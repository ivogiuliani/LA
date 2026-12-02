#!/bin/bash
#
# daily_publish.sh — wrapper invocato da launchd (poll ogni 30 min).
#
# Pipeline:
#   1.  radar.py (se il radar di oggi manca)
#   1b. generate_radar_report.py (draft pitch + contatti + dashboard HTML)
#   2.  generate_journal.py (articoli draft)
#   3.  publish_all_drafts.py (publish + pitch + follow-up + digest mail)
#   4.  feature_pitch.py (proposte feature alle testate locali)
#   5.  commit+push finale dello stato (log outreach, cache, dedup)
#
# Idempotenza giornaliera:
#   - no-op prima delle TARGET_HOUR
#   - no-op se il log di oggi contiene la riga canonica
#     "=== daily_publish END ===" (scritta SOLO a run completato con
#     successo — i fallimenti scrivono "END (failed ...)" che NON
#     matcha, così il poll successivo ritenta)
#   - cross-rail: marker _system/outreach/.last_digest_date condiviso
#     via git con GitHub Actions; letto da origin/main (immune a
#     working tree sporco), chi arriva primo vince.
#
# Log:  _system/logs/daily_publish_YYYY-MM-DD.log
# Lock: mkdir atomico — una sola istanza alla volta.

set -uo pipefail

# Git SEMPRE non-interattivo: un prompt credenziali / pager / editor di
# rebase appenderebbe la pipeline a tempo indefinito (è un altro modo in
# cui un git "si inceppa"). Forziamo no-prompt + no-pager.
export GIT_TERMINAL_PROMPT=0
export GIT_PAGER=cat
export GIT_EDITOR=true

# Claude via ABBONAMENTO (policy 2026-09-16): i modelli passano da
# llm_client.py → Claude Code CLI headless (login keychain sul Mac, token
# CLAUDE_CODE_OAUTH_TOKEN sul VPS). launchd/systemd hanno un PATH minimo:
# rendiamo visibile la CLI installata da npm (l'adapter ha comunque i suoi
# fallback hardcoded, questo è cintura+bretelle).
export PATH="$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"

# Override per il rail server (systemd setta MYVILLA_ROOT=/opt/myvilla/LA);
# default = runtime storico del Mac, così il launchd resta compatibile.
PROJECT_ROOT="${MYVILLA_ROOT:-/Users/ivogiuliani/Code/myvilla-la}"
cd "$PROJECT_ROOT" || exit 1

# Ora-target: la pipeline gira solo a partire da questa ora locale.
# Pattern poll-based (come io.giuliani.fallingknife): robusto allo
# sleep del Mac — launchd esegue l'intervallo perso appena sveglio.
TARGET_HOUR="${TARGET_HOUR:-5}"   # 05:00 locali (2026-10-13: di notte per non consumare il piano Claude di giorno)

# Tetto di tempo per il radar. Una singola API lenta (es. x.ai/Grok che
# manda dati col contagocce oltre il read-timeout per-richiesta, o rete
# degradata con decine di chiamate) può tenere il radar appeso per ORE e
# bloccare TUTTA la pipeline prima della digest — è quello che è successo
# il 14/06 (report non arrivato). Oltre il tetto il radar viene ucciso e
# si prosegue: la digest deve partire comunque.
RADAR_MAX_SECONDS="${RADAR_MAX_SECONDS:-1500}"  # 25 min

TODAY="$(date +%Y-%m-%d)"
CURRENT_HOUR="$(date +%-H)"
RADAR_FILE="_system/radar/reports/radar_${TODAY}.json"
LOG_DIR="_system/logs"
LOG_FILE="${LOG_DIR}/daily_publish_${TODAY}.log"
LOCK_FILE="${LOG_DIR}/.daily_publish.lock"
MARKER_FILE="_system/outreach/.last_digest_date"
GIT_HEAL_EVENT=0   # 1 se in questo poll abbiamo ripulito un git a metà

