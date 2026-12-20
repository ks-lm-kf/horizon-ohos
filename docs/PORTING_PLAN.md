# Horizon for HarmonyOS NEXT (`horizon-ohos`) 评估与移植计划

## 1. 项目概览与基线

- **工作目录**：`D:\horizon-ohos`
- **上游基线**：`horizon-rust/horizon`（`D:\horizon-ohos\upstream\horizon`）
  - Commit：`4c15bb324a980966d734e192a2afa7c8cf5ef11a`（`2026-12-19`）
  - 许可证：`LGPL-3.0-or-later`
  - 规模：约 `222 MB`（浅克隆，15,120 文件），Rust Edition `2024`，要求 `rust-version = "1.95"`
- **参考仓库（仅作设计思路对照）**：`starling-client/starling`（`D:\horizon-ohos\upstream\starling`）
  - Commit：`1541394ca139a7309c1532af067bee869622fb90`（`2026-12-17`）
  - **合规红线**：当前 `starling` HEAD 许可证为 `PolyForm-Shield-1.0.0`，**禁止从该仓库复制代码**。本项目全部代码基于 `horizon-rust/horizon`（`LGPL-3.0-or-later`）与自行编写的 ArkTS/NAPI/OHOS 适配层。
- **版权红线**：安装包内**严禁**内置任何 Mojang/Minecraft 官方资产、贴图、音效或 JAR 文件；所有资源由用户自行导入合法拥有的 26.3 版本文件。

---

## 2. 本地环境与工具链评估

| 项目 | 当前状态 | 评估 / 所需动作 |
| :--- | :--- | :--- |
| 磁盘空间 | `D:\` 可用 `70.7 GB` | 充足（建议预留 15-25 GB 给 Rust `target` 与构建缓存） |
| Git / Node / `devecocli` / `hdc` | 已安装 | 就绪 |
| Rust 工具链 | `rustc 1.94.0`（`stable-x86_64-pc-windows-msvc`） | **需升级**：`horizon` 要求 `>= 1.95`，`rustup check` 显示可用 `1.100.1` |
| OHOS Rust Target | `aarch64-unknown-linux-ohos` 未安装（`rustup` 支持） | **需安装**：`rustup target add aarch64-unknown-linux-ohos` |
| DevEco Native SDK | `C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\native`（**API 24 / 6.1.1.125**） | 就绪：含 `llvm`、`sysroot`、`cmake`、`ninja`，以及 `vulkan`、`native_window`、`ohaudio`、`ohaudiosuite` 头文件 |
| 环境变量 | 未设置 `OHOS_NDK_HOME` 等 | 在构建脚本或 `.cargo/config.toml` 中显式配置 `linker` / `ar` / `sysroot` 指向上述 NDK |
| 测试设备 | 无已连接真机；有 5 台模拟器（含 `Pura 90` API 24、`Pura90_API23`、`MatePad Pro 13`、`Mate X7`、`MateBook Pro`） | 早期启动与 UI 冒烟可在模拟器验证；Vulkan 渲染与真实帧率需后续真机验证 |

---

## 3. 架构与依赖审计结论

### 3.1 关键利好（比预期干净很多）

1. **`wgpu-hal` 已原生支持 HarmonyOS / OpenHarmony**：
   - `third_party/wgpu-hal/src/vulkan/instance.rs` 已内置 `VK_OHOS_surface`（`create_surface_ohos`）并在 `Rwh::OhosNdk(handle)` 分支直接调用。
   - `third_party/wgpu-hal/src/gles/egl.rs` 也已包含 `target_env = "ohos"` 与 `OhosNdk` 分支。
2. **核心客户端依赖非常纯净**：
   - 客户端**不依赖** `tokio`、`openssl`、`rusqlite`。
   - 图片、音频、压缩与字体解码均为纯 Rust：`png`、`image-webp`、`zune-jpeg`、`symphonia`（ogg/vorbis）、`flate2`（`zlib-rs`）、`lz4_flex`、`ab_glyph`。
   - TLS 走 `ureq` + `rustls`（纯 Rust / webpki-roots，无 OpenSSL 交叉编译负担）。
3. **重型/桌面依赖均已 Feature 化**：
   - `audio`（`cpal`）、`controllers`（`gilrs` + `horizon-dualsense`）、`horizon-extras`（`friends` 等）均可通过 `--no-default-features` 裁剪。
   - `system-allocator` feature 可一键跳过 `mimalloc` / `libmimalloc-sys`，优先使用 musl 系统分配器降低交叉编译风险。
4. **`wasmtime` 不在 `horizon-client` 默认依赖链中**：
   - `horizon-mod-wasm`（`wasmtime 50`）仅被 `horizon-mod-host` 及测试代码引用；`horizon-client` 与 `horizon-client-lib` 默认不直接依赖 `wasmtime`。
   - 因此 MVP 完全可以绕开 `wasmtime`（Cranelift JIT + W^X 限制），先跑通纯游戏本体与内容资源包。
5. **已有跨平台手机输入状态机**：
   - `crates/horizon-client-render/src/android_runtime.rs` 为纯状态管理（无 OS 调用），可参考/复用其触控与手柄输入模式设计。

### 3.2 关键风险与必须处理项

| 风险项 | 位置 / 原因 | 严重度 | 应对方案 |
| :--- | :--- | :--- | :--- |
| **`target_os = "linux"` 误命中** | `aarch64-unknown-linux-ohos` 的 `target_os` 为 `"linux"`、`target_env` 为 `"ohos"`，所有 `cfg(target_os = "linux")` 会默认生效 | **高** | 逐项加 `not(target_env = "ohos")` 保护：`horizon-hdr`（排除 `wayland-backend`）、`horizon-client-input`（排除 `arboard`）、`horizon-narrator`（禁用 flite `libloading`）、`horizon-threads`（核查 `framehop`/采样/栈回溯）、`horizon-world`（验证 `nix` `fs` 编译通过） |
| **`winit` 与 `XComponent` 解耦** | 上游 `horizon-client-render/src/gfx/{device,compositor,surface_setup}.rs` 与 `horizon-client` 多处直接使用 `Arc<winit::window::Window>` 和 `WindowEvent` | **高** | 路线：在 `crates/horizon-ohos` 中通过 ArkTS `XComponent` 拿到 `OH_NativeWindow`，封装为满足 `HasWindowHandle` + `HasDisplayHandle`（`OhosNdkWindowHandle` / `OhosDisplayHandle`）的句柄；同时将渲染与主循环抽离对 `EventLoop` / `Arc<Window>` 的强绑定（或提供最小 `ohos` 窗口适配层） |
| **W^X / 代码签名限制** | 鸿蒙禁止运行时动态加载外部未签名 `.so` 和任意 `PROT_EXEC` 内存 | **中** | MVP 阶段不启用 `horizon-mod-host` 的 `wasmtime` JIT 与原生 `.so` 热加载；所有代码静态编入 `libhorizon_ohos.so` 并随 HAP 签名。后续若需 WASM 模组，再评估 `wasmtime` `pulley` 字节码解释器或 `wasmi` |
| **音频后端替换** | 上游使用 `cpal 0.16`（Linux 默认走 ALSA） | **中** | MVP 禁用 `audio` feature 先出画面；Phase 4 通过 NDK `OHAudio`（`OH_AudioStreamBuilder`）实现低延迟音频回调输出 |
| **构建依赖中的 `winresource`** | `horizon-client/Cargo.toml` 与 `horizon-game/Cargo.toml` 的 `[build-dependencies]` 包含 `winresource = "0.1"` | **低** | 运行在 Windows 宿主上，需确认针对 `ohos` 目标时 `build.rs` 不会错误嵌入 Windows 资源 |
| **Vulkan 驱动与模拟器差异** | 模拟器 GPU 特性/扩展、WGSL 编译与真实手机不同 | **中** | Phase 1 立即在 `Pura 90` 模拟器（及后续真机）验证 `wgpu` Vulkan 初始化、Swapchain 格式与清屏；同时保留 `wgpu` `gles` 作为回退排查手段 |
| **手机端 UI / 触控 / 内存与发热** | 桌面 UI 缩放、无键盘鼠标、大视距内存占用 | **中** | 在 ArkTS 层叠放可配置触控按键/摇杆覆盖层并通过 NAPI 投递输入；默认限制移动端视距、mipmap 与后台帧率 |

---

## 4. 建议目录结构

```text
D:\horizon-ohos\
├── docs\
│   └── PORTING_PLAN.md          # 本文档
├── upstream\
│   ├── horizon\                 # horizon-rust/horizon 基线镜像（只读对照）
│   └── starling\                # starling-client/starling 仅设计对照（禁止拷贝代码）
├── app\                         # Phase 1 创建：HarmonyOS ArkTS/Stage 工程（HAP）
│   ├── entry\src\main\ets\      # 启动器、资源导入、XComponent 宿主、触控覆盖层
│   └── entry\libs\arm64-v8a\    # 构建产出的 libhorizon_ohos.so
└── rust\                        # Phase 2 推进：适配工作区（或基于 horizon 的独立 git 分支）
```

> 建议：实际改造源码时，使用 `D:\horizon-ohos\upstream\horizon` 的独立分支（或 `git worktree` / 拷贝到 `D:\horizon-ohos\horizon-src`），保留干净的 `upstream` commit 以便后续跟踪上游 `git diff` 与升级合并。

---

## 5. 分阶段移植路线图

### Phase 0：工具链打通与最小检查（预计最先执行）
- 升级 Rust 至最新 stable（`>= 1.95`，当前 `1.100.1`），安装 `aarch64-unknown-linux-ohos`。
- 编写可复用的 Cargo OHOS 交叉编译配置（指向 DevEco Studio API 24 LLVM `clang` 与 `sysroot`）。
- **验收标准**：能将最小 Rust `cdylib` 编译为合法 `arm64-v8a` ELF `.so`（musl/ohos 链接通过）。

### Phase 1：最小 GPU 验证（`XComponent` + `wgpu` Vulkan 清屏）
- 使用 `devecocli create` 创建 `D:\horizon-ohos\app` 鸿蒙工程。
- 编写最小 Rust NAPI `cdylib`：`XComponent` 获取 `OH_NativeWindow` -> `raw-window-handle` `OhosNdkWindowHandle` -> `wgpu`（使用 `horizon` 的 `third_party/wgpu-hal`）创建 Vulkan Surface 并渲染动态渐变清屏帧 + 回传触控坐标日志。
- **验收标准**：在 `Pura 90` 模拟器（以及后续真机）稳定出画面、无崩溃，旋转/前后台切换不丢 Surface。

### Phase 2：`horizon` 核心 crate 交叉编译通关
- 建立 `ohos` 适配分支，完成 `cfg(target_env = "ohos")` 补丁：
  - `horizon-hdr`（跳过 `wayland-backend`）
  - `horizon-client-input`（跳过 `arboard`）
  - `horizon-narrator`（无操作实现）
  - `horizon-threads`（验证 `system-allocator` 与 `stack_dump`/`sampler`）
  - `horizon-client-render` / `horizon-client`（`--no-default-features`，先关闭 `audio` / `controllers` / `horizon-extras`）
- **验收标准**：`cargo check/build --target aarch64-unknown-linux-ohos` 逐层通过：`horizon-core` -> `horizon-world` -> `horizon-protocol` -> `horizon-assets` -> `horizon-client-render` -> `horizon-client-lib` -> `horizon-client`（不含 `horizon-mod-host`/`wasmtime`）。

### Phase 3：进入主界面与单人世界（MVP）
- 抽象最小 `OhosWindow` / `Surface` 注入接口，替换对 `Arc<winit::window::Window>` 的硬编码创建。
- ArkTS 层实现最小启动器：沙箱目录初始化、文件选择器导入用户本地 26.3 资源目录/ZIP、启动游戏。
- 接通 `XComponent` 触控事件 -> 基础移动摇杆、视角拖拽、跳跃/潜行/破坏/放置/快捷栏切换。
- **验收标准**：真机/模拟器可导入资源进入标题界面并进入单人世界渲染方块与移动。

### Phase 4：移动端体验完善
- 接入 `OHAudio` 音频输出（替换 `cpal`）。
- 接入系统剪贴板、软键盘/IME 聊天与命令输入、蓝牙手柄支持。
- 完善触控布局编辑器（大小/透明度/位置）与移动端默认性能预设（视距、帧率上限、功耗控制）。
- 前后台生命周期暂停/恢复与 Surface 重建加固。

### Phase 5：联机、账号与模组扩展
- 接入微软 OAuth 登录（ArkWeb / 系统浏览器回调）与多人联机/局域网连接。
- 评估 `wasmtime` `pulley` 字节码解释器或 `wasmi` 在不违反 W^X 限制下支持 `.hmod` 模组的可行性。
- 整理 `LGPL-3.0-or-later` 合规声明、构建脚本与开源文档。

---

## 6. 需要你拍板的决策项

1. **工具链升级**：是否现在就执行 `rustup update stable`（升到 `1.100.1`，满足 `horizon` 的 `rust-version = "1.95"`）并安装 `aarch64-unknown-linux-ohos`？
2. **源码管理方式**：是否直接基于 `D:\horizon-ohos\upstream\horizon` 切出 `ohos` 开发分支（还是额外新建独立仓库目录放置补丁/源码）？
3. **验证设备**：前期是否先用 `Pura 90`（API 24）模拟器跑通 Phase 0-2，后面再连真机测 Vulkan 性能？
4. **应用包名 / 显示名**：先暂定 `com.horizon.ohos` / `Horizon OHOS`，还是你有偏好名称？

---

## 7. 实测进度记录（Phase 0 & Phase 1 已完成）

### Phase 0：工具链与核心检查（已完成）
- Rust 已升级至 **`1.100.1`**，已安装 **`aarch64-unknown-linux-ohos`** 与 **`x86_64-unknown-linux-ohos`** 双目标。
- 已创建无空格路径联接 `D:\horizon-ohos\ndk -> C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\native`（规避 `cc-rs` 对空格路径的拆分问题）。
- `D:\horizon-ohos\upstream\horizon` 已切至 `ohos` 分支。
- **核心 crate 零修改通过 `aarch64-unknown-linux-ohos` `cargo check`**：`horizon-core`、`horizon-items`、`horizon-world`、`horizon-protocol`、`horizon-assets`、`horizon-client-core`、`horizon-mod-runtime`、`horizon-mod-package`、`horizon-threads`（含 `libmimalloc-sys`）。

### Phase 1：`XComponent` + `wgpu 31.0.1` Vulkan 探针（已完成，实机截图通过）
- 鸿蒙工程：`D:\horizon-ohos\app`（包名 `com.horizon.ohos`，API 24，`arm64-v8a` + `x86_64` 双架构 HAP）。
- Rust 探针：`D:\horizon-ohos\probe`（`libhorizon_probe.so`，仅依赖 `libhilog_ndk.z.so` 与 `libc.so`）。
- 实测踩坑与修复：
  1. **模拟器 ABI**：Windows 宿主 `Pura 90`（API 24）模拟器 ABI 为 `x86_64`（真机为 `arm64-v8a`），已双架构编译验证。
  2. **`DT_SONAME` 缺失**：补充 `-Wl,-soname,libhorizon_probe.so` 后，避免 `libhorizon_bridge.so` 记录 Windows 绝对路径。
  3. **`libvulkan.so` 崩溃**：模拟器宿主 ICD 宣称支持 `VK_KHR_cooperative_matrix` 但未导出函数指针，导致 `terminator_GetPhysicalDeviceCooperativeMatrixPropertiesKHR` 触发 `SIGABRT`。已在 `upstream/horizon/third_party/wgpu-hal/src/vulkan/adapter.rs` 增加 `#[cfg(not(target_env = "ohos"))]` 保护。
  4. **适配器探测**：开启 `ALLOW_UNDERLYING_NONCOMPLIANT_ADAPTER` 后，模拟器成功启用 **Vulkan 硬件加速**。
