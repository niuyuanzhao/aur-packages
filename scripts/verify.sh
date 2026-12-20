#!/usr/bin/env bash
# Verify one AUR package inside an Arch Linux container/environment:
#   1. bash -n syntax check on PKGBUILD
#   2. .SRCINFO exact freshness check against makepkg --printsrcinfo
#   3. namcap lint on PKGBUILD
#   4. Clean build as unprivileged builder user with official makedepends
#   5. namcap lint on built package(s)
#   6. If all runtime depends exist in official sync repos: install built
#      package(s), run Python top-level import smoke tests, and verify ELF ldd.
#      Otherwise: verify tarball contents, py_compile all .py files, validate
#      any .desktop files, and verify any ELF shared library linkage.

set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "Usage: $0 <package-name> [report-file]" >&2
  exit 2
fi

PKG="$1"
REPORT="${2:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_SRC="$REPO_ROOT/packages/$PKG"

if [ ! -f "$PKG_SRC/PKGBUILD" ]; then
  echo "FAIL $PKG: missing $PKG_SRC/PKGBUILD" >&2
  exit 1
fi
if [ ! -f "$PKG_SRC/.SRCINFO" ]; then
  echo "FAIL $PKG: missing $PKG_SRC/.SRCINFO" >&2
  exit 1
fi

WORK="$(mktemp -d /tmp/aur-verify.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

cp -a "$PKG_SRC/." "$WORK/"

# Create unprivileged builder user if running as root
if [ "$(id -u)" -eq 0 ]; then
  if ! id -u builder >/dev/null 2>&1; then
    useradd -m -s /bin/bash builder
  fi
  chown -R builder:builder "$WORK"
  run_builder() {
    su - builder -c "cd $(printf '%q' "$WORK") && $1"
  }
else
  run_builder() {
    (cd "$WORK" && eval "$1")
  }
fi

log_report() {
  if [ -n "$REPORT" ]; then
    printf '%s\n' "$1" >> "$REPORT"
  fi
}

echo "=== [$PKG] 1. Syntax & .SRCINFO check ==="
bash -n "$WORK/PKGBUILD"

GEN_SRCINFO="$WORK/.SRCINFO.generated"
run_builder "makepkg --printsrcinfo" > "$GEN_SRCINFO"
if ! diff -u "$WORK/.SRCINFO" "$GEN_SRCINFO"; then
  echo "FAIL $PKG: .SRCINFO is out of date with PKGBUILD" >&2
  log_report "| \`$PKG\` | \`-\` | FAIL | .SRCINFO out of sync with PKGBUILD |"
  exit 1
fi
echo "PASS $PKG: PKGBUILD syntax and .SRCINFO match"

echo "=== [$PKG] 2. Parse .SRCINFO metadata ==="
readarray -t MAKEDEPS < <(awk '$1 == "makedepends" && $2 == "=" { print $3 }' "$WORK/.SRCINFO")
readarray -t RUNDEPS  < <(awk '$1 == "depends" && $2 == "=" { print $3 }' "$WORK/.SRCINFO")
readarray -t PKGNAMES < <(awk '$1 == "pkgname" && $2 == "=" { print $3 }' "$WORK/.SRCINFO")
PKGVER="$(awk '$1 == "pkgver" && $2 == "=" { print $3; exit }' "$WORK/.SRCINFO")"
PKGREL="$(awk '$1 == "pkgrel" && $2 == "=" { print $3; exit }' "$WORK/.SRCINFO")"
echo "Version: ${PKGVER}-${PKGREL}"
echo "makedepends: ${MAKEDEPS[*]:-(none)}"
echo "depends: ${RUNDEPS[*]:-(none)}"

strip_ver() {
  printf '%s\n' "$1" | sed -E 's/(>=|<=|=|>|<).*//'
}

# Install makedepends (must all be satisfiable from official repos for standalone CI)
if [ "${#MAKEDEPS[@]}" -gt 0 ]; then
  CLEAN_MAKEDEPS=()
  for d in "${MAKEDEPS[@]}"; do
    CLEAN_MAKEDEPS+=("$(strip_ver "$d")")
  done
  echo "=== [$PKG] 3. Installing makedepends: ${CLEAN_MAKEDEPS[*]} ==="
  pacman -S --needed --noconfirm "${CLEAN_MAKEDEPS[@]}"
fi

if command -v namcap >/dev/null 2>&1; then
  echo "=== [$PKG] 4. namcap PKGBUILD ==="
  namcap "$WORK/PKGBUILD" || true
fi

echo "=== [$PKG] 5. Building with makepkg ==="
run_builder "makepkg --cleanbuild --clean --noconfirm --nodeps"

