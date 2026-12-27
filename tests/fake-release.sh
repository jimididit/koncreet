#!/usr/bin/env bash
# Shared by tests/install.sh and tests/upgrade.sh: a fake GitHub release server (python3 on
# loopback), release tarballs built from this tree, and an install dir inside a temp dir.
# Source it with ROOT set. FAKE_TREE is the tree releases are built from (default: ROOT).
# shellcheck shell=bash
PASS=0
FAIL=0
[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "Run as root (install.sh requires it): sudo bash $0" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 is needed for the fake release server" >&2; exit 2; }
command -v curl >/dev/null || { echo "curl is needed" >&2; exit 2; }

ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

WORK="$(mktemp -d)"
SRV="$WORK/srv"
SERVER_PID=""
cleanup() {
  [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$SRV"

# Static files, plus what GitHub does for /releases/latest: a redirect to /releases/tag/<tag>
# (or to /releases when nothing is published; the tag comes from the latest_tag file).
cat >"$WORK/server.py" <<'PY'
import http.server, os, sys

class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def special(self):
        if self.path == "/releases/latest":
            tag = ""
            try:
                tag = open("latest_tag").read().strip()
            except OSError:
                pass
            self.send_response(302)
            self.send_header("Location", "/releases/tag/" + tag if tag else "/releases")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return True
        if self.path == "/releases" or self.path.startswith("/releases/tag/"):
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return True
        return False

    def do_GET(self):
        if not self.special():
            super().do_GET()

    def do_HEAD(self):
        if not self.special():
            super().do_HEAD()

os.chdir(sys.argv[1])
# Port 0: the kernel picks a free one, already bound, so nothing can take it in between.
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[2] + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(sys.argv[2] + ".tmp", sys.argv[2])
server.serve_forever()
PY

python3 "$WORK/server.py" "$SRV" "$WORK/port" >/dev/null 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 100); do
  [[ -s "$WORK/port" ]] && break
  sleep 0.1
done
PORT="$(cat "$WORK/port" 2>/dev/null)"
curl -fsS "http://127.0.0.1:$PORT/releases" >/dev/null 2>&1 || { echo "the fake release server did not start" >&2; exit 2; }

export KONCREET_DOWNLOAD_BASE="http://127.0.0.1:$PORT"
export KONCREET_ALLOW_HTTP=1
export KONCREET_INSTALL_DIR="$WORK/opt/koncreet"
export KONCREET_PATH_LINK="$WORK/bin/koncreet"
export NO_COLOR=1

# make_tarball VERSION OUT [broken]: a release tarball rooted at koncreet/ built from this tree.
make_tarball() {
  local ver="$1" out="$2" broken="${3:-}" stage p
  stage="$(mktemp -d "$WORK/stage.XXXXXX")"
  mkdir -p "$stage/koncreet"
  for p in koncreet install.sh CHANGELOG.md lib modules share assets; do
    [[ -e "${FAKE_TREE:-$ROOT}/$p" ]] && cp -a "${FAKE_TREE:-$ROOT}/$p" "$stage/koncreet/"
  done
  printf '%s\n' "$ver" >"$stage/koncreet/VERSION"
  [[ -n "$broken" ]] && printf '#!/usr/bin/env bash\nexit 1\n' >"$stage/koncreet/koncreet"
  chmod +x "$stage/koncreet/koncreet"
  tar -C "$stage" -czf "$out" koncreet
  rm -rf "$stage"
}

# publish VERSION [tamper|nosums|badsums|broken]: put release vVERSION on the server.
publish() {
  local ver="$1" mode="${2:-}" dir="$SRV/releases/download/v$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  make_tarball "$ver" "$dir/koncreet.tar.gz" "$([[ "$mode" == broken ]] && echo 1)"
  cp "${FAKE_TREE:-$ROOT}/install.sh" "$dir/install.sh"
  case "$mode" in
    nosums) ;;
    badsums) printf '%s  other.tar.gz\n' "$(printf x | sha256sum | awk '{print $1}')" >"$dir/SHA256SUMS" ;;
    *) (cd "$dir" && sha256sum koncreet.tar.gz install.sh >SHA256SUMS) ;;
  esac
  if [[ "$mode" == tamper ]]; then
    # sums were computed above for the honest tarball; swap in different bytes afterwards
    make_tarball "$ver-evil" "$dir/koncreet.tar.gz"
  fi
}
# publish_latest VERSION [mode]: publish it and make it the release GitHub calls "latest".
publish_latest() { publish "$@"; printf 'v%s\n' "$1" >"$SRV/latest_tag"; }
no_releases() { rm -rf "$SRV/releases" "$SRV/latest_tag"; }

# path_without TOOL: print a PATH directory holding every system binary except TOOL.
path_without() {
  local tool="$1" dir="$WORK/path-without-$1" f
  mkdir -p "$dir"
  for f in /usr/bin/* /bin/*; do
    [[ "${f##*/}" == "$tool" ]] || ln -sf "$(readlink -f "$f")" "$dir/${f##*/}" 2>/dev/null
  done
  echo "$dir"
}
installed_version() { tr -d '[:space:]' <"$KONCREET_INSTALL_DIR/VERSION" 2>/dev/null; }
reset_install() { rm -rf "${KONCREET_INSTALL_DIR:?}" "${KONCREET_INSTALL_DIR:?}.prev" "${KONCREET_INSTALL_DIR:?}.new" "${WORK:?}/bin"; }
