#!/usr/bin/env bash
# koncreet upgrade tests against a local fake release server, with throwaway signing keys.
# Needs root (upgrade refuses otherwise) but installs only into a temp dir.
#   sudo bash tests/upgrade.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/fake-release.sh
source "$ROOT/tests/fake-release.sh"
command -v openssl >/dev/null || { echo "openssl is needed" >&2; exit 2; }
# The non-root checks need to reach the install dir.
chmod 755 "$WORK"

KEYS="$WORK/keys"
mkdir -p "$KEYS"
for k in primary backup rogue; do
  openssl ecparam -name prime256v1 -genkey -noout -out "$KEYS/$k.key" 2>/dev/null
  openssl pkey -in "$KEYS/$k.key" -pubout -out "$KEYS/$k.pem" 2>/dev/null
done
chmod 644 "$KEYS"/*.pem

# Releases are built from a copy of this tree that pins the throwaway keys.
FAKE_TREE="$WORK/tree"
mkdir -p "$FAKE_TREE"
for p in koncreet install.sh lib modules share assets; do cp -a "$ROOT/$p" "$FAKE_TREE/"; done
rm -rf "$FAKE_TREE/lib/release-keys"
mkdir -p "$FAKE_TREE/lib/release-keys"
cp "$KEYS/primary.pem" "$KEYS/backup.pem" "$FAKE_TREE/lib/release-keys/"
cat >"$FAKE_TREE/CHANGELOG.md" <<'MD'
# Changelog

## Unreleased

- not released yet

## 9.2.0

- new in nine two

## 9.1.0

- new in nine one

## 9.0.0 (2026-01-01)

- new in nine zero
MD

rel() { echo "$SRV/releases/download/v$1"; }
sign() { openssl dgst -sha256 -sign "$KEYS/$2.key" -out "$(rel "$1")/koncreet-release.txt.sig" "$(rel "$1")/koncreet-release.txt"; }
# statement VERSION [PRODUCT] [STATED_VERSION]: write the statement for the published tarball.
statement() {
  local sha
  sha="$(sha256sum "$(rel "$1")/koncreet.tar.gz" | awk '{print $1}')"
  printf 'product=%s\nversion=%s\nreleased=2026-01-02\nsha256=%s\n' "${2:-koncreet}" "${3:-$1}" "$sha" >"$(rel "$1")/koncreet-release.txt"
}
# release VERSION [KEY]: publish VERSION as latest, signed with KEY (default primary).
release() { publish_latest "$1"; statement "$1"; sign "$1" "${2:-primary}"; }

kc() { "$KONCREET_INSTALL_DIR/koncreet" "$@" </dev/null; }
as_nobody() { runuser -u nobody -- env HOME=/nonexistent "$@" </dev/null; }
# start_at VERSION: a clean install of VERSION.
start_at() {
  reset_install
  publish_latest "$1"
  bash "$ROOT/install.sh" >/dev/null 2>&1
  [[ "$(installed_version)" == "$1" ]] || bad "setup: install $1"
}
# refused NAME PATTERN: the last run failed, said PATTERN, and left 9.0.0 installed.
refused() {
  check "$1: refused" test "$RC" -eq 1
  check "$1: says why" grep -q -- "$2" <<<"$OUT"
  check "$1: install untouched" test "$(installed_version)" = "9.0.0"
}

echo "== upgrade --check =="
start_at 9.0.0
OUT="$(kc upgrade --check 2>&1)"; RC=$?
check "check: up to date exits 0" test "$RC" -eq 0
check "check: says up to date" grep -q "is up to date" <<<"$OUT"
release 9.2.0
OUT="$(as_nobody "$KONCREET_INSTALL_DIR/koncreet" upgrade --check 2>&1)"; RC=$?
check "check: works without root, exit 10 when there is an update" test "$RC" -eq 10
check "check: names both versions" grep -q "9.0.0 -> 9.2.0" <<<"$OUT"
check "check: changed nothing" test "$(installed_version)" = "9.0.0"
OUT="$(as_nobody "$KONCREET_INSTALL_DIR/koncreet" --yes upgrade 2>&1)"; RC=$?
refused "upgrade as non-root" "Run as root"

echo "== upgrade: asks first, dry-run changes nothing =="
OUT="$(kc upgrade 2>&1)"; RC=$?
refused "no terminal and no --yes" "pass --yes"
OUT="$(kc --dry-run upgrade 2>&1)"; RC=$?
check "dry-run exits 0" test "$RC" -eq 0
check "dry-run shows the plan" grep -q "PLAN: download v9.2.0" <<<"$OUT"
check "dry-run changed nothing" test "$(installed_version)" = "9.0.0"

echo "== upgrade: signed release =="
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
check "upgrade exits 0" test "$RC" -eq 0
check "upgraded" test "$(installed_version)" = "9.2.0"
check "names the key" grep -q "primary release key" <<<"$OUT"
check "previous version kept" test "$(tr -d '[:space:]' <"$KONCREET_INSTALL_DIR.prev/VERSION")" = "9.0.0"
check "shows the newest changes" grep -q "new in nine two" <<<"$OUT"
check "shows skipped releases' changes too" grep -q "new in nine one" <<<"$OUT"
check "does not repeat changes already installed" bash -c '! grep -q "new in nine zero" <<<"$1"' _ "$OUT"
check "does not show unreleased notes" bash -c '! grep -q "not released yet" <<<"$1"' _ "$OUT"
check "PATH link still works" test "$("$KONCREET_PATH_LINK" version)" = "koncreet 9.2.0"
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
check "a second run is a no-op" test "$RC" -eq 0
check "a second run says up to date" grep -q "is up to date" <<<"$OUT"

echo "== upgrade --rollback =="
OUT="$(kc upgrade --rollback 2>&1)"; RC=$?
check "rollback without --yes and no terminal is refused" test "$RC" -eq 1
OUT="$(kc --dry-run upgrade --rollback 2>&1)"; RC=$?
check "rollback dry-run exits 0" test "$RC" -eq 0
check "rollback dry-run changed nothing" test "$(installed_version)" = "9.2.0"
OUT="$(flock "$KONCREET_INSTALL_DIR.lock" "$KONCREET_INSTALL_DIR/koncreet" --yes upgrade --rollback 2>&1 </dev/null)"; RC=$?
check "rollback refused while an install holds the lock" grep -q "already running" <<<"$OUT"
check "rollback under lock changed nothing" test "$(installed_version)" = "9.2.0"
OUT="$(kc --yes upgrade --rollback 2>&1)"; RC=$?
check "rollback exits 0" test "$RC" -eq 0
check "rolled back" test "$(installed_version)" = "9.0.0"
OUT="$(kc --yes upgrade --rollback 2>&1)"; RC=$?
check "rollback again returns to the newer version" test "$(installed_version)" = "9.2.0"
check "no leftover rollback dir" test ! -e "$KONCREET_INSTALL_DIR.rollback"
printf '#!/usr/bin/env bash\nexit 1\n' >"$KONCREET_INSTALL_DIR.prev/koncreet"
OUT="$(kc --yes upgrade --rollback 2>&1)"; RC=$?
check "a previous version that does not start is refused" test "$RC" -eq 1
check "and the working one stays" test "$(installed_version)" = "9.2.0"
start_at 9.0.0
OUT="$(kc --yes upgrade --rollback 2>&1)"; RC=$?
refused "rollback with nothing to go back to" "no previous version"

echo "== upgrade: signatures =="
start_at 9.0.0
release 9.1.0 backup
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
check "the backup key is accepted" test "$RC" -eq 0
check "says it was the backup key" grep -q "backup release key" <<<"$OUT"

start_at 9.0.0
release 9.1.0 rogue
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "unknown key" "NOT from a koncreet release key"

publish_latest 9.1.0; statement 9.1.0
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "published but unsigned" "not signed yet"
OUT="$(kc upgrade --check 2>&1)"; RC=$?
check "check on an unsigned release is an error, not an update" test "$RC" -eq 1

publish_latest 9.1.0
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "no statement at all" "not a signed release"

release 9.1.0
sed -i 's/^released=.*/released=2026-01-03/' "$(rel 9.1.0)/koncreet-release.txt"
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "statement edited after signing" "NOT from a koncreet release key"