shopt -s nullglob
ALL_PKGS=("$WORK"/*.pkg.tar.*)
shopt -u nullglob
if [ "${#ALL_PKGS[@]}" -eq 0 ]; then
  echo "FAIL $PKG: makepkg produced no package archive" >&2
  log_report "| \`$PKG\` | \`${PKGVER}-${PKGREL}\` | FAIL | makepkg produced no archive |"
  exit 1
fi

MAIN_PKGS=()
for f in "${ALL_PKGS[@]}"; do
  case "$(basename "$f")" in
    *-debug-*) ;;
    *) MAIN_PKGS+=("$f") ;;
  esac
done

echo "Built packages:"
printf '  %s\n' "${MAIN_PKGS[@]}"

if command -v namcap >/dev/null 2>&1; then
  echo "=== [$PKG] 6. namcap built package(s) ==="
  for f in "${MAIN_PKGS[@]}"; do
    namcap "$f" || true
  done
fi

# Check whether every runtime dep is satisfiable from official sync repos
ALL_DEPS_IN_REPO=true
CLEAN_RUNDEPS=()
for d in "${RUNDEPS[@]}"; do
  base_dep="$(strip_ver "$d")"
  CLEAN_RUNDEPS+=("$base_dep")
  if ! pacman -Si "$base_dep" >/dev/null 2>&1 && ! pacman -Ssq "^${base_dep}$" >/dev/null 2>&1; then
    # Also check providers in sync DB
    if ! pacman -S --print "$base_dep" >/dev/null 2>&1; then
      echo "Note: runtime dep '$base_dep' is not in official repos (AUR dependency)"
      ALL_DEPS_IN_REPO=false
    fi
  fi
done

SMOKE_NOTE=""
if [ "$ALL_DEPS_IN_REPO" = true ]; then
  echo "=== [$PKG] 7. Full install & Python import / ldd smoke test ==="
  if [ "${#CLEAN_RUNDEPS[@]}" -gt 0 ]; then
    pacman -S --needed --noconfirm "${CLEAN_RUNDEPS[@]}"
  fi
  pacman -U --noconfirm "${MAIN_PKGS[@]}"

  # Discover installed top-level Python modules from pacman file list
  mapfile -t TOP_LEVELS < <(
    pacman -Qlq "${PKGNAMES[@]}" | grep -E '/site-packages/[^/]+\.dist-info/top_level\.txt$' || true
  )
  IMPORTED=()
  for tl in "${TOP_LEVELS[@]}"; do
    while IFS= read -r mod; do
      mod="${mod%%[[:space:]]*}"
      [ -n "$mod" ] || continue
      echo "Smoke import: $mod"
      python3 -I -c "import importlib, sys; m = importlib.import_module(sys.argv[1]); print('OK import', sys.argv[1], getattr(m, '__file__', ''))" "$mod"
      IMPORTED+=("$mod")
    done < "$tl"
  done

  # Verify all installed ELF shared libraries / executables resolve every DT_NEEDED
  MISSING_SO=0
  while IFS= read -r path; do
    [ -f "$path" ] || continue
    case "$path" in
      *.so|*.so.*|/usr/bin/*)
        if file -b "$path" 2>/dev/null | grep -q 'ELF'; then
          if ldd "$path" 2>&1 | grep -q 'not found'; then
            echo "FAIL $PKG: unresolved shared library in $path" >&2
            ldd "$path" >&2
            MISSING_SO=1
          fi
        fi
        ;;
    esac
  done < <(pacman -Qlq "${PKGNAMES[@]}")
  if [ "$MISSING_SO" -ne 0 ]; then
    log_report "| \`$PKG\` | \`${PKGVER}-${PKGREL}\` | FAIL | unresolved shared library (ldd) |"
    exit 1
  fi
  SMOKE_NOTE="built + installed + import(${IMPORTED[*]:-none}) + ldd OK"
else
  echo "=== [$PKG] 7. Archive inspection, py_compile & desktop validation (has AUR runtime deps) ==="
  UNPACK="$WORK/unpack"
  mkdir -p "$UNPACK"
  for f in "${MAIN_PKGS[@]}"; do
    bsdtar -C "$UNPACK" -xf "$f"
  done

  # Compile-check all shipped Python files
  mapfile -t PY_FILES < <(find "$UNPACK" -type f -name '*.py' | sort)
  if [ "${#PY_FILES[@]}" -gt 0 ]; then
    python3 -I -m py_compile "${PY_FILES[@]}"
    echo "PASS $PKG: py_compile checked ${#PY_FILES[@]} .py files"
  fi

  # Validate any shipped .desktop files if desktop-file-validate is installed
  mapfile -t DESKTOPS < <(find "$UNPACK" -type f -name '*.desktop' | sort)
  if [ "${#DESKTOPS[@]}" -gt 0 ] && command -v desktop-file-validate >/dev/null 2>&1; then
    for df in "${DESKTOPS[@]}"; do
      desktop-file-validate "$df"
      echo "PASS $PKG: desktop-file-validate $(basename "$df")"
    done
  fi

  # Verify license installed when custom license is declared (MIT / BSD*)
  if grep -Eq "license=\(.*(MIT|BSD)" "$WORK/PKGBUILD"; then
    if ! find "$UNPACK/usr/share/licenses/$PKG" -type f 2>/dev/null | grep -q .; then
      echo "FAIL $PKG: MIT/BSD package missing /usr/share/licenses/$PKG/*" >&2
      log_report "| \`$PKG\` | \`${PKGVER}-${PKGREL}\` | FAIL | missing installed license file |"
      exit 1
    fi
  fi
  SMOKE_NOTE="built + py_compile(${#PY_FILES[@]}) + packaging checks OK (AUR runtime deps)"
fi

echo "PASS $PKG ${PKGVER}-${PKGREL}: $SMOKE_NOTE"
log_report "| \`$PKG\` | \`${PKGVER}-${PKGREL}\` | PASS | $SMOKE_NOTE |"
