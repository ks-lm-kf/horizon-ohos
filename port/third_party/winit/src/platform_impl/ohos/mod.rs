#![cfg(target_env = "ohos")]

use std::collections::VecDeque;
use std::ffi::c_void;
use std::fmt::{self, Display, Formatter};
use std::sync::{Arc, Condvar, LazyLock, Mutex};

use smol_str::SmolStr;

use crate::dpi::{PhysicalPosition, PhysicalSize};
use crate::keyboard::{Key, KeyCode};
use crate::platform::ohos::{OhosMouseButton, OhosTouchPhase};

pub(crate) use self::event_loop::{ActiveEventLoop, EventLoop, EventLoopProxy, OwnedDisplayHandle};
mod event_loop;

pub use self::window::Window;
mod window;

#[derive(Clone, Debug)]
pub(crate) enum OhosEvent {
    SurfaceCreated {
        native_window: usize,
        width: u32,
        height: u32,
        scale_factor: f64,
    },
    SurfaceChanged {
        native_window: usize,
        width: u32,
        height: u32,
        scale_factor: f64,
    },
    SurfaceDestroyed,
    Touch {
        phase: OhosTouchPhase,
        id: u64,
        x: f64,
        y: f64,
    },
    MouseMotion {
        dx: f64,
        dy: f64,
    },
    CursorMoved {
        x: f64,
        y: f64,
    },
    MouseButton {
        button: OhosMouseButton,
        pressed: bool,
    },
    Key {
        physical: KeyCode,
        logical: Key,
        pressed: bool,
        repeat: bool,
        text: Option<SmolStr>,
    },
    Text(String),
    Focus(bool),
    Redraw,
    Wake,
    Exit,
}

#[derive(Debug)]
pub(crate) struct OhosShared {
    pub(crate) native_window: usize,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) scale_factor: f64,
    pub(crate) focused: bool,
    pub(crate) ime_allowed: bool,
    pub(crate) keyboard_height_px: u32,
    pub(crate) redraw_pending: bool,
    pub(crate) events: VecDeque<OhosEvent>,
}

impl Default for OhosShared {
    fn default() -> Self {
        Self {
            native_window: 0,
            width: 1280,
            height: 720,
            scale_factor: 1.0,
            focused: true,
            ime_allowed: false,
            keyboard_height_px: 0,
            redraw_pending: false,
            events: VecDeque::new(),
        }
    }
}

pub(crate) struct OhosQueue {
    pub(crate) state: Mutex<OhosShared>,
    pub(crate) condvar: Condvar,
}

pub(crate) static OHOS_QUEUE: LazyLock<OhosQueue> = LazyLock::new(|| OhosQueue {
    state: Mutex::new(OhosShared::default()),
    condvar: Condvar::new(),
});

pub(crate) fn push_event(event: OhosEvent) {
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.events.push_back(event);
    OHOS_QUEUE.condvar.notify_all();
}

pub(crate) unsafe fn push_surface_created(
    native_window: *mut c_void,
    width: u32,
    height: u32,
    scale_factor: f64,
) {
    let ptr = native_window as usize;
    let w = width.max(1);
    let h = height.max(1);
    let sf = if scale_factor.is_finite() && scale_factor > 0.0 {
        scale_factor
    } else {
        1.0
    };
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.native_window = ptr;
    state.width = w;
    state.height = h;
    state.scale_factor = sf;
    state.events.push_back(OhosEvent::SurfaceCreated {
        native_window: ptr,
        width: w,
        height: h,
        scale_factor: sf,
    });
    OHOS_QUEUE.condvar.notify_all();
}

pub(crate) unsafe fn push_surface_changed(
    native_window: *mut c_void,
    width: u32,
    height: u32,
    scale_factor: f64,
) {
    let ptr = native_window as usize;
    let w = width.max(1);
    let h = height.max(1);
    let sf = if scale_factor.is_finite() && scale_factor > 0.0 {
        scale_factor
    } else {
        1.0
    };
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if ptr != 0 {
        state.native_window = ptr;
    }
    let current_ptr = state.native_window;
    state.width = w;
    state.height = h;
    state.scale_factor = sf;
    state.events.push_back(OhosEvent::SurfaceChanged {
        native_window: current_ptr,
        width: w,
        height: h,
        scale_factor: sf,
    });
    OHOS_QUEUE.condvar.notify_all();
}

pub(crate) fn push_surface_destroyed() {
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.native_window = 0;
    state.events.push_back(OhosEvent::SurfaceDestroyed);
    OHOS_QUEUE.condvar.notify_all();
}

pub(crate) fn push_touch_event(phase: OhosTouchPhase, id: u64, x: f64, y: f64) {
    push_event(OhosEvent::Touch { phase, id, x, y });
}