mkdir -p "$LOG_DIR"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# Esegue un comando con un tetto di tempo (macOS non ha `timeout`).
# Alla scadenza: SIGTERM, poi SIGKILL dopo 8s. La verifica del file
# prodotto a valle decide se proseguire o saltare gli step dipendenti.
run_with_timeout() {
    local secs="$1"; shift
    "$@" &
    local cmd_pid=$!
    ( sleep "$secs"; kill -TERM "$cmd_pid" 2>/dev/null
      sleep 8; kill -KILL "$cmd_pid" 2>/dev/null ) &
    local watch_pid=$!
    wait "$cmd_pid" 2>/dev/null
    local rc=$?
    kill -TERM "$watch_pid" 2>/dev/null   # disarma il watchdog
    wait "$watch_pid" 2>/dev/null
    return $rc
}

# Vero se git è NEL MEZZO di un'operazione (rebase/merge appeso). È solo
# uno stat su .git — nessuna rete — quindi è cheap abbastanza da girare
# anche nel percorso di no-op.
git_mid_operation() {
    [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ] || [ -f .git/MERGE_HEAD ]
}

# ── Git self-heal: ripulisce uno stato git a metà (rebase/merge appeso) ──
# Un rebase rimasto APPESO (.git/rebase-merge da un pull --rebase
# interrotto, o un processo git ucciso dal watchdog run_with_timeout)
# blocca OGNI pull/push successivo: il marker .last_digest_date non
# raggiunge più origin → l'altro rail invia una 2ª digest E rigenera lo
# stesso articolo con uno slug diverso (split-brain, incidente 06-22).
# Questa funzione gira SOTTO IL LOCK (una sola istanza locale): qualunque
# dir rebase presente è perciò ORFANA di un run morto, quindi è sicuro
# abortirla. Preferiamo `git rebase --abort` (ripristina lo stato
# pre-rebase); se fallisce, HEAD conserva comunque il lavoro committato e
# rimuoviamo a mano le dir di controllo. Mai distruttiva sul contenuto.
heal_git_state() {
    if ! git_mid_operation; then
        # Nessuna operazione a metà: ripulisci solo un puntatore REBASE_HEAD
        # orfano (innocuo, ma fa rumore in .git).
        [ -f .git/REBASE_HEAD ] && rm -f .git/REBASE_HEAD
        return 0
    fi
    if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ]; then
        local rdir=".git/rebase-merge"
        [ -d .git/rebase-apply ] && rdir=".git/rebase-apply"
        local mt age_min="?"
        mt="$(stat -f %m "$rdir" 2>/dev/null || stat -c %Y "$rdir" 2>/dev/null)"
        [ -n "$mt" ] && age_min=$(( ( $(date +%s) - mt ) / 60 ))
        log "  ⚠ GIT SELF-HEAL: rebase appeso (~${age_min} min) da un run precedente — git rebase --abort"
        if run_with_timeout 30 git rebase --abort >> "$LOG_FILE" 2>&1; then
            log "    ✓ rebase --abort riuscito — working tree ripristinato"
        else
            log "    ⚠ rebase --abort fallito — rimuovo $rdir + REBASE_HEAD a mano (HEAD conserva il lavoro)"
            rm -rf .git/rebase-merge .git/rebase-apply
            rm -f .git/REBASE_HEAD
        fi
        GIT_HEAL_EVENT=1
    fi
    if [ -f .git/MERGE_HEAD ]; then
        log "  ⚠ GIT SELF-HEAL: merge appeso — git merge --abort"
        run_with_timeout 30 git merge --abort >> "$LOG_FILE" 2>&1 || rm -f .git/MERGE_HEAD
        GIT_HEAL_EVENT=1
    fi
}

# ── No-op #1: troppo presto (silenzioso) ───────────────────────────
if [ "$CURRENT_HOUR" -lt "$TARGET_HOUR" ]; then
    exit 0
fi

# ── No-op #2: già completato oggi (silenzioso) ─────────────────────
# Matcha SOLO la riga canonica di successo. "END (failed ...)" /
# "END (dry-run)" / "END (radar failed)" non matchano → retry al
# prossimo poll. È sicuro ritentare: radar esistente viene riusato,
# journal ha i cooldown, i pitch hanno il dedup URL, la digest ha il
# marker cross-rail.
#
# ECCEZIONE CRITICA (root cause del blocco di ~23h del 06-22): se git è a
# metà di un'operazione (rebase/merge appeso), NON usciamo qui. Altrimenti
# la pulizia (sotto il lock, allo START) non viene MAI raggiunta finché
# l'END resta nel log di OGGI → i push restano bloccati fino al log fresco
# di domani. Lasciando passare questo poll, heal_git_state ripulisce entro
# 30 min e i push si sbloccano. git_mid_operation è solo uno stat su .git:
# il no-op resta cheap come deve.
if [ -f "$LOG_FILE" ] && grep -q "=== daily_publish END ===" "$LOG_FILE" \
   && ! git_mid_operation; then
    exit 0
