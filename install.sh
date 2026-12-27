#!/usr/bin/env bash
# Install koncreet without git. Safe to re-run (updates in place).
#
#   curl -fsSL https://raw.githubusercontent.com/jimididit/koncreet/main/install.sh | sudo bash
#
# Or pin a release:
#   curl -fsSL https://github.com/jimididit/koncreet/releases/latest/download/install.sh | sudo bash
#   curl -fsSL https://github.com/jimididit/koncreet/releases/download/v0.2.6/install.sh | sudo KONCREET_VERSION=0.2.6 bash
#
# Env:
#   KONCREET_VERSION      semver (e.g. 0.2.6), "latest" (default), or "main" (unreleased, unverified)
#   KONCREET_INSTALL_DIR  install root (default /opt/koncreet)
#   KONCREET_PATH_LINK    PATH symlink (default /usr/local/bin/koncreet)
#   KONCREET_ARCHIVE      local tarball to install instead of downloading; needs KONCREET_VERSION
#                         and KONCREET_ARCHIVE_SHA256 (set by `koncreet upgrade` after it has
#                         verified the release signature)
#
# Releases publish a SHA256SUMS file. The tarball is checked against it before anything
# on disk is replaced. The new tree is staged next to the old one, smoke-tested, then
# swapped in; the previous tree is kept as <install dir>.prev.
set -euo pipefail

REPO="${KONCREET_REPO:-jimididit/koncreet}"
BASE="${KONCREET_DOWNLOAD_BASE:-https://github.com/${REPO}}"
DEST="${KONCREET_INSTALL_DIR:-/opt/koncreet}"
LINK="${KONCREET_PATH_LINK:-/usr/local/bin/koncreet}"
VERSION="${KONCREET_VERSION:-latest}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

