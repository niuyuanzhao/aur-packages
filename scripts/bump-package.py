#!/usr/bin/env python3
"""Bump a package PKGBUILD to a new upstream version and update its source URL & sha256sums."""

from __future__ import annotations

import hashlib
import json
import re
import sys
import tomllib
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGES_DIR = ROOT / "packages"
NVCHECKER_TOML = ROOT / "nvchecker.toml"


def sha256_url(url: str) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "aur-packages-ci"})
    h = hashlib.sha256()
    with urllib.request.urlopen(req, timeout=60) as resp:
        while True:
            chunk = resp.read(1 << 16)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def replace_first_sha256(text: str, new_sha: str) -> str:
    pattern = re.compile(r"(sha256sums=\(\s*['\"])[0-9a-fA-F]{64}(['\"])")
    updated, count = pattern.subn(rf"\g<1>{new_sha}\g<2>", text, count=1)
    if count != 1:
        raise SystemExit("Could not locate first sha256sums entry in PKGBUILD")
    return updated


def main() -> int:
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <package-name> <new-pkgver>", file=sys.stderr)
        return 2

    pkg, new_ver = sys.argv[1], sys.argv[2]
    cfg = tomllib.loads(NVCHECKER_TOML.read_text(encoding="utf-8"))
    if pkg not in cfg:
        print(f"ERROR: {pkg} not found in nvchecker.toml", file=sys.stderr)
        return 1

    entry = cfg[pkg]
    pkgbuild_path = PACKAGES_DIR / pkg / "PKGBUILD"
    text = pkgbuild_path.read_text(encoding="utf-8")

    # Update pkgver and reset pkgrel=1
    text, n_ver = re.subn(r"^pkgver=.*$", f"pkgver={new_ver}", text, count=1, flags=re.M)
    text, n_rel = re.subn(r"^pkgrel=.*$", "pkgrel=1", text, count=1, flags=re.M)
    if n_ver != 1 or n_rel != 1:
        raise SystemExit(f"Failed to update pkgver/pkgrel in {pkgbuild_path}")

    source_kind = entry.get("source")
    if source_kind == "pypi":
        pypi_name = entry.get("pypi", pkg)
        url = f"https://pypi.org/pypi/{urllib.parse.quote(pypi_name)}/{urllib.parse.quote(new_ver)}/json"
        req = urllib.request.Request(url, headers={"User-Agent": "aur-packages-ci"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            meta = json.load(resp)
        sdist = next((u for u in meta.get("urls", []) if u.get("packagetype") == "sdist"), None)
        if not sdist:
            raise SystemExit(f"No PyPI sdist found for {pypi_name}=={new_ver}")
        new_url = sdist["url"]
        new_sha = sdist["digests"]["sha256"]

        # Preserve ${pkgver} variable inside the filename portion of the URL
        templated_url = new_url.replace(f"-{new_ver}.", "-${pkgver}.")
        text, n_src = re.subn(
            r'https://files\.pythonhosted\.org/packages/[^"\')\s]+',
            templated_url,
            text,
            count=1,
        )
        if n_src != 1:
            raise SystemExit(f"Could not update PyPI source URL in {pkgbuild_path}")
        text = replace_first_sha256(text, new_sha)
    elif source_kind == "github":
        repo = entry["github"]
        prefix = entry.get("prefix", "")
        tarball_url = f"https://github.com/{repo}/archive/refs/tags/{prefix}{new_ver}.tar.gz"
        new_sha = sha256_url(tarball_url)
        text = replace_first_sha256(text, new_sha)
    else:
        raise SystemExit(f"Unsupported source kind '{source_kind}' for {pkg}")

    pkgbuild_path.write_text(text, encoding="utf-8")
    print(f"Updated {pkgbuild_path} to {new_ver}-1 (sha256={new_sha})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
