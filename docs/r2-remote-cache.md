# Cloudflare R2 远程 Bazel 缓存使用指南

本仓库支持通过轻量级 `bazel-remote` 代理将 **Cloudflare R2** 作为 Bazel 共享二进制缓存后端，实现：
- **GitHub Actions 与本地 Mac 共享编译产物二进制**（WebRTC、FFmpeg、OpenSSL、TDLib、Rust、Lean、Swift 模块等）。
- **零常驻服务器运维、零 R2 流出流量费**。
- **突破 GitHub Actions Cache 10 GB 上限**，跨分支、跨机器按内容哈希复用。

---

## 1. Cloudflare R2 准备

1. 在 Cloudflare 控制台创建一个 R2 Bucket（例如 `reza-bazel-cache`）。
2. 在 Bucket 的 **Settings → Object lifecycle rules** 中添加一条自动过期规则（例如 **30 天后过期删除对象**），将长期存储稳定控制在 30–50 GB 内。
3. 创建 R2 API Token（Object Read & Write），记下：
   - `R2_ENDPOINT`（如 `https://<ACCOUNT_ID>.r2.cloudflarestorage.com`）
   - `R2_BUCKET`
   - `R2_ACCESS_KEY_ID`
   - `R2_SECRET_ACCESS_KEY`

---

## 2. GitHub Actions 配置与工作流

在仓库 **Settings → Secrets and variables → Actions** 中配置上述 4 个 Secret 后：

- **[Warm Bazel R2 Cache](../.github/workflows/r2-cache-warm.yml)**：
  - 每次 `push` 自动使用 `sim_debug` 模式预热 Apple Silicon 模拟器 Debug 缓存（无需个人证书或 `REZA_BUILD_CONFIGURATION`）。
  - 也可在 Actions 页面手动触发 `workflow_dispatch`，选择 `sim_debug`、`release_arm64` 或 `both`。
- **[Build Reza](../.github/workflows/build.yml)**：
  - 配置了 `REZA_BUILD_CONFIGURATION` 时构建真机 `arm64` 参考 IPA；若同时配置了 `R2_*` Secrets，会自动使用 Cloudflare R2 替代 GitHub Actions Cache。

---

## 3. 本地 Mac 接入 R2 缓存进行调试

1. 复制模板到被 Git 忽略的 `build-input/r2-cache.env` 并填入你的 R2 凭据：
   ```sh
   mkdir -p build-input
   cp build-system/r2-cache.env.example build-input/r2-cache.env
   ```
2. 启动本地 `bazel-remote` 代理（默认监听 `127.0.0.1:9092`，本地 30 GB L1 磁盘缓存 + R2 L2 共享缓存）：
   ```sh
   bash build-system/ci/start-r2-cache.sh
   ```
3. 另开一个终端，使用 `--cacheHost=grpc://127.0.0.1:9092` 生成 Xcode 工程：
   ```sh
   python3 build-system/Make/Make.py --overrideXcodeVersion \
     --cacheHost=grpc://127.0.0.1:9092 \
     generateProject \
     --configurationPath=build-input/reza-development.json \
     --codesigningInformationPath=build-input/local-codesigning \
     --disableExtensions
   ```
4. 在 Xcode 中打开 `Telegram/Reza.xcodeproj`，选择 `Reza` scheme 和任意 iOS 模拟器直接运行调试即可。

> **命中率提示**：要让本地 Mac 直接命中 GitHub Actions 写入 R2 的编译产物，本机 Xcode 版本需要与 `xcode-27` Runner 输出的 Xcode 版本一致（可在 Actions Summary 的 **Runner Toolchain** 区块查看）。