fi

# ── Lock: una sola istanza alla volta ──────────────────────────────
if ! mkdir "$LOCK_FILE" 2>/dev/null; then
    exit 0
fi
trap 'rmdir "$LOCK_FILE" 2>/dev/null' EXIT

log "=== daily_publish START ==="
log "PWD: $(pwd)"
log "Python: $(which python3) ($(python3 --version 2>&1))"

# ── Controllo ambiente LLM (solo log, non bloccante) ─────────────────
# Stato dell'adapter: backend, binario CLI, auth (loggedIn/subscription),
# alias modello per tier. Se la CLI manca o non è autenticata gli script
# degradano da soli (LLMUnavailable → step saltato): qui lo rendiamo
# visibile nel log del giorno, così il digest di debug lo mostra.
LLM_STATUS="$(python3 _system/scripts/llm_client.py --status 2>/dev/null | python3 -c '
import json, sys
try:
    s = json.load(sys.stdin)
except Exception:
    print("status non leggibile"); sys.exit(0)
auth = s.get("auth") or {}
logged = auth.get("loggedIn") if isinstance(auth, dict) else None
sub = auth.get("subscriptionType", "?") if isinstance(auth, dict) else "?"
backend = s.get("backend"); cli = s.get("cli") or "ASSENTE"
tok = s.get("oauth_token_in_env"); key = s.get("api_key_in_env"); models = s.get("models")
print(f"backend={backend} cli={cli} loggedIn={logged} subscription={sub} "
      f"oauth_token_env={tok} api_key_env={key} models={models}")
' 2>/dev/null)"
log "LLM: ${LLM_STATUS:-status non disponibile}"
case "$LLM_STATUS" in
    *"cli=ASSENTE"*)     log "  ⚠ Claude Code CLI non trovata: gli step LLM verranno saltati (npm i -g @anthropic-ai/claude-code)";;
    *"loggedIn=False"*)  log "  ⚠ Claude Code non autenticata: gli step LLM verranno saltati (claude login / CLAUDE_CODE_OAUTH_TOKEN)";;
esac
case "$LLM_STATUS" in
    *"api_key_env=True"*) log "  ⚠ ANTHROPIC_API_KEY ancora nell'ambiente/.env: ignorata dall'adapter, ma va rimossa (policy abbonamento)";;
esac
if [ "${MYVILLA_LLM_BACKEND:-}" = "api" ]; then
    log "  ⚠ MYVILLA_LLM_BACKEND=api: backend a consumo (consentito SOLO con MYVILLA_ALLOW_API=1, emergenza)"
fi

# Riepilogo delle chiamate LLM del giorno (da _system/logs/llm_calls.jsonl).
# Chiamata all'END: la riga "billed" deve restare 0.
log_llm_usage() {
    local f="${LOG_DIR}/llm_calls.jsonl"
    [ -f "$f" ] || { log "LLM oggi: nessuna chiamata registrata"; return 0; }
    local summary
    summary="$(grep "\"ts\": \"${TODAY}" "$f" 2>/dev/null | python3 -c '
import json, sys, collections
n = 0; billed = 0; other = 0; cost = 0.0; tiers = collections.Counter()
for line in sys.stdin:
    try: e = json.loads(line)
    except Exception: continue
    n += 1; tiers[e.get("tier")] += 1
    billed += 1 if e.get("billed") else 0
    other += 1 if e.get("backend") != "claude_code" else 0
    cost += e.get("cost_reported_usd") or 0
print(f"{n} chiamate {dict(tiers)} · backend non-CLI={other} · billed={billed} · equivalente API ${cost:.2f} (non fatturato)")
' 2>/dev/null)"
    log "LLM oggi: ${summary:-n/d}"
    case "$summary" in
        *"billed=0"*) ;;
        *"billed="*) log "  ⚠ chiamate FATTURATE rilevate oggi (backend api): verificare _system/logs/llm_calls.jsonl";;
    esac
}

