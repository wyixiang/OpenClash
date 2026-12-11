# Sourced by the router daemon. The daemon supplies the controller and event helpers.
HEALTH_URL_PRIMARY=https://www.gstatic.com/generate_204
HEALTH_URL_SECONDARY=https://cp.cloudflare.com/generate_204
HEALTH_COOLDOWN=180

# Output the outer selector, automatic member, recovery member, fixed automatic
# member and active leaf on separate lines, followed by a ranked shortlist.
health_snapshot() {
    hc_snapshot=$(api GET /proxies) || return 1
    printf '%s' "$hc_snapshot" | ruby -ryaml -e '
        proxies = YAML.safe_load(STDIN.read).fetch("proxies")
        outer, auto, recovery = ARGV.map { |group| proxies.fetch(group) }
        outer_name = outer.fetch("now")
        auto_name = auto["now"] || ""
        recovery_name = recovery["now"] || ""
        fixed = auto["fixed"] || ""
        abort unless [outer_name, auto_name, recovery_name, fixed].all? { |name|
          name.is_a?(String) && !name.match?(/[[:cntrl:]]/)
        }
        leaf = lambda do |name|
          (0...8).each do
            break unless name.is_a?(String) && !name.empty? &&
              !name.match?(/[[:cntrl:]]/) &&
              !%w[DIRECT REJECT REJECT-DROP PASS COMPATIBLE GLOBAL DNS].include?(name)
            item = proxies[name]
            break unless item.is_a?(Hash)
            return name unless item.key?("all")
            name = item["now"]
          end
          ""
        end
        active = leaf.call(outer_name)
        puts outer_name, auto_name, recovery_name, fixed, active
        Array(recovery["all"]).uniq.each_with_index.filter_map do |name, index|
          next if name == active || leaf.call(name) != name || name == ""
          info = proxies.fetch(name)
          delay = Array(info["history"]).last&.fetch("delay", nil)
          delay = 65536 unless delay.is_a?(Integer) && delay.positive?
          [info["alive"] == false ? 1 : 0, delay, index, name]
        end.sort.take(3).each { |entry| puts entry.last }
    ' -- "$GROUP" "$AUTO_GROUP" "$RECOVERY_GROUP" 2>/dev/null
}

health_probe_url() {
    hc_probe_path="/proxies/$(encode_path "$1")" || return 1
    hc_probe_url=$(encode_path "$2") || return 1
    hc_delay=$(api GET "$hc_probe_path/delay?url=$hc_probe_url&timeout=4500&expected=204") ||
        return 1
    # URLTest may return a delay even when the response misses expected=204.
    # Mihomo records that case as not alive for the exact test URL.
    printf '%s' "$hc_delay" | ruby -ryaml -e '
        delay = YAML.safe_load(STDIN.read)["delay"]
        exit(delay.is_a?(Integer) && delay.positive? ? 0 : 1)
    ' 2>/dev/null || return 1
    hc_history=$(api GET "$hc_probe_path") || return 1
    printf '%s' "$hc_history" | ruby -ryaml -e '
        entry = YAML.safe_load(STDIN.read).dig("extra", ARGV.fetch(0))
        exit(entry.is_a?(Hash) && entry["alive"] == true ? 0 : 1)
    ' -- "$2" 2>/dev/null
}

health_probe() {
    health_probe_url "$1" "$HEALTH_URL_PRIMARY" ||
        health_probe_url "$1" "$HEALTH_URL_SECONDARY"
}

health_select() {
    hc_select_group=$(encode_path "$1") || return 1
    hc_select_node=$(json_string "$2") || return 1
    api PUT "/proxies/$hc_select_group" "{\"name\":$hc_select_node}" >/dev/null
}

health_selection_is() {
    hc_verify=$(health_snapshot) || return 1
    [ "$(printf '%s\n' "$hc_verify" | sed -n '1,5p')" = "$(printf '%s\n%s\n%s\n\n%s' "$1" "$2" "$3" "$4")" ]
}

health_record() {
    hc_stamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
    printf '%s\t%s\t%s\n' "$hc_stamp" "$1" "$2" > "$STATE_DIR/health-last.tmp" &&
        mv "$STATE_DIR/health-last.tmp" "$STATE_DIR/health-last"
}