die() { echo "koncreet install: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Run as root: curl -fsSL … | sudo bash" >&2
  exit 1
fi

# The install dir is replaced wholesale, so refuse anything that is not clearly ours.
# Resolve it first (".." components and symlinks) so /opt/../etc cannot slip past the list.
[[ "$DEST" == /* ]] || die "KONCREET_INSTALL_DIR must be an absolute path (got '$DEST')"
command -v realpath >/dev/null 2>&1 || die "need realpath (coreutils)"
DEST="$(realpath -m -- "$DEST")" || die "cannot resolve KONCREET_INSTALL_DIR '$DEST'"
DEST="${DEST%/}"
case "$DEST" in
  "" | / | /bin | /boot | /dev | /etc | /home | /lib | /lib64 | /opt | /proc | /root | /run | /sbin | /srv | /sys | /tmp | /usr | /var \
    | /usr/bin | /usr/sbin | /usr/lib | /usr/lib64 | /usr/local | /usr/local/bin | /usr/share | /etc/ssh | /var/lib | /var/log | /var/tmp)
    die "refusing to install into '$DEST' (choose a dedicated directory, e.g. /opt/koncreet)" ;;
esac
STAGE="${DEST}.new"
PREV="${DEST}.prev"

# Two installers sharing .new/.prev would trample each other (the loser can end up
# with the old tree nested inside the winner's). One at a time per install dir.
command -v flock >/dev/null 2>&1 || die "need flock (util-linux) to keep two installs from colliding"
PARENT="$(dirname "$DEST")"
mkdir -p "$PARENT"
# .new, .prev and .lock live next to the install dir with predictable names. In a directory
# other users can write to (like /tmp), one of them could plant a symlink there and point a
# root install at a file of their choosing. Only install under a parent only root can change,
# and under ancestors that cannot be renamed out from under it: group/other-writable ancestors
# are refused unless they have the sticky bit (like /tmp itself).
if [[ -n "$(find "$PARENT" -maxdepth 0 -perm /022 2>/dev/null)" ]]; then
  die "refusing to install under $PARENT: it is writable by group or others (use a directory such as /opt)"
fi
ANCESTOR="$(dirname "$PARENT")"
while :; do
  if [[ -n "$(find "$ANCESTOR" -maxdepth 0 -perm /022 ! -perm -1000 2>/dev/null)" ]]; then
    die "refusing to install: $ANCESTOR is writable by group or others and has no sticky bit, so $PARENT could be swapped out"
  fi
  [[ "$ANCESTOR" == / ]] && break
  ANCESTOR="$(dirname "$ANCESTOR")"
done
[[ ! -L "${DEST}.lock" ]] || die "${DEST}.lock is a symlink; not following it"
exec 9>>"${DEST}.lock"
flock -n 9 || die "another koncreet install is already running for $DEST"

# The first release that publishes SHA256SUMS. From here on a missing checksum file is
# an error, not a warning: older releases simply have none.
SUMS_FROM="0.2.6"

HTTPS_ONLY=0
if [[ "$BASE" == https://* ]]; then
  HTTPS_ONLY=1
else
  [[ "${KONCREET_ALLOW_HTTP:-0}" == "1" ]] \
    || die "KONCREET_DOWNLOAD_BASE must be an https:// URL (KONCREET_ALLOW_HTTP=1 is for local testing only)"
  warn "using a non-HTTPS download base: downloads and checksums are not protected in transit"
fi

download() {
  local url="$1" out="$2"
  if command -v curl >/dev/null 2>&1; then
    if [[ "$HTTPS_ONLY" -eq 1 ]]; then
      curl -fsSL --proto '=https' --proto-redir '=https' "$url" -o "$out"
    else
      curl -fsSL "$url" -o "$out"
    fi
  elif command -v wget >/dev/null 2>&1; then
    if [[ "$HTTPS_ONLY" -eq 1 ]]; then
      wget -qO "$out" --https-only "$url"
    else
      wget -qO "$out" "$url"
    fi
  else
    die "need curl or wget"
  fi
}

url_ok() {
  local url="$1"
  if command -v curl >/dev/null 2>&1; then
    if [[ "$HTTPS_ONLY" -eq 1 ]]; then
      curl -fsSIL --proto '=https' --proto-redir '=https' "$url" >/dev/null 2>&1
    else
      curl -fsSIL "$url" >/dev/null 2>&1
    fi
  elif [[ "$HTTPS_ONLY" -eq 1 ]]; then
    wget --spider -q --https-only "$url" 2>/dev/null
  else
    wget --spider -q "$url" 2>/dev/null
  fi
}

# latest_tag: the tag GitHub currently calls "latest" (e.g. v0.2.6), from the redirect on
# /releases/latest. Resolving it once means the tarball and its SHA256SUMS come from the
# same release even if a new one is published mid-install.
latest_tag() {
  local final="" last
  if command -v curl >/dev/null 2>&1; then
    local args=(-sSIL -o /dev/null -w '%{url_effective}')
    [[ "$HTTPS_ONLY" -eq 1 ]] && args+=(--proto '=https' --proto-redir '=https')
    final="$(curl "${args[@]}" "${BASE}/releases/latest" 2>/dev/null || true)"
  else
    # No -q: wget hides the -S response headers when it is quiet, and the headers are what we read.
    local wargs=(-S --spider --max-redirect=0)
    [[ "$HTTPS_ONLY" -eq 1 ]] && wargs+=(--https-only)
    final="$(wget "${wargs[@]}" "${BASE}/releases/latest" 2>&1 | awk 'tolower($1) == "location:" { print $2; exit }' || true)"
  fi
  final="${final%/}"
  last="${final##*/}"
  [[ "$last" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  echo "${last#v}"
}

# ver_ge A B: true when version A >= version B.
ver_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]; }

# Fetch a file that may legitimately not exist.
# Returns 0 fetched, 1 not published (HTTP 404), 2 any other failure (network, server error).
fetch_optional() {
  local url="$1" out="$2" code
  if command -v curl >/dev/null 2>&1; then
    local args=(-sSL -o "$out" -w '%{http_code}')
    [[ "$HTTPS_ONLY" -eq 1 ]] && args+=(--proto '=https' --proto-redir '=https')
    code="$(curl "${args[@]}" "$url" 2>/dev/null || true)"
    case "$code" in
      200) return 0 ;;
      404) rm -f "$out"; return 1 ;;
      *) rm -f "$out"; return 2 ;;
    esac
  fi
  # No -q here either: the status line we match on is printed by -S, which -q silences.
  local log wargs=(-S -O "$out")
  [[ "$HTTPS_ONLY" -eq 1 ]] && wargs+=(--https-only)
  if log="$(wget "${wargs[@]}" "$url" 2>&1)"; then
    return 0
  fi
  rm -f "$out"
  [[ "$log" == *" 404 "* ]] && return 1
  return 2
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "need sha256sum or shasum to verify the download"
  fi
}

