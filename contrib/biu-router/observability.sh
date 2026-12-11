#!/bin/sh

# Read a byte range without using one-byte reads on a large OpenClash log.
observability_slice() {
    obs_slice_blocks=$(( ($2 % 4096 + $3 + 4095) / 4096 ))
    dd if="$1" bs=4096 skip="$(($2 / 4096))" count="$obs_slice_blocks" 2>/dev/null |
        tail -c "+$(($2 % 4096 + 1))" | head -c "$3"
}

observability_anchor() {
    obs_anchor_size=$2
    [ "$obs_anchor_size" -le 128 ] || obs_anchor_size=128
    if [ "$obs_anchor_size" -eq 0 ]; then
        printf '0\n'
    else
        observability_slice "$1" "$(($2 - obs_anchor_size))" "$obs_anchor_size" |
            sha256sum | awk '{ print $1 }'
    fi
}

observability_parse() {
    LC_ALL=C awk -v skip_first="$1" '
        function valid_ipv4(host, parts, n, i) {
            if (host !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return 0
            n = split(host, parts, "[.]")
            if (n != 4) return 0
            for (i = 1; i <= n; i++)
                if (length(parts[i]) > 3 || parts[i] + 0 > 255) return 0
            return 1
        }
        function valid_address(host, tail, groups, n, i, count, compressed) {
            if (valid_ipv4(host)) return 1
            if (host !~ /:/ || host ~ /:::/ || host ~ /^:[^:]|[^:]:$/) return 0
            if (host ~ /[.]/) {
                tail = host
                sub(/^.*:/, "", tail)
                if (!valid_ipv4(tail)) return 0
                sub(/[^:]*$/, "0:0", host)
            }
            compressed = index(host, "::")
            if (compressed && index(substr(host, compressed + 2), "::")) return 0
            n = split(host, groups, ":")
            for (i = 1; i <= n; i++) {
                if (!length(groups[i])) continue
                if (length(groups[i]) > 4 || groups[i] !~ /^[0-9a-f]+$/) return 0
                count++
            }
            return compressed ? count < 8 : count == 8
        }
        function valid_domain(host, parts, n, i) {
            if (length(host) > 253 || host !~ /[a-z]/) return 0
            n = split(host, parts, "[.]")
            if (n < 2 || host !~ /\.[a-z][a-z0-9-]*$/) return 0
            for (i = 1; i <= n; i++)
                if (length(parts[i]) > 63 || parts[i] !~ /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/) return 0
            return 1
        }
        function address(endpoint, host) {
            host = tolower(endpoint)
            sub(/:[0-9]+$/, "", host)
            sub(/^\[/, "", host)
            sub(/\]$/, "", host)
            sub(/\.$/, "", host)
            return host
        }
        function category(message) {
            message = tolower(message)
            if (message ~ /no such host|failed to resolve|dns|lookup /) return "dns"
            if (message ~ /tls|ssl|x509|certificate/) return "tls"
            if (message ~ /timeout|timed out|deadline exceeded/) return "timeout"
            if (message ~ /refused/) return "connection_refused"
            if (message ~ /closed|broken pipe|reset by peer|eof/) return "connection_closed"
            if (message ~ /unreachable|no route/) return "unreachable"
            return "unknown"
        }
        NR == 1 && skip_first { next }
        length($0) > 8192 { next }
        {
            line = $0
            timestamp = "-"
            if (line ~ /^time="/) {
                candidate = substr(line, 7)
                sub(/".*$/, "", candidate)
                if (length(candidate) <= 36 && candidate ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.+-]+Z?$/) {
                    timestamp = candidate
                }
            }
            sub(/^time="[^"]*" level=(warn|warning|error) msg="/, "", line)
            if (line !~ /^\[(TCP|UDP)\] dial /) next
            proto = tolower(substr(line, 2, 3))
            sub(/^\[(TCP|UDP)\] dial /, "", line)
            match_at = index(line, " (match ")
            if (!match_at) next
            route = substr(line, 1, match_at - 1)
            if (route !~ /^(DIRECT|REJECT|REJECT-DROP|GLOBAL|PASS|COMPATIBLE)$/) route = "PROXY"
            line = substr(line, match_at + 8)
            split_at = index(line, " --> ")
            if (!split_at) next
            before = substr(line, 1, split_at - 1)
            sub(/^.* /, "", before)
            if (before !~ /:[0-9]+$/) next
            source = address(before)
            if (!valid_address(source)) next
            line = substr(line, split_at + 5)
            error_at = index(line, " error:")
            if (!error_at) next
            endpoint = substr(line, 1, error_at - 1)
            if (endpoint !~ /:[0-9]+$/) next
            port = endpoint
            sub(/^.*:/, "", port)
            if (length(port) > 5 || port + 0 < 1 || port + 0 > 65535) next
            target = address(endpoint)
            if (!valid_address(target) && !valid_domain(target)) next
            cause = category(substr(line, error_at + 7))
            key = proto SUBSEP source SUBSEP target SUBSEP port SUBSEP route SUBSEP cause
            if (seen[key]++) next
            printf "%s\t%s\t%s\t%d\t%s\t%s\t%s\n", proto, source, target, port, route, cause, timestamp
            if (++emitted >= 64) exit
        }
    '
}

