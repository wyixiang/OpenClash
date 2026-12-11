#!/bin/sh
# Invoked by the native OpenClash custom-overwrite hook.

set -eu
umask 077
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
conf=${BIU_ROUTER_CONF:-/etc/openclash/biu-router.conf}
. "$conf"
path=${1:?Pass the config path}
tmp=$(mktemp "$path.biu.XXXXXX")
trap 'rm -f "$tmp"' EXIT HUP INT TERM
cp -p "$path" "$tmp"
ruby "$root/augment.rb" "$tmp" "$GROUP" "$AUTO_GROUP" "$RECOVERY_GROUP"
mv -f "$tmp" "$path"
