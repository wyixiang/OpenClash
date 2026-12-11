#!/bin/sh
# Source from guard.sh. Stages inline-proxy Clash subscriptions without editing UCI.

subscription_source() {
    uci -q get openclash.@overwrite[0].config_path ||
        uci -q get openclash.config.config_path
}

subscription_section() {
    local section wanted="$1"
    for section in $(uci -q show openclash |
        sed -n 's/^openclash\.\([^ .]*\)=config_subscribe$/\1/p'); do
        [ "$(uci -q get "openclash.$section.name")" = "$wanted" ] || continue
        [ "$(uci -q get "openclash.$section.enabled" || printf 1)" = 1 ] || continue
        printf '%s' "$section"
        return 0
    done
    return 1
}

subscription_fetch() {
    local section="$1" output="$2" url agent header
    [ "$(uci -q get "openclash.$section.sub_convert" || printf 0)" = 0 ] || return 64
    url=$(uci -q get "openclash.$section.address") || return 64
    agent=$(uci -q get "openclash.$section.sub_ua" || printf 'clash-verge/v2.4.5')
    header=$(uci -q get "openclash.$section.sub_headers" || :)
    # Do not guess the shape of credentials for converted or custom-header feeds.
    [ -z "$header" ] || return 64
    case "$url" in https://?*) ;; *) return 64;; esac
    case "$url$agent" in *'\'*|*'"'*) return 64;; esac
    # Reject multi-line UCI values and curl config control characters.
    printf '%s%s' "$url" "$agent" | ruby -e '
        exit (STDIN.binmode.read.bytes.any? { |byte| byte < 32 || byte == 127 } ? 1 : 0)
    ' || return 64
    printf 'url = "%s"\nuser-agent = "%s"\n' "$url" "$agent" |
        curl --noproxy '*' --silent --fail --location --max-redirs 3 --proto '=https' \
            --proto-redir '=https' --connect-timeout 5 --max-time 25 \
            --max-filesize 4194304 --config - --output "$output" 2>/dev/null || return 1
}

