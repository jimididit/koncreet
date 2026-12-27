#!/usr/bin/env bash
# koncreet upgrade: replace this install with a newer signed release, or roll back.
# shellcheck shell=bash
#
# Trust: each release carries koncreet-release.txt (product, version, date, SHA-256 of the
# tarball) and koncreet-release.txt.sig, an ECDSA P-256 signature made offline with a key
# that never touches GitHub. The public halves ship in lib/release-keys/, so the installed
# copy decides what it accepts. The download host is not trusted: nothing in the statement
# is read before its signature verifies, and the tarball only counts if it has the signed hash.
#
# Nothing here runs on its own. The network is only used when someone runs `koncreet upgrade`.

UPG_TMP=""
UPG_VERSION="" UPG_RELEASED="" UPG_SHA256="" UPG_KEY=""

upgrade_cleanup() { [[ -z "$UPG_TMP" ]] || rm -rf "$UPG_TMP"; }

upgrade_base_url() {
  echo "${KONCREET_DOWNLOAD_BASE:-https://github.com/${KONCREET_REPO:-jimididit/koncreet}}"
}

upgrade_is_semver() { [[ "$1" =~ ^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$ ]]; }

# upgrade_newer A B: true when version A is strictly newer than B.
upgrade_newer() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# upgrade_fetch URL OUT: 0 fetched, 1 not published (HTTP 404), 2 any other failure.
# The size cap (20 MiB) keeps an untrusted host from filling the disk. The release workflow
# refuses to publish a tarball over it, since installs in the field could not fetch that.
upgrade_fetch() {
  local url="$1" out="$2" rc=0
  if command -v curl >/dev/null 2>&1; then
    local code args=(-sSL --connect-timeout 15 --max-time 300 --max-filesize 20971520 -o "$out" -w '%{http_code}')
    [[ "$url" == https://* ]] && args+=(--proto '=https' --proto-redir '=https')
    code="$(curl "${args[@]}" "$url" 2>/dev/null)" || rc=$?
    [[ "$rc" -eq 0 && "$code" == 200 ]] && return 0
    rm -f "$out"
    [[ "$code" == 404 ]] && return 1
    return 2
  fi
  # No -q: it hides the -S status line that tells a 404 from a network problem.
  local log wargs=(-S --timeout=30 --tries=2 -O "$out")
  [[ "$url" == https://* ]] && wargs+=(--https-only)
  log="$(LC_ALL=C wget "${wargs[@]}" "$url" 2>&1)" && return 0
  rm -f "$out"
  [[ "$log" == *" 404 "* ]] && return 1
  return 2
}

# The version GitHub calls "latest", from the redirect on /releases/latest. Only a hint for
# which release to look at: the signed statement has to name the same version.
upgrade_latest_version() {
  local url final="" last
  url="$(upgrade_base_url)/releases/latest"
  if command -v curl >/dev/null 2>&1; then
    local args=(-sSIL --connect-timeout 15 --max-time 60 -o /dev/null -w '%{url_effective}')
    [[ "$url" == https://* ]] && args+=(--proto '=https' --proto-redir '=https')
    final="$(curl "${args[@]}" "$url" 2>/dev/null || true)"
  else
    local wargs=(-S --spider --timeout=30 --tries=2 --max-redirect=0)
    [[ "$url" == https://* ]] && wargs+=(--https-only)
    final="$(LC_ALL=C wget "${wargs[@]}" "$url" 2>&1 | awk 'tolower($1) == "location:" { print $2; exit }' || true)"
  fi
  final="${final%/}"
  last="${final##*/}"
  [[ "$last" == v* ]] && upgrade_is_semver "${last#v}" || return 1
  echo "${last#v}"
}

# upgrade_verify_signature FILE SIG: true (and UPG_KEY set) when a pinned key signed FILE.
upgrade_verify_signature() {
  local file="$1" sig="$2" key
  UPG_KEY=""
  for key in "$KONCREET_ROOT"/lib/release-keys/*.pem; do
    [[ -f "$key" ]] || continue
    if openssl dgst -sha256 -verify "$key" -signature "$sig" "$file" >/dev/null 2>&1; then
      UPG_KEY="$(basename "$key" .pem)"
      return 0
    fi
  done
  return 1
}

# upgrade_parse_statement FILE: fill UPG_VERSION, UPG_RELEASED and UPG_SHA256. Call this only
# after the signature verified. The first four lines are fixed; later ones are ignored, so a
# future release can add fields without locking out installs of this version.
upgrade_parse_statement() {
  local -a l=()
  mapfile -t l <"$1"
  [[ "${#l[@]}" -ge 4 ]] || return 1
  [[ "${l[0]}" == "product=koncreet" ]] || return 1
  [[ "${l[1]}" == version=* ]] && upgrade_is_semver "${l[1]#version=}" || return 1
  [[ "${l[2]}" =~ ^released=[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  [[ "${l[3]}" =~ ^sha256=[0-9a-f]{64}$ ]] || return 1
  UPG_VERSION="${l[1]#version=}"
  UPG_RELEASED="${l[2]#released=}"
  UPG_SHA256="${l[3]#sha256=}"
}

# upgrade_load_statement VERSION: download, verify and parse the statement of that release.
upgrade_load_statement() {
  local ver="$1" url rc=0
  local st="$UPG_TMP/koncreet-release.txt"
  url="$(upgrade_base_url)/releases/download/v${ver}/koncreet-release.txt"
  upgrade_fetch "$url" "$st" || rc=$?
  case "$rc" in
    0) ;;
    1) die "v${ver} does not exist or is not a signed release. Nothing was changed." ;;
    *) die "could not download $url. Nothing was changed." ;;
  esac
  rc=0
  upgrade_fetch "${url}.sig" "${st}.sig" || rc=$?
  case "$rc" in
    0) ;;
    1) die "v${ver} is published but not signed yet (releases are signed by hand). Try again later. Nothing was changed." ;;
    *) die "could not download ${url}.sig. Nothing was changed." ;;
  esac
  upgrade_verify_signature "$st" "${st}.sig" \
    || die "the signature on v${ver} is NOT from a koncreet release key. Do not install it. Nothing was changed."
  upgrade_parse_statement "$st" || die "the signed statement of v${ver} is not one this version understands. Nothing was changed."
  # An old, correctly signed release served under a newer name must not pass.
  [[ "$UPG_VERSION" == "$ver" ]] \
    || die "asked for v${ver} but the signed statement is for v${UPG_VERSION}. Nothing was changed."
}

# Print the CHANGELOG sections of FILE newer than version FROM.
upgrade_print_changes() {
  local file="$1" from="$2"
  [[ -f "$file" ]] || return 0
  awk -v from="$from" '
    $1 == "##" && $2 == from { exit }
    /^## [0-9]/ { on = 1 }
    on { print }
  ' "$file"
}

# Only the installed copy can be replaced or rolled back, not a git clone or a loose tree.
upgrade_require_installed() {
  local install_dir
  install_dir="$(readlink -m "${KONCREET_INSTALL_DIR:-/opt/koncreet}")"
  [[ "$(readlink -f "$KONCREET_ROOT")" == "$install_dir" ]] \
    || die "this koncreet runs from $KONCREET_ROOT, not $install_dir. For a git clone use: git pull"
}

upgrade_rollback() {
  upgrade_require_installed
  local dest prev tmp now old
  dest="$(readlink -f "$KONCREET_ROOT")"
  prev="${dest}.prev"
  tmp="${dest}.rollback"
  [[ -d "$prev" && ! -L "$prev" ]] || die "no previous version to go back to ($prev does not exist)"
  "$prev/koncreet" version >/dev/null 2>&1 || die "the previous version in $prev does not start. Nothing was changed."
  now="$(koncreet_version)"
  old="$(tr -d '[:space:]' <"$prev/VERSION")"

  if [[ "$KONCREET_DRY_RUN" -eq 1 ]]; then
    plan "swap $dest ($now) with $prev ($old)"
    return 0
  fi
  if ! confirm "Go back from koncreet $now to $old?"; then
    [[ -t 0 ]] || die "not a terminal: pass --yes to roll back without asking"
    ui_muted "Aborted. Nothing was changed."
    return 0
  fi

  # Same lock as install.sh, so a rollback and an install cannot run together.
  command -v flock >/dev/null 2>&1 || die "need flock (util-linux)"
  [[ ! -L "${dest}.lock" ]] || die "${dest}.lock is a symlink; not following it"
  exec 9>>"${dest}.lock"
  flock -n 9 || die "a koncreet install is already running for $dest"
  [[ ! -e "$tmp" && ! -L "$tmp" ]] || die "$tmp is left over from an interrupted rollback; check it and remove it first"

  mv "$dest" "$tmp" || die "could not move $dest. Nothing was changed."
  if ! mv "$prev" "$dest"; then
    mv "$tmp" "$dest" || die "rollback failed half way: your koncreet $now is at $tmp"
    die "could not move $prev into place; koncreet $now was put back"
  fi
  mv "$tmp" "$prev" || log_warn "koncreet $now was left at $tmp"
  log_ok "koncreet $now -> $old (rolled back; $now is kept at $prev)"
  ui_muted "Server settings were not touched."
}

cmd_upgrade() {
  local check=0 rollback=0 want="" current
  local usage_line="Usage: koncreet upgrade [--check] [--to X.Y.Z] | --rollback"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check) check=1; shift ;;
      --rollback) rollback=1; shift ;;
      --to)
        [[ $# -ge 2 ]] || die "$usage_line"
        want="${2#v}"
        upgrade_is_semver "$want" || die "--to needs a version like 0.3.0 (got '$2')"
        shift 2
        ;;
      *) die "$usage_line" ;;
    esac
  done

  if [[ "$rollback" -eq 1 ]]; then
    [[ "$check" -eq 0 && -z "$want" ]] || die "$usage_line"
    require_root upgrade --rollback
    upgrade_rollback
    return 0
  fi

  # --check only reads, so it needs neither root nor an installed copy.
  if [[ "$check" -eq 0 ]]; then
    require_root upgrade
    upgrade_require_installed
    [[ -f "$KONCREET_ROOT/install.sh" ]] || die "$KONCREET_ROOT/install.sh is missing; use the install one-liner from the README"
  fi

  current="$(koncreet_version)"
  upgrade_is_semver "$current" || die "cannot tell which version this is (VERSION says '$current')"
  command -v openssl >/dev/null 2>&1 || die "need openssl to verify the release signature: apt-get install openssl"
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || die "need curl or wget"
  compgen -G "$KONCREET_ROOT/lib/release-keys/*.pem" >/dev/null \
    || die "this build has no release keys, so it cannot verify an upgrade. Use the install one-liner from the README"
  if [[ "$(upgrade_base_url)" != https://* && "${KONCREET_ALLOW_HTTP:-0}" != 1 ]]; then
    die "KONCREET_DOWNLOAD_BASE must be an https:// URL (KONCREET_ALLOW_HTTP=1 is for local testing only)"
  fi

  UPG_TMP="$(mktemp -d)"
  trap upgrade_cleanup EXIT

  if [[ -z "$want" ]]; then
    want="$(upgrade_latest_version)" || die "could not find the latest release (network problem?). Nothing was changed."
  fi
  if [[ "$want" == "$current" ]]; then
    log_ok "koncreet $current is up to date"
    return 0
  fi
  if ! upgrade_newer "$want" "$current"; then
    die "v${want} is older than the installed ${current}. To go back one version: sudo koncreet upgrade --rollback"
  fi

  upgrade_load_statement "$want"
  log_ok "v${want} (${UPG_RELEASED}) is signed with the koncreet ${UPG_KEY} release key"

  if [[ "$check" -eq 1 ]]; then
    log_info "Update available: $current -> $want. Install it with: sudo koncreet upgrade"
    # Distinct status for scripts: 0 up to date, 10 update available, 1 error.
    exit 10
  fi
  if [[ "$KONCREET_DRY_RUN" -eq 1 ]]; then
    plan "download v${want}, check it against the signed SHA-256, and swap it into $KONCREET_ROOT"
    return 0
  fi
  if ! confirm "Upgrade koncreet $current to $want?"; then
    [[ -t 0 ]] || die "not a terminal: pass --yes to upgrade without asking"
    ui_muted "Aborted. Nothing was changed."
    return 0
  fi

  local archive="$UPG_TMP/koncreet.tar.gz" got
  upgrade_fetch "$(upgrade_base_url)/releases/download/v${want}/koncreet.tar.gz" "$archive" \
    || die "could not download the v${want} tarball. Nothing was changed."
  got="$(sha256sum "$archive" | awk '{ print $1 }')"
  [[ "$got" == "$UPG_SHA256" ]] \
    || die "the v${want} tarball does not match its signed SHA-256. Do not install it. Nothing was changed."

  # The installed (already trusted) installer does the locking, staging, smoke test and swap.
  local dest
  dest="$(readlink -f "$KONCREET_ROOT")"
  KONCREET_ARCHIVE="$archive" KONCREET_ARCHIVE_SHA256="$UPG_SHA256" KONCREET_VERSION="$want" \
    KONCREET_INSTALL_DIR="$dest" KONCREET_PATH_LINK="$KONCREET_PATH_LINK" \
    bash "$dest/install.sh" || die "the upgrade did not complete (see above)"

  _log_file INFO "upgraded koncreet $current -> $want (signed with the ${UPG_KEY} key)"
  ui_header "what changed since $current"
  upgrade_print_changes "$dest/CHANGELOG.md" "$current"
  echo
  log_ok "koncreet $current -> $want"
  ui_muted "Server settings were not touched. Next: sudo koncreet doctor"
  ui_muted "To go back: sudo koncreet upgrade --rollback"
}