# ── Self-heal git + Sync + cross-rail guard ────────────────────────
# CAUSA RADICE della doppia digest (21-22/6): un rebase rimasto APPESO da un
# run precedente (.git/rebase-merge, da un pull --rebase interrotto su un
# conflitto di file di stato, o da un git ucciso dal watchdog) blocca OGNI
# pull/push successivo → il marker .last_digest_date non raggiunge più
# origin → l'altro rail (cloud) invia una SECONDA digest e rigenera lo
# stesso articolo. heal_git_state torna a uno stato pulito (vedi sopra).
heal_git_state
# pull --rebase --autostash NON-INTERATTIVO e con TETTO DI TEMPO: l'autostash
# è ESSENZIALE (i run precedenti lasciano file di stato modificati, senza
# autostash il pull fallisce); il timeout impedisce che una rete col
# contagocce appenda la pipeline. Su fallimento/timeout: self-heal (abort
# di un eventuale rebase lasciato a metà dal kill) + fetch, così il marker
# resta leggibile da origin/main via git show (immune al working tree).
log "git pull --rebase --autostash per sincronizzare lo stato..."
if ! run_with_timeout 120 git pull --rebase --autostash origin main >> "$LOG_FILE" 2>&1; then
    log "  ⚠ git pull fallito/timeout — self-heal + fetch del marker da origin"
    heal_git_state
    run_with_timeout 60 git fetch origin main >> "$LOG_FILE" 2>&1 || \
        log "  ⚠ anche il fetch è fallito (offline?)"
fi

REMOTE_MARKER="$(git show "origin/main:${MARKER_FILE}" 2>/dev/null | tr -d '[:space:]')"
LOCAL_MARKER="$(cat "$MARKER_FILE" 2>/dev/null | tr -d '[:space:]')"
if [ "$REMOTE_MARKER" = "$TODAY" ] || [ "$LOCAL_MARKER" = "$TODAY" ]; then
    log "Digest di oggi già inviato dall'altro rail (marker=$TODAY) — skip."
    # Se un run precedente aveva lasciato commit NON pushati (push bloccato
    # da un rebase appeso, ora risolto da heal_git_state), portiamoli su
    # origin adesso: niente force, è un fast-forward dopo il pull --rebase
    # qui sopra. Così lo stato locale non resta orfano. Non fatale.
    if [ -n "$(git log origin/main..HEAD --oneline 2>/dev/null)" ]; then
        log "  commit locali in attesa → git push origin main (fast-forward, no force)"
        run_with_timeout 60 git push origin main >> "$LOG_FILE" 2>&1 || \
            log "  ⚠ push dei commit in attesa fallito (riproverà il prossimo run)"
    fi
    [ "$GIT_HEAL_EVENT" = "1" ] && \
        log "Nota: git self-heal eseguito in questo poll — push sbloccati."
    # Riga canonica così i poll successivi diventano no-op silenziosi.
    log "=== daily_publish END ==="
    exit 0
fi

# ── Rail senza Claude: lascia la giornata a chi ce l'ha (2026-10-13) ──
# Incidente 16/09→13/10: il VPS gira per primo (~08:05) ma senza token
# dell'abbonamento; saltava la generazione degli articoli e poi "prenotava"
# comunque la giornata (marker + digest), così GitHub Actions, che ha il token
# come secret, trovava il marker e saltava: zero articoli per 4 settimane.
# Ora un rail senza Claude NON prenota la giornata fino a LLM_DEFER_UNTIL_HOUR
# (default 23, ora locale): esce con una riga END non canonica, i poll
# successivi riprovano e, se nel frattempo un rail con Claude ha pubblicato,
# vedono il marker e chiudono. Dopo l'ora limite gira lo stesso (digest senza
# articoli) come ultima rete. Un rail con Claude non è toccato da questo blocco.
# Disponibile = CLI presente E (login attivo O token dell'abbonamento nel .env).
case "$LLM_STATUS" in
    ""|*"non leggibile"*|*"cli=ASSENTE"*)              LLM_OK=0;;
    *"loggedIn=True"*|*"oauth_token_env=True"*)        LLM_OK=1;;
    *)                                                 LLM_OK=0;;
