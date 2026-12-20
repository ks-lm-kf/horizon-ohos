# horizon-ohos

Minecraft: Java Edition 26.3 开源 Rust 重写项目 [Horizon](https://github.com/horizon-rust/horizon) 的 HarmonyOS NEXT 移植仓库。

## 目录结构

- `app/`：HarmonyOS ArkTS 启动器与 C++ XComponent 桥接工程（不包含签名证书、密码、构建产物和 `.so`）。
- `port/UPSTREAM_COMMIT`：当前对齐的上游 `horizon-rust/horizon` 提交号。
- `port/patches/upstream-horizon.patch`：对上游仓库的增量补丁。
- `port/crates/horizon-ohos/`：OHOS 平台入口、OHAudio、登录态桥接、Ed25519 仓库验证与 `horizon-port-pack` 封装。
- `port/third_party/winit/`：HarmonyOS 窗口与输入适配实现。
- `scripts/cargo-ohos.ps1`：交叉编译辅助脚本。
- `tools/build-wasm-hmod.py`：把纯 `mod_api` 的 `.hmod` 源码包重编为当前版本 ABI 的 `mod.wasm`。
- `tools/build_ohos_wasm_registry.py`：批量扫描官方商店索引并产出 `ohos-wasm-index.json` 与预编译 `.hmod`。
- `tools/wasm-build-server.py`：可选的本地/局域网转码编译 HTTP 服务。
- `.github/workflows/build-wasm-mods.yml`：GitHub Actions 托管编译工作流，自动把可编译的纯 `mod_api` 模组发布至 Release `wasm-mods-v1`。

## 当前功能

- Vulkan 渲染、OHAudio 音频、原生系统输入法（支持中文拼音与聊天栏键盘避让）。
- 手机 / 平板 / 2in1 响应式布局，默认简体中文。
- 微软正版 OAuth 设备码登录、Xbox Live / XSTS 校验与 `AssetStoreKit` 多账号保存切换。
- 多实例隔离、实例导出（`.zip`）、`servers.dat` 无压缩大端 NBT 读写、世界备份/复制/删除与数据包管理。
- `horizon-friends` 邀请码联机（STUN / IPv6 / 可选 `horizon-relay`，免系统 VPN）。
- Horizon 官方仓库 Ed25519 签名链校验、Modrinth 搜索（SHA-512 校验）、GitHub Release 直连安装（域名白名单 + SHA-256 输出）与可选 CurseForge 源（自备 API Key，支持资源包/光影/数据包）。
- 内置 4 套启动器外观主题（Horizon 暗紫 / OLED 纯黑 / Nord 冰蓝 / Forest 苔绿）。
- 内置 Wasmtime `Pulley64` 零 JIT 解释器加载 `mod.wasm` `.hmod`；内置纯 Rust `horizon-port-pack` 提取 Java `.jar` 资源、配方与语言文件。

## 模组兼容说明

启动器官方仓库默认读取本项目 Release 托管的 `ohos-wasm-index.json`（可在设置中修改为自定义地址），并按颜色标注状态：

- 绿色（可用）：内容模组、资源包、光影、数据包，以及已完成预编译且 ABI 匹配的 Wasm `.hmod`，下载校验后直接运行。
- 黄色（待编译）：仅包含 Rust 源码且尚未进入本轮预编译产物的纯 `mod_api` 模组，可等待 GitHub Actions 下一批次构建或使用 `wasm-build-server.py` 按需编译。
- 红色（暂不支持）：包含 `[[native.mixin]]` 源码注入、请求 `http`/`websocket` 原生权限或依赖引擎内部接口的模组（桌面端 Horizon 对 `[[native.mixin]]` 同样需要重编游戏可执行文件）。

Java `.jar` 中的 `.class` 字节码与 Mixin 逻辑需要 JVM 运行时，本移植版只提取资源与数据，不执行 Java 字节码。

## 本地构建

1. 克隆上游 `horizon-rust/horizon` 到 `upstream/horizon`，检出 `port/UPSTREAM_COMMIT` 指定的提交。
2. 应用补丁并拷入 OHOS 文件：
   ```sh
   git -C upstream/horizon apply ../../port/patches/upstream-horizon.patch
   cp -r port/crates/horizon-ohos upstream/horizon/crates/
   cp -r port/third_party/winit upstream/horizon/third_party/
   ```
3. 使用 HarmonyOS NDK 配合 `scripts/cargo-ohos.ps1` 编译 `aarch64-unknown-linux-ohos`，产物放入 `app/entry/libs/arm64-v8a/libhorizon_ohos.so`。
4. 使用 Rust `1.99.1` 构建 `horizon-wasm-std.wasm`：
   ```sh
   cargo run --release -p cargo-horizon-mod -- wasm-std app/entry/src/main/resources/rawfile/horizon-wasm-std.wasm
   ```
5. 复制 `app/build-profile.example.json5` 为 `app/build-profile.json5`，填入自己的签名配置（该文件已被 `.gitignore` 排除，不要提交）。
6. 如需启用微软正版登录，将 `app/entry/src/main/resources/rawfile/msa_client_id.local.txt.example` 复制为 `msa_client_id.local.txt`（已被 `.gitignore` 排除），填入你自己且通过 Mojang 审核的 Azure Application (Client) ID。该 ID 在构建时打入应用且在界面中不可修改。
7. 使用 DevEco Studio 或 `hvigorw` 打包签名 HAP。

## 资源与版权说明

本仓库不包含任何 Mojang / Minecraft 受版权保护的游戏资源、个人签名证书或 Azure Client ID。游玩前需自行准备 26.3 资源包或通过正版账号从官方下载。

## 开源协议

本项目与上游 Horizon 保持一致，采用 `LGPL-3.0-or-later` 协议，全文见 [LICENSE](LICENSE)。
