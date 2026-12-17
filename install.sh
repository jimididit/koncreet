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
DEST="${DEST%/}"
case "$DEST" in
  "" | / | /bin | /boot | /dev | /etc | /home | /lib | /lib64 | /opt | /proc | /root | /run | /sbin | /srv | /sys | /tmp | /usr | /var)
    die "refusing to install into '$DEST' (choose a dedicated directory, e.g. /opt/koncreet)" ;;
  /*) ;;
  *) die "KONCREET_INSTALL_DIR must be an absolute path (got '$DEST')" ;;
esac
STAGE="${DEST}.new"
PREV="${DEST}.prev"

HTTPS_ONLY=0
[[ "$BASE" == https://* ]] && HTTPS_ONLY=1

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
    curl -fsSIL "$url" >/dev/null 2>&1
  else
    wget --spider -q "$url" 2>/dev/null
  fi
}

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
  local log
  if log="$(wget -S -qO "$out" "$url" 2>&1)"; then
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

# verify_release SUMS_URL ARCHIVE: check the tarball against the release's SHA256SUMS.
# A release published before checksums existed (0.2.5 and older) only warns. A checksum
# file that exists but does not match, or cannot be read, stops the install.
verify_release() {
  local sums_url="$1" archive="$2" sums="$TMP/SHA256SUMS" rc=0 want got
  fetch_optional "$sums_url" "$sums" || rc=$?
  case "$rc" in
    0) ;;
    1)
      warn "this release publishes no SHA256SUMS (releases before 0.2.6 have none)."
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

if [[ "$VERSION" == "latest" ]]; then
  RELEASE_URL="${BASE}/releases/latest/download/koncreet.tar.gz"
  if url_ok "$RELEASE_URL"; then
    echo "Downloading latest release…"
    download "$RELEASE_URL" "$ARCHIVE"
    verify_release "${BASE}/releases/latest/download/SHA256SUMS" "$ARCHIVE"
    FETCHED="release:latest"
  else
    die "no release found at $RELEASE_URL. To install unreleased code from the main branch, run again with KONCREET_VERSION=main"
  fi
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
    verify_release "${BASE}/releases/download/v${VER}/SHA256SUMS" "$ARCHIVE"
    FETCHED="release:v${VER}"
  elif url_ok "$TAG_URL"; then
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

if [[ -e "$DEST" ]]; then
  rm -rf "$PREV"
  mv "$DEST" "$PREV"
fi
if ! mv "$STAGE" "$DEST"; then
  [[ -e "$PREV" ]] && mv "$PREV" "$DEST"
  die "could not move the new tree into place; the previous install was restored"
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

echo
echo "Ready. Run:  sudo koncreet"
echo "Upgrade later with the same one-liner (stages, checks and swaps $DEST)."
