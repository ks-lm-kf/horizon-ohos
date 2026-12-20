mod auth;
mod mojang_dl;
mod ohaudio;
mod port_pack;
mod registry;
mod resources_import;
mod tls_pool;

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex, Once};

use horizon_client::entry::{self, CodeRuntime};
use horizon_client::menu_style::{
    Fonts, MenuStyle, Motion, OverlayColours, SettingsColours, Sizes, Surfaces,
};
use horizon_mod_package::runtime::Runtime;
use horizon_theme as theme;
use winit::platform::ohos::{self, OhosTouchPhase};

#[link(name = "hilog_ndk.z")]
unsafe extern "C" {
    fn OH_LOG_Print(
        log_type: c_int,
        level: c_int,
        domain: u32,
        tag: *const c_char,
        fmt: *const c_char,
        ...
    ) -> c_int;
}

const LOG_APP: c_int = 0;
const LOG_DEBUG: c_int = 3;
const LOG_INFO: c_int = 4;
pub(crate) const LOG_WARN: c_int = 5;
const LOG_ERROR: c_int = 6;
const LOG_DOMAIN: u32 = 0x1234;

pub(crate) fn hilog_raw(level: c_int, msg: &str) {
    let tag = c"Horizon";
    let fmt = c"%{public}s";
    for chunk in msg.as_bytes().chunks(900) {
        let s = String::from_utf8_lossy(chunk).replace('\0', " ");
        if let Ok(cmsg) = CString::new(s) {
            unsafe {
                let _ = OH_LOG_Print(
                    LOG_APP,
                    level,
                    LOG_DOMAIN,
                    tag.as_ptr(),
                    fmt.as_ptr(),
                    cmsg.as_ptr(),
                );
            }
        }
    }
}

struct HilogLogger;

impl log::Log for HilogLogger {
    fn enabled(&self, metadata: &log::Metadata<'_>) -> bool {
        metadata.level() <= log::Level::Info
    }

    fn log(&self, record: &log::Record<'_>) {
        if !self.enabled(record.metadata()) {
            return;
        }
        let level = match record.level() {
            log::Level::Error => LOG_ERROR,
            log::Level::Warn => LOG_WARN,
            log::Level::Info => LOG_INFO,
            log::Level::Debug | log::Level::Trace => LOG_DEBUG,
        };
        hilog_raw(level, &format!("[{}] {}", record.target(), record.args()));
    }

    fn flush(&self) {}
}

static INIT_LOG: Once = Once::new();
static STARTED: AtomicBool = AtomicBool::new(false);
static STATUS: LazyLock<Mutex<String>> = LazyLock::new(|| Mutex::new(String::from("idle")));

fn set_status(text: impl Into<String>) {
    let text = text.into();
    hilog_raw(LOG_INFO, &format!("STATUS: {text}"));
    if let Ok(mut guard) = STATUS.lock() {
        *guard = text;
    }
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

fn files_dir_from_ptr(ptr: *const c_char) -> PathBuf {
    let s = cstr_to_string(ptr);
    if s.is_empty() {
        PathBuf::from("/data/storage/el2/base/haps/entry/files")
    } else {
        PathBuf::from(s)
    }
}

fn copy_str_to_buf(text: &str, buf: *mut c_char, buf_len: usize) -> usize {
    if buf.is_null() || buf_len == 0 {
        return 0;
    }
    let bytes = text.as_bytes();
    let copy_len = bytes.len().min(buf_len - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf.cast::<u8>(), copy_len);
        *buf.add(copy_len) = 0;
    }
    copy_len
}

fn init_logging_and_panic_hook() {
    INIT_LOG.call_once(|| {
        let _ = log::set_logger(&HilogLogger);
        log::set_max_level(log::LevelFilter::Info);
        std::panic::set_hook(Box::new(|info| {
            hilog_raw(LOG_ERROR, &format!("RUST PANIC: {info}"));
            set_status(format!("PANIC: {info}"));
        }));
    });
}

