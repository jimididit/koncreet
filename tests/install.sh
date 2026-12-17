#!/usr/bin/env bash
# install.sh tests against a local fake release server (python3 http.server on loopback).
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

PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
(cd "$SRV" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
for _ in $(seq 1 50); do
  curl -fsS "http://127.0.0.1:$PORT/" >/dev/null 2>&1 && break
  sleep 0.1
done

export KONCREET_DOWNLOAD_BASE="http://127.0.0.1:$PORT"
export KONCREET_INSTALL_DIR="$WORK/opt/koncreet"
export KONCREET_PATH_LINK="$WORK/bin/koncreet"
export NO_COLOR=1

# make_tarball VERSION OUT [broken]: a release tarball rooted at koncreet/ built from this tree.
make_tarball() {
  local ver="$1" out="$2" broken="${3:-}" stage
  stage="$(mktemp -d "$WORK/stage.XXXXXX")"
  mkdir -p "$stage/koncreet"
  local p
  for p in koncreet lib modules share assets; do
    [[ -e "$ROOT/$p" ]] && cp -a "$ROOT/$p" "$stage/koncreet/"
  done
  printf '%s\n' "$ver" >"$stage/koncreet/VERSION"
  [[ -n "$broken" ]] && printf '#!/usr/bin/env bash\nexit 1\n' >"$stage/koncreet/koncreet"
  chmod +x "$stage/koncreet/koncreet"
  tar -C "$stage" -czf "$out" koncreet
  rm -rf "$stage"
}

# publish_latest VERSION [tamper|nosums|badsums|broken]: set what /releases/latest/download serves.
publish_latest() {
  local ver="$1" mode="${2:-}" dir="$SRV/releases/latest/download"
  rm -rf "$SRV/releases"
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

run_install() { bash "$ROOT/install.sh"; }
installed_version() { tr -d '[:space:]' <"$KONCREET_INSTALL_DIR/VERSION" 2>/dev/null; }
reset_install() { rm -rf "${KONCREET_INSTALL_DIR:?}" "${KONCREET_INSTALL_DIR:?}.prev" "${KONCREET_INSTALL_DIR:?}.new" "${WORK:?}/bin"; }

echo "== install.sh: verified install =="
reset_install
publish_latest 9.1.0
OUT="$(run_install 2>&1)"; RC=$?
check "fresh install exits 0" test "$RC" -eq 0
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

echo "== install.sh: releases without SHA256SUMS =="
publish_latest 9.4.0 nosums
OUT="$(run_install 2>&1)"; RC=$?
check "installs but warns" test "$RC" -eq 0
check "warning names the missing checksum" grep -q "WITHOUT a checksum check" <<<"$OUT"
check "installed the new version" test "$(installed_version)" = "9.4.0"

echo "== install.sh: no silent fallback to main =="
reset_install
rm -rf "$SRV/releases"
OUT="$(run_install 2>&1)"; RC=$?
check "no release: refuses" test "$RC" -ne 0
check "points at KONCREET_VERSION=main" grep -q "KONCREET_VERSION=main" <<<"$OUT"
check "nothing installed" test ! -e "$KONCREET_INSTALL_DIR"

mkdir -p "$SRV/archive/refs/heads"
make_tarball 9.9.9-main "$SRV/archive/refs/heads/main.tar.gz"
OUT="$(KONCREET_VERSION=main run_install 2>&1)"; RC=$?
check "explicit main installs" test "$RC" -eq 0
check "main warns it is unverified" grep -q "unreleased and unverified" <<<"$OUT"

echo "== install.sh: pinned versions =="
reset_install
mkdir -p "$SRV/releases/download/v9.5.0"
make_tarball 9.5.0 "$SRV/releases/download/v9.5.0/koncreet.tar.gz"
(cd "$SRV/releases/download/v9.5.0" && sha256sum koncreet.tar.gz >SHA256SUMS)
OUT="$(KONCREET_VERSION=9.5.0 run_install 2>&1)"; RC=$?
check "pinned release installs" test "$RC" -eq 0
check "pinned release is verified" grep -q "Checksum OK" <<<"$OUT"
check "pinned version installed" test "$(installed_version)" = "9.5.0"

OUT="$(KONCREET_VERSION=9.5.0 run_install 2>&1)"
check "same version says reinstalled" grep -q "Reinstalled koncreet 9.5.0" <<<"$OUT"

OUT="$(KONCREET_VERSION='1.0;rm -rf /' run_install 2>&1)"; RC=$?
check "junk version string is refused" test "$RC" -ne 0
OUT="$(KONCREET_VERSION=7.7.7 run_install 2>&1)"; RC=$?
check "unknown version is refused" test "$RC" -ne 0
check "install untouched after unknown version" test "$(installed_version)" = "9.5.0"

echo "== install.sh: guards the install dir =="
for bad_dir in /usr /etc / /opt relative/path; do
  OUT="$(KONCREET_INSTALL_DIR="$bad_dir" run_install 2>&1)"; RC=$?
  check "refuses KONCREET_INSTALL_DIR=$bad_dir" test "$RC" -ne 0
done

echo "== uninstall removes the kept previous tree =="
publish_latest 9.6.0
run_install >/dev/null 2>&1
publish_latest 9.7.0
run_install >/dev/null 2>&1
check ".prev exists before uninstall" test -d "$KONCREET_INSTALL_DIR.prev"
"$KONCREET_INSTALL_DIR/koncreet" --yes uninstall >/dev/null 2>&1
check "uninstall removed the tree" test ! -e "$KONCREET_INSTALL_DIR"
check "uninstall removed .prev" test ! -e "$KONCREET_INSTALL_DIR.prev"

echo
echo "install tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