esac
DEFER_UNTIL="${LLM_DEFER_UNTIL_HOUR:-23}"
if [ "$LLM_OK" = "0" ] && [ "$CURRENT_HOUR" -lt "$DEFER_UNTIL" ] && [ "${DRY_RUN:-0}" != "1" ]; then
    log "⚠ Claude non disponibile su questo rail: qui niente articoli né pitch."
    log "  Lascio la giornata a un rail con Claude (GitHub Actions) fino alle ${DEFER_UNTIL}:00; poi ultima rete."
    log "=== daily_publish END (deferred: no LLM) ==="
    exit 0
fi

# Step 1: radar di oggi. Se manca lo lanciamo noi (auto-sufficiente),
# con tetto di tempo. Se non lo produce (timeout/rete) NON usciamo:
# proseguiamo saltando solo gli step che dipendono dal radar — la
# digest e l'outreach devono partire comunque.
RADAR_OK=1
if [ ! -f "$RADAR_FILE" ]; then
    log "Radar di oggi non trovato — lancio radar.py (tetto ${RADAR_MAX_SECONDS}s)..."
    run_with_timeout "$RADAR_MAX_SECONDS" python3 _system/scripts/radar.py >> "$LOG_FILE" 2>&1
    RADAR_EXIT=$?
    log "radar.py exit code: $RADAR_EXIT"
    if [ ! -f "$RADAR_FILE" ]; then
        RADAR_OK=0
        log "⚠ radar non ha prodotto $RADAR_FILE (timeout o rete)."
        log "  Proseguo SENZA gli step che dipendono dal radar; digest e"
        log "  outreach partono comunque (un radar appeso non deve più"
        log "  bloccare il report giornaliero)."
    fi
fi
[ "$RADAR_OK" = "1" ] && \
    log "Radar trovato: $RADAR_FILE ($(stat -f '%z' "$RADAR_FILE") bytes)"

# Step 1b: generate_radar_report — draft pitch + contatti editoriali +
# dashboard HTML. Non-bloccante. Dipende dal radar.
if [ "$RADAR_OK" = "1" ]; then
    log "--- generate_radar_report.py (draft + contatti + dashboard) ---"
    python3 _system/scripts/generate_radar_report.py --radar "$RADAR_FILE" \
        >> "$LOG_FILE" 2>&1 || log "generate_radar_report errore non bloccante (continuo)"
else
    log "--- generate_radar_report.py — SKIP (radar non disponibile) ---"
fi

# Step 1c: reply_monitor — rileva risposte e bounce dei giornalisti.
# GAP storico: non era schedulato da NESSUNA parte → bounce/risposte
# fermi al 23/4, blacklist stantia, dashboard "Risposte: 0" cieca.
# --since limita la scansione Gmail agli ultimi 60 giorni (quota).
# Non-bloccante.
log "--- reply_monitor.py (risposte + bounce) ---"
SINCE_DATE="$(date -v-60d +%Y-%m-%d 2>/dev/null || date -d '60 days ago' +%Y-%m-%d)"
python3 _system/scripts/reply_monitor.py --since "$SINCE_DATE" \
    >> "$LOG_FILE" 2>&1 || log "reply_monitor errore non bloccante (continuo)"

# DRY_RUN=1 → simula senza spedire mail né pubblicare (smoke test)
DRY_FLAGS=""
FP_DRY=""
if [ "${DRY_RUN:-0}" = "1" ]; then
    log "DRY_RUN=1 — modalità simulazione, niente email/push"
    DRY_FLAGS="--dry-run --no-email --no-push"
    FP_DRY="--dry-run"
fi

# Step 1d: ig_publisher — CANALE DISMESSO 2026-07-06 (decisione Ivo:
# niente più contenuti Instagram, né produzione né engagement). Lo script
# resta nel repo, dormiente; il refresh settimanale del token IG continua
# (account vivo, riattivabile). Per riaccendere: ripristinare questo step.
log "--- ig_publisher.py — SKIP (canale IG dismesso 2026-07-06) ---"

# Step 1d-bis: x_publisher — PRODUZIONE SOCIAL DISMESSA 2026-08-05
# (decisione Ivo: stop a tutti i contenuti social; restano solo articoli
# sito + outreach stampa). Script dormiente nel repo; le chiavi X OAuth1
# restano nel .env (riattivazione = ripristinare questo step).
log "--- x_publisher.py — SKIP (produzione social dismessa 2026-08-05) ---"

