#!/usr/bin/env python3
"""Check upstream versions (from nvchecker.toml) and live AUR RPC status."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tomllib
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGES_DIR = ROOT / "packages"
NVCHECKER_TOML = ROOT / "nvchecker.toml"


def parse_srcinfo(pkg_dir: Path) -> dict[str, str]:
    srcinfo = pkg_dir / ".SRCINFO"
    data: dict[str, str] = {}
    for line in srcinfo.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if " = " in line:
            k, v = line.split(" = ", 1)
            if k not in data:
                data[k] = v
    return data


def query_aur_rpc(pkgs: list[str]) -> dict[str, dict]:
    if not pkgs:
        return {}
    qs = "&".join(f"arg[]={urllib.parse.quote(p)}" for p in pkgs)
    url = f"https://aur.archlinux.org/rpc/v5/info?{qs}"
    req = urllib.request.Request(url, headers={"User-Agent": "aur-packages-ci"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        payload = json.load(resp)
    return {item["Name"]: item for item in payload.get("results", [])}


def fetch_upstream_nvchecker(config_path: Path) -> dict[str, str]:
    """Run nvchecker if installed; otherwise fall back to direct PyPI/GitHub queries."""
    try:
        proc = subprocess.run(
            ["nvchecker", "--logger", "json", "-c", str(config_path)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            versions: dict[str, str] = {}
            for line in proc.stdout.splitlines():
                line = line.strip()
                if not line.startswith("{"):
                    continue
                try:
                    ev = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if "name" in ev and "version" in ev and ev["version"]:
                    versions[ev["name"]] = str(ev["version"])
            if versions:
                return versions
    except FileNotFoundError:
        pass

    return fetch_upstream_direct(config_path)


def fetch_upstream_direct(config_path: Path) -> dict[str, str]:
    cfg = tomllib.loads(config_path.read_text(encoding="utf-8"))
    gh_token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""
    versions: dict[str, str] = {}
    for name, entry in cfg.items():
        if name == "__config__" or not isinstance(entry, dict):
            continue
        source = entry.get("source")
        prefix = entry.get("prefix", "")
        if source == "pypi":
            pypi_name = entry.get("pypi", name)
            url = f"https://pypi.org/pypi/{urllib.parse.quote(pypi_name)}/json"
            req = urllib.request.Request(url, headers={"User-Agent": "aur-packages-ci"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                ver = json.load(resp)["info"]["version"]
        elif source == "github":
            repo = entry["github"]
            endpoint = "releases/latest" if entry.get("use_latest_release") else "tags?per_page=1"
            url = f"https://api.github.com/repos/{repo}/{endpoint}"
            headers = {"User-Agent": "aur-packages-ci", "Accept": "application/vnd.github+json"}
            if gh_token:
                headers["Authorization"] = f"Bearer {gh_token}"
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = json.load(resp)
            if isinstance(data, list):
                ver = data[0]["name"] if data else ""
            else:
                ver = data.get("tag_name", "")
        else:
            raise SystemExit(f"Unsupported nvchecker source '{source}' for {name}")
        if prefix and ver.startswith(prefix):
            ver = ver[len(prefix):]
        versions[name] = ver
    return versions


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--json-out", type=Path, help="Write machine-readable report JSON")
    ap.add_argument("--md-out", type=Path, help="Write Markdown summary table")
    args = ap.parse_args()

    cfg = tomllib.loads(NVCHECKER_TOML.read_text(encoding="utf-8"))
    configured = sorted(k for k in cfg if k != "__config__")
    on_disk = sorted(p.name for p in PACKAGES_DIR.iterdir() if p.is_dir() and (p / "PKGBUILD").is_file())

    missing_nv = sorted(set(on_disk) - set(configured))
    if missing_nv:
        print(f"ERROR: packages missing from nvchecker.toml: {', '.join(missing_nv)}", file=sys.stderr)
        return 1

    upstream = fetch_upstream_nvchecker(NVCHECKER_TOML)
    aur_info = query_aur_rpc(on_disk)

    rows = []
    updates = []
    aur_drifts = []
    flagged = []

    for pkg in on_disk:
        meta = parse_srcinfo(PACKAGES_DIR / pkg)
        local_ver = meta.get("pkgver", "")
        local_rel = meta.get("pkgrel", "")
        local_full = f"{local_ver}-{local_rel}"
        up_ver = upstream.get(pkg, "")
        aur = aur_info.get(pkg)
        aur_full = aur.get("Version", "MISSING") if aur else "MISSING"
        aur_ood = bool(aur and aur.get("OutOfDate"))

        status_parts = []
        if not up_ver:
            status_parts.append("UPSTREAM_ERROR")
        elif up_ver != local_ver:
            status_parts.append("UPDATE_AVAILABLE")
            updates.append({"package": pkg, "current": local_ver, "upstream": up_ver})
        else:
            status_parts.append("UP_TO_DATE")

        if aur_full != local_full:
            status_parts.append("AUR_DRIFT")
            aur_drifts.append({"package": pkg, "local": local_full, "aur": aur_full})
        if aur_ood:
            status_parts.append("AUR_OUT_OF_DATE")
            flagged.append({"package": pkg, "aur": aur_full})

        rows.append(
            {
                "package": pkg,
                "local": local_full,
                "local_pkgver": local_ver,
                "upstream": up_ver,
                "aur": aur_full,
                "aur_out_of_date": aur_ood,
                "status": ", ".join(status_parts),
            }
        )

    report = {
        "packages": rows,
        "updates": updates,
        "aur_drifts": aur_drifts,
        "aur_out_of_date": flagged,
    }

    md_lines = [
        "### Upstream & AUR Version Check",
        "",
        "| Package | Repo Version | Upstream | Live AUR | Status |",
        "| --- | --- | --- | --- | --- |",
    ]
    for r in rows:
        md_lines.append(
            f"| `{r['package']}` | `{r['local']}` | `{r['upstream']}` | `{r['aur']}` | {r['status']} |"
        )
    md_text = "\n".join(md_lines) + "\n"
    print(md_text)

    if args.json_out:
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.md_out:
        args.md_out.write_text(md_text, encoding="utf-8")

    return 0


if __name__ == "__main__":
    sys.exit(main())