release 9.1.0
: >"$(rel 9.1.0)/koncreet-release.txt.sig"
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "empty signature" "NOT from a koncreet release key"

echo "== upgrade: what a compromised download host could try =="
release 9.1.0
make_tarball 9.1.0 "$(rel 9.1.0)/koncreet.tar.gz" broken
(cd "$(rel 9.1.0)" && sha256sum koncreet.tar.gz install.sh >SHA256SUMS)
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "swapped tarball with matching SHA256SUMS" "does not match its signed SHA-256"

release 9.1.0
publish_latest 9.3.0
cp "$(rel 9.1.0)"/{koncreet.tar.gz,koncreet-release.txt,koncreet-release.txt.sig} "$(rel 9.3.0)/"
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "older signed release replayed as a newer one" "signed statement is for v9.1.0"

release 8.0.0
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "latest points at an older release" "is older than the installed"

echo "== upgrade: signed mistakes are refused too =="
publish_latest 9.1.0; statement 9.1.0 otherproduct; sign 9.1.0 primary
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "statement for another product" "not one this version understands"

publish_latest 9.1.0
make_tarball 9.9.9 "$(rel 9.1.0)/koncreet.tar.gz"
statement 9.1.0; sign 9.1.0 primary
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "tarball holds a different version" "contains koncreet 9.9.9, not 9.1.0"