fn install_menu_look() {
    let (blocks, dark) = (theme::BLOCKS_DARK, theme::DARK);
    horizon_client::menu_style::install(MenuStyle {
        settings: SettingsColours {
            page: blocks.page,
            ink: blocks.ink,
            ink_soft: blocks.ink_soft,
            muted: blocks.muted,
            outline: blocks.outline,
            accent: blocks.accent,
            face: blocks.face,
            face_hover: 0x6a50e6,
            success: blocks.success,
            warn: blocks.warn,
            danger: blocks.danger,
        },
        overlay: OverlayColours {
            page: dark.page,
            backdrop_muted: theme::BACKDROP_MUTED,
            ink: dark.ink,
            ink_soft: dark.ink_soft,
            rule: dark.rule,
            accent: dark.accent,
            on_accent: dark.on_accent,
            lit: theme::night::NIGHT.accent,
            lit_edge: theme::night::NIGHT.accent_hi,
        },
        sizes: Sizes {
            caption: theme::CAPTION.px,
            label: theme::LABEL.px,
            ui: theme::UI.px,
            body: theme::BODY.px,
            title: theme::TITLE.px,
            display: theme::DISPLAY.px,
            micro: theme::MICRO.px,
            radius: theme::RADIUS,
            radius_plate: theme::RADIUS_PLATE,
            control_large: theme::CONTROL_LARGE,
        },
        fonts: Some(Fonts {
            regular: theme::fonts::GEIST_REGULAR,
            medium: theme::fonts::GEIST_MEDIUM,
            semibold: theme::fonts::GEIST_SEMIBOLD,
            mono: theme::fonts::GEIST_MONO,
        }),
        surfaces: Surfaces::Flat,
        motion: Motion {
            ms: theme::MOVE.ms,
            curve: theme::MOVE.curve,
        },
    });
}

pub(crate) fn resolve_game_dir(home_dir: &std::path::Path) -> (String, PathBuf) {
    let raw = std::fs::read_to_string(home_dir.join("selected_instance.txt")).unwrap_or_default();
    let id = raw.trim();
    let valid = !id.is_empty()
        && id != "default"
        && id.len() <= 48
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if valid {
        (id.to_owned(), home_dir.join("instances").join(id))
    } else {
        (String::from("default"), home_dir.join("game"))
    }
}

pub(crate) fn ensure_mobile_defaults(
    home_dir: &std::path::Path,
    instance_id: &str,
    game_dir: &std::path::Path,
) {
    let gfx_path = game_dir.join("horizon-graphics.txt");
    if !gfx_path.exists() {
        let workers = std::thread::available_parallelism()
            .map(|n| n.get().clamp(2, 4))
            .unwrap_or(4);
        let contents = format!(
            "preset:custom\n\
lodDistance:48\n\
farDetail:reduced\n\
caveCulling:true\n\
entityCulling:async\n\
particleCulling:async\n\
leafCulling:off\n\
opaqueIce:false\n\
sky:true\n\
fog:true\n\
weather:true\n\
animatedTextures:true\n\
ditherCutoutMips:true\n\
presentMode:mailbox\n\
framePacing:efficient\n\
workers:{workers}\n\
overlay:fps\n\
resolutionScale:85\n\
dynamicResolution:false\n\
targetFps:90\n\
fxaa:false\n\
taa:false\n\
upscaling:native\n\
hdr:false\n\
batteryMode:false\n\
msaa4x:false\n\
gpuCulling:auto\n\
graphicsApi:vulkan\n"
        );
        if let Err(err) = std::fs::write(&gfx_path, contents) {
            hilog_raw(LOG_WARN, &format!("Failed writing default horizon-graphics.txt: {err}"));
        } else {
            hilog_raw(
                LOG_INFO,
                &format!("Applied OHOS first-run mobile graphics defaults (workers={workers}, lod=48, scale=85%, hdr=false)"),
            );
            let _ = std::fs::write(game_dir.join("mobile_preset.txt"), "balanced");
            if instance_id == "default" {
                let _ = std::fs::write(home_dir.join("mobile_preset.txt"), "balanced");
            }
        }
    }

    let opt_path = game_dir.join("options.txt");
    if !opt_path.exists() {
        let contents = "lang:zh_cn\n\
renderDistance:12\n\
simulationDistance:8\n\
biomeBlendRadius:1\n\
entityDistanceScaling:1.0\n\
enableVsync:false\n\
maxFps:90\n\
resourcePacks:[\"vanilla\"]\n";
        if let Err(err) = std::fs::write(&opt_path, contents) {
            hilog_raw(LOG_WARN, &format!("Failed writing default options.txt: {err}"));
        } else {
            hilog_raw(LOG_INFO, "Applied OHOS first-run mobile options.txt defaults (zh_cn, rd=12, sim=8, maxFps=60)");
        }
    }
}