# verify_release VERSION SUMS_URL ARCHIVE: check the tarball against the release's SHA256SUMS.
# Releases before SUMS_FROM publish none, so for those a missing file only warns. From
# SUMS_FROM on, a missing, unreadable or non-matching checksum file stops the install.
verify_release() {
  local ver="$1" sums_url="$2" archive="$3" sums="$TMP/SHA256SUMS" rc=0 want got
  fetch_optional "$sums_url" "$sums" || rc=$?
  case "$rc" in
    0) ;;
    1)
      if ver_ge "$ver" "$SUMS_FROM"; then
        die "release v${ver} should publish SHA256SUMS but none was found at $sums_url. Not installing unverified code."
      fi
      warn "release v${ver} predates SHA256SUMS (added in ${SUMS_FROM})."
      warn "continuing WITHOUT a checksum check."
      return 0 ;;
    *) die "could not download SHA256SUMS from $sums_url (not installing unverified code)" ;;
  esac
  want="$(awk '$2 == "koncreet.tar.gz" || $2 == "*koncreet.tar.gz" { print $1; exit }' "$sums")"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS has no valid entry for koncreet.tar.gz"
  got="$(sha256_of "$archive")"
  if [[ "$got" != "$want" ]]; then
    die "checksum mismatch for koncreet.tar.gz (expected $want, got $got). Nothing was installed."
  fi
  echo "Checksum OK (sha256 ${got:0:16}…)"
}

echo "koncreet installer → $DEST (version=$VERSION)"

ARCHIVE="$TMP/koncreet.tar.gz"
FETCHED=""

