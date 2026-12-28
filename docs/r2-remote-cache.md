# Cloudflare R2 远程 Bazel 缓存使用指南（CircleCI + 本地 Mac）

本仓库通过轻量级 `bazel-remote` 代理将 **Cloudflare R2** 作为 Bazel 共享二进制缓存后端，实现：
- **CircleCI（M4 Pro + Xcode 27.0）与本地 Mac 共享编译产物二进制**（WebRTC、FFmpeg、OpenSSL、TDLib、Rust、Lean、Swift 模块等）。
- **零常驻服务器运维、零 R2 流出流量费**，突破 CI 单次缓存体积限制。

---

## 1. Cloudflare R2 准备

1. 创建 R2 Bucket（例如 `reza-bazel-cache`）。
2. 在 Bucket 的 **Settings → Object lifecycle rules** 中添加一条自动过期规则（例如 **30 天后过期删除对象**），将长期存储稳定控制在 30–50 GB 内。
3. 创建 R2 API Token（Object Read & Write），准备 4 个环境变量：
   - `R2_ENDPOINT`（如 `https://<ACCOUNT_ID>.r2.cloudflarestorage.com`）
   - `R2_BUCKET`
   - `R2_ACCESS_KEY_ID`
   - `R2_SECRET_ACCESS_KEY`

---

## 2. 分支规范与 CircleCI 配置（默认主力 CI）

### 分支约定
- `master`：保持与上游 `RegramDev/Regram-ios` 同步（纯净上游基线，不承载定制提交）。
- `mixlink-iOS/master`：MixLink 定制主干分支。
- `mixlink-iOS/develop`（及 `mixlink-iOS/*`）：MixLink 日常开发与特性分支。

### CircleCI 工作流
配置文件位于 [.circleci/config.yml](../.circleci/config.yml)，仅对 `mixlink-iOS/*` 分支（含 `mixlink-iOS/master`、`mixlink-iOS/develop`）自动触发，不会在同步上游 `master` 时误跑：
- **Xcode**：`27.0.0`（与本地 Xcode 27.0 完全对齐，无需升级即可 100% 命中同一批 R2 缓存；也可在手动触发时改成 `27.1.0`）
- **机器规格**：`m4pro.medium`（6 核 / 28 GB RAM，支持手动切换 `m4pro.large`）
- **默认模式**：`sim_debug`（预热 Apple Silicon 模拟器 Debug 缓存；手动触发可选 `sim_debug` / `release_arm64` / `both`）

接入步骤：
1. 登录 [CircleCI](https://app.circleci.com/)，关联你的 Fork 仓库 `mjiadfwaff-bot/Regram-ios`（选择分支 `mixlink-iOS/master` 或 `mixlink-iOS/develop` 下的 `.circleci/config.yml`）。
2. 在项目的 **Project Settings → Environment Variables** 中添加上述 4 个环境变量：
   - `R2_ENDPOINT`
   - `R2_BUCKET`
   - `R2_ACCESS_KEY_ID`
   - `R2_SECRET_ACCESS_KEY`
3. 推送代码到 `mixlink-iOS/*` 分支，或在 CircleCI 界面点击 **Trigger Pipeline** 即可秒级启动构建并写入 R2 缓存。

*(GitHub Actions 工作流已改为手动 `workflow_dispatch`，避免推送时在无 `xcode-27` 权限的账号下产生空转排队任务。)*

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
