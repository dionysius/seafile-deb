#!/bin/bash
# Upgrade the installed packages to the newest release of the next major version in the published
# apt repository, as `apt upgrade` would, without touching the configuration or the services by
# hand. The schema must be migrated, seafdav must stay enabled, an account, its token and a file
# from before must still work, and boot-check.sh and proxy-check.sh must pass on the new version.
# Run last, after proxy-check.sh: uses its account and enabled seafdav.
#
# Runs IN PLACE as root, requires systemd - ephemeral testbed only.
#
# Usage: next-major-check.sh [--out FILE]
set -u
OUT="${OUT:-/dev/stdout}"
HERE=$(cd "$(dirname "$0")" && pwd)
B=https://seafile.example.com
info()  { printf '\n========== %s ==========\n' "$1"; }
error() { local code="$1"; shift; echo "$*" >&2; exit "$code"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) error 2 "unknown option: $1" ;;
  esac
done
[ -d /run/systemd/system ] || error 4 "systemd is not running (/run/systemd/system missing)"
systemctl is-active --quiet seafdav.service || error 4 "seafdav is not active (run proxy-check.sh first)"
export DEBIAN_FRONTEND=noninteractive
rc=0; rows=()
ok()   { echo "OK   $1"; rows+=("| $1 | ✅ |"); }
fail() { echo "FAIL $1${2:+: $2}"; rows+=("| $1 | ❌ |"); rc=1; }
STAMP="$(set -a; . /etc/seafile/seafile.env; echo "$SEAFILE_DATA_DIR/current_version")"

from=$(dpkg-query -W -f '${Version}' seafile-server)
next=$(( ${from%%.*} + 1 ))

info "Upload a file on $from"
T=$(curl -sSk -d "username=proxytest@example.com&password=proxytest-password-123" "$B/api2/auth-token/" | sed -E 's/.*"token": ?"([^"]+)".*/\1/')
RID=$(curl -sSk -H "Authorization: Token $T" -d "name=upgradetest" "$B/api2/repos/" | grep -oE '"repo_id": ?"[0-9a-f-]{36}"' | grep -oE '[0-9a-f-]{36}')
UL=$(curl -sSk -H "Authorization: Token $T" "$B/api2/repos/$RID/upload-link/" | tr -d '"')
head -c 65536 /dev/urandom > /tmp/upgradetest.bin
curl -sSkf -o /dev/null -H "Authorization: Token $T" -F file=@/tmp/upgradetest.bin -F parent_dir=/ "$UL" || error 1 "cannot upload on $from"

info "Upgrade to the newest released $next.x"
curl -fsSL https://apt.crunchy.run/seafile/install.sh | bash - || error 1 "cannot add the apt repository"
apt-get update -qq
to=$(apt-cache madison seafile-server | awk '{print $3}' | grep "^$next\." | sort -V | tail -n 1)
[ -n "$to" ] || error 1 "no $next.x release in the apt repository"
mapfile -t pkgs < <(dpkg-query -W -f '${db:Status-Abbrev} ${Package} ${Version}\n' 'seafile-*' | awk -v v="$from" '$1 == "ii" && $3 == v && $2 !~ /-dbgsym$/ {print $2}')
since=$(date '+%F %T')
if apt-get install -y "${pkgs[@]/%/=$to}"; then ok "packages upgrade $from -> $to"
else fail "packages upgrade $from -> $to"; fi

info "State after the upgrade"
[ "$(cat "$STAMP")" = "$(cat /usr/lib/seafile/version)" ] && ok "version stamp $(cat /usr/lib/seafile/version)" || fail "version stamp" "$(cat "$STAMP")"
failed=$(systemctl list-units --state=failed --plain --no-legend 'seaf*' 'seahub*' | awk '{print $1}')
[ -z "$failed" ] && ok "no failed unit" || fail "no failed unit" "$failed"
systemctl is-enabled --quiet seafdav.service && systemctl is-active --quiet seafdav.service \
  && ok "seafdav still enabled and active" || fail "seafdav still enabled and active"
DL=$(curl -sSk -H "Authorization: Token $T" "$B/api2/repos/$RID/file/?p=/upgradetest.bin" | tr -d '"')
curl -sSk -o /tmp/upgradetest.out "$DL" && cmp -s /tmp/upgradetest.bin /tmp/upgradetest.out \
  && ok "token and file from $from work" || fail "token and file from $from work" "$DL"

for check in boot-check proxy-check; do
  info "$check.sh on $to"
  bash "$HERE/$check.sh" && ok "$check on $to" || fail "$check on $to"
done

if [ "$rc" != 0 ]; then
  echo "--- journal since the upgrade ---"
  journalctl --since "$since" -u seafile-migrate -u 'seaf*' -u seahub --no-pager -n 150 || true
fi

info "Summary"
[ "$rc" -eq 0 ] && verdict="✅ upgrade to $to works" || verdict="❌ upgrade to $to: see failures above"
[ "$OUT" = /dev/stdout ] || mkdir -p "$(dirname "$OUT")"
{
  echo ""
  echo "| Upgrade to the next major version | Result |"
  echo "|---|---|"
  printf '%s\n' "${rows[@]}"
  echo ""
  echo "$verdict"
} | if [ "$OUT" = /dev/stdout ]; then cat; else cat >> "$OUT"; fi

[ "$rc" -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$rc"