observability_tick() (
    obs_log=${OBSERVABILITY_LOG:-/tmp/openclash.log}
    [ -r "$obs_log" ] || exit 0
    obs_info=$(stat -L -c '%d %i %s' "$obs_log" 2>/dev/null) || exit 0
    set -- $obs_info
    [ "$#" -eq 3 ] || exit 0
    obs_dev=$1 obs_inode=$2 obs_size=$3 obs_start=0 obs_skip_first=0
    obs_cursor="$STATE_DIR/openclash-log.cursor"
    if [ -r "$obs_cursor" ] && read -r obs_old_dev obs_old_inode obs_offset obs_expected < "$obs_cursor"; then
        case "$obs_offset" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$obs_dev" = "$obs_old_dev" ] && [ "$obs_inode" = "$obs_old_inode" ] &&
                    [ "$obs_offset" -le "$obs_size" ] &&
                    [ "$(observability_anchor "$obs_log" "$obs_offset")" = "$obs_expected" ]; then
                    obs_start=$obs_offset
                fi
                ;;
        esac
    fi

    # Skip excess backlog and the potentially cut first record in this sample.
    if [ "$((obs_size - obs_start))" -gt 65536 ]; then
        obs_start=$((obs_size - 65536))
        obs_skip_first=1
    fi
    obs_length=$((obs_size - obs_start))
    [ "$obs_length" -gt 0 ] || exit 0
    umask 077
    obs_sample=$(mktemp "$STATE_DIR/route-sample.XXXXXX") || exit 0
    trap 'rm -f "$obs_sample" "$obs_sample.cursor"' EXIT
    observability_slice "$obs_log" "$obs_start" "$obs_length" > "$obs_sample"
    [ "$(wc -c < "$obs_sample")" -eq "$obs_length" ] || exit 0
    # Leave a partially written final record for the next tick.
    if [ "$(tail -c 1 "$obs_sample" | wc -l)" -eq 0 ]; then
        obs_length=$((obs_length - $(tail -n 1 "$obs_sample" | wc -c)))
    fi
    [ "$obs_length" -gt 0 ] || exit 0
    obs_end=$((obs_start + obs_length))
    obs_digest=$(observability_anchor "$obs_log" "$obs_end")
    obs_check=$(stat -L -c '%d %i %s' "$obs_log" 2>/dev/null) || exit 0
    set -- $obs_check
    [ "$#" -eq 3 ] && [ "$1" = "$obs_dev" ] && [ "$2" = "$obs_inode" ] &&
        [ "$3" -ge "$obs_end" ] || exit 0
    obs_compare=$obs_length
    [ "$obs_compare" -le 128 ] || obs_compare=128
    obs_sample_tail=$(observability_slice "$obs_sample" "$((obs_length - obs_compare))" "$obs_compare" | sha256sum | awk '{ print $1 }')
    obs_current_tail=$(observability_slice "$obs_log" "$((obs_end - obs_compare))" "$obs_compare" | sha256sum | awk '{ print $1 }')
    [ "$obs_sample_tail" = "$obs_current_tail" ] || exit 0

    # Commit the cursor before emitting to avoid repeating a batch after restart.
    printf '%s %s %s %s\n' "$obs_dev" "$obs_inode" "$obs_end" "$obs_digest" > "$obs_sample.cursor" &&
        mv -f "$obs_sample.cursor" "$obs_cursor" || exit 0
    obs_sep=$(printf '\t')
    head -c "$obs_length" "$obs_sample" | observability_parse "$obs_skip_first" |
        while IFS="$obs_sep" read -r proto src target port route cause timestamp; do
            set -- protocol "$proto" source "$src" target "$target" port "$port" route "$route" category "$cause"
            [ "$timestamp" = - ] || set -- "$@" core_time "$timestamp"
            event route_failure "$@"
        done
)
