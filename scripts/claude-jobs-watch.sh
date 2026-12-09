#!/usr/bin/env bash
# Claude scheduled-job watchdog — runs every 30 min via launchd (macOS).
#
# Why: the com.claude.* LaunchAgents (daily-log, aggregate, weekly-log,
# config-push, config-sync) fail silently. 2026-12-05 a half-finished npm
# update left `claude` non-executable and every job died with exit 126 for
# four days before anyone noticed. This script must NOT depend on `claude`
# itself — it is plain bash + curl.
#
# Checks, per tick:
#   1. `claude --version` in the same environment the jobs use (nvm) — catches
#      a broken binary before the next job even runs.
#   2. Each job's LastExitStatus from launchd. A failed run alerts once
#      (keyed by the job log's mtime), at most one alert per job per 6 h.
#   3. A job that is not loaded in launchd at all.
#   4. A job whose log has not been touched for longer than its schedule
#      allows (job never fired).
# All findings of one tick go out as a single Telegram message. A recovery
# message is sent once when everything is healthy again.
#
# First run only records the current state (no alert for failures that
# predate the install).
#
# Usage: claude-jobs-watch.sh            normal tick
#        claude-jobs-watch.sh --dry-run  print the message instead of sending
#        claude-jobs-watch.sh --test     send one test message and exit
set -uo pipefail

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

LOG_DIR="${CLAUDE_JOBS_WATCH_LOGS:-${HOME}/.claude/logs}"
STATE_DIR="${CLAUDE_JOBS_WATCH_STATE:-${HOME}/.claude/state/jobs-watch}"
LOG_FILE="${HOME}/.claude/logs/jobs-watch.log"
ENV_FILE="${HOME}/.claude/channels/telegram/.env"
ACCESS_FILE="${HOME}/.claude/channels/telegram/access.json"
REALERT_SEC=21600          # per job: at most one alert per 6 h

# label | log file | max seconds between runs (schedule + slack)
JOBS=(
  "com.claude.config-push|push.log|10800"               # hourly      → 3 h
  "com.claude.config-sync|sync.log|93600"               # daily 07:30 → 26 h
  "com.claude.daily-log|daily.log|93600"                # daily 22:00 → 26 h
  "com.claude.daily-log-aggregate|aggregate.log|93600"  # daily 23:00 → 26 h
  "com.claude.weekly-log|weekly.log|612000"             # Thu 12:30   → 7 d 2 h
)

FIRST_RUN=0
[[ -d "$STATE_DIR" ]] || FIRST_RUN=1
mkdir -p "${HOME}/.claude/logs" "$STATE_DIR"

log() { printf '%s [jobs-watch] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >> "$LOG_FILE"; }

mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0; }

send_telegram() {
  local msg="$1" chat_id=""
  if (( DRY_RUN )); then printf '%s\n' "--- would send ---" "$msg"; return 0; fi
  # shellcheck disable=SC1090
  [[ -r "$ENV_FILE" ]] && source "$ENV_FILE"
  if [[ -r "$ACCESS_FILE" ]]; then
    chat_id=$(python3 -c 'import json,sys
try:
    a=json.load(open(sys.argv[1])).get("allowFrom",[])
    print(a[0] if a else "")
except Exception: pass' "$ACCESS_FILE" 2>/dev/null || true)
  fi
  if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "$chat_id" ]]; then
    log "send skipped (token=${TELEGRAM_BOT_TOKEN:+present} chat_id=${chat_id:-empty})"
    return 1
  fi
  if curl -s -m 15 -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
       --data-urlencode "chat_id=${chat_id}" --data-urlencode "text=${msg}" \
       | grep -q '"ok":true'; then
    log "telegram sent"
    return 0
  fi
  log "telegram send failed"
  return 1
}

if [[ "${1:-}" == "--test" ]]; then            # verify the Telegram path end to end
  send_telegram "🔔 jobs-watch 테스트 알림 ($(hostname -s 2>/dev/null || uname -n) $(date '+%m/%d %H:%M')) — 실제 장애 아님"
  exit $?
fi

NOW=$(date +%s)
PROBLEMS=()        # lines for the message
ANY_BAD=0          # anything unhealthy this tick (alerted or suppressed)