# Step 2: generate_journal — dipende dal radar. Se saltato, GEN_EXIT=0
# (non è un fallimento: la digest può comunque chiudere con successo).
GEN_EXIT=0
if [ "$RADAR_OK" = "1" ]; then
    log "--- generate_journal.py ---"
    python3 _system/scripts/generate_journal.py \
        --radar "$RADAR_FILE" \
        --min-score 14 \
        --max-articles 1 \
        >> "$LOG_FILE" 2>&1
    GEN_EXIT=$?
    log "generate_journal.py exit code: $GEN_EXIT"
else
    log "--- generate_journal.py — SKIP (radar non disponibile) ---"
fi

# Step 3: publish_all_drafts (gestisce coda vuota senza problemi)
log "--- publish_all_drafts.py $DRY_FLAGS ---"
python3 _system/scripts/publish_all_drafts.py $DRY_FLAGS \
    >> "$LOG_FILE" 2>&1
PUB_EXIT=$?
log "publish_all_drafts.py exit code: $PUB_EXIT"

# Step 3a: pulizia proposte social stantie (>7 giorni) → _archive.
# Il pannello deve mostrare solo contenuto attuale: un post reattivo
# su una notizia vecchia è rumore per chi gestisce i social.
mkdir -p _archive/social
find _drafts/social _system/social/posts/reactive -name "*.md" -mtime +7 \
    -exec mv {} _archive/social/ \; 2>/dev/null || true

# Step 3a-bis: rotazione magazzino proposte — tieni solo le 3 reactive
# IG + 2 X più recenti, archivia le eccedenti (il pannello ne mostra
# comunque max 3/2: il magazzino deve rispecchiare la vetrina).
python3 - << 'PRUNE'
from pathlib import Path
import shutil
arch = Path("_archive/social"); arch.mkdir(parents=True, exist_ok=True)
for pattern, keep in (("-ig-", 3), ("-x-", 2)):
    files = []
    for d in (Path("_drafts/social"), Path("_system/social/posts/reactive")):
        if d.exists():
            files += [f for f in d.glob("*.md") if pattern in f.name]
    files.sort(key=lambda f: f.stat().st_mtime, reverse=True)
    for f in files[keep:]:
        shutil.move(str(f), str(arch / f.name))
        print(f"  [rotazione] archiviato {f.name}")
PRUNE

# Step 3b: generate_social — PRODUZIONE SOCIAL DISMESSA 2026-08-05
# (era rimasto solo X dopo il pivot 2026-07-06; ora stop totale).
# Script dormiente nel repo. Per riaccendere: ripristinare questo step.
log "--- generate_social.py — SKIP (produzione social dismessa 2026-08-05) ---"

# Step 3c: ig_viral_radar — CANALE DISMESSO 2026-07-06 (con tutto IG:
# anche l'engagement sui post virali altrui). Script dormiente nel repo;
# risparmio: ~$10-12/mese di Apify. Per riaccendere: ripristinare lo step.
log "--- ig_viral_radar.py — SKIP (canale IG dismesso 2026-07-06) ---"

# Step 3d: generate_evergreen — CANALE DISMESSO 2026-07-06 (evergreen
# era solo Instagram). Script + grading immagini dormienti nel repo.
log "--- generate_evergreen.py — SKIP (canale IG dismesso 2026-07-06) ---"

# Step 3e: social_digest — DISMESSO 2026-08-05 insieme alla produzione
# social (la digest fotografava solo contenuti social: senza produzione
# sarebbe sempre vuota). Script dormiente nel repo.
log "--- social_digest.py — SKIP (produzione social dismessa 2026-08-05) ---"

# Step 4: feature_pitch — non-bloccante
# ── Fase 2 (2026-09-16): richieste dei giornalisti (bozze, mai invio) e,
#    il lunedì, la bozza LinkedIn del founder. Entrambi non fatali. ──
log "--- journalist_requests.py (bozze da MV/JournoRequests) ---"
python3 _system/scripts/journalist_requests.py >> "$LOG_FILE" 2>&1 || log "  ⚠ journalist_requests.py fallito (non fatale)"
if [ "$(date +%u)" = "1" ]; then
    log "--- linkedin_founder_drafts.py (lunedì) ---"
    python3 _system/scripts/linkedin_founder_drafts.py >> "$LOG_FILE" 2>&1 || log "  ⚠ linkedin_founder_drafts.py fallito (non fatale)"