- 实测日志（`Pura 90` `127.0.0.1:11555`）：
  - `OK | backend=Vulkan | adapter=NVIDIA GeForce RTX 4060 Laptop GPU | 1320x2622 | f=1`
  - 持续渲染到达 `f=120`，无崩溃、无丢帧错误。
  - 触控回传成功：`touch DOWN (900.0, 1664.0) norm=(0.68, 0.63)`。
- 截图存档：`D:\horizon-ohos\docs\phase1_probe.png`。
- 代理/构建备注：Windows 下运行 `hvigorw` 需清除 `socks5:` 代理变量并指定 `DEVECO_SDK_HOME=C:\Program Files\Huawei\DevEco Studio\sdk`，加 `--no-daemon` 可避免管道挂起；模拟器支持直接安装未签名 debug HAP。

### Phase 2：`horizon` 核心引擎接入与实测通关（已完成）
- 已完成 `ohos` 分支改造（仅修改 21 个上游文件 `+142 / -44`，另新增 `crates/horizon-ohos/` 与 vendored `third_party/winit/`）：
  - 新增 `third_party/winit`（vendored `winit-0.30.13`）最小 `ohos` 后端（`OhosNdkWindowHandle` + `OhosDisplayHandle`、`Condvar` 事件循环、触控/键盘/焦点/尺寸回调）。
  - 排除 Linux 桌面专属依赖：`horizon-hdr`（`wayland-*`）、`horizon-client-input`（`arboard`）、`horizon-narrator`（flite `libloading`）、`display_watch`、`pointer_capture`、`loading_screen` / `window_handler` Wayland 分支。
  - 新增 `crates/horizon-ohos`（`cdylib` `libhorizon_ohos.so`），接入 `entry::prepare_for_command` + `entry::start` + `HilogLogger`。
  - 修复 `scripts/cargo-ohos.ps1` 的 `-p` 参数冲突，并支持默认注入 `-Wl,-soname,libhorizon_ohos.so`。
  - 在 `crates/horizon-client/src/game/runtime/no_resources.rs` 增加 `WindowEvent::Touch` 点击处理。
