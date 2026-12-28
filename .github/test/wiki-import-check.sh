#!/bin/bash
# Import a markdown page into a wiki: seahub stages the upload in the temporary directory it
# shares with seafevents, which uploads it to the file server and has it converted. A stub on
# port 80 stands in for the SeaDoc converter and routes /seafhttp. Run after boot-check.sh and
# before proxy-check.sh, which takes port 80. Restores seafile.env on exit.
#
# Runs IN PLACE as root, requires systemd - ephemeral testbed only.
#
# Usage: wiki-import-check.sh [--out FILE]
set -u
OUT="${OUT:-/dev/stdout}"
ENVFILE=/etc/seafile/seafile.env
B=http://127.0.0.1:8000
info()  { printf '\n========== %s ==========\n' "$1"; }
error() { local code="$1"; shift; echo "$*" >&2; exit "$code"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) error 2 "unknown option: $1" ;;
  esac
done
[ -d /run/systemd/system ] || error 4 "systemd is not running (/run/systemd/system missing)"
rc=0; rows=()
ok()   { echo "OK   $1"; rows+=("| $1 | ✅ |"); }
fail() { echo "FAIL $1${2:+: $2}"; rows+=("| $1 | ❌ |"); rc=1; }

work=$(mktemp -d)
cp -p "$ENVFILE" "$work/seafile.env"
cleanup() {
  systemctl stop wiki-import-stub.service 2>/dev/null
  cat "$work/seafile.env" > "$ENVFILE"
  systemctl restart seafile.target
  rm -rf "$work"
}
trap cleanup EXIT

info "Start the stub and point seafile at it"
cat > "$work/stub.py" <<'PY'
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        status, reply = 200, b"{}"
        if self.path.startswith("/seafhttp/"):
            conn = http.client.HTTPConnection("127.0.0.1", 8082)
            conn.request("POST", self.path[len("/seafhttp"):], body,
                         {"Content-Type": self.headers["Content-Type"]})
            resp = conn.getresponse()
            status, reply = resp.status, resp.read()
        self.send_response(status)
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)


ThreadingHTTPServer(("127.0.0.1", 80), Handler).serve_forever()
PY
systemd-run --quiet --collect --unit=wiki-import-stub.service /usr/bin/python3 "$work/stub.py"
sed -i -e "s|^SEAFILE_SERVER_PROTOCOL=.*|SEAFILE_SERVER_PROTOCOL=http|" \
       -e "s|^SEAFILE_SERVER_HOSTNAME=.*|SEAFILE_SERVER_HOSTNAME=127.0.0.1|" "$ENVFILE"
printf '\nENABLE_SEADOC=true\nSEADOC_SERVER_URL=http://127.0.0.1\n' >> "$ENVFILE"
systemctl restart seafile.target

info "Import a page"
seahub-reset-admin --noinput --username=wikitest --email=wikitest@example.com --password=wikitest-password-123 >/dev/null 2>&1 || true
T=$(curl -sS -d "username=wikitest@example.com&password=wikitest-password-123" "$B/api2/auth-token/" | sed -nE 's/.*"token": ?"([^"]+)".*/\1/p')
# without a color or icon the api answers 500 although it created the wiki
W=$(curl -sS -H "Authorization: Token $T" -d "name=wikitest-$$" -d "icon=x" "$B/api/v2.1/wikis2/" | sed -nE 's/.*"repo_id": ?"([^"]+)".*/\1/p')
[ -n "$W" ] && ok "create a wiki" || fail "create a wiki"
echo "# imported" > "$work/imported.md"
task=$(curl -sS -H "Authorization: Token $T" -F "file=@$work/imported.md" "$B/api/v2.1/wiki2/$W/import-page/" | sed -nE 's/.*"task_id": ?"([^"]+)".*/\1/p')
status=
for _ in $(seq 30); do
  status=$(curl -sS -H "Authorization: Token $T" "$B/api/v2.1/query-io-status/?task_type=import&task_id=$task")
  grep -qE '"is_finished": ?false' <<<"$status" || break
  sleep 1
done
curl -sS -H "Authorization: Token $T" "$B/api/v2.1/wiki2/$W/config/" | grep -q imported \
  && ok "import a page through seafevents" || fail "import a page through seafevents" "$status"

if [ "$rc" != 0 ]; then
  echo "--- seafevents journal ---"; journalctl -u seafevents.service --no-pager -n 40 || true
  echo "--- seahub journal ---"; journalctl -u seahub.service --no-pager -n 40 || true
fi

info "Summary"
[ "$rc" -eq 0 ] && verdict="✅ wiki import works" || verdict="❌ wiki import failure (see above)"
[ "$OUT" = /dev/stdout ] || mkdir -p "$(dirname "$OUT")"
{
  echo ""
  echo "| Wiki import check | Result |"
  echo "|---|---|"
  printf '%s\n' "${rows[@]}"
  echo ""
  echo "$verdict"
} | if [ "$OUT" = /dev/stdout ]; then cat; else cat >> "$OUT"; fi

[ "$rc" -eq 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$rc"