subscription_stage() {
    local scratch="$1" include="$2" exclude="$3"
    ruby -ryaml - "$scratch" "$include" "$exclude" "$AUTO_GROUP" <<'RUBY'
dir, include_terms, exclude_terms, auto_name = ARGV
load_config = ->(name) { YAML.safe_load(File.read(File.join(dir, name)), aliases: true) }
source = load_config.call('source.previous')
runtime = load_config.call('runtime.previous')
downloaded = load_config.call('downloaded')

def condition(terms)
  parts = terms.lines.map(&:strip).reject(&:empty?).map do |term|
    term.split('&').reject(&:empty?).map { |fragment| Regexp.new(fragment, Regexp::IGNORECASE) }
  end
  ->(name) { parts.empty? || parts.any? { |rule| !rule.empty? && rule.all? { |p| p.match?(name) } } }
end

include_node = condition(include_terms)
exclude_node = exclude_terms.strip.empty? ? ->(_name) { false } : condition(exclude_terms)
eligible = ->(node) do
  name = node.fetch('name')
  name.is_a?(String) && !name.empty? && !name.match?(/[[:cntrl:]]/) &&
    include_node.call(name) && !exclude_node.call(name)
end

# The downloader owns the node list. Retain both local policies, group definitions,
# and runtime settings. Deferred support for feeds that depend on provider files.
abort unless [source, runtime, downloaded].all? { |c| c.is_a?(Hash) &&
  Array(c['proxy-providers']).empty? && c['proxies'].is_a?(Array) }
existing = source['proxies']
nodes = downloaded['proxies'].select { |node| node.is_a?(Hash) && eligible.call(node) }
abort if existing.empty? || !existing.all?(&eligible) || nodes.empty? || nodes.size > 512
old_names = existing.map { |node| node.fetch('name') }
new_names = nodes.map { |node| node.fetch('name') }
abort if new_names.uniq.size != new_names.size ||
  nodes.any? { |node| node['dialer-proxy'] && !node['dialer-proxy'].empty? }
if existing == nodes
  File.write(File.join(dir, 'unchanged'), '')
end

[source, runtime].each do |config|
  abort unless (config['proxies'].map { |p| p.fetch('name') }.sort == old_names.sort)
  config['proxies'] = nodes
  Array(config['proxy-groups']).each do |group|
    members = group['proxies']
    next unless members.is_a?(Array) && (members & old_names).any?
    if (old_names - members).empty?
      first = members.index { |name| old_names.include?(name) }
      members = members.reject { |name| old_names.include?(name) }
      members.insert(first, *new_names)
    else
      members = members.reject { |name| old_names.include?(name) && !new_names.include?(name) }
    end
    abort if members.empty?
    group['proxies'] = members
  end
end

automatic = Array(runtime['proxy-groups']).find { |group| group['name'] == auto_name }
abort unless automatic
candidate_names = Array(automatic['proxies']) & new_names
abort if candidate_names.empty?
# Test a bounded shortlist with existing members first, then recently added nodes.
shortlist = ((candidate_names & old_names).take(2) + candidate_names).uniq.take(3)
probe = {
  'mode' => 'rule', 'ipv6' => runtime['ipv6'], 'log-level' => 'silent',
  'proxies' => nodes.select { |node| shortlist.include?(node['name']) },
  'rules' => ['MATCH,REJECT']
}
if runtime['dns'].is_a?(Hash) && Array(runtime['dns']['proxy-server-nameserver']).any?
  original = runtime['dns']['proxy-server-nameserver']
  # DNS endpoints that require named policies cannot run in the isolated core.
  direct = original.select { |item| item.is_a?(String) && !item.include?('#') }
  unless direct.empty?
    probe['dns'] = {'enable' => true, 'nameserver' => direct, 'proxy-server-nameserver' => direct}
  end
end
File.write(File.join(dir, 'probe.yaml'), YAML.dump(probe))
File.write(File.join(dir, 'probe-nodes'), shortlist.join("\n") + "\n")
File.write(File.join(dir, 'removed-nodes'), (old_names - new_names).join("\n") + "\n")
File.write(File.join(dir, 'source.next'), YAML.dump(source))
File.write(File.join(dir, 'runtime.next'), YAML.dump(runtime))
RUBY
}

subscription_probe() (
    local core="$1" scratch="$2" probe port token pid launcher count host url random
    core=$(readlink -f "$core") || exit 1
    probe=$(mktemp -d /tmp/openclash-biu-probe.XXXXXX) || exit 1
    trap '
        if [ -r "$probe/core.pid" ]; then
            pid=$(cat "$probe/core.pid")
            case "$pid" in ""|*[!0-9]*) ;; *)
                if [ -r "/proc/$pid/cmdline" ] &&
                    tr "\000" "\n" < "/proc/$pid/cmdline" | grep -Fqx "$probe/probe.yaml"; then
                    kill "$pid" 2>/dev/null || :
                fi
            esac
        fi
        case "$probe" in /tmp/openclash-biu-probe.??????) rm -rf "$probe" ;; esac
    ' EXIT
    trap 'exit 1' HUP INT TERM
    random=$(ruby -e 'r=File.binread("/dev/urandom",26); puts "#{42000+r.byteslice(0,2).unpack1("n")%8000} #{r.byteslice(2,24).unpack1("H*")}"') || exit 1
    port=${random%% *}
    token=${random#* }
    [ "${#token}" -eq 48 ] || exit 1
    {
        cat "$scratch/probe.yaml"
        printf 'external-controller: "127.0.0.1:%s"\nsecret: "%s"\n' "$port" "$token"
    } > "$probe/probe.yaml" || exit 1
    # OpenClash's fw4 rules exempt nogroup (65534), same as the production core.
    chown nobody "$probe" "$probe/probe.yaml" || exit 1
    chmod 700 "$probe" || exit 1
    (
        exec 8>&- 9>&-
        exec su -s /bin/sh nobody -c "echo \$\$ > '$probe/core.pid'; exec '$core' -d '$probe' -f '$probe/probe.yaml'"
    ) > /dev/null 2>&1 &
    launcher=$!
    probe_api() {
        printf 'header = "Authorization: Bearer %s"\n' "$token" |
            curl --noproxy '*' --silent --fail --connect-timeout 1 --max-time 5 \
                --config - "http://127.0.0.1:$port$1"
    }
    count=0
    until probe_api /version >/dev/null 2>&1; do
        kill -0 "$launcher" 2>/dev/null || exit 1
        count=$((count + 1))
        [ "$count" -lt 8 ] || exit 1
        sleep 1
    done
    while IFS= read -r host; do
        host=$(encode_path "$host") || continue
        for url in https://www.gstatic.com/generate_204 https://cp.cloudflare.com/generate_204; do
            query=$(encode_path "$url") || continue
            delay=$(probe_api "/proxies/$host/delay?url=$query&timeout=3200&expected=204") || continue
            if ! printf '%s' "$delay" | ruby -ryaml -e '
                d=YAML.safe_load(STDIN.read); exit (d.is_a?(Hash) && d.fetch("delay",0).to_i > 0 ? 0 : 1)
            '; then continue; fi
            probe_api "/proxies/$host" | ruby -ryaml -e '
                d=YAML.safe_load(STDIN.read); exit(d.dig("extra", ARGV[0], "alive") == true ? 0 : 1)
            ' "$url" && exit 0
        done
    done < "$scratch/probe-nodes"
    exit 1
)