- 已修复的真实根因（按排查顺序）：
  1. **`HorizonMain` 启动即触发 `SIGABRT`（`Unexpected call: exit(1)`）**：原实现在 16 MiB 子线程内调用 `horizon_guest_stack::run_main`，触发 `prepare_main()` 的 `RLIMIT_STACK`/re-exec 检查并调用 `exit(1)`。改为直接使用 `horizon_guest_stack::builder()`（136 MiB 栈预留），实测输出 `HorizonMain guest stack ready (139264 KiB)`。
  2. **Vulkan `max_buffer_size = 0` 验证崩溃**：`Pura 90` 模拟器 `vkGetPhysicalDeviceProperties2` 丢弃 `pNext` 链，`maintenance_3`（`(0, 0)`）、`maintenance_4`（`0`）与 `driver_properties`（空）均为零，而基础 `VkPhysicalDeviceLimits` 正常（`ubo=65536 ssbo=4294967295 tex2d=32768 layers=2048`）。已在 `third_party/wgpu-hal/src/vulkan/adapter.rs` 过滤非法零值并回退到 `i32::MAX`。
  3. **模拟器 Windows 宿主 Vulkan 代理崩溃**：`Emulator.exe` 在 `vk_trans.c(vk_decode_invoke:1961): Host: vkQueueSubmit` 稳定触发 `0xc0000374`（`STATUS_HEAP_CORRUPTION`），属于模拟器 `vk_trans.c` 代理层缺陷；已保留默认 Vulkan 路径，并在 `EntryAbility.ets` 与 `horizon-ohos` 增加可选 `--ps graphicsApi opengl` 运行时切换（通过 `filesDir/horizon/graphics_api.txt`）。
  4. **OpenGL ES `Weather` 着色器 `max_inter_stage_shader_variables = 7` 报错**：模拟器 GLES（底层 `NVIDIA 617.71` OpenGL 4.1.0）对已废弃的 `GL_MAX_VARYING_COMPONENTS` 返回 `31`，而 `MAX_VERTEX_OUTPUT_COMPONENTS` 与 `MAX_FRAGMENT_INPUT_COMPONENTS` 均为 `128`。已在 `third_party/wgpu-hal/src/gles/adapter.rs` 对 `ohos` 增加低值校验并改读现代属性（扣减 `gl_Position` 4 分量）。
- **Phase 2 验收结果**：
  - `x86_64-unknown-linux-ohos`（`Pura 90` `127.0.0.1:11555`，OpenGL ES 3.2）：
    - `Horizon renderer: pipelines ready` -> `acquiring` -> `submitting` -> `presenting the first frame`
    - 截图 `D:\horizon-ohos\docs\phase2_horizon_boot_gl.jpeg` 清晰显示 Horizon 原生 "No prepared game files" 界面、Geist 字体与 `Quit` 按钮。
    - 触控端到端验证通过：`uinput -T -c 343 1471` 点击 `Quit` 后状态从 `STATUS: running` 正常切换为 `STATUS: exited`。
  - `aarch64-unknown-linux-ohos`（`arm64-v8a`）完整链接通过：
    - 产物 `165.73 MB`（未 strip），`NEEDED`: `libhilog_ndk.z.so`、`libtime_service_ndk.so`、`libc.so`，`SONAME`: `libhorizon_ohos.so`。
- **Phase 3 进度（正版登录 + 官方下载 + 资源导入 + 多点触控覆盖层已落地并验证）**：
  - 新增 `crates/horizon-ohos/src/auth.rs`：纯 Rust (`ureq` + `rustls`) 实现 Microsoft OAuth 2.0 Device Code -> Xbox Live -> XSTS（含完整 `XErr` 错误映射）-> `login_with_xbox` -> `entitlements/mcstore` 正版校验 -> `minecraft/profile`，支持刷新与一次性 `0600` `--session-file` 交接；预留 `HORIZON_MSA_CLIENT_ID` 配置入口（不硬编码他人 Client ID，不打印任何 Token）。
  - 新增 `crates/horizon-ohos/src/mojang_dl.rs`：正版校验通过后直连 Mojang 官方下载 `26.3.json`、`26.3.jar`、资产索引与全部资产对象（基于 `research-lock.json` SHA-1 + 大小校验、8 并发、断点续传、可取消）。
  - 新增 `crates/horizon-ohos/src/resources_import.rs`：基于 `zip 9.1.3` 实现安全的 `resources/26.3` `.zip` 导入器（防路径穿越、自动剥离外层目录、校验 `horizon-resources.json` JSON 有效性、后台进度上报）。
  - 升级 `app/entry/src/main/cpp/bridge.cpp`：转发 `OH_NativeXComponent` 全部多点触控指针（`touchPoints[i]`），并新增 `sendMouseMotion`、`sendMouseButton`、`sendKey`、`sendText`、`requestExit`、`importResourcesZip`、`importGetState` NAPI 接口。
  - 新增 `app/entry/src/main/ets/components/TouchOverlay.ets`：可切换虚拟触控覆盖层（标准 `Stack` 四角锚定，预留顶部 `36vp` 安全区，含 `MOVE` 摇杆、右侧视镜拖拽区、`ATK`/`USE`/`SNK`/`RUN`/`INV`/`JMP`、`Esc`/`Chat`/`F3`/`F5`/`Q` 与底部 `1-9` 快捷栏）。
  - 新增 `app/entry/src/main/ets/services/AccountStore.ets`：基于鸿蒙系统级 **`@kit.AssetStoreKit`** 安全持久化敏感 Token，`accounts.json` 仅保存公开资料。
  - 更新 `app/entry/src/main/ets/pages/Index.ets`（使用 `.overlay(this.GameHud())` 叠加控制层、接入 `DocumentViewPicker` 导入 `.zip` 与 `onBackPress` -> `Esc`；0 ArkTS warnings）。
  - 双架构构建验证通过：`aarch64-unknown-linux-ohos` (`166.11 MB`, `NEEDED`: `libhilog_ndk.z.so`, `libtime_service_ndk.so`, `libc.so`, `SONAME`: `libhorizon_ohos.so`) 与 `x86_64-unknown-linux-ohos` 均 0 错误。
  - `Pura 90` 实测（冷重启模拟器修复连续运行 11h41m 后的 `DGLES` 黑屏状态；同时已回退无效的 `gl.finish()` 改动）：
    - 启动器截图 `D:\horizon-ohos\docs\phase3_launcher_v3.jpeg`
    - 实时渲染 + `TouchOverlay` 叠加截图 `D:\horizon-ohos\docs\phase3_live_with_pad.jpeg`（`BG=(13,14,19)`, `Quit=(45,46,51)`）
