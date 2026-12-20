# aur-packages

由 `yznnyz` 维护的 AUR 软件包统一源码仓库与 GitHub Actions 自动化验证/发布流水线。

## 目录结构

- `packages/<pkgname>/`：各包的 `PKGBUILD`、`.SRCINFO` 及随包文件（如 `.desktop`、补丁），与 `ssh://aur@aur.archlinux.org/<pkgname>.git` 一一对应。
- `nvchecker.toml`：每个包的上游版本源声明（PyPI / GitHub Releases）。
- `scripts/verify.sh`：在 Arch Linux 容器内执行完整检查：`bash -n` 语法校验、`.SRCINFO` 一致性核对、`namcap` 静态检查、非 root 洁净 `makepkg` 构建；若运行依赖均在官方仓库中，自动安装构建产物并做 Python `import` 冒烟和 `ldd` 动态库检查；若含 AUR 运行依赖，则对包内所有 `.py` 做 `py_compile`、校验 `.desktop` 与许可证文件。
- `scripts/check-updates.py` 与 `scripts/bump-package.py`：每日核对上游新版本与 AUR 线上状态，自动更新 `PKGBUILD` 的版本号、源码地址和 `sha256sums`。
- `scripts/publish-aur.sh`：保留 AUR 原有提交历史，将 `packages/<pkgname>/` 幂等同步推送到 AUR `master`。

## 工作流

1. **Verify AUR Packages**（`.github/workflows/verify.yml`）：每次 push、PR 以及每周定期在 `quay.io/archlinux/archlinux:latest` 里构建与冒烟测试，提前发现 Arch 滚动升级（如 Python 小版本升级）导致的构建或导入失效；定期任务失败时自动维护一个 `build-failure` Issue，恢复后自动关闭。
2. **Check Upstream Updates**（`.github/workflows/check-updates.yml`）：每日检查上游新版本和 AUR 线上差异（含过时标记）。发现上游发版时自动升级配方、重生成 `.SRCINFO`、在 Arch 容器中验证通过后开 PR；若自动构建失败则开 `upstream-update` Issue 提醒人工处理。
3. **Publish to AUR**（`.github/workflows/publish-aur.yml`）：合入 `main` 且涉及 `packages/**`（或手动触发）时，先复验变更包，再用写死的 AUR 官方 ED25519 主机公钥指纹校验连接并推送至 `aur.archlinux.org`。

## 启用自动推送 AUR

建议为 CI 单独生成一对 SSH 密钥，把公钥添加到 AUR 账号设置里，再把私钥写入本仓库的 Actions Secret `AUR_SSH_PRIVATE_KEY`：

```sh
gh secret set AUR_SSH_PRIVATE_KEY --repo niuyuanzhao/aur-packages < ~/.ssh/aur_ci_ed25519
```

在未配置 `AUR_SSH_PRIVATE_KEY` 之前，发布工作流会自动安全跳过，不会导致红叉。