# should_alert <key> <fingerprint> — true if this failure was not alerted yet
# (different fingerprint) and the last alert for this key is older than REALERT_SEC.
should_alert() {
  local fp="$2" f="${STATE_DIR}/$1" old_fp="" old_at=0
  [[ -f "$f" ]] && read -r old_fp old_at < "$f"
  [[ "$old_fp" == "$fp" ]] && return 1          # same failed run — already alerted
  (( NOW - ${old_at:-0} < REALERT_SEC )) && return 1   # new failure, inside quiet window
  return 0
}
mark_alerted() { printf '%s %s\n' "$2" "$NOW" > "${STATE_DIR}/$1"; }

# report <key> <fingerprint> <message line>
report() {
  ANY_BAD=1
  if (( FIRST_RUN )); then
    printf '%s 0\n' "$2" > "${STATE_DIR}/$1"   # baseline: known failure, no quiet window
  elif should_alert "$1" "$2"; then
    PROBLEMS+=("$3")
    (( DRY_RUN )) || mark_alerted "$1" "$2"
  fi
}

# ---- 1. claude binary in the jobs' environment --------------------------------
VER_OUT=$(perl -e 'alarm 60; exec @ARGV' /bin/zsh -c \
  'export NVM_DIR="$HOME/.nvm"; [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"; ${CLAUDE_JOBS_WATCH_BIN:-claude} --version' 2>&1)
VER_RC=$?
if (( VER_RC != 0 )); then
  report "claude-binary" "rc${VER_RC}" \
    "• claude 실행 불가 (exit ${VER_RC}): $(printf '%s' "$VER_OUT" | tail -1 | cut -c1-120)"
else
  rm -f "${STATE_DIR}/claude-binary"
fi

# ---- 2~4. each job -----------------------------------------------------------
for entry in "${JOBS[@]}"; do
  IFS='|' read -r label logname max_age <<<"$entry"
  short="${label#com.claude.}"
  logf="${LOG_DIR}/${logname}"
  lm=$(mtime "$logf")

  info=$(launchctl list "$label" 2>/dev/null)
  if [[ -z "$info" ]]; then
    report "$label" "unloaded" "• ${short}: launchd 에 등록되어 있지 않음"
    continue
  fi

  raw=$(printf '%s\n' "$info" | sed -n 's/.*"LastExitStatus" = \([0-9-]*\);.*/\1/p')
  raw=${raw:-0}
  rc=$raw
  (( raw > 255 )) && rc=$(( raw >> 8 ))        # launchd reports a wait status

  if (( rc != 0 )); then
    last=$(tail -1 "$logf" 2>/dev/null | cut -c1-120)
    report "$label" "fail-${lm}" "• ${short}: 실패 (exit ${rc}) — ${last:-로그 없음}"
    continue
  fi

  if (( lm > 0 && NOW - lm > max_age )); then
    report "$label" "stale-${lm}" "• ${short}: $(( (NOW - lm) / 3600 ))시간째 실행 기록 없음"
    continue
  fi

  rm -f "${STATE_DIR}/${label}"                # healthy → forget old failure
done

HOST="$(hostname -s 2>/dev/null || uname -n)"
FLAG="${STATE_DIR}/.alerting"

if (( FIRST_RUN )); then
  log "first run — baseline recorded (any_bad=${ANY_BAD}), no alert"
  (( ANY_BAD )) && touch "$FLAG"               # so recovery from pre-existing failures is announced
  exit 0
fi

if (( ${#PROBLEMS[@]} > 0 )); then
  msg="⚠️ Claude 예약 작업 이상 (${HOST} $(date '+%m/%d %H:%M'))"$'\n'
  for p in "${PROBLEMS[@]}"; do msg+="${p}"$'\n'; done
  msg+="로그: ~/.claude/logs/"
  log "alert: ${PROBLEMS[*]}"
  if send_telegram "$msg"; then (( DRY_RUN )) || touch "$FLAG"; fi
  exit 2
fi

if (( ANY_BAD == 0 )) && [[ -f "$FLAG" ]]; then
  (( DRY_RUN )) || rm -f "$FLAG"
  log "recovered"
  send_telegram "✅ Claude 예약 작업 정상 복귀 (${HOST} $(date '+%m/%d %H:%M'))"
fi
exit 0