- **Phase 4 进度（音频、横屏、生命周期焦点、启动器体验与资源导入器安全实测已落地并验证）**：
  - 新增 `crates/horizon-ohos/src/ohaudio.rs`：封装 HarmonyOS NDK `OHAudio`（`libohaudio.so`，`48 kHz` / 双声道 / `f32` / `FAST` 低延迟 / `AUDIOSTREAM_USAGE_GAME`），通过安全回调钩子注册进 `crates/horizon-client-render/src/audio.rs`（严格保留 `horizon-client-render` 的 `#![forbid(unsafe_code)]`），移除 `HORIZON_NO_AUDIO=1` 硬编码，并修复 `audio.rs` 2 个 `dead_code` 警告。
  - 双架构构建完成并核验 ELF：
    - `x86_64-unknown-linux-ohos`：`172.93 MB`，`NEEDED`: `libohaudio.so`, `libhilog_ndk.z.so`, `libtime_service_ndk.so`, `libc.so`，`SONAME`: `libhorizon_ohos.so`。
    - `aarch64-unknown-linux-ohos`：`166.28 MB`，`NEEDED`: `libohaudio.so`, `libhilog_ndk.z.so`, `libtime_service_ndk.so`, `libc.so`，`SONAME`: `libhorizon_ohos.so`。
  - 修复启动器与游戏页交互缺陷：
    - `EntryAbility.ets`：每次 `applyLaunchParams` 显式写入 `horizonAutoStart`，避免残留参数跳过启动器；`onForeground` / `onBackground` 调用 `horizonBridge.setFocus(true/false)`，共享 `horizonMainWindow`。
    - `Index.ets`：监听 `engineStatus`，退出/报错时自动回到竖屏启动器并展示 `Horizon exited.`（二次启动调用 `ApplicationContext.restartApp` 启动新进程，规避 `horizon_hooks::engine::seal()` 单次初始化限制）；无 `resourcesReady` 时隐藏 `Pad` 按钮和临时 `TouchOverlay`；接入 `window.getWindowAvoidArea`（`TYPE_CUTOUT` + `TYPE_SYSTEM`）与 `avoidAreaChange` 动态避让挖孔和系统栏；状态提示不再与 `Esc` 重叠。
    - `TouchOverlay.ets`：接入 `safeTop` / `safeLeft` / `safeRight` / `safeBottom` 安全边距。
    - 截图验证：`D:\horizon-ohos\docs\launcher_fixed.jpeg`、`D:\horizon-ohos\docs\after_quit.jpeg`（横屏点击 `Quit` 后触发 `STATUS: exited` -> `surface_destroyed` 自动返回竖屏启动器）。注：本次模拟器横屏运行期间 `DGLES` 出现 `createimage with ctx null` / `bind external with nullptr gbuffer 0` 导致横屏截屏全黑（历史正常横屏截图见 `D:\horizon-ohos\docs\phase4_landscape2.jpeg`）。
  - 确认上游自带 `crates/horizon-client-render/src/touch.rs`（`TouchControls`）尚未在 `horizon-client` 中接线（`touch_buttons.rs` 注明待 `Part 11a` 接入），后续有真实 `resources/26.3` 图集后再直接对接上游方案并替换临时 `TouchOverlay.ets`。
  - 加固并端到端实测 `crates/horizon-ohos/src/resources_import.rs`：拒绝符号链接、统计跳过的不安全条目、使用 `.import_old` 原子替换与回滚、导入结束后自动删除 `horizon/import_tmp.zip`。在 `Pura 90` 模拟器通过真实 `DocumentViewPicker` 导入不含任何 Mojang 资源的 `synthetic_test.zip`（含外层目录包装、`../` 穿越、嵌套 `../../` 穿越、绝对路径、反斜杠路径及 Unix 符号链接）：
    - 启动器显示 `Prepared resources (horizon-resources.json) ready.` 与 `Imported 2 prepared resource files (skipped 5 unsafe entries).`（截图 `D:\horizon-ohos\docs\import_result.jpeg`）。
    - 文件系统核验通过：`/data/local/tmp/evil_abs.txt` 不存在，`import_tmp.zip` 已清理，`resources/26.3/` 仅含 `horizon-resources.json` 与 `sub/note.txt`。测试完成后已删除合成测试包并执行 `bm clean -n com.horizon.ohos -d` 恢复干净状态。
  - 已编译 Windows 宿主资源准备工具：`D:\horizon-ohos\upstream\horizon\target\release\horizon-prepare.exe`（`2.58 MB`，供用户使用自有正版 `26.3` 与 JDK 25 生成 `resources/26.3`）。
  - 备注：模拟器剩余可用空间约 `2.2 GB`（已导入完整 26.3 资源后）；启动器右上角资源卡片徽标目前按 `mojangReady` 显示 `Missing`，后续可区分 `mojangReady` 与 `resourcesReady` 两项状态显示。