fn run_engine(files_dir: PathBuf) {
    let home_dir = files_dir.join("horizon");
    let (instance_id, game_dir) = resolve_game_dir(&home_dir);
    let resources_dir = home_dir.join("resources").join("26.3");

    for dir in [&home_dir, &game_dir, &resources_dir] {
        if let Err(err) = std::fs::create_dir_all(dir) {
            set_status(format!("ERR mkdir {}: {err}", dir.display()));
            return;
        }
    }
    ensure_mobile_defaults(&home_dir, &instance_id, &game_dir);

    let (active_tls, peak_tls) = tls_pool::stats();
    hilog_raw(
        LOG_INFO,
        &format!(
            "Starting Horizon engine: instance={instance_id} home={} game={} resources={} (tls_keys active={active_tls} peak={peak_tls})",
            home_dir.display(),
            game_dir.display(),
            resources_dir.display()
        ),
    );
    set_status("starting");

    install_menu_look();
    horizon_chunk_native::install();
    if let Err(error) = mod_api::__private::initialize() {
        set_status(format!("ERR mod_api init: {error}"));
        return;
    }
    if let Err(error) = horizon_engine_slots::install_platform(horizon_engine_slots::Platform {
        install_packages: mod_api::__private::install_packages,
        install_registration_data: mod_api::__private::install_registration_data,
        install_parts: mod_api::__private::install_parts,
        profiler_is_enabled: mod_api::__private::profiler::is_enabled,
        profiler_start: mod_api::__private::profiler::start,
        profiler_stop: mod_api::__private::profiler::stop,
        profiler_summary: mod_api::__private::profiler::summary,
        profiler_firefox_profile: mod_api::__private::profiler::firefox_profile,
        profiler_rotate: mod_api::__private::profiler::rotate,
        profiler_trace_set: mod_api::__private::profiler::trace_set,
        profiler_trace_take: mod_api::__private::profiler::trace_take,
        profiler_set_turn: mod_api::__private::profiler::set_turn,
    }) {
        set_status(format!("ERR platform socket: {error}"));
        return;
    }
    mod_render::render::install();
    horizon_antidupe::install();
    horizon_chat_filter::install();
    horizon_client_render::audio::install_ohos_audio(
        |cb, _rate, _channels| ohaudio::open(cb),
        ohaudio::SAMPLE_RATE,
        ohaudio::CHANNELS,
    );
    auth::load_client_id_from_dir(&home_dir);

    let api_override = std::fs::read_to_string(home_dir.join("graphics_api.txt"))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());

    // Register Play with Friends (`friend:<code>` invite-code tunnel, STUN, UPnP/NAT-PMP/PCP,
    // SPAKE2/ChaCha20-Poly1305 encrypted P2P + optional horizon-relay short codes).
    if let Err(err) = horizon_platform::hooks::register(&horizon_friends::game::HOOKS) {
        hilog_raw(LOG_WARN, &format!("Play with Friends hook registration skipped: {err}"));
    }

    let wasm_std_path = home_dir.join("horizon-wasm-std.wasm");
    // SAFETY: called once on the dedicated engine thread before spawning game workers.
    unsafe {
        std::env::set_var("HOME", &home_dir);
        std::env::set_var("XDG_CONFIG_HOME", home_dir.join("config"));
        std::env::set_var("XDG_DATA_HOME", home_dir.join("data"));
        std::env::set_var("XDG_CACHE_HOME", home_dir.join("cache"));
        if wasm_std_path.exists() {
            std::env::set_var("HORIZON_WASM_STD_PATH", &wasm_std_path);
        }
        if let Some(api) = api_override.as_deref() {
            hilog_raw(LOG_INFO, &format!("HORIZON_GRAPHICS_API override: {api}"));
            std::env::set_var("HORIZON_GRAPHICS_API", api);
        }
    }

    let mut cmd = Command::new("horizon-ohos");
    cmd.arg("--home")
        .arg(&home_dir)
        .arg("--game-dir")
        .arg(&game_dir)
        .arg("--resources")
        .arg(&resources_dir);

    if let Some(session_path) = auth::write_session_file(&home_dir) {
        hilog_raw(LOG_INFO, "Passing read-once MSA session file to horizon-client");
        cmd.arg("--session-file").arg(session_path);
    }

    let startup = match entry::prepare_for_command(&cmd) {
        Ok(Some(s)) => s,
        Ok(None) => {
            let (active_tls, peak_tls) = tls_pool::stats();
    hilog_raw(LOG_INFO, &format!("Horizon engine exited (tls_keys active={active_tls} peak={peak_tls})"));
    set_status("exited");
            return;
        }
        Err(err) => {
            set_status(format!("ERR prepare: {err}"));
            return;
        }
    };

    let code = CodeRuntime {
        initialize: horizon_mod_wasm::initialize,
        refusal: |id| horizon_mod_wasm::refusal(id).map(|why| format!("{why:?}")),
        startup_refused: |id| horizon_mod_wasm::refusal(id).is_some(),
    };

    set_status("running");
    let player_dir_for_wasm = game_dir.clone();
    entry::start(
        Runtime::default(),
        move |_runtime, launch| {
            let (wasm, packages) = horizon_mod_wasm::load_installed(launch, &player_dir_for_wasm);
            if !wasm.refused.is_empty() {
                for (id, why) in &wasm.refused {
                    hilog_raw(LOG_WARN, &format!("Wasm mod {id} refused: {why:?}"));
                }
            }
            if !wasm.mods.is_empty() {
                hilog_raw(
                    LOG_INFO,
                    &format!("Loaded {} sandboxed Pulley64 wasm mod(s)", wasm.mods.len()),
                );
                mod_api::__private::install(wasm.mods.into());
            }
            (packages, ())
        },
        code,
        startup,
    );
    let (active_tls, peak_tls) = tls_pool::stats();
    hilog_raw(LOG_INFO, &format!("Horizon engine exited (tls_keys active={active_tls} peak={peak_tls})"));
    set_status("exited");
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_start(files_dir_ptr: *const c_char) -> i32 {
    init_logging_and_panic_hook();
    if STARTED.swap(true, Ordering::SeqCst) {
        hilog_raw(LOG_INFO, "horizon_ohos_start: already started");
        return 0;
    }
    let files_dir = files_dir_from_ptr(files_dir_ptr);

    let spawned = horizon_guest_stack::builder()
        .name("HorizonMain".into())
        .spawn(move || {
            match horizon_guest_stack::check_current() {
                Ok(()) => hilog_raw(
                    LOG_INFO,
                    &format!(
                        "HorizonMain guest stack ready ({} KiB)",
                        (horizon_guest_stack::GUEST_STACK_BYTES
                            + horizon_guest_stack::HOST_HEADROOM)
                            / 1024
                    ),
                ),
                Err(err) => hilog_raw(LOG_WARN, &format!("HorizonMain stack check: {err}")),
            }
            run_engine(files_dir);
        });

    match spawned {
        Ok(_) => 0,
        Err(err) => {
            STARTED.store(false, Ordering::SeqCst);
            set_status(format!("ERR spawn: {err}"));
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_surface_created(
    native_window: *mut c_void,
    width: u64,
    height: u64,
    scale_factor: f64,
) {
    init_logging_and_panic_hook();
    hilog_raw(
        LOG_INFO,
        &format!("surface_created: {width}x{height} scale={scale_factor:.2} ptr={native_window:p}"),
    );
    unsafe {
        ohos::set_surface(native_window, width as u32, height as u32, scale_factor);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_surface_changed(
    native_window: *mut c_void,
    width: u64,
    height: u64,
    scale_factor: f64,
) {
    unsafe {
        ohos::resize_surface(native_window, width as u32, height as u32, scale_factor);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_surface_destroyed() {
    hilog_raw(LOG_INFO, "surface_destroyed");
    ohos::clear_surface();
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_touch(event_type: i32, pointer_id: i32, x: f32, y: f32) {
    let phase = match event_type {
        0 => OhosTouchPhase::Down,
        1 => OhosTouchPhase::Up,
        2 => OhosTouchPhase::Move,
        _ => OhosTouchPhase::Cancel,
    };
    ohos::push_touch(phase, pointer_id as u64, f64::from(x), f64::from(y));
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_focus(focused: i32) {
    ohos::set_focus(focused != 0);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_request_exit() {
    ohos::request_exit();
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_get_status(buf: *mut c_char, buf_len: usize) -> usize {
    let text = STATUS
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| String::from("lock_err"));
    copy_str_to_buf(&text, buf, buf_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_set_client_id(
    files_dir_ptr: *const c_char,
    client_id_ptr: *const c_char,
) {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let client_id = cstr_to_string(client_id_ptr);
    let _ = std::fs::create_dir_all(&home_dir);
    let path = home_dir.join("msa_client_id.txt");
    if client_id.trim().is_empty() {
        let _ = std::fs::remove_file(&path);
    } else {
        let _ = std::fs::write(&path, client_id.trim());
    }
    auth::set_client_id(client_id);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_start(files_dir_ptr: *const c_char) {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let _ = std::fs::create_dir_all(&home_dir);
    auth::start_device_code_flow(home_dir);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_cancel() {
    auth::cancel();
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_sign_out() {
    auth::sign_out();
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_restore(
    files_dir_ptr: *const c_char,
    profile_json_ptr: *const c_char,
    secrets_json_ptr: *const c_char,
) {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let profile_json = cstr_to_string(profile_json_ptr);
    let secrets_json = cstr_to_string(secrets_json_ptr);
    auth::restore_from_store(&profile_json, &secrets_json, home_dir);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_get_state(buf: *mut c_char, buf_len: usize) -> usize {
    init_logging_and_panic_hook();
    let text = auth::get_state_json();
    copy_str_to_buf(&text, buf, buf_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_auth_take_secrets(buf: *mut c_char, buf_len: usize) -> usize {
    let text = auth::take_pending_secrets_json();
    copy_str_to_buf(&text, buf, buf_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_dl_start(files_dir_ptr: *const c_char) -> i32 {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let _ = std::fs::create_dir_all(&home_dir);
    mojang_dl::start(home_dir)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_dl_cancel() {
    mojang_dl::cancel();
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_mouse_motion(dx: f64, dy: f64) {
    ohos::push_mouse_motion(dx, dy);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_mouse_button(button: i32, pressed: i32) {
    let btn = match button {
        0 => ohos::OhosMouseButton::Left,
        1 => ohos::OhosMouseButton::Right,
        2 => ohos::OhosMouseButton::Middle,
        3 => ohos::OhosMouseButton::Back,
        _ => ohos::OhosMouseButton::Forward,
    };
    ohos::push_mouse_button(btn, pressed != 0);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_key(code: i32, pressed: i32) {
    use winit::keyboard::{Key, KeyCode, NamedKey};
    let (physical, logical) = match code {
        1 => (KeyCode::KeyW, Key::Character("w".into())),
        2 => (KeyCode::KeyA, Key::Character("a".into())),
        3 => (KeyCode::KeyS, Key::Character("s".into())),
        4 => (KeyCode::KeyD, Key::Character("d".into())),
        5 => (KeyCode::Space, Key::Named(NamedKey::Space)),
        6 => (KeyCode::ShiftLeft, Key::Named(NamedKey::Shift)),
        7 => (KeyCode::ControlLeft, Key::Named(NamedKey::Control)),
        8 => (KeyCode::KeyE, Key::Character("e".into())),
        9 => (KeyCode::Escape, Key::Named(NamedKey::Escape)),
        10 => (KeyCode::KeyQ, Key::Character("q".into())),
        11 => (KeyCode::KeyF, Key::Character("f".into())),
        12 => (KeyCode::F5, Key::Named(NamedKey::F5)),
        13 => (KeyCode::F3, Key::Named(NamedKey::F3)),
        14 => (KeyCode::KeyT, Key::Character("t".into())),
        15 => (KeyCode::Enter, Key::Named(NamedKey::Enter)),
        16 => (KeyCode::Backspace, Key::Named(NamedKey::Backspace)),
        21 => (KeyCode::Digit1, Key::Character("1".into())),
        22 => (KeyCode::Digit2, Key::Character("2".into())),
        23 => (KeyCode::Digit3, Key::Character("3".into())),
        24 => (KeyCode::Digit4, Key::Character("4".into())),
        25 => (KeyCode::Digit5, Key::Character("5".into())),
        26 => (KeyCode::Digit6, Key::Character("6".into())),
        27 => (KeyCode::Digit7, Key::Character("7".into())),
        28 => (KeyCode::Digit8, Key::Character("8".into())),
        29 => (KeyCode::Digit9, Key::Character("9".into())),
        _ => return,
    };
    ohos::push_key(physical, logical, pressed != 0, false, None);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_text(text_ptr: *const c_char) {
    let text = cstr_to_string(text_ptr);
    if !text.is_empty() {
        ohos::push_text(text);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_ime_wanted() -> i32 {
    i32::from(ohos::is_ime_allowed())
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_keyboard_height(height_px: u32) {
    ohos::set_keyboard_height_px(height_px);
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_import_resources_zip(
    files_dir_ptr: *const c_char,
    zip_path_ptr: *const c_char,
) -> i32 {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let zip_path = PathBuf::from(cstr_to_string(zip_path_ptr));
    resources_import::start_import_zip(home_dir, zip_path)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_import_get_state(buf: *mut c_char, buf_len: usize) -> usize {
    let text = resources_import::get_state_json();
    copy_str_to_buf(&text, buf, buf_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_dl_get_state(
    files_dir_ptr: *const c_char,
    buf: *mut c_char,
    buf_len: usize,
) -> usize {
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let text = mojang_dl::get_state_json(&home_dir);
    copy_str_to_buf(&text, buf, buf_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_registry_sync(files_dir_ptr: *const c_char) -> i32 {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    registry::start_sync(home_dir)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_registry_get_state(buf: *mut c_char, buf_len: usize) -> usize {
    let text = registry::get_state_json();
    copy_str_to_buf(&text, buf, buf_len)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_port_jar(
    files_dir_ptr: *const c_char,
    jar_path_ptr: *const c_char,
) -> i32 {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let jar_path = PathBuf::from(cstr_to_string(jar_path_ptr));
    port_pack::start_port_jar(home_dir, jar_path)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_import_mrpack(
    files_dir_ptr: *const c_char,
    mrpack_path_ptr: *const c_char,
) -> i32 {
    init_logging_and_panic_hook();
    let home_dir = files_dir_from_ptr(files_dir_ptr).join("horizon");
    let mrpack_path = PathBuf::from(cstr_to_string(mrpack_path_ptr));
    port_pack::start_import_mrpack(home_dir, mrpack_path)
}

#[unsafe(no_mangle)]
pub extern "C" fn horizon_ohos_port_get_state(buf: *mut c_char, buf_len: usize) -> usize {
    let text = port_pack::get_state_json();
    copy_str_to_buf(&text, buf, buf_len)
}