fi
log "--- lead_intake.py --rebuild-from-label (riallinea i lead acked dal rail cloud) ---"
python3 _system/scripts/lead_intake.py --rebuild-from-label --no-llm >> "$LOG_FILE" 2>&1 || log "  ⚠ lead_intake rebuild fallito (non fatale)"

# ── Rapporto traffico mensile (2026-09-24): dal 3 al 6 del mese (dal 2026-12-02:
#    prima partiva il 1°, ma Search Console consolida i dati con 2-3 giorni di
#    ritardo e gli ultimi giorni del mese mancavano), idempotente per mese
#    (marker _system/history/.last_seo_report); senza service account esce da
#    solo con skip. Destinatari da .env SEO_REPORT_TO / SEO_REPORT_CC. ──
if [ "$(date +%-d)" -ge 3 ] && [ "$(date +%-d)" -le 6 ] && [ "${DRY_RUN:-0}" != "1" ]; then
    log "--- seo_monthly_report.py (rapporto traffico del mese scorso) ---"
    python3 _system/scripts/seo_monthly_report.py >> "$LOG_FILE" 2>&1 || log "  ⚠ seo_monthly_report.py fallito (non fatale)"
fi

log "--- feature_pitch.py $FP_DRY ---"
python3 _system/scripts/feature_pitch.py $FP_DRY >> "$LOG_FILE" 2>&1 || \
    log "feature_pitch.py errore non bloccante (continuo)"

# Step 5: commit+push finale dello stato. feature_pitch (e gli step
# precedenti) scrivono file TRACKED (feature_pitch_log.jsonl, cache
# scraper, send_log...) DOPO il push interno di publish_all_drafts:
# senza questo commit il working tree resta sporco, il pull del run
# successivo fallirebbe e i due rail divergerebbero (split-brain).
if [ "${DRY_RUN:-0}" != "1" ]; then
    if ! git diff --quiet || ! git diff --cached --quiet; then
        log "--- commit finale stato post-run ---"
        git add -A >> "$LOG_FILE" 2>&1
        git commit -m "Daily pipeline state ${TODAY} (post-run) [skip ci]" \
            >> "$LOG_FILE" 2>&1 || true
        # Push resiliente a un origin avanzato (l'altro rail ha pushato
        # durante il run): su rifiuto/timeout NON forziamo — self-heal +
        # pull --rebase --autostash (fast-forward dei nostri commit sopra
        # origin) e ritentiamo. Mai force-push: non clobberiamo il cloud.
        if ! run_with_timeout 90 git push origin main >> "$LOG_FILE" 2>&1; then
            log "  ⚠ push stato finale rifiutato/timeout — self-heal + pull --rebase + retry"
            heal_git_state
            run_with_timeout 90 git pull --rebase --autostash origin main >> "$LOG_FILE" 2>&1 || \
                heal_git_state
            run_with_timeout 90 git push origin main >> "$LOG_FILE" 2>&1 || \
                log "  ⚠ push stato finale ancora fallito (il prossimo run farà pull --autostash)"
        fi
    fi
fi

# Riepilogo chiamate LLM del giorno (solo log).
log_llm_usage

# Riga canonica SOLO a successo: i poll successivi della giornata
# diventano no-op. Su fallimento il poll dopo 30 min ritenta.
if [ $GEN_EXIT -eq 0 ] && [ $PUB_EXIT -eq 0 ]; then
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log "=== daily_publish END (dry-run) ==="
    else
        [ "$RADAR_OK" = "0" ] && \
            log "Nota: radar saltato (timeout/rete); digest e outreach inviati comunque."
        [ "$GIT_HEAL_EVENT" = "1" ] && \
            log "Nota: git self-heal eseguito (rebase/merge appeso ripulito) — push sbloccati."
        log "=== daily_publish END ==="
    fi
    exit 0
fi

log "=== daily_publish END (failed gen=$GEN_EXIT pub=$PUB_EXIT) ==="
if [ $GEN_EXIT -ne 0 ]; then
    exit $GEN_EXIT
fi
exit $PUB_EXIT
