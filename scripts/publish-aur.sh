#!/usr/bin/env bash
# Sync one package directory from packages/<pkg> to ssh://aur@aur.archlinux.org/<pkg>.git

set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "Usage: $0 <package-name> [commit-ref]" >&2
  exit 2
fi

PKG="$1"
COMMIT_REF="${2:-local}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_SRC="$REPO_ROOT/packages/$PKG"

if [ ! -f "$PKG_SRC/PKGBUILD" ] || [ ! -f "$PKG_SRC/.SRCINFO" ]; then
  echo "ERROR: $PKG_SRC must contain PKGBUILD and .SRCINFO" >&2
  exit 1
fi

PKGVER="$(awk '$1 == "pkgver" && $2 == "=" { print $3; exit }' "$PKG_SRC/.SRCINFO")"
PKGREL="$(awk '$1 == "pkgrel" && $2 == "=" { print $3; exit }' "$PKG_SRC/.SRCINFO")"

WORK="$(mktemp -d /tmp/aur-publish.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

AUR_URL="ssh://aur@aur.archlinux.org/${PKG}.git"
echo "=== [$PKG] Cloning $AUR_URL ==="
git clone "$AUR_URL" "$WORK/aur"

cd "$WORK/aur"
git config user.name "${AUR_GIT_NAME:-yznnyz}"
git config user.email "${AUR_GIT_EMAIL:-yzniu1@gmail.com}"

# Remove old tracked files (except .git) so deleted patches/scripts are cleaned up
find "$WORK/aur" -mindepth 1 -maxdepth 1 ! -name '.git' -exec rm -rf {} +
cp -a "$PKG_SRC/." "$WORK/aur/"

git add -A
if git diff --cached --quiet; then
  echo "SKIP $PKG (${PKGVER}-${PKGREL}): already in sync with AUR"
  exit 0
fi

echo "=== [$PKG] Diff to push to AUR ==="
git diff --cached --stat

git commit -m "Update ${PKG} to ${PKGVER}-${PKGREL} (sync ${COMMIT_REF})"
git push origin HEAD:master
echo "PUSHED $PKG ${PKGVER}-${PKGREL}"
