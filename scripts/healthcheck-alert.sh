#!/usr/bin/env bash
# healthcheck-alert.sh — Run healthcheck.sh and send Telegram alerts ONLY on
# state transitions (OK -> WARN/FAIL, recovery -> OK) or after ALERT_REPEAT_HOURS.
# Designed for systemd timer execution (zero persistent RAM footprint).
#
# Config file: /etc/dpowcoin/healthcheck-alert.env (chmod 600, root:root)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ALERT_ENV_FILE:-/etc/dpowcoin/healthcheck-alert.env}"
STATE_DIR="${ALERT_STATE_DIR:-/var/lib/dpowcoin-health}"
STATE_FILE="${STATE_DIR}/last_state"
TS_FILE="${STATE_DIR}/last_alert_ts"

if [[ -r "${ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
fi

TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
NODE_LABEL="${NODE_LABEL:-$(hostname -f 2>/dev/null || hostname)}"
ALERT_REPEAT_HOURS="${ALERT_REPEAT_HOURS:-6}"

mkdir -p "${STATE_DIR}"
chmod 0700 "${STATE_DIR}"

set +e
OUTPUT="$("${SCRIPT_DIR}/healthcheck.sh" 2>&1)"
RC=$?
set -e

case "${RC}" in
    0) CUR_STATE="OK" ;;
    2) CUR_STATE="WARN" ;;
    *) CUR_STATE="FAIL" ;;
esac

PREV_STATE="OK"
[[ -r "${STATE_FILE}" ]] && PREV_STATE="$(cat "${STATE_FILE}")"

LAST_TS=0
[[ -r "${TS_FILE}" ]] && LAST_TS="$(cat "${TS_FILE}")"
NOW_TS="$(date +%s)"
REPEAT_SECS="$((ALERT_REPEAT_HOURS * 3600))"

SHOULD_NOTIFY=0
SUBJECT=""

if [[ "${CUR_STATE}" != "OK" ]]; then
    if [[ "${PREV_STATE}" != "${CUR_STATE}" ]]; then
        SHOULD_NOTIFY=1
        SUBJECT="[${CUR_STATE}] Dpowcoin VPS (${NODE_LABEL})"
    elif [[ "$((NOW_TS - LAST_TS))" -ge "${REPEAT_SECS}" ]]; then
        SHOULD_NOTIFY=1
        SUBJECT="[${CUR_STATE} reminder] Dpowcoin VPS (${NODE_LABEL})"
    fi
elif [[ "${PREV_STATE}" != "OK" ]]; then
    SHOULD_NOTIFY=1
    SUBJECT="[RECOVERED] Dpowcoin VPS (${NODE_LABEL})"
fi

printf '%s\n' "${CUR_STATE}" > "${STATE_FILE}"

send_telegram() {
    local msg="$1"
    [[ -n "${TELEGRAM_BOT_TOKEN}" && -n "${TELEGRAM_CHAT_ID}" ]] || return 0
    curl -fsS --max-time 10 \
        -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=${msg}" \
        -d "disable_web_page_preview=true" >/dev/null
}

if [[ "${SHOULD_NOTIFY}" -eq 1 ]]; then
    # Trim output to stay well under Telegram's 4096-char message limit
    TRIMMED="$(printf '%s\n' "${OUTPUT}" | head -n 45)"
    MESSAGE="${SUBJECT}"$'\n\n'"${TRIMMED}"
    if send_telegram "${MESSAGE}"; then
        printf '%s\n' "${NOW_TS}" > "${TS_FILE}"
    else
        echo "[WARN] Failed to send Telegram alert." >&2
    fi
fi

printf '%s\n' "${OUTPUT}"
exit "${RC}"
