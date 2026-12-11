#!/bin/sh
# OpenWrt companion for OpenClash. No service actions are performed on import.

set -u
umask 077
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
CONF=${BIU_ROUTER_CONF:-/etc/openclash/biu-router.conf}
STATE_DIR=${BIU_ROUTER_STATE_DIR:-/tmp/openclash-biu}
CONTROLLER_PORT=9090
TICK_SECONDS=30
SUBSCRIPTION_ENABLED=0
SUBSCRIPTION_INTERVAL=86400
[ -r "$CONF" ] || exit 1
. "$CONF"
: "${GROUP:?Set GROUP}" "${AUTO_GROUP:?Set AUTO_GROUP}" "${RECOVERY_GROUP:?Set RECOVERY_GROUP}"
case "$CONTROLLER_PORT:$TICK_SECONDS" in *[!0-9:]*) exit 1;; esac
[ "$CONTROLLER_PORT" -ge 1 ] && [ "$CONTROLLER_PORT" -le 65535 ] &&
    [ "$TICK_SECONDS" -ge 15 ] || exit 1
mkdir -p "$STATE_DIR" || exit 1
chmod 700 "$STATE_DIR" || exit 1
LOG_FILE=${BIU_ROUTER_LOG:-$STATE_DIR/events.jsonl}

json_string() {
    ucode -e 'printf("%J", ARGV[0]);' -- "$1"
}

encode_path() {
    ruby -e 'print ARGV.fetch(0).b.bytes.map{|b| b.chr.match?(/[A-Za-z0-9_.~-]/n) ? b.chr : "%%%02X" % b}.join' -- "$1"
}

event() {
    local type="$1" size
    shift
    size=0
    [ ! -r "$LOG_FILE" ] || size=$(wc -c < "$LOG_FILE") || size=0
    if [ "$size" -ge 262144 ]; then
        mv -f "$LOG_FILE" "$LOG_FILE.1" || return 1
    fi
    ucode -e '
        let record = {time: ARGV[0], event: ARGV[1]};
        for (let i = 2; i + 1 < length(ARGV); i += 2) record[ARGV[i]] = ARGV[i + 1];
        printf("%J\n", record);
    ' -- "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$type" "$@" >> "$LOG_FILE"
}

read_controller() {
    local pid next signature
    if [ -n "${BIU_ROUTER_RUNTIME:-}" ]; then
        next=$BIU_ROUTER_RUNTIME
    else
        pid=$(pidof clash_meta clash mihomo 2>/dev/null | awk '{print $1}')
        [ -n "$pid" ] || return 1
        next=$(tr '\000' '\n' < "/proc/$pid/cmdline" |
            awk 'prev=="-f" {print; exit} {prev=$0}')
    fi
    [ -r "$next" ] || return 1
    signature=$(stat -c '%i:%Y:%s' "$next" 2>/dev/null) || return 1
    signature="${pid:-test}:$signature"
    if [ "${CORE_SIGNATURE:-}" != "$signature" ] || [ "${RUNTIME_FILE:-}" != "$next" ]; then
        CONTROLLER_SECRET=$(ruby -ryaml -e 'print YAML.load_file(ARGV[0], aliases: true).fetch("secret","").to_s' "$next" 2>/dev/null) || return 1
        case "$CONTROLLER_SECRET" in *[!A-Za-z0-9._~+=:/@-]*) return 1;; esac
        CORE_SIGNATURE=$signature
        RUNTIME_FILE=$next
    fi
    return 0
}

api() {
    local method="$1" path="$2"
    shift 2
    case "$path" in /*) ;; *) return 1;; esac
    if [ "$#" -eq 1 ]; then
        printf 'header = "Authorization: Bearer %s"\n' "$CONTROLLER_SECRET" |
            curl --noproxy '*' --silent --fail --connect-timeout 2 --max-time 8 --config - \
                -X "$method" -H 'Content-Type: application/json' --data-binary "$1" \
                "http://127.0.0.1:$CONTROLLER_PORT$path"
    else
        printf 'header = "Authorization: Bearer %s"\n' "$CONTROLLER_SECRET" |
            curl --noproxy '*' --silent --fail --connect-timeout 2 --max-time 8 --config - \
                -X "$method" "http://127.0.0.1:$CONTROLLER_PORT$path"
    fi
}

. "$ROOT/health.sh"
. "$ROOT/observability.sh"
. "$ROOT/subscription.sh"

tick() {
    if ! read_controller; then
        if [ ! -e "$STATE_DIR/controller-missing" ]; then
            event controller_unavailable
            : > "$STATE_DIR/controller-missing"
        fi
        return 0
    fi
    if [ -e "$STATE_DIR/controller-missing" ]; then
        rm -f "$STATE_DIR/controller-missing"
        event controller_available
    fi
    health_tick
    observability_tick
    if [ "$SUBSCRIPTION_ENABLED" = 1 ]; then
        subscription_tick
    fi
}

exec 9> "$STATE_DIR/guard.lock" || exit 1
flock -n 9 || exit 0
case "${1:-loop}" in
    loop) while :; do tick; sleep "$TICK_SECONDS"; done ;;
    once) tick ;;
    *) exit 2 ;;
esac
