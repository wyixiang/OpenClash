#!/bin/sh
# Run as root on an OpenClash 0.48 router. Check is read-only outside /tmp.

set -eu
umask 077
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
conf=/etc/openclash/biu-router.conf
hook=/etc/openclash/custom/openclash_custom_overwrite.sh
target=/usr/share/openclash-biu
service=/etc/init.d/openclash-biu
source_conf=${BIU_ROUTER_INSTALL_CONF:-$root/guard.conf}
if [ -r "$conf" ]; then source_conf=$conf; fi
[ -r "$source_conf" ] && [ -f "$hook" ] || exit 1
for tool in ruby curl ucode flock sha256sum; do command -v "$tool" >/dev/null; done

pid=$(pidof clash_meta clash mihomo | awk '{print $1}')
[ -n "$pid" ] || exit 1
runtime=$(tr '\000' '\n' < "/proc/$pid/cmdline" | awk 'prev=="-f" {print; exit} {prev=$0}')
case "$runtime" in /etc/openclash/*.yaml) ;; *) exit 1;; esac
[ -r "$runtime" ] || exit 1
binary=$(readlink "/proc/$pid/exe")
[ -x "$binary" ] || exit 1
safe=$(tr '\000' '\n' < "/proc/$pid/environ" | sed -n 's/^SAFE_PATHS=//p' | head -1)
work=$(mktemp -d)
trap 'rm -f "$work/runtime" "$work/candidate" "$work/hook" "$work/diagnostics"; rmdir "$work"' EXIT
cp -p "$runtime" "$work/runtime"
cp -p "$runtime" "$work/candidate"
BIU_ROUTER_CONF="$source_conf" /bin/sh "$root/apply-group.sh" "$work/candidate"
if ! SAFE_PATHS="$safe" "$binary" -t -d /etc/openclash -f "$work/candidate" > "$work/diagnostics" 2>&1; then
    echo 'Mihomo rejected the staged configuration.' >&2
    exit 1
fi
echo 'Mihomo accepted the staged configuration.'
case "${1:-check}" in check) exit 0;; apply) ;; *) exit 2;; esac

# Keeping the existing OpenClash hook and controller in place avoids restarting the service.
marker='# OpenClash biu companion'
if grep -qF "$marker" "$hook"; then
    cp -p "$hook" "$work/hook"
else
    [ "$(grep -c '^exit 0[[:space:]]*$' "$hook")" = 1 ] || {
        echo 'Custom overwrite hook has no unique final exit. Install the apply-group.sh call manually.' >&2
        exit 1
    }
    awk -v marker="$marker" '
        /^exit 0[[:space:]]*$/ {
            print marker
            print "[ ! -r /etc/openclash/biu-router.conf ] || /bin/sh /usr/share/openclash-biu/apply-group.sh \"$1\" || logger -t openclash-biu \"group setup failed\""
        }
        { print }
    ' "$hook" > "$work/hook"
fi
/bin/sh -n "$work/hook"

secret=$(ruby -ryaml -e 'print YAML.load_file(ARGV[0], aliases: true).fetch("secret","").to_s' "$runtime" 2>/dev/null)
. "$source_conf"
case "$CONTROLLER_PORT" in ''|*[!0-9]*) exit 1;; esac
case "$secret" in *[!A-Za-z0-9._~+=:/@-]*) exit 1;; esac
reload() {
    printf 'header = "Authorization: Bearer %s"\n' "$secret" |
        curl --noproxy '*' --silent --fail --connect-timeout 3 --max-time 25 --config - \
            -X PUT -H 'Content-Type: application/json' --data-binary '{"path":""}' \
            "http://127.0.0.1:$CONTROLLER_PORT/configs"
}

backup="/etc/openclash/biu-router-backups/install-$(date '+%Y%m%d-%H%M%S')"
mkdir -p "${backup%/*}" "$target"
mkdir "$backup"
cp -p "$runtime" "$backup/runtime.yaml"
cp -p "$hook" "$backup/overwrite.sh"
[ ! -e "$conf" ] || cp -p "$conf" "$backup/guard.conf"
for file in guard.sh health.sh observability.sh subscription.sh apply-group.sh augment.rb; do
    cp "$root/$file" "$target/$file"
    chmod 644 "$target/$file"
done
if [ ! -e "$conf" ]; then cp "$source_conf" "$conf"; chmod 600 "$conf"; fi
cp "$root/openclash-biu" "$service"
chmod 755 "$service"

cmp -s "$work/runtime" "$runtime" || { echo 'Live configuration changed during install.' >&2; exit 1; }
cp -p "$runtime" "$runtime.biu-install"
cat "$work/candidate" > "$runtime.biu-install"
mv "$runtime.biu-install" "$runtime"
if ! reload; then
    cp -p "$backup/runtime.yaml" "$runtime.biu-install"
    mv "$runtime.biu-install" "$runtime"
    reload || echo 'Original config was restored on disk. Check OpenClash controller before retrying.' >&2
    exit 1
fi
cp -p "$hook" "$hook.biu-install"
cat "$work/hook" > "$hook.biu-install"
mv "$hook.biu-install" "$hook"
"$service" enable
"$service" restart
printf 'Installed; OpenClash PID %s; backups: %s\n' "$pid" "$backup"