publish_latest 9.1.0 broken; statement 9.1.0; sign 9.1.0 primary
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "signed build that does not start" "did not start"

publish_latest 9.1.0; statement 9.1.0
echo "future=field" >>"$(rel 9.1.0)/koncreet-release.txt"
sign 9.1.0 primary
OUT="$(kc upgrade --check 2>&1)"; RC=$?
check "extra statement lines from a future release are ignored" test "$RC" -eq 10

echo "== upgrade --to =="
release 9.1.0
release 9.2.0
OUT="$(kc --yes upgrade --to 9.1.0 2>&1)"; RC=$?
check "--to installs that release, not the latest" test "$(installed_version)" = "9.1.0"
start_at 9.0.0
OUT="$(kc --yes upgrade --to 8.0.0 2>&1)"; RC=$?
refused "--to an older version" "is older than the installed"
OUT="$(kc --yes upgrade --to 7.7 2>&1)"; RC=$?
refused "--to junk" "needs a version like"
OUT="$(kc --yes upgrade --to 9.8.7 2>&1)"; RC=$?
refused "--to a release that does not exist" "does not exist"
OUT="$(kc --yes upgrade --nonsense 2>&1)"; RC=$?
refused "unknown option" "Usage: koncreet upgrade"

echo "== upgrade: where it refuses to run =="
release 9.1.0
printf '9.0.0\n' >"$FAKE_TREE/VERSION"
OUT="$("$FAKE_TREE/koncreet" --yes upgrade 2>&1 </dev/null)"; RC=$?
refused "a copy that is not the installed one" "git pull"
OUT="$(env -u KONCREET_ALLOW_HTTP "$KONCREET_INSTALL_DIR/koncreet" --yes upgrade 2>&1 </dev/null)"; RC=$?
refused "plain http base" "must be an https"
no_releases
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "no release found" "could not find the latest release"
release 9.1.0
rm -f "$KONCREET_INSTALL_DIR"/lib/release-keys/*.pem
OUT="$(kc --yes upgrade 2>&1)"; RC=$?
refused "no pinned keys" "no release keys"

echo "== upgrade: wget-only machines =="
if command -v wget >/dev/null 2>&1; then
  NOCURL="$(path_without curl)"
  start_at 9.0.0
  publish_latest 9.1.0; statement 9.1.0
  OUT="$(PATH="$NOCURL" kc --yes upgrade 2>&1)"; RC=$?
  refused "wget: unsigned" "not signed yet"
  sign 9.1.0 primary
  OUT="$(PATH="$NOCURL" kc --yes upgrade 2>&1)"; RC=$?
  check "wget: upgrade exits 0" test "$RC" -eq 0
  check "wget: upgraded" test "$(installed_version)" = "9.1.0"
else
  echo "  SKIP: wget not installed"
fi

echo "== the real signing scripts produce what upgrade accepts =="
if command -v pwsh >/dev/null 2>&1; then
  mkdir -p "$WORK/ps/lib/release-keys"
  cp -a "$ROOT/packaging" "$WORK/ps/"
  cat >"$WORK/ps/make.ps1" <<'PS'
param([string]$Out, [string]$BackupRole = 'backup')
$ErrorActionPreference = 'Stop'
$p = ConvertTo-SecureString 'throwaway-test-primary' -AsPlainText -Force
$b = ConvertTo-SecureString "throwaway-test-$BackupRole" -AsPlainText -Force
& "$PSScriptRoot/packaging/new-release-key.ps1" -OutputFolder $Out -PrimaryPassword $p -BackupPassword $b
PS
  cat >"$WORK/ps/sign.ps1" <<'PS'
param([string]$Version, [string]$Role, [string]$Statement)
$ErrorActionPreference = 'Stop'
$p = ConvertTo-SecureString "throwaway-test-$Role" -AsPlainText -Force
$Key = "$PSScriptRoot/keys/koncreet-release-key-$Role.pfx"
& "$PSScriptRoot/packaging/sign-release.ps1" -Version $Version -KeyPath $Key -StatementPath $Statement -Password $p
PS
  ps_sign() { pwsh -NoProfile -File "$WORK/ps/sign.ps1" "$1" "$2" "$(rel "$3")/koncreet-release.txt"; }
  OUT="$(pwsh -NoProfile -File "$WORK/ps/make.ps1" "$WORK/ps/samepw" primary 2>&1)"; RC=$?
  check "new-release-key.ps1 refuses one password for both keys" test "$RC" -ne 0
  check "and writes no keys" test ! -e "$WORK/ps/samepw"
  OUT="$(pwsh -NoProfile -File "$WORK/ps/make.ps1" "$WORK/ps/keys" 2>&1)"; RC=$?
  check "new-release-key.ps1 makes the keys" test "$RC" -eq 0
  OUT="$(pwsh -NoProfile -File "$WORK/ps/make.ps1" "$WORK/ps/keys" 2>&1)"; RC=$?
  check "new-release-key.ps1 never overwrites a key" test "$RC" -ne 0
  check "openssl reads the public key as P-256" bash -c "openssl pkey -pubin -in '$WORK/ps/keys/primary.pem' -noout -text | grep -q prime256v1"

  publish_latest 9.1.0; statement 9.1.0
  OUT="$(ps_sign 9.1.0 primary 9.1.0 2>&1)"; RC=$?
  check "sign-release.ps1 refuses a key that is not pinned" test "$RC" -ne 0
  check "and writes no signature" test ! -e "$(rel 9.1.0)/koncreet-release.txt.sig"
  cp "$WORK/ps/keys"/*.pem "$WORK/ps/lib/release-keys/"
  OUT="$(ps_sign 9.2.0 primary 9.1.0 2>&1)"; RC=$?
  check "sign-release.ps1 refuses a statement for another version" test "$RC" -ne 0
  echo "extra=line" >>"$(rel 9.1.0)/koncreet-release.txt"
  OUT="$(ps_sign 9.1.0 primary 9.1.0 2>&1)"; RC=$?
  check "sign-release.ps1 refuses extra lines after the statement" grep -q "expected layout" <<<"$OUT"
  check "and signs nothing" test ! -e "$(rel 9.1.0)/koncreet-release.txt.sig"

  cp "$WORK/ps/keys"/*.pem "$FAKE_TREE/lib/release-keys/"
  start_at 9.0.0
  publish_latest 9.1.0; statement 9.1.0
  for role in primary backup; do
    OUT="$(ps_sign 9.1.0 "$role" 9.1.0 2>&1)"; RC=$?
    check "sign-release.ps1 signs with the $role key" test "$RC" -eq 0
    OUT="$(kc upgrade --check 2>&1)"; RC=$?
    check "upgrade accepts the $role signature" test "$RC" -eq 10
  done
  OUT="$(kc --yes upgrade 2>&1)"; RC=$?
  check "upgrade installs the release signed by the script" test "$(installed_version)" = "9.1.0"
else
  echo "  SKIP: pwsh not installed"
fi

echo
echo "upgrade tests: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