health_tick() (
    hc_state=$(health_snapshot) || {
        if [ ! -e "$STATE_DIR/health-controller-down" ]; then
            : > "$STATE_DIR/health-controller-down"
            event egress_controller_unavailable group "$GROUP"
        fi
        return 0
    }
    rm -f "$STATE_DIR/health-controller-down"
    {
        IFS= read -r hc_outer &&
        IFS= read -r hc_auto &&
        IFS= read -r hc_recovery &&
        IFS= read -r hc_fixed &&
        IFS= read -r hc_active
    } <<EOF || return 0
$hc_state
EOF
    [ -n "$hc_active" ] || return 0

    hc_owner=${HEALTH_OWNER_FILE:-"$STATE_DIR/health-owner"}
    hc_failures="$STATE_DIR/health-failures"
    hc_attempt="$STATE_DIR/health-attempt"
    hc_owned=false
    if [ "$hc_outer" = "$RECOVERY_GROUP" ] && [ -z "$hc_fixed" ] &&
        [ -n "$hc_recovery" ] &&
        [ "$(cat "$hc_owner" 2>/dev/null)" = "$hc_recovery" ]; then
        hc_owned=true
    elif [ -e "$hc_owner" ]; then
        rm -f "$hc_owner"
    fi
    hc_managed=false
    if [ -z "$hc_fixed" ] && { [ "$hc_outer" = "$AUTO_GROUP" ] || "$hc_owned"; }; then
        hc_managed=true
    fi

    hc_count=0
    if [ -r "$hc_failures" ]; then
        {
            IFS= read -r hc_failed_outer || hc_failed_outer=
            IFS= read -r hc_failed_node || hc_failed_node=
            IFS= read -r hc_failed_count || hc_failed_count=
        } < "$hc_failures"
        if [ "$hc_failed_outer" = "$hc_outer" ] && [ "$hc_failed_node" = "$hc_active" ]; then
            case "$hc_failed_count" in
                1|2) hc_count=$hc_failed_count ;;
            esac
        fi
    fi
    hc_now=$(awk '{print int($1)}' /proc/uptime) || return 0
    hc_last_attempt=$(cat "$hc_attempt" 2>/dev/null) || hc_last_attempt=
    case "$hc_last_attempt" in
        ''|*[!0-9]*) hc_last_attempt=-$HEALTH_COOLDOWN ;;
    esac
    hc_elapsed=$((hc_now - hc_last_attempt))

    if health_probe "$hc_active"; then
        rm -f "$hc_failures"
        if [ ! -e "$STATE_DIR/health-last" ]; then
            event egress_healthy group "$hc_outer" node "$hc_active"
        fi
        health_record healthy "$hc_active"
        if [ "$hc_count" -eq 2 ]; then
            event egress_restored group "$hc_outer" node "$hc_active"
        fi
        if "$hc_owned" && [ "$hc_elapsed" -ge "$HEALTH_COOLDOWN" ] && [ -n "$hc_auto" ]; then
            printf '%s\n' "$hc_now" > "$hc_attempt"
            if { [ "$hc_active" = "$hc_auto" ] || health_probe "$hc_auto"; } &&
                health_selection_is "$hc_outer" "$hc_auto" "$hc_recovery" "$hc_active" &&
                health_select "$GROUP" "$AUTO_GROUP"; then
                rm -f "$hc_owner"
                event egress_auto_resumed group "$GROUP" node "$hc_auto"
            fi
        fi
        return 0
    fi

    health_record failed "$hc_active"
    if [ "$hc_count" -lt 2 ]; then
        hc_count=$((hc_count + 1))
        printf '%s\n' "$hc_outer" "$hc_active" "$hc_count" > "$hc_failures"
        if [ "$hc_count" -eq 2 ]; then
            event egress_unavailable group "$hc_outer" node "$hc_active"
        fi
    fi
    if [ "$hc_count" -lt 2 ] || ! "$hc_managed" || [ "$hc_elapsed" -lt "$HEALTH_COOLDOWN" ]; then
        return 0
    fi

    printf '%s\n' "$hc_now" > "$hc_attempt"
    hc_replace=
    while IFS= read -r hc_candidate; do
        [ -n "$hc_candidate" ] || continue
        if health_probe "$hc_candidate"; then
            hc_replace=$hc_candidate
            break
        fi
    done <<EOF
$(printf '%s\n' "$hc_state" | sed -n '6,$p')
EOF
    if [ -z "$hc_replace" ]; then
        event egress_no_replacement group "$hc_outer" node "$hc_active"
        return 0
    fi
    health_selection_is "$hc_outer" "$hc_auto" "$hc_recovery" "$hc_active" || return 0
    health_select "$RECOVERY_GROUP" "$hc_replace" || return 0
    if ! "$hc_owned"; then
        health_selection_is "$hc_outer" "$hc_auto" "$hc_replace" "$hc_active" || return 0
        health_select "$GROUP" "$RECOVERY_GROUP" || return 0
    fi
    printf '%s\n' "$hc_replace" > "$hc_owner.tmp" && mv "$hc_owner.tmp" "$hc_owner"
    rm -f "$hc_failures"
    event egress_switched group "$GROUP" previous "$hc_active" node "$hc_replace"
)