- **Phase 3/4 重大突破（真实 Minecraft: Java Edition 26.3 全链路通关：标题界面 -> 单人世界 -> 游泳/暂停/重生 -> 58 FPS -> OHAudio 实测）**：
  - 使用用户提供的本地 PCL2 纯净 `26.3`（`26.3.jar` SHA-1 `e877b6a0...` 与 `assets/indexes/34.json` SHA-1 `56132402...` 完全匹配 `research-lock.json`）+ `a49f7d61` 官方 manifest + 官方 `server.jar`（SHA-1 `33680f5f...`）+ JDK 25，运行 `horizon-prepare.exe --prepare --complete`（仅 **21.6 秒**）生成 **28,182 个文件 / 598.71 MB**（均存放在 gitignore 的 `.local/`，未入库、未打包进 HAP）。
  - 通过启动器真实 `DocumentViewPicker` 导入 `resources_26_3.zip`（403.60 MB / 28,182 文件），启动器实时显示 `Extracting resources (12350/28182)...` -> `Imported 28182 prepared resource files.`（截图 `D:\horizon-ohos\docs\import_263_prog.jpeg`、`D:\horizon-ohos\docs\import_263_done.jpeg`），`import_tmp.zip` 自动删除，无卡死。
  - 修复真实首启动与进世界三大根因：
    1. **`engine platform socket is not installed`**：在 `crates/horizon-ohos/Cargo.toml` 与 `src/lib.rs` 中接入纯 Rust 的 `horizon-mod-api`、`horizon-engine-slots`、`horizon-chunk-native`、`horizon-mod-render`、`horizon-antidupe` 与 `horizon-chat-filter`（不引入 `wasmtime` / `libloading`）。
    2. **菜单无触控响应**：在 `third_party/winit/src/platform_impl/ohos/event_loop.rs` 将主指 `OhosEvent::Touch` 转换为 `CursorMoved` + `MouseInput::Left`，所有引导页、标题菜单、世界列表、创建世界、死亡重生、暂停菜单均原生支持触控。
    3. **进世界触发 `SIGABRT`（`LazyKey::lazy_init` / `ArkEtsVm: failed to create sigchain thread key: Resource temporarily unavailable`）**：定位到 OpenHarmony musl `PTHREAD_KEYS_MAX = 128`（`limits.h:66`）进程级共享限制被耗尽。新增 `crates/horizon-ohos/build.rs` 与 `src/tls_pool.rs`，通过 `ld.lld` `-Wl,--wrap=pthread_key_*` 仅在 `libhorizon_ohos.so` 内将最多 `2048` 个 TLS key 复用到 **1 个**真实 OS `pthread_key_t` 上（无锁读热路径、奇偶代号防 ABA、按 POSIX 4 轮析构），不触碰上游任何 crate，不影响 `ArkEtsVm` 等系统库。实测退出时日志：`tls_keys active=125 peak=125`（证实单靠 `libhorizon_ohos.so` 就消耗了 125 个 key，叠加系统库必然突破 128）。
  - **`Pura 90` 模拟器（`2856x1320`, OpenGL ES 3.2）真实实测数据**：
    - 引导页与标题界面：`D:\horizon-ohos\docs\real_boot_2.jpeg`、`D:\horizon-ohos\docs\real_title_2.jpeg`（`35,723` 方块状态、`1,658` 物品、`67` 生物群系、`1,301` 个 64px 方块贴图、`VmRSS` 约 `626 MB`）。
    - **`OHAudio` 音频实测**：`stream started (48000 Hz, 2 ch, f32, FAST)`，2ms 后回调渲染 `8916` samples；`symphonia` 正常解码 12+ 个游戏内 `.ogg` Vorbis 音效流。
    - **单人世界与 `F3` 数据**：`D:\horizon-ohos\docs\real_world_2.jpeg`、`D:\horizon-ohos\docs\real_world_f3.jpeg`、`D:\horizon-ohos\docs\real_world_moved.jpeg`、`D:\horizon-ohos\docs\real_world_pause.jpeg`。
      - 帧率：**`58 fps T: 120 (fifo) @60Hz`**
      - 集成服务端：**`4.6/50.0 ms`**
      - 内存：游戏内 `Mem: 15% 617/3931MiB`（进程 `VmRSS` **`830 MB`**，`58` 线程）
      - 完整交互验证：创世生成、溺水死亡 -> `Respawn` 重生、`F3` 开关、`JMP` 游泳出水面、`Esc` 暂停菜单全部正常响应。
  - **已上线 Horizon 上游原生 `TouchControls` 与启动器徽标优化**：
    - 移除 `Index.ets` 中临时 ArkTS `Pad` 按钮与 `TouchOverlay` 覆盖层，并将资源卡片右上角徽标修正为按 `resourcesReady` 显示绿色 `Ready`（`mojangReady` 显示 `Downloaded`，均缺失显示黄色 `Missing`），截图 `D:\horizon-ohos\docs\launcher_v4.jpeg`。
    - 在 `crates/horizon-client/src/game.rs`、`game/interface/hud_throttle.rs`、`game/interface/pad/mod.rs`、`game/interface/play_keys.rs` 接通上游 `crates/horizon-client-render/src/touch.rs`（`TouchControls`），并回退 `third_party/winit/src/platform_impl/ohos/event_loop.rs` 中的全局触控转鼠标补丁（改由 `horizon-client` 根据是否在世界内自动分流多点触控与菜单鼠标点击）。
    - **`Pura 90` 模拟器实测截图**：
      - 标题界面（零多余按钮）：`D:\horizon-ohos\docs\native_touch_title.jpeg`
      - 3D 世界内原生摇杆与材质按钮（`[F3] [Chat] [II] [Touch] [F5]`、`Use`/`Attack`/`Sprint`/`Jump`/`Sneak`/`...`，完全不遮挡原版快捷栏）：`D:\horizon-ohos\docs\native_touch_world.jpeg`
      - 点按快捷栏切格、`F5` 第三人称视角、拖拽转视角（教程推进至 `Look around`）：`D:\horizon-ohos\docs\native_touch_f5.jpeg`
      - 点按 `...` 打开生存背包并自动隐藏触控层：`D:\horizon-ohos\docs\native_touch_inv.jpeg`
  - **已对齐 PC 界面、接入原生系统输入法并上线基岩版触控模式（`x86_64` 与 `arm64-v8a` 双架构同步完成）**：
    - **图形后端（Vulkan）说明**：`arm64-v8a` 真机默认启用 Vulkan 1.3；Windows `Pura 90` 模拟器（`x86_64`）因 `Emulator.exe` 内部 `vk_trans.c(vk_decode_invoke:1961): Host: vkQueueSubmit` 触发 `0xc0000374` 堆损坏，模拟器下固定使用 OpenGL ES 3.2。已在启动器 `Graphics Backend` 卡片明确标注该差异。
    - **抑制手柄提示与游戏内小键盘（`osk`）**：在 `crates/horizon-client/src/game/interface/pad/mod.rs` 识别触控来源（`from_touch = self.pad.feed.is_none() && touch_pad.is_some()`），触控期间保持 `self.pad.in_use = false`，彻底消除 `A Swim Up`、`R Stand Up`、`Y Open/Close Inventory`、`Break RT`、`Close B` 等手柄提示以及 `pad_menu.rs` 自动弹出的控制器小键盘（`osk`）。
    - **原生鸿蒙系统输入法（支持中文拼音/英文/退格/发送）**：在 `third_party/winit/src/platform_impl/ohos/`、`third_party/winit/src/platform/ohos.rs`、`crates/horizon-ohos/src/lib.rs`（新增 `horizon_ohos_ime_wanted`、`KEY_ENTER`、`KEY_BACKSPACE`）、`app/entry/src/main/cpp/bridge.cpp`（`isImeWanted`）与 `app/entry/src/main/ets/pages/Index.ets` 打通 `Window::set_ime_allowed`。将隐藏 `TextInput`（`id('horizon_ime_sink')`）从 `XComponent.overlay()` 移至根 `Stack` 同级节点并挂载 `TextInputController`、`defaultFocus(true)`、`enableKeyboardOnFocus(true)` 与 `previewText` 拼音组词保护，修复了 `overlay()` 下 `FocusController.requestFocus` 无法聚焦的问题；退格采用前导空格哨兵差值计算。
    - **基岩版触控交互与启动器设置**：在 `AccountStore.ets` 新增 `horizon-touch.json` 读写，`Index.ets` 新增 `Touch Controls` 2x2 模式选择卡片（`Crosshair`、`Bedrock Tap`、`D-Pad Tap`、`D-Pad Crosshair`）并将 `Launch Horizon` 按钮固定在底部免滚动；在 `game.rs` `drain_touch_actions()` 接通顶部 `[Touch]` 按钮循环切换全部 4 种模式（同步写入 `horizon-touch.json` 并在动作栏显示提示）与 `touch_controls.take_tap()` -> `use_clicks.press()` / `attack_clicks.press()`；已删除废弃的临时 `TouchOverlay.ets`。
    - **`Pura 90` 模拟器实测截图**：
      - 启动器（固定底部 `Launch Horizon`、`D-Pad Tap` 持久化高亮、Vulkan/模拟器说明）：`D:\horizon-ohos\docs\launcher_v5.jpeg`
      - 生存世界 HUD（零手柄提示）：`D:\horizon-ohos\docs\pc_hud_world.jpeg`
      - 基岩版 `Tap` 模式（`Touch: Joystick & tap to interact`）：`D:\horizon-ohos\docs\touch_bedrock_tap.jpeg`
      - 经典 `D-Pad Tap` 模式（`Touch: D-Pad & tap to interact`）：`D:\horizon-ohos\docs\touch_dpad_tap.jpeg`
      - 创造模式背包（零手柄提示，触控自动隐藏）：`D:\horizon-ohos\docs\pc_creative_inv.jpeg`
      - 原生鸿蒙系统键盘唤起（`Create New World` -> `World Name`）：`D:\horizon-ohos\docs\ime_system_kb.jpeg`
      - 英文输入与中文拼音组词提交（`New WorlAb你`）：`D:\horizon-ohos\docs\ime_pinyin_cn.jpeg`
      - 连续退格删除中英文字符（`New Worl`）：`D:\horizon-ohos\docs\ime_backspace.jpeg`
  - **已上线模组管理、Modrinth 在线浏览器与世界数据包管理（Mate 80 Pro Max 实测通过）**：
    - 核验确认 `crates/horizon-ohos` 已接入 `mod_api`、`horizon_engine_slots`、`Runtime::default()`，`StartupPackages::read(&[])` 下 `content_packages_with_snapshot` 会按 `horizon-mods/` 与 `horizon-mods.txt` 实时加载 Horizon 内容模组（`.hmod` / 文件夹）；受鸿蒙签名与沙箱限制，原生 `.so` 代码模组、Wasm JIT 模组与 Java `.jar` 直跑不可用，已在界面如实说明。
    - **`GameDataStore.ets` 新增**：`horizon-mods/` + `horizon-mods.txt`（`mod.<id>:true/false`）内容模组扫描、`.hmod` 导入、启停与删除（文件夹模组自动读取 `horizon-mod.toml`/`mod.toml` 中的 `id`）；按世界管理 `saves/<world>/datapacks/`（列表、添加 `.zip`、删除）；修复 `toggleResourcePack` 保持 `"vanilla"` 位于首位。
    - **新增 `ModBrowserService.ets`**：直连 `https://api.modrinth.com/v2` 搜索 `26.3` 资源包与数据包，强制校验 `https://cdn.modrinth.com/`、纯文件名安全规则、文件大小与 **SHA-512**（`@kit.CryptoArchitectureKit`），经 `.part` 原子落盘并记录 `mod-browser.json`。
    - **真机实测通过**：`hm_mods.jpeg`（模组管理与能力边界说明）、`hm_browse.jpeg`（实连 Modrinth 返回 `Fresh Animations`、`Low On Fire` 等 26.3 包）、`hm_installed.jpeg`（端到端下载并校验 `LowOnFire v26.2§8.zip` SHA-512 通过，写入 `mod-browser.json` 与 `options.txt` 并启用）、`hm_worlds.jpeg`（世界卡片 `数据包` 行与 `添加数据包 (.zip)`）；设置页检测到桌面高开销默认参数（`HDR 开 + LOD 128`）时提示切换 `平衡流畅`。
  - **已上线 OHOS 首启动移动端默认参数、多实例、多账号切换、`servers.dat` NBT 与 Horizon 官方仓库（Mate 80 Pro Max 实测通过）**：
    - **Rust 侧（`crates/horizon-ohos/src/lib.rs`，`aarch64` 增量编译 16.80s 通过）**：
      - 新增 `resolve_game_dir(&home_dir)`：读取 `horizon/selected_instance.txt`，合法 slug（`[a-zA-Z0-9_-]{1,48}`）路由至 `horizon/instances/<id>`，默认保持 `horizon/game` 不变，共享 `resources/26.3` 与账号目录。
      - 新增 `ensure_mobile_defaults`：仅在 `horizon-graphics.txt` / `options.txt` 不存在时写入移动端平衡默认值（`lodDistance:48`、`hdr:false`、`fxaa:false`、`resolutionScale:85`、`workers` 按核心数 clamp 至 `2..=4`、`targetFps:60`、`lang:zh_cn`、`renderDistance:12`、`simulationDistance:8`、`biomeBlendRadius:1`、`entityDistanceScaling:1.0`、`maxFps:60`、`resourcePacks:["vanilla"]`），不覆盖用户既有配置。
    - **`ServersDatStore.ets`（纯无压缩大端 Java NBT 读写）**：支持添加、编辑、上/下移、删除及 `acceptTextures` 策略，保留 `hidden` 隐藏条目；真机初测发现 ArkTS `DataView` `ByteWriter` 抛运行时异常，已改为纯 `Array<number>` 大端序列化并复测通过（写入 `97` 字节：`TAG_Compound("") -> List("servers", Compound{name:"HorizonTest", ip:"play.example.com:25565", acceptTextures:1b, hidden:0b})`；UI 删除后精确回写 `19` 字节空列表 `0a000009000773657276657273000000000000`）。
    - **`HorizonRegistryService.ets`（官方仓库 `dl.playhorizon.dev`）**：真机直连 `https://dl.playhorizon.dev/dist/registry.json` 并按 `index` 固定 `size` + `SHA-256` 校验拉取 `2,285,622` 字节索引（含 374 个项目：`mod` 78、`native-mod` 266、`shader` 17、`shaderpack` 4、`resourcepack` 6、`datapack` 3）。核对发现 78 个 `kind: "mod"` 均为 `api: "0.2"`，界面已诚实标注“纯内容 `.hmod` 可加载；若内含 Wasm 代码，鸿蒙端仅忽略代码执行；原生 `.so` 仅限桌面端查看”。已接入下载主机白名单（`github.com` / `objects.githubusercontent.com` / `release-assets.githubusercontent.com` / `dl.playhorizon.dev`）、文件名安全校验、`size` + `SHA-256` 校验与 `.part` 原子落盘；Ed25519 `roles-*.json` 签名链校验尚未在 ArkTS 实现。
    - **多实例与多账号快速切换**：`GameDataStore.ets` 的 `gameDir()` 随 `selected_instance.txt` 切换（世界、模组、资源包、光影、服务器、日志、触控与性能预设全链路隔离，并按实例记录 `mobile_preset.txt`）；`AccountStore.ets` 新增 `accounts_list.json` 与 `AssetStoreKit` `v2_<uuid>` 凭据槽位（兼容旧版 `v1` 单账号读取）。
    - **真机截图**：`hl2_play.jpeg`、`hl2_instances.jpeg`、`hl2_servers_list.jpeg`、`hl2_reg_loaded.jpeg`、`hl2_native.jpeg`（`hvigorw` 26.4s，ArkTS 0 报错 / 0 警告，覆盖安装保留 `26.3` 资源与 `New World` 存档）。
  - **已对齐 Ed25519 签名链校验、机上 `horizon-port-pack` Java `.jar` 转换、`.mrpack` 整合包导入与鸿蒙静态桌面快捷方式（Mate 80 Pro Max 实测通过）**：
    - **Ed25519 签名链校验（`crates/horizon-ohos/src/registry.rs`，复用上游 `horizon-release-sign`）**：使用 `Anchor::built_in()` + `dist_store::refresh` + `registry.dist`（`0700` 权限保护防篡改检查点），完成真实 `roles-*.json` 链验证与 `index` SHA-256/大小校验；真机实测通过并生成 `registry_verified.json`（`verified: true`, `epoch: 1`, `seq: 1797217160`, `roles_end: "Current"`, `sha256: 2de5da56...`, `size: 2285622`），截图 `hl3_ed25519.jpeg`。
    - **内置纯 Rust 无 JVM `horizon-port-pack`（`crates/horizon-ohos/src/port_pack.rs`）**：
      - **`转换 .jar`**：通过 `DocumentViewPicker` 选取 Java Fabric/NeoForge `.jar`，机上调用 `jar::read` + `carry::carry` 提取资源/配方/战利品表/标签并生成 `horizon-mods/<id>/` 与 `horizon-mod.toml`（自动忽略 `.class` 字节码与 Mixin）。真机端到端实测通过 `demo_port_test.jar` -> `horizon-mods/demo_port_test/`（生成 `en_us.json`、`ruby_block.json`、`horizon-mod.toml`，写入 `mod.demo_port_test:true`，`1 Java classes ignored`），测试完成后已通过 UI 删除清理，截图 `hl3_port_ok.jpeg`。
      - **`导入 .mrpack`**：已实现解析 `modrinth.index.json`、创建隔离实例、安全提取 `overrides/`/`client-overrides/`（拒绝符号链接、`..` 与 `.jar`/`.so`/可执行文件）、从 `cdn.modrinth.com` 下载 `resourcepacks`/`shaderpacks`/`datapacks`（校验 SHA-512/SHA-1）并统计列示需桌面转换的 Java `.jar`（待真机用真实 `.mrpack` 归档进一步实测）。
    - **鸿蒙静态桌面快捷方式**：新增 `resources/base/profile/shortcuts_config.json`（`开始游戏`、`世界与服务器`、`模组与资源包`）并在 `module.json5` 注册 `ohos.ability.shortcuts`、`EntryAbility.ets` 解析 `initialTab` / `autoStart`；真机 `bm dump -n com.horizon.ohos` 确认已注册，且 `aa start --ps initialTab worlds` 直达“世界存档”页。
    - **局域网与外部边界说明**：多人服务器页新增「局域网与独立服说明」卡片，指引使用游戏内「对局域网开放」；如实标注 `horizon-server` 无头子进程守护（RCON/MCP/Discord）、`Tailscale` 系统级 VPN 守护进程仅适用桌面端；`libhorizon_ohos.so` 体积仅从 `178.5 MB` 增至 `180.9 MB`。
  - **待继续打磨项**：
    - **真机 `F3` 性能前后对比**：待用户方便时在 `New World` 对比桌面默认参数与 `平衡流畅` 预设的 `F3` 帧率/温度/RSS（注：本次检查时手机 `saves/` 与 `resourcepacks/` 已被清空，`resources/26.3` 完整保留且时间为 `20:39`）。
    - **真实 `.mrpack` 包实测与 `x86_64` 双架构同步**：待使用真实 `.mrpack` 验证端到端下载解压链路；`x86_64` `libhorizon_ohos.so` 尚未同步 `horizon_ohos_keyboard_height`、`resolve_game_dir`、`ensure_mobile_defaults`、`registry.rs` 与 `port_pack.rs`。
    - **外部前置条件**：真实微软正版登录与 Mojang 官方下载仍待用户提供通过 Mojang 审核的 `HORIZON_MSA_CLIENT_ID`。
