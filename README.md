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

## 安装预编译未签名 HAP（侧载）

HarmonyOS NEXT 要求所有 `.hap` 安装包必须经过签名，且调试 Profile（`.p7b`）必须绑定安装设备自身的 UDID，因此 GitHub Releases 提供的是未签名包（`horizon-ohos-*-unsigned.hap`），请不要直接执行 `hdc install`。

### 方式一：使用社区自签名安装工具（推荐普通用户）

1. 在手机上打开 `设置 -> 关于本机`，连续点击 `版本号` 7 次开启开发者模式。
2. 返回 `设置 -> 系统与更新 -> 开发者选项`，开启 `USB 调试`，用数据线连接电脑并在手机上点击允许。
3. 在电脑上下载开源侧载签名工具之一（需自行核验来源）：
   - [`likuai2010/auto-installer`](https://github.com/likuai2010/auto-installer)（图形界面，支持登录华为账号自动注册当前设备 UDID、生成调试证书/Profile、重签名并推送安装）
   - [`amw1933/hap-installer`](https://github.com/amw1933/hap-installer)（同理，自动申请调试签名并调用 `hdc` 安装）
4. 从本项目 [Releases](https://github.com/ks-lm-kf/horizon-ohos/releases) 下载 `horizon-ohos-*-unsigned.hap` 并拖入工具。
5. 登录自己的华为开发者/消费者账号，点击签名并安装（工具会自动绑定你手机的 UDID 并完成安装）。

### 方式二：使用 DevEco Studio 或 `hap-sign-tool`（开发者）

1. 使用你自己的调试证书（`.p12`/`.cer`）与包含目标设备 UDID 的 Profile（`.p7b`），通过 DevEco Studio 或 `hap-sign-tool` 对未签名 `.hap` 签名。
2. 执行安装：
   ```sh
   hdc install -r <signed-hap-path>
   ```

### 常见注意事项

- 个人账号申请的调试证书有有效期限制（到期后重新连接电脑覆盖签名安装即可）。
- 若手机已存在不同签名的同包名应用（`com.horizon.ohos`），需先卸载旧包再安装。
- 首次进入游戏前，需自行准备 `26.3` 资源包并在启动器内导入（或使用已登录正版账号从官方下载）。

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

本仓库按代码来源分区适用不同许可协议：

| 路径 / 模块 | 适用协议 | 说明 |
| :--- | :--- | :--- |
| 根目录 [LICENSE](LICENSE)、`port/patches/`、`port/crates/horizon-ohos/`、源自上游 `horizon.svg` 的应用图标与 `horizon_logo` | `LGPL-3.0-or-later` | 与上游 `horizon-rust/horizon` 保持一致；附原版 [LICENSES/GPL-3.0.txt](LICENSES/GPL-3.0.txt)。 |
| 上游转协议前合并的历史代码 | `MIT` | 保留原版 [LICENSES/MIT.txt](LICENSES/MIT.txt)。 |
| `port/third_party/winit/` | `Apache-2.0` | 保持上游 `winit` 原许可协议（见目录内 `LICENSE`）。 |
| `app/`（不含源自上游 `horizon.svg` 的图标/标志与外部二进制）、`tools/`、`scripts/` | `LicenseRef-MITNC-1.0` | 原创 HarmonyOS ArkTS 外壳、C++ 桥接与辅助脚本适用 `MIT + NO CLAUDE License (MITNC-1.0)`，详见 [LICENSES/MITNC-1.0.txt](LICENSES/MITNC-1.0.txt)、[app/LICENSE](app/LICENSE)、[tools/LICENSE](tools/LICENSE)、[scripts/LICENSE](scripts/LICENSE)。 |

说明：`MITNC-1.0` 属于自定义 source-available 协议（非 OSI 认证的开源协议），仅适用于本项目完全独立原创的上述目录，不影响也不限制 `LGPL-3.0-or-later` 或 `Apache-2.0` 部分的权利；依据 LGPL-3.0 第 4 条，使用者仍可自由修改并重编 `libhorizon_ohos.so` 后替换进 HAP 并重新签名。
