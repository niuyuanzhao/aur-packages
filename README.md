# aur-packages

Central source repository and GitHub Actions CI for AUR packages maintained by `yznnyz`.

## Layout

- `packages/<pkgname>/` — `PKGBUILD`, `.SRCINFO`, and auxiliary files (`.desktop`, patches) synced 1:1 to `ssh://aur@aur.archlinux.org/<pkgname>.git`.
- `nvchecker.toml` — declarative upstream version sources (PyPI / GitHub Releases) for every package under `packages/`.
- `scripts/verify.sh` — Arch Linux container verification: `bash -n`, `.SRCINFO` sync check, `namcap`, clean unprivileged `makepkg`, and full install + Python import + `ldd` smoke tests (or `py_compile` + `desktop-file-validate` when runtime deps live in AUR).
- `scripts/check-updates.py` & `scripts/bump-package.py` — upstream release detection, live AUR RPC drift check, and automated `PKGBUILD` version/URL/checksum bumping.
- `scripts/publish-aur.sh` — idempotent sync from `packages/<pkgname>/` to AUR `master` preserving AUR git history.

## Workflows

1. **Verify AUR Packages** (`.github/workflows/verify.yml`): runs on every push, PR, and weekly against `quay.io/archlinux/archlinux:latest` to catch Arch rolling rebuild regressions (such as Python minor-version bumps). Opens/updates a `build-failure` issue on scheduled/main failures and closes it automatically once green.
2. **Check Upstream Updates** (`.github/workflows/check-updates.yml`): runs daily to check upstream versions (`nvchecker.toml`) and live AUR RPC status. When an upstream release appears, it bumps `PKGBUILD`, regenerates `.SRCINFO`, runs `scripts/verify.sh` in Arch Linux, and opens a PR (or an `upstream-update` issue if manual intervention is required).
3. **Publish to AUR** (`.github/workflows/publish-aur.yml`): runs on pushes to `main` touching `packages/**` (or manual dispatch), re-verifies changed packages in Arch Linux, and pushes them to `aur.archlinux.org` using a pinned ED25519 host key.

## Enabling Automatic AUR Publishing

Add an AUR SSH private key (ideally a dedicated key whose public key is added to your AUR account profile) as a repository secret named `AUR_SSH_PRIVATE_KEY`:

```sh
gh secret set AUR_SSH_PRIVATE_KEY --repo niuyuanzhao/aur-packages < ~/.ssh/aur_ci_ed25519
```

Until `AUR_SSH_PRIVATE_KEY` is set, the publish workflow skips cleanly without failing.
