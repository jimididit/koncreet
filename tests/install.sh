#!/usr/bin/env bash
# install.sh tests against a local fake release server (python3 on loopback).
# Needs root (install.sh refuses otherwise) but touches only a temp dir: the install dir
# and PATH link are redirected with KONCREET_INSTALL_DIR and KONCREET_PATH_LINK.
#   sudo bash tests/install.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "Run as root (install.sh requires it): sudo bash tests/install.sh" >&2; exit 2; }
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
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), Handler).serve_forever()
PY

PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
python3 "$WORK/server.py" "$SRV" "$PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
  curl -fsS "http://127.0.0.1:$PORT/releases" >/dev/null 2>&1 && break
  sleep 0.1
done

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
  for p in koncreet lib modules share assets; do
    [[ -e "$ROOT/$p" ]] && cp -a "$ROOT/$p" "$stage/koncreet/"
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
  cp "$ROOT/install.sh" "$dir/install.sh"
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

run_install() { bash "$ROOT/install.sh"; }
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

echo "== install.sh: verified install =="
reset_install
publish_latest 9.1.0
OUT="$(run_install 2>&1)"; RC=$?
check "fresh install exits 0" test "$RC" -eq 0
check "latest resolves to a version" grep -q "Latest release is v9.1.0" <<<"$OUT"
check "installs the released version" test "$(installed_version)" = "9.1.0"
check "reports the checksum check" grep -q "Checksum OK" <<<"$OUT"
check "PATH link points into the install dir" test "$(readlink -f "$KONCREET_PATH_LINK")" = "$(readlink -f "$KONCREET_INSTALL_DIR/koncreet")"
check "no staging dir left behind" test ! -e "$KONCREET_INSTALL_DIR.new"
check "first install has no .prev" test ! -e "$KONCREET_INSTALL_DIR.prev"

echo "== install.sh: upgrade swaps and keeps the previous tree =="
publish_latest 9.2.0
OUT="$(run_install 2>&1)"; RC=$?
check "upgrade exits 0" test "$RC" -eq 0
check "now at the new version" test "$(installed_version)" = "9.2.0"
check "previous tree kept as .prev" test "$(tr -d '[:space:]' <"$KONCREET_INSTALL_DIR.prev/VERSION")" = "9.1.0"
check "says old to new" grep -q "9.1.0 → 9.2.0" <<<"$OUT"

echo "== install.sh: a bad download never replaces a working install =="
publish_latest 9.3.0 tamper
OUT="$(run_install 2>&1)"; RC=$?
check "tampered tarball is refused" test "$RC" -ne 0
check "says checksum mismatch" grep -q "checksum mismatch" <<<"$OUT"
check "existing install untouched" test "$(installed_version)" = "9.2.0"
check "no staging dir left behind" test ! -e "$KONCREET_INSTALL_DIR.new"

publish_latest 9.3.0 badsums
OUT="$(run_install 2>&1)"; RC=$?
check "SHA256SUMS without our file is refused" test "$RC" -ne 0
check "existing install untouched (badsums)" test "$(installed_version)" = "9.2.0"

publish_latest 9.3.0 broken
OUT="$(run_install 2>&1)"; RC=$?
check "a build that does not start is refused" test "$RC" -ne 0
check "says existing install was not touched" grep -q "was not touched" <<<"$OUT"
check "existing install untouched (broken)" test "$(installed_version)" = "9.2.0"
check "no staging dir left behind (broken)" test ! -e "$KONCREET_INSTALL_DIR.new"

echo "== install.sh: checksums are required from 0.2.6 on =="
publish_latest 9.4.0 nosums
OUT="$(run_install 2>&1)"; RC=$?
check "a current release without SHA256SUMS is refused" test "$RC" -ne 0
check "says it should publish SHA256SUMS" grep -q "should publish SHA256SUMS" <<<"$OUT"
check "existing install untouched (no sums)" test "$(installed_version)" = "9.2.0"

publish 0.2.6 nosums
OUT="$(KONCREET_VERSION=0.2.6 run_install 2>&1)"; RC=$?
check "pinned 0.2.6 without SHA256SUMS is refused" test "$RC" -ne 0

echo "== install.sh: releases before checksums existed =="
publish 0.2.5 nosums
OUT="$(KONCREET_VERSION=0.2.5 run_install 2>&1)"; RC=$?
check "0.2.5 installs but warns" test "$RC" -eq 0
check "warning names the missing checksum" grep -q "WITHOUT a checksum check" <<<"$OUT"
check "installed 0.2.5" test "$(installed_version)" = "0.2.5"