LOCAL_ARCHIVE="${KONCREET_ARCHIVE:-}"
if [[ -n "$LOCAL_ARCHIVE" ]]; then
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "KONCREET_ARCHIVE needs KONCREET_VERSION=X.Y.Z"
  [[ "${KONCREET_ARCHIVE_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || die "KONCREET_ARCHIVE needs KONCREET_ARCHIVE_SHA256"
  cp -- "$LOCAL_ARCHIVE" "$ARCHIVE" || die "cannot read $LOCAL_ARCHIVE"
  [[ "$(sha256_of "$ARCHIVE")" == "$KONCREET_ARCHIVE_SHA256" ]] || die "$LOCAL_ARCHIVE does not match KONCREET_ARCHIVE_SHA256. Nothing was installed."
  FETCHED="local archive, v${VERSION}"
elif [[ "$VERSION" == "latest" ]]; then
  VERSION="$(latest_tag)" \
    || die "no release found. To install unreleased code from the main branch, run again with KONCREET_VERSION=main (or pin a release with KONCREET_VERSION=X.Y.Z)"
  echo "Latest release is v${VERSION}"
fi

if [[ -n "$LOCAL_ARCHIVE" ]]; then
  : # already checked above
elif [[ "$VERSION" == "main" ]]; then
  warn "installing the main branch: unreleased and unverified. Use a release for anything that matters."
  download "${BASE}/archive/refs/heads/main.tar.gz" "$ARCHIVE"
  FETCHED="branch:main"
else
  VER="${VERSION#v}"
  [[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "KONCREET_VERSION must look like 0.2.6, latest, or main (got '$VERSION')"
  RELEASE_URL="${BASE}/releases/download/v${VER}/koncreet.tar.gz"
  TAG_URL="${BASE}/archive/refs/tags/v${VER}.tar.gz"
  if url_ok "$RELEASE_URL"; then
    echo "Downloading release v${VER}…"
    download "$RELEASE_URL" "$ARCHIVE"
    verify_release "$VER" "${BASE}/releases/download/v${VER}/SHA256SUMS" "$ARCHIVE"
    FETCHED="release:v${VER}"
  elif url_ok "$TAG_URL"; then
    if ver_ge "$VER" "$SUMS_FROM"; then
      die "v${VER} has no release asset, and releases from ${SUMS_FROM} on are only installed from a checksummed release (not from the tag's source archive)"
    fi
    warn "v${VER} has no release asset; using the tag's source archive (no checksum available)."
    download "$TAG_URL" "$ARCHIVE"
    FETCHED="tag:v${VER}"
  else
    die "could not find version ${VER} (tried release asset and tag archive)"
  fi
fi

mkdir -p "$TMP/extract"
tar -xzf "$ARCHIVE" -C "$TMP/extract"

# Release tarball is rooted at ./koncreet/... ; GitHub source archives use koncreet-<ref>/
SRC="$(find "$TMP/extract" -maxdepth 3 -type f -name koncreet | head -n1)"
[[ -n "$SRC" ]] || die "archive did not contain a koncreet entrypoint"
SRC_ROOT="$(cd "$(dirname "$SRC")" && pwd)"
[[ -f "$SRC_ROOT/VERSION" ]] || die "archive missing VERSION"
[[ -d "$SRC_ROOT/lib" ]] || die "archive missing lib/"

NEW_VER="$(tr -d '[:space:]' <"$SRC_ROOT/VERSION")"
if [[ -n "$LOCAL_ARCHIVE" && "$NEW_VER" != "$VERSION" ]]; then
  die "the archive contains koncreet $NEW_VER, not $VERSION. Nothing was installed."
fi
OLD_VER=""
[[ -f "$DEST/VERSION" ]] && OLD_VER="$(tr -d '[:space:]' <"$DEST/VERSION")"

# Stage beside the live tree and prove it runs before touching the live one.
mkdir -p "$(dirname "$DEST")"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -a "$SRC_ROOT"/. "$STAGE"/
chmod +x "$STAGE/koncreet"
if ! "$STAGE/koncreet" version >/dev/null 2>&1; then
  rm -rf "$STAGE"
  die "the downloaded koncreet did not start; your existing install was not touched"
fi

HAD_INSTALL=0
if [[ -e "$DEST" ]]; then
  HAD_INSTALL=1
  rm -rf "$PREV"
  mv "$DEST" "$PREV"
fi
if ! mv "$STAGE" "$DEST"; then
  if [[ "$HAD_INSTALL" -eq 0 ]]; then
    die "could not move the new tree into place (this was a first install, nothing to restore)"
  fi
  if mv "$PREV" "$DEST"; then
    die "could not move the new tree into place; the previous install was restored"
  fi
  die "could not move the new tree into place and could not restore the previous install; it is at $PREV"
fi

if [[ -n "$OLD_VER" && "$OLD_VER" != "$NEW_VER" ]]; then
  echo "Updated koncreet $OLD_VER → $NEW_VER (previous tree kept at $PREV)"
elif [[ -n "$OLD_VER" ]]; then
  echo "Reinstalled koncreet $NEW_VER (previous tree kept at $PREV)"
fi
echo "Installed from $FETCHED"
"$DEST/koncreet" version

# Always put koncreet on PATH. Do not rely on `koncreet self-install` alone:
# curl|bash has no TTY, and older builds refused self-install on non-Debian/Ubuntu.
mkdir -p "$(dirname "$LINK")"
ln -sfn "$DEST/koncreet" "$LINK"
echo "Linked $LINK -> $DEST/koncreet"

# Best-effort: also go through self-install for consistent messaging / replace logic
KONCREET_PATH_LINK="$LINK" "$DEST/koncreet" --yes self-install >/dev/null 2>&1 || true

if [[ ! -x "$LINK" ]]; then
  echo "PATH link missing. Run: sudo ln -sfn $DEST/koncreet $LINK" >&2
  exit 1
fi

# `koncreet upgrade` prints its own summary.
[[ -z "$LOCAL_ARCHIVE" ]] || exit 0

echo
echo "Ready. Run:  sudo koncreet"
if [[ -f "$DEST/lib/upgrade.sh" ]]; then
  echo "Upgrade later with:  sudo koncreet upgrade"
else
  echo "Upgrade later with the same one-liner (stages, checks and swaps $DEST)."
fi