- **HUAWEI Mate 80 Pro Max 真机实测与品牌/启动器对齐（已完成）**：
  - **真机环境**：`SGT-AL10`（`5XM0226114009497`，`arm64-v8a`，API 26，`OpenHarmony-7.0.0.130`，`2848x1320`，`9` 核 CPU，调试签名有效至 `2027-12-20`）。
  - **真机 Vulkan 1.3.309 首跑通关**：
    - GPU：`Maleoon 935`（`B312`），`HDR10 (PQ)`，`Mailbox`，`multi-draw on`、`occlusion culling on`、`GPU culling available`、`GPU timer on`、`mdi=5.195ms`，零崩溃、无 OpenGL 回退。
    - `OHAudio` 实测：`stream started (48000 Hz, 2 ch, f32, FAST)`，首回调 `480` samples（10 ms）。
    - 资源导入：通过真实 `DocumentViewPicker` 导入 `resources_26_3.zip`（28,182 文件，数秒内完成并清理临时文件）。
    - 实机存档与日志：用户已在真机游玩超过 20 分钟并触发原版进度 `[来硬的]`、`[永恒的伙伴]`，`crash-reports` 为 `0`。
    - 截图：`phone_vk_live.jpeg`、`phone_263_title.jpeg`、`phone_world.jpeg`、`phone_f3_real.jpeg`、`phone_chat_kb2.jpeg`（`window.on('keyboardHeightChange')` 精准将聊天输入条与 `_` 光标抬升至原生系统键盘正上方边缘）。
  - **离屏射线拾取与品牌/启动器对齐**：
    - Rust 客户端已接入 `touch::aim::screen_direction`（`Game::aim()` + `touch_tap_aim` 在 `release_tick_targets()` 清理）及 `chat_keyboard_lift_gui`（`#[cfg(target_env = "ohos")]`）。
    - 应用名称统一为 **`Horizon`**（`app_name` 与 `EntryAbility_label`），按上游 `packaging/icons/hicolor/scalable/apps/horizon.svg`（`#16181F` / `#ECEDF3` / `#9A86FF`）生成 `1024x1024` 分层图标与启动图标，启动页底色设为 `#16181F`。
    - `entry/src/main/module.json5` 的 `deviceTypes` 扩展为 `["phone", "tablet", "2in1"]`；启动器通过 `@Env(SystemProperties.BREAK_POINT)` 实现“一次开发，多端部署”（手机底部导航 / 平板、折叠屏与 `2in1` 电脑左侧边栏），默认语言设为简体中文（且首次写入 `options.txt` `lang:zh_cn`），移除启动器多余的 Vulkan/OpenGL 切换卡片（只读展示当前 `graphicsApi` 并提示在游戏内修改）。
    - 新增 `GameDataStore.ets` 与 5 页签新版 `Index.ets`（`开始`、`世界`、`资源包`、`日志`、`设置`），支持世界图标/大小/备份（`zlib.compressFile`）/复制/删除、资源包/光影包启停与导入、截图管理、实时 `latest.log` 与关键词过滤、移动端性能预设（`省电模式` / `平衡流畅` / `高画质`）、触控高级参数调节（左手/动态摇杆/摇杆疾跑/缩放/灵敏度）。
    - 真机启动器截图：`hl_play.jpeg`、`hl_worlds.jpeg`、`hl_logs.jpeg`、`hl_settings.jpeg`。