echo "== install.sh: tag source archives =="
reset_install
mkdir -p "$SRV/archive/refs/tags"
make_tarball 0.1.0 "$SRV/archive/refs/tags/v0.1.0.tar.gz"
OUT="$(KONCREET_VERSION=0.1.0 run_install 2>&1)"; RC=$?
check "an old tag with no release asset installs from its archive" test "$RC" -eq 0
check "and warns there is no checksum" grep -q "no checksum available" <<<"$OUT"
reset_install
make_tarball 9.9.1 "$SRV/archive/refs/tags/v9.9.1.tar.gz"
OUT="$(KONCREET_VERSION=9.9.1 run_install 2>&1)"; RC=$?
check "a current tag with no release asset is refused" test "$RC" -ne 0
check "says only checksummed releases are installed" grep -q "only installed from a checksummed release" <<<"$OUT"
check "nothing installed from the tag archive" test ! -e "$KONCREET_INSTALL_DIR"

echo "== install.sh: no silent fallback to main =="
reset_install
no_releases
OUT="$(run_install 2>&1)"; RC=$?
check "no release: refuses" test "$RC" -ne 0
check "points at KONCREET_VERSION=main" grep -q "KONCREET_VERSION=main" <<<"$OUT"
check "nothing installed" test ! -e "$KONCREET_INSTALL_DIR"

mkdir -p "$SRV/archive/refs/heads"
make_tarball 9.9.9-main "$SRV/archive/refs/heads/main.tar.gz"
OUT="$(KONCREET_VERSION=main run_install 2>&1)"; RC=$?
check "explicit main installs" test "$RC" -eq 0
check "main warns it is unverified" grep -q "unreleased and unverified" <<<"$OUT"
check "the main build is what got installed" test "$(installed_version)" = "9.9.9-main"

echo "== install.sh: pinned versions =="
reset_install
publish 9.5.0
OUT="$(KONCREET_VERSION=9.5.0 run_install 2>&1)"; RC=$?
check "pinned release installs" test "$RC" -eq 0
check "pinned release is verified" grep -q "Checksum OK" <<<"$OUT"
check "pinned version installed" test "$(installed_version)" = "9.5.0"

OUT="$(KONCREET_VERSION=9.5.0 run_install 2>&1)"; RC=$?
check "reinstall exits 0" test "$RC" -eq 0
check "same version says reinstalled" grep -q "Reinstalled koncreet 9.5.0" <<<"$OUT"

OUT="$(KONCREET_VERSION='1.0;rm -rf /' run_install 2>&1)"; RC=$?
check "junk version string is refused" test "$RC" -ne 0
OUT="$(KONCREET_VERSION=7.7.7 run_install 2>&1)"; RC=$?
check "unknown version is refused" test "$RC" -ne 0
check "install untouched after unknown version" test "$(installed_version)" = "9.5.0"

echo "== install.sh: guards the install dir =="
ln -sfn /usr "$WORK/link-to-usr"
for bad_dir in /usr /etc / /opt relative/path /opt/../etc /usr/local/bin/.. "$WORK/link-to-usr" /usr/local /etc/ssh; do
  OUT="$(KONCREET_INSTALL_DIR="$bad_dir" run_install 2>&1)"; RC=$?
  check "refuses KONCREET_INSTALL_DIR=$bad_dir" test "$RC" -ne 0
done
check "no system dir was moved aside" test ! -e /etc.prev -a ! -e /usr.prev -a ! -e /etc.new -a ! -e /usr.new

echo "== install.sh: no installs under a directory other users can write =="
mkdir -p "$WORK/shared"
chmod 777 "$WORK/shared"
OUT="$(KONCREET_INSTALL_DIR="$WORK/shared/koncreet" run_install 2>&1)"; RC=$?
check "a world-writable parent is refused" test "$RC" -ne 0
check "says the parent is writable by others" grep -q "writable by group or others" <<<"$OUT"
check "nothing created under the shared dir" test ! -e "$WORK/shared/koncreet"

mkdir -p "$WORK/shared/sub"
chmod 755 "$WORK/shared/sub"
OUT="$(KONCREET_INSTALL_DIR="$WORK/shared/sub/koncreet" run_install 2>&1)"; RC=$?
check "a safe parent under a group/other-writable ancestor (no sticky bit) is refused" test "$RC" -ne 0
check "names the writable ancestor" grep -q "no sticky bit" <<<"$OUT"
chmod 1777 "$WORK/shared"
publish_latest 9.8.3
OUT="$(KONCREET_INSTALL_DIR="$WORK/shared/sub/koncreet" run_install 2>&1)"; RC=$?
check "the same layout with a sticky ancestor (like /tmp) is accepted" test "$RC" -eq 0
rm -rf "$WORK/shared/sub/koncreet"*

OUT="$(env -u KONCREET_ALLOW_HTTP "$(command -v bash)" "$ROOT/install.sh" 2>&1)"; RC=$?
check "a plain http download base is refused by default" test "$RC" -ne 0
check "says the base must be https" grep -q "must be an https" <<<"$OUT"

reset_install
printf 'precious\n' >"$WORK/victim"
mkdir -p "$(dirname "$KONCREET_INSTALL_DIR")"
ln -sfn "$WORK/victim" "$KONCREET_INSTALL_DIR.lock"
OUT="$(run_install 2>&1)"; RC=$?
check "a lock path that is a symlink is refused" test "$RC" -ne 0
check "the symlink target was not touched" test "$(cat "$WORK/victim")" = "precious"
rm -f "$KONCREET_INSTALL_DIR.lock"