subscription_tick() (
    local interval="${SUBSCRIPTION_INTERVAL:-86400}" now next source runtime section
    local scratch source_tmp='' runtime_tmp='' runtime_replaced=0 mode=apply core
    local request backup include exclude name native_lock safe_paths failed_stage delimiter
    case "$interval" in ''|*[!0-9]*) return 0;; esac
    [ "$interval" -ge 1800 ] || return 0
    now=$(date +%s)
    next=$(cat "$STATE_DIR/subscription-next" 2>/dev/null || printf '0')
    case "$next" in ''|*[!0-9]*) next=0;; esac
    [ "${SUBSCRIPTION_CHECK_ONLY:-0}" = 1 ] && mode=check
    if [ "$mode" = apply ] && [ "${SUBSCRIPTION_FORCE:-0}" != 1 ]; then
        if [ "$next" -eq 0 ]; then
            printf '%s\n' "$((now + interval))" > "$STATE_DIR/subscription-next"
            return 0
        fi
        [ "$now" -ge "$next" ] || return 0
    fi
    [ "$mode" = check ] || printf '%s\n' "$((now + interval))" > "$STATE_DIR/subscription-next"
    source=$(subscription_source) || return 0
    runtime=$RUNTIME_FILE
    [ -s "$source" ] && [ -s "$runtime" ] && [ "$source" != "$runtime" ] || return 0
    name=$(basename "$source" .yaml)
    section=$(subscription_section "$name") || { event subscription_skipped reason no_matching_subscription; return 0; }
    delimiter=$(printf '\n.')
    delimiter=${delimiter%.}
    include=$(uci -q -d "$delimiter" get "openclash.$section.keyword" || :)
    exclude=$(uci -q -d "$delimiter" get "openclash.$section.ex_keyword" || :)
    if [ "$(uci -q get "openclash.$section.keyword_option" || printf 1)" = 0 ]; then
        include=''; exclude=''
    fi
    core=${BIU_SUBSCRIPTION_CORE:-/etc/openclash/core/clash_meta}
    native_lock=${BIU_SUBSCRIPTION_NATIVE_LOCK:-/tmp/lock/openclash_subs.lock}
    exec 8> "$native_lock" || return 0
    flock -n 8 || { event subscription_skipped reason native_update_in_progress; return 0; }
    scratch=$(mktemp -d "$STATE_DIR/subscription.XXXXXX") || return 0
    request="{\"path\":$(json_string "$runtime")}"
    subscription_cleanup() {
        if [ "$runtime_replaced" -eq 1 ]; then
            if cp -p "$scratch/runtime.previous" "$runtime_tmp" && mv -f "$runtime_tmp" "$runtime" &&
                api PUT /configs "$request" >/dev/null; then
                event subscription_rolled_back stage "$failed_stage"
            else
                event subscription_rollback_failed stage "$failed_stage"
            fi
        fi
        [ -z "$source_tmp" ] || rm -f "$source_tmp"
        [ -z "$runtime_tmp" ] || rm -f "$runtime_tmp"
        case "$scratch" in "$STATE_DIR"/subscription.??????) rm -rf "$scratch" ;; esac
    }
    failed_stage=staging
    trap subscription_cleanup EXIT
    trap 'exit 1' HUP INT TERM
    cp -p "$source" "$scratch/source.previous" &&
        cp -p "$runtime" "$scratch/runtime.previous" || return 0
    event subscription_check_started mode "$mode"
    subscription_fetch "$section" "$scratch/downloaded"
    case $? in
        0) ;;
        64) event subscription_skipped reason unsupported_feed; return 0;;
        *) event subscription_rejected stage download; return 0;;
    esac
    subscription_stage "$scratch" "$include" "$exclude" 2>/dev/null
    case $? in
        0) ;;
        *) event subscription_rejected stage profile_or_group_validation; return 0;;
    esac
    if [ "$mode" = apply ] && [ -e "$scratch/unchanged" ]; then
        event subscription_unchanged
        return 0
    fi
    safe_paths=$(tr '\000' '\n' 2>/dev/null < "/proc/${CORE_SIGNATURE%%:*}/environ" |
        sed -n 's/^SAFE_PATHS=//p' | head -1)
    if ! SAFE_PATHS="${safe_paths:+$safe_paths:}$scratch" "$core" -t \
        -d "$(dirname "$runtime")" -f "$scratch/runtime.next" >/dev/null 2>&1; then
        event subscription_rejected stage mihomo_config_test
        return 0
    fi
    if ! subscription_probe "$core" "$scratch"; then
        event subscription_rejected stage eligible_https_probe
        return 0
    fi
    event subscription_validated mode "$mode"
    [ "$mode" = apply ] || return 0
    if grep -q . "$scratch/removed-nodes"; then
        local current selector
        selector=$(encode_path "$GROUP") || return 0
        current=$(api GET "/proxies/$selector" | ruby -ryaml -e '
            g=YAML.safe_load(STDIN.read); print g.fetch("now","") if g.is_a?(Hash)
        ') || return 0
        if [ -z "$current" ] || grep -Fqx -- "$current" "$scratch/removed-nodes"; then
            event subscription_skipped reason would_remove_selected_node
            return 0
        fi
    fi
    [ "$(subscription_source)" = "$source" ] && cmp -s "$scratch/source.previous" "$source" &&
        cmp -s "$scratch/runtime.previous" "$runtime" ||
        { event subscription_skipped reason config_changed_during_validation; return 0; }
    backup=${BIU_SUBSCRIPTION_BACKUP:-/etc/openclash/biu-subscription-backup}
    mkdir -p "$backup" && chmod 700 "$backup" || return 0
    cp -p "$scratch/source.previous" "$backup/source.next" &&
        cp -p "$scratch/runtime.previous" "$backup/runtime.next" &&
        mv -f "$backup/source.next" "$backup/source.yaml" &&
        mv -f "$backup/runtime.next" "$backup/runtime.yaml" || return 0
    source_tmp=$(mktemp "$source.biu.XXXXXX") || return 0
    runtime_tmp=$(mktemp "$runtime.biu.XXXXXX") || return 0
    cp -p "$source" "$source_tmp" && cat "$scratch/source.next" > "$source_tmp" &&
        cp -p "$runtime" "$runtime_tmp" && cat "$scratch/runtime.next" > "$runtime_tmp" &&
        mv -f "$runtime_tmp" "$runtime" || return 0
    runtime_replaced=1
    failed_stage=reload
    api PUT /configs "$request" >/dev/null || return 0
    failed_stage=source_publish
    mv -f "$source_tmp" "$source" || return 0
    runtime_replaced=0
    event subscription_applied
)