pub(crate) fn push_mouse_motion_event(dx: f64, dy: f64) {
    push_event(OhosEvent::MouseMotion { dx, dy });
}

pub(crate) fn push_cursor_moved_event(x: f64, y: f64) {
    push_event(OhosEvent::CursorMoved { x, y });
}

pub(crate) fn push_mouse_button_event(button: OhosMouseButton, pressed: bool) {
    push_event(OhosEvent::MouseButton { button, pressed });
}

pub(crate) fn push_key_event(
    physical: KeyCode,
    logical: Key,
    pressed: bool,
    repeat: bool,
    text: Option<String>,
) {
    push_event(OhosEvent::Key {
        physical,
        logical,
        pressed,
        repeat,
        text: text.map(SmolStr::from),
    });
}

pub(crate) fn push_text_event(text: String) {
    push_event(OhosEvent::Text(text));
}

pub(crate) fn push_focus_event(focused: bool) {
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.focused = focused;
    state.events.push_back(OhosEvent::Focus(focused));
    OHOS_QUEUE.condvar.notify_all();
}

pub(crate) fn push_exit_event() {
    push_event(OhosEvent::Exit);
}

pub(crate) fn push_redraw_event() {
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.redraw_pending = true;
    OHOS_QUEUE.condvar.notify_all();
}

pub(crate) fn set_ime_allowed(allowed: bool) {
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.ime_allowed = allowed;
}

pub(crate) fn is_ime_allowed() -> bool {
    OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .ime_allowed
}

pub(crate) fn set_keyboard_height_px(height_px: u32) {
    let mut state = OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    state.keyboard_height_px = height_px;
}

pub(crate) fn keyboard_height_px() -> u32 {
    OHOS_QUEUE
        .state
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .keyboard_height_px
}

#[derive(Default, Debug, Copy, Clone, PartialEq, Eq, Hash)]
pub(crate) struct PlatformSpecificEventLoopAttributes {}

#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct WindowId(pub(crate) u64);

impl WindowId {
    pub const fn dummy() -> Self {
        WindowId(u64::MAX)
    }
}

impl From<WindowId> for u64 {
    fn from(id: WindowId) -> Self {
        id.0
    }
}

impl From<u64> for WindowId {
    fn from(id: u64) -> Self {
        Self(id)
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct DeviceId;

impl DeviceId {
    pub const fn dummy() -> Self {
        DeviceId
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct PlatformSpecificWindowAttributes;

#[derive(Clone, Debug)]
pub struct OsError(Arc<String>);

impl OsError {
    pub(crate) fn new(msg: impl Into<String>) -> Self {
        Self(Arc::new(msg.into()))
    }
}

impl Display for OsError {
    fn fmt(&self, fmt: &mut Formatter<'_>) -> Result<(), fmt::Error> {
        fmt.write_str(&self.0)
    }
}

pub(crate) use crate::cursor::{
    NoCustomCursor as PlatformCustomCursor, NoCustomCursor as PlatformCustomCursorSource,
};
pub(crate) use crate::icon::NoIcon as PlatformIcon;

#[derive(Clone, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct MonitorHandle;

impl MonitorHandle {
    pub fn name(&self) -> Option<String> {
        Some("HarmonyOS Display".to_owned())
    }

    pub fn size(&self) -> PhysicalSize<u32> {
        let state = OHOS_QUEUE
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        PhysicalSize::new(state.width, state.height)
    }

    pub fn position(&self) -> PhysicalPosition<i32> {
        (0, 0).into()
    }

    pub fn scale_factor(&self) -> f64 {
        let state = OHOS_QUEUE
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.scale_factor
    }

    pub fn refresh_rate_millihertz(&self) -> Option<u32> {
        Some(60_000)
    }

    pub fn video_modes(&self) -> impl Iterator<Item = VideoModeHandle> {
        let size = self.size().into();
        std::iter::once(VideoModeHandle {
            size,
            bit_depth: 32,
            refresh_rate_millihertz: 60_000,
            monitor: self.clone(),
        })
    }
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
pub struct VideoModeHandle {
    size: (u32, u32),
    bit_depth: u16,
    refresh_rate_millihertz: u32,
    monitor: MonitorHandle,
}

impl VideoModeHandle {
    pub fn size(&self) -> PhysicalSize<u32> {
        self.size.into()
    }

    pub fn bit_depth(&self) -> u16 {
        self.bit_depth
    }

    pub fn refresh_rate_millihertz(&self) -> u32 {
        self.refresh_rate_millihertz
    }

    pub fn monitor(&self) -> MonitorHandle {
        self.monitor.clone()
    }
}

#[derive(Debug, Clone, Eq, PartialEq, Hash)]
pub struct KeyEventExtra {
    pub key_without_modifiers: Key,
    pub text_with_all_modifiers: Option<SmolStr>,
}