echo "== install.sh: required tools are checked, not silently skipped =="
for tool in flock realpath; do
  reset_install
  publish_latest 9.8.0
  P="$(path_without "$tool")"
  OUT="$(env PATH="$P" "$(command -v bash)" "$ROOT/install.sh" 2>&1)"; RC=$?
  check "without $tool the installer refuses" test "$RC" -ne 0
  check "and names the missing tool" grep -q "need $tool" <<<"$OUT"
  check "nothing installed without $tool" test ! -e "$KONCREET_INSTALL_DIR"
done

echo "== install.sh: wget-only machines =="
if command -v wget >/dev/null 2>&1; then
  NOCURL="$(path_without curl)"
  run_install_nocurl() { env PATH="$NOCURL" "$(command -v bash)" "$ROOT/install.sh"; }
  check "the nocurl PATH really has no curl" bash -c "! PATH='$NOCURL' command -v curl"

  reset_install
  publish_latest 9.8.1
  OUT="$(run_install_nocurl 2>&1)"; RC=$?
  check "wget: latest resolves and installs" test "$RC" -eq 0
  check "wget: latest names the release" grep -q "Latest release is v9.8.1" <<<"$OUT"
  check "wget: tarball verified against SHA256SUMS" grep -q "Checksum OK" <<<"$OUT"
  check "wget: installed version" test "$(installed_version)" = "9.8.1"

  publish_latest 9.8.2 tamper
  OUT="$(run_install_nocurl 2>&1)"; RC=$?
  check "wget: tampered tarball is refused" test "$RC" -ne 0
  check "wget: install untouched" test "$(installed_version)" = "9.8.1"

  reset_install
  publish 0.2.5 nosums
  OUT="$(KONCREET_VERSION=0.2.5 run_install_nocurl 2>&1)"; RC=$?
  check "wget: pre-0.2.6 release without sums warns and installs" test "$RC" -eq 0
  check "wget: says it continues without a checksum" grep -q "WITHOUT a checksum check" <<<"$OUT"

  publish 0.2.6 nosums
  OUT="$(KONCREET_VERSION=0.2.6 run_install_nocurl 2>&1)"; RC=$?
  check "wget: current release without sums is refused" test "$RC" -ne 0
  check "wget: refused because the 404 was seen (not a download error)" grep -q "should publish SHA256SUMS" <<<"$OUT"

  no_releases
  OUT="$(run_install_nocurl 2>&1)"; RC=$?
  check "wget: no release is refused" test "$RC" -ne 0
  check "wget: no release gives the main hint" grep -q "KONCREET_VERSION=main" <<<"$OUT"
else
  echo "  SKIP: wget not installed"
fi

echo "== install.sh: one installer at a time =="
if command -v flock >/dev/null 2>&1; then
  reset_install
  publish_latest 9.8.0
  mkdir -p "$(dirname "$KONCREET_INSTALL_DIR")"
  rm -f "$WORK/holder.ready"
  (
    exec 8>"$KONCREET_INSTALL_DIR.lock"
    flock 8
    : >"$WORK/holder.ready"
    sleep 4
  ) &
  HOLDER=$!
  # Wait until the holder really has the lock (up to 10s), instead of guessing with a sleep.
  for _ in $(seq 1 100); do
    [[ -e "$WORK/holder.ready" ]] && break
    sleep 0.1
  done
  check "lock holder started" test -e "$WORK/holder.ready"
  OUT="$(run_install 2>&1)"; RC=$?
  check "a second installer is refused while one holds the lock" test "$RC" -ne 0
  check "says another install is running" grep -q "already running" <<<"$OUT"
  check "nothing installed by the refused run" test ! -e "$KONCREET_INSTALL_DIR"
  wait "$HOLDER" 2>/dev/null
  OUT="$(run_install 2>&1)"; RC=$?
  check "installs once the lock is free" test "$RC" -eq 0
else
  echo "  SKIP: flock not installed"
fi

echo "== uninstall removes the kept previous tree =="
reset_install
publish_latest 9.6.0
OUT="$(run_install 2>&1)"; RC=$?
check "setup install 1 exits 0" test "$RC" -eq 0
publish_latest 9.7.0
OUT="$(run_install 2>&1)"; RC=$?
check "setup install 2 exits 0" test "$RC" -eq 0
check ".prev exists before uninstall" test -d "$KONCREET_INSTALL_DIR.prev"
"$KONCREET_INSTALL_DIR/koncreet" --yes uninstall >/dev/null 2>&1
check "uninstall removed the tree" test ! -e "$KONCREET_INSTALL_DIR"
check "uninstall removed .prev" test ! -e "$KONCREET_INSTALL_DIR.prev"
check "uninstall leaves the lock file alone (unlinking it would break mutual exclusion)" test -e "$KONCREET_INSTALL_DIR.lock"

echo
echo "install tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
