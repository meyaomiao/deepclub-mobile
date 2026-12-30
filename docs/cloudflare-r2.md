# Cloudflare R2 高速下载同步

DeepClub Android 正式签名 APK 发布到 GitHub Release 后，可通过工作流 `.github/workflows/publish-r2.yml`（调用 `scripts/publish-r2.mjs`）同步至 Cloudflare R2（与桌面端共用 `https://download.deepclub.net` 域名与 `deepclub-desktop-downloads` 存储桶），路径为：

- `https://download.deepclub.net/mobile/DeepClub-<version>-arm64.apk`
- `https://download.deepclub.net/mobile/DeepClub-<version>-arm64.apk.sha256`

由于对象键包含明确版本号，上传时设置 `Cache-Control: public, max-age=31536000, immutable`，既可享受边缘缓存加速，也避免覆盖同名旧文件产生缓存污染。

## 在仓库 `release` 环境中需要配置的密钥

进入仓库 **Settings → Environments → `release`**，添加与 `deepclub-desktop` 相同的 3 个 Secrets：

| 类型 | 名称 | 说明 |
|---|---|---|
| Secret | `R2_ACCOUNT_ID` | Cloudflare 32 位 Account ID |
| Secret | `R2_ACCESS_KEY_ID` | 具备 `deepclub-desktop-downloads` 读写权限的 R2 Access Key ID |
| Secret | `R2_SECRET_ACCESS_KEY` | 对应的 R2 Secret Access Key |
| Variable（可选） | `R2_BUCKET` | 存储桶名称，未配置时默认 `deepclub-desktop-downloads` |
| Variable（可选） | `AUTO_PUBLISH_R2` | 设为 `true` 时，发布非草稿 GitHub Release 将自动触发同步 |

## 手动一键同步

在 GitHub Actions 中选择 **Publish Android APK to R2 → Run workflow**，填入 Release 标签（如 `v0.2.0`）即可先校验 `SHA256SUMS` 再上传，并在上传后自动执行公网 `HEAD` 长度校验。