- **黑屏启动修复、30 帧锁死修复、免 VPN 好友联机与 Pulley64 Wasm 模组运行时（Mate 80 Pro Max 实测）**：
  - **开始游戏黑屏 P0 修复**：冷启动时 `Index.ets` 调用 `configure(dir, scale, false)`，但 `launchGame()` 原先只翻转 `this.inGame = true`，导致 `OnSurfaceCreatedCB` 跳过 `horizon_ohos_start()`。已改为在切入游戏视图前调用 `horizonBridge.configure(this.filesDir, scaleFactor, true)`，真机复测恢复正常。
  - **LTPO2 30 帧锁死修复**：
    - `app/entry/src/main/cpp/bridge.cpp`：`OnSurfaceCreatedCB` 新增 `OH_NativeXComponent_SetExpectedFrameRateRange(component, {60, 120, 120})`，真机日志确认返回 `rateRc=0` 且 `hgm` 收到 `SyncXComponentExpectedFrameRateCallback 11828:[horizon_surface,120]`。
    - `app/entry/src/main/ets/services/GameDataStore.ets`：`applyPerfPreset` 全部预设改为 `presentMode: 'mailbox'` + `enableVsync: 'false'`（`balanced` 额外设为 `hdr: 'false'`、`workers: '4'`、`targetFps/maxFps: '90'`）。
    - 真机复测：`configuring the surface (2848x1320 Rgba8Unorm, Mailbox, 2 frames ahead)`，世界内首帧 `117 fps`（`frame 8.5 ms`），运行 21 秒后稳定 `80-95 fps`（无 30 帧锁死），`GetPhysicalDeviceSurfacePresentModesKHR` 错误调用次数停留在启动阶段 `20` 次不再每 2 秒刷屏。
  - **免 VPN 好友联机（`horizon-friends` + `horizon-relay`）**：
    - `crates/horizon-ohos` 开启 `horizon-client` `friends` 特性，并在启动前注册 `horizon_platform::hooks::register(&horizon_friends::game::HOOKS)`；启动器 `多人服务器` 页新增「好友联机（Play with Friends · 免 VPN）」卡片与 `friendsRelay` 地址保存。
    - 真机实测通过：标题页好友按钮激活并打开「加入好友」（`邀请码` + `中继（可选）` + 原生输入法，`v1_join_friend_real.jpeg`）；世界暂停菜单 -> `与好友一起玩` -> `开始共享` 成功开放局域网端口 `42703`、生成加密邀请码并探测到公网可达地址（`v2_friends_sharing.jpeg`）。
  - **Wasmtime `Pulley64` 零 JIT 解释器与 `horizon-wasm-std.wasm`**：
    - `crates/horizon-mod-wasm` 在 `target_env = "ohos"` 下启用 `config.target("pulley64")`、`memory_reservation(64 << 20)` 并进程内直接编译字节码（跳过子进程 `appspawn` 与 `PROT_EXEC`），支持 `HORIZON_WASM_STD_PATH` 环境变量回退；`libhorizon_ohos.so` 体积增至 `213,983,576` 字节。
    - 已使用精确匹配的 Rust `1.99.1`（`58cf8f9c3`）通过 `cargo-horizon-mod.exe wasm-std` 构建 `app/entry/src/main/resources/rawfile/horizon-wasm-std.wasm`（`652,958` 字节），`EntryAbility.ensureWasmStd()` 真机启动自动释放至 `${filesDir}/horizon/horizon-wasm-std.wasm`。
    - 真机实测：零 `PROT_EXEC`、零 `SIGSEGV`、零 W^X 拦截。导入真实 `zoom-3.0.3.hmod`（`2.88 MB`，Rust `1.99.1`）已完成 `Pulley64` 编译与 `horizon-wasm-std.wasm` 链接，仅因当前上游仓库移除了 `ClientHost::clipboard_text` 被安全拒绝；导入真实 `nofog.hmod`（`58 KB`，WABT）已完成解析并进入 transport layout 校验，仅因旧包版本差异被安全拒绝（`built: 11897470129045515198, game: 10881673345074229327`）。
  - **启动器安装超时与 `.hmod` ID 错位修复**：
    - `HorizonRegistryService.ets`：真机直连 GitHub 速度约 `35 KB/s`，原 `readTimeout: 60000` 导致 `Zoom 3.0.3` 在 `2.14 / 2.88 MB` 处触发 `2300028` 超时；已调整为 `connectTimeout: 30000`、`readTimeout: 180000`、超时自动重试 1 次并给出明确中文错误文案。
    - `GameDataStore.ets` / `Index.ets`：新增 `resolveHmodIdAndEnable()` 使用 `zlib.decompressFile` 探测 `.hmod` 内 `horizon-mod.toml` 的真实 `id` 后写入 `horizon-mods.txt`（修复文件名 `zoom-3.0.3` 与 `id = "zoom"` 不一致的问题），已真机验证 `nofog.hmod` 自动写入 `mod.nofog:true`。
  - **原生模组（`native-mod` / 所谓“原生 `.so`”）核实与路线**：
    - 经核查 `registry.json`（266 个 `native-mod` 全部为 `.hmod`），上游 Horizon 的 `native-mod` 并非预编译 `.so` 动态库，而是带 `[native]` source pins 的 **Rust 源码包**，桌面端启动器通过 `horizon-mixins` + `rustc` 重编游戏可执行文件实现。
    - 鸿蒙端无法运行时 `dlopen` 未签名 `.so` 或机上重编签名 HAP；合规可用路线为：（1）纯 API 逻辑模组优先走 Wasm `.hmod` + `Pulley64`（无需重打包）；（2）确需 mixin / HTTP / 引擎内部接口的 `native-mod`，在 PC 构建期通过 `horizon-mixins` 静态编入 `libhorizon_ohos.so` 并重签 HAP（`hdc install -r` 保留存档与资源）；（3）后续可配套 `native-mods.lock.json` + PC 一键构建脚本实现自动化定制打包。
  - **Wasm 模组闪退（`Permission denied`）根因修复与 `Zoom 3.0.3` 真机 `Pulley64` 实跑通关（Mate 80 Pro Max）**：
    - **根因定位（`devecocli log --crash`）**：`zoom-ohos.hmod` 已在 `452 ms` 内完成 `Pulley64` 加载与 `horizon-wasm-std.wasm` 链接（`Loaded 1 sandboxed Pulley64 wasm mod(s)`），但在构建 `.horizon-cache/mod-content/` 时崩溃退出（`Permission denied (os error 13)` -> `appspawn exit(1)`）。精确根因是 [mod_content.rs](file:///D:/horizon-ohos/upstream/horizon/crates/horizon-client/src/mod_content.rs) 在 `#[cfg(unix)]` 下无条件调用 `std::os::unix::fs::symlink()`，而鸿蒙 `el2` 沙箱禁止符号链接。
    - **已修复**：将 `mod_content.rs` 中 `link()` / `link_file()` 的 `target_env = "ohos"` 分支切至已有的 `hard_link -> fs::copy` 实现（同时在 `crates/horizon-ohos/src/lib.rs` `ensure_mobile_defaults` 中同步 `presentMode:mailbox` 与 `enableVsync:false`）。
    - **零 HAP 重编工具 [build-wasm-hmod.py](file:///D:/horizon-ohos/tools/build-wasm-hmod.py)**：将任意纯 `mod_api` 的 `native-mod` 或旧版 Wasm `.hmod` 直接按当前游戏树 `horizon-mod-api` 重编为兼容 `Pulley64` 的 `mod.wasm` `.hmod`（无需重编 HAP 或重签名）；已实测将 `zoom-3.0.3.hmod` 编译为 `zoom-ohos.hmod`（`3,802,020` 字节）。
    - **真机实测通过**：`horizon-mods/` 仅保留 `zoom-ohos.hmod` 启动，首次构建 `.horizon-cache/mod-content/446f6d6658311437` 覆盖层耗时约 `30s`（后续启动复用缓存），游戏稳定运行于标题页与世界内 **`88 fps`（`frame 11.3 ms`）**，零崩溃、零 `PROT_EXEC` / `Permission denied`。截图：[v3_zoom_title2.jpeg](file:///D:/horizon-ohos/docs/v3_zoom_title2.jpeg)、[v3_options.jpeg](file:///D:/horizon-ohos/docs/v3_options.jpeg)。
  - **本地 Client ID 隔离固化、Microsoft 设备码实测、自动转码编译服务与缓存清理（Mate 80 Pro Max 实测）**：
    - **开源与隐私隔离（[.gitignore](file:///D:/horizon-ohos/.gitignore)、[app/.gitignore](file:///D:/horizon-ohos/app/.gitignore)）**：排除全部证书/密钥/Profile（`*.p12`、`*.cer`、`*.p7b`、`*.csr`、`*.jks`、`*.keystore`、`app/signing/`、`app/build-profile.json5`、`*.local.*`、`rawfile/msa_client_id.local.txt`、`rawfile/horizon-wasm-std.wasm` 与 `upstream/horizon/target/`）；用户的 Azure Client ID 仅存于 gitignored 的 `rawfile/msa_client_id.local.txt`，源码零硬编码。
    - **自动注入与真实 OAuth 设备码验证**：`EntryAbility.ensureLocalClientId()` 启动时自动写入沙盒 `msa_client_id.txt`（`36` 字节，开源构建缺省文件时静默跳过）。真机点击「使用 Microsoft 账号登录」成功向 Microsoft 实盘获取设备码（`复制授权码` / `打开网页授权` 均正常显示）；`login_with_xbox` 仍待 Mojang 审核通过该 ID。
    - **自动转码编译与仓库路由**：[build-wasm-hmod.py](file:///D:/horizon-ohos/tools/build-wasm-hmod.py) 升级为复用共享 `_active` 缓存目录；新增纯标准库 HTTP 服务 [wasm-build-server.py](file:///D:/horizon-ohos/tools/wasm-build-server.py)（`/health`、`/build` 按 SHA-256 缓存编译结果并拦截 `[[native.mixin]]` / `http` / `websocket`）。[HorizonRegistryService.ets](file:///D:/horizon-ohos/app/entry/src/main/ets/services/HorizonRegistryService.ets) 与 `Index.ets` 已接入可选「Wasm 自动转码编译服务」（支持 `hdc rport tcp:8787 tcp:8787`），配置后官方仓库的 `mod` 与纯 `mod_api` `native-mod` 点击即可自动编译并免重签导入启用；同时补齐 `GameDataStore.listMods()` 真实清单 `id` 缓存（`.mod-ids.json`）与「存储与缓存清理」卡片（真机实时统计 `668.9 MB`）。
  - **开源仓库创建、Client ID 只读固化、三色兼容徽章与 GitHub 托管 Wasm 编译流水线**：
    - 已创建并推送公开仓库 `https://github.com/ks-lm-kf/horizon-ohos`（`LGPL-3.0-or-later`，采用 `port/UPSTREAM_COMMIT` + `port/patches/upstream-horizon.patch` + `port/crates/horizon-ohos` + `port/third_party/winit`；已校验排除全部证书、密钥、`app/build-profile.json5`、`rawfile/msa_client_id.local.txt`、`rawfile/horizon-wasm-std.wasm`、`app/entry/libs/` 与 `upstream/`）。
    - 设置页按要求移除 `Azure 应用 (Client) ID` 输入框与 `保存` 按钮，改为只读构建期注入，并保留多账号快速切换与添加其他微软账号入口（真机截图 `v4_settings.jpeg`；先前 `media_1797777259875_3daf241b.jpg` 已确认 OAuth/Xbox/XSTS 全链路打通，仅 Mojang `login_with_xbox` 返回 HTTP 403 等待审核）。
    - 官方仓库默认读取 `https://github.com/ks-lm-kf/horizon-ohos/releases/download/wasm-mods-v1/ohos-wasm-index.json`（设置页支持自定义修改与恢复默认），卡片按三色标识状态：绿色（可用）、黄色（待编译）、红色（暂不支持）；原「原生(桌面)」标签改为「源码模组」（真机截图 `v4_store2.jpeg`）。
    - 已上线 `.github/workflows/build-wasm-mods.yml` 与 `tools/build_ohos_wasm_registry.py`，在 GitHub Actions（`ubuntu-latest`）自动编译纯 `mod_api` 模组并发布至 Release `wasm-mods-v1`。三轮批次（`50639221675` / `50641054178` / `50643084036`）全部成功，`374` 个官方项目已全量扫描完成（`queued: 0`）：`ready: 233`（含 **`156` 个预编译 `hosted_wasm` `.hmod`**：`129` 个 `native-mod` + `27` 个 `mod`，以及 `47` 个纯内容 `mod`、`17` 个 `shader`、`4` 个 `shaderpack`、`6` 个 `resourcepack`、`3` 个 `datapack`）、`unsupported: 57`（`[[native.mixin]]` 等）、`needs_build: 84`（`80` 个 `native-mod` + `4` 个 `mod`，为 API 漂移或资源校验失败）。
  - **桌面端启动器功能补齐（纯 ArkTS 编译验证通过，待实机回归）**：
    - **GitHub Release 直连来源（[GitHubModsService.ets](file:///D:/horizon-ohos/app/entry/src/main/ets/services/GitHubModsService.ets)）**：在「模组 -> 浏览」新增 `GitHub Release` 入口，支持输入 `owner/repo` 或 Release 链接解析 `.hmod` / `.hshader` / `.zip` 附件，限制 `github.com` / `objects.githubusercontent.com` / `release-assets.githubusercontent.com` 域名白名单，输出 SHA-256 前缀并原子落盘启用（提示第三方未经官方审核）。
    - **CurseForge 可选来源（[CurseForgeService.ets](file:///D:/horizon-ohos/app/entry/src/main/ets/services/CurseForgeService.ets)）**：在「设置」新增可选 `CurseForge API Key` 输入卡（仅保存在本机沙盒 `curseforge_api_key.txt`，源码零硬编码），在「浏览」支持检索与下载资源包 / 光影 / 数据包（`edge.forgecdn.net` / `mediafilez.forgecdn.net` 白名单）。
    - **实例导出（[GameDataStore.ets](file:///D:/horizon-ohos/app/entry/src/main/ets/services/GameDataStore.ets)）**：在「开始 -> 管理实例」新增「导出当前实例 (.zip)」，收集 `options.txt`、`horizon-graphics.txt`、`horizon-mods.txt`、`horizon.txt`、`horizon-touch.json`、`servers.dat`、`mobile_preset.txt` 以及 `horizon-mods/`、`resourcepacks/`、`shaderpacks/`、`saves/`（自动排除 `.horizon-cache`、`backups`、`logs`、`crash-reports`、`session.lock`、`*.part`、`msa_*` 与 `curseforge_api_key*`），写入 `instance.json` 后压缩并调用 `DocumentViewPicker.save()`（取消则保留在 `horizon/exports/`）。
    - **启动器外观主题切换**：新增 `Horizon 暗紫`、`OLED 纯黑`、`Nord 冰蓝`、`Forest 苔绿` 4 套主题（后两者参考上游 `launcher/src/themes.rs`），`Index.ets` 已全量改为响应式主题方法读取并持久化至 `theme.txt`。
    - **构建验证**：`hvigorw assembleHap --no-daemon` 通过，ArkTS 0 错误、0 警告。
  - **无线实机验证（`10.141.14.217:44149`，Mate 80 Pro Max）**：
    - 无线覆盖安装保留既有 `26.3` 资源、`2` 个世界存档与 `zoom-ohos.hmod`。
    - 实测发现 `fetchHostedWasmMap` 原 `connectTimeout: 10000` 在直连 GitHub 握手慢时触发 `CURLcode 28 / errCode 2300028`（`10002.790 ms`）并静默回退为空表（且 `JSON.stringify(Error)` 输出 `{}`）。已修复 [HorizonRegistryService.ets](file:///D:/horizon-ohos/app/entry/src/main/ets/services/HorizonRegistryService.ets) 为 `connectTimeout: 30000`、`readTimeout: 60000`、自动重试 1 次、真实错误消息日志及持久化缓存 `horizon/ohos-wasm-index.json`。
    - 复测日志确认 `Loaded hosted Wasm index (live): 374 entries`（实际握手 `15325.607 ms`、总耗时 `19258.798 ms`、`HTTP 200`、`182,651` 字节）；「源码模组」已准确亮出绿色 `可用·Wasm` + `安装`（`Bridging Mod`、`Dynamic FPS`、`AppleSkin (Horizon)`、`Artifacts`、`Living Camera`、`I'm Fast`、`First Person Body`、`ukus_armor_hud` 等）与红色 `暂不支持`（`Minimap`、`Freecam+`、`Do a Barrel Roll`、`Universal Viewer`、`Spider-Man` 等），截图 `v5_green_wasm.jpeg`。
    - 设置页与实例管理核验通过：Microsoft 正版账号卡片保持只读无输入框无保存按钮；`CurseForge API Key（可选）`、4 套主题即时切换（`v5_nord.jpeg`）、`浏览` 四来源按钮与 `导出当前实例 (.zip)` 均正常显示。
- **剩余待实机手测项**：
  - 点击绿色 `可用·Wasm` 模组一键下载校验并进世界试跑（如 `AppleSkin (Horizon)` / `Bridging Mod` / `Living Camera`）。
  - `浏览 -> GitHub Release` 解析安装、可选 CurseForge 自备 Key 检索、导出当前实例 `.zip` 保存校验、真实 `.mrpack` 导入。
  - 待 Mojang 审核通过 Client ID 后复测正版账号 `login_with_xbox` 与官方下载。
- **仍需外部条件或后续迭代的真实缺口**：
  - 用户 Azure Client ID 尚待 Mojang 审核通过，审核后方可验证 `login_with_xbox` 返回 200 获取正版档案与进服。
  - 含 `[[native.mixin]]` 与 Java `.jar` `.class` 字节码暂按要求搁置。
  - 尚未对齐项：应用内衣柜/商店（`wardrobe` / `shop`）、`horizon-server` 守护进程、桌面级 `Tailscale` VPN 守护与 `x86_64` `.so` 同步。
