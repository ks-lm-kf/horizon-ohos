use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Mutex;

use crate::cursor::Cursor;
use crate::dpi::{PhysicalPosition, PhysicalSize, Position, Size};
use crate::error::{ExternalError, NotSupportedError, OsError as RootOsError};
use crate::platform_impl::Fullscreen;
use crate::window::{
    CursorGrabMode, ImePurpose, ResizeDirection, Theme, UserAttentionType, WindowAttributes,
    WindowButtons, WindowLevel,
};

use super::{push_redraw_event, ActiveEventLoop, MonitorHandle, WindowId, OHOS_QUEUE};

pub struct Window {
    id: WindowId,
    title: Mutex<String>,
}

impl Window {
    pub(crate) fn new(
        _el: &ActiveEventLoop,
        attrs: WindowAttributes,
    ) -> Result<Self, RootOsError> {
        Ok(Self {
            id: WindowId(1),
            title: Mutex::new(attrs.title),
        })
    }

    pub fn id(&self) -> WindowId {
        self.id
    }

    pub fn primary_monitor(&self) -> Option<MonitorHandle> {
        Some(MonitorHandle)
    }

    pub fn available_monitors(&self) -> impl Iterator<Item = MonitorHandle> {
        std::iter::once(MonitorHandle)
    }

    pub fn current_monitor(&self) -> Option<MonitorHandle> {
        Some(MonitorHandle)
    }

    pub fn scale_factor(&self) -> f64 {
        OHOS_QUEUE
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .scale_factor
    }

    pub fn request_redraw(&self) {
        push_redraw_event();
    }

    pub fn pre_present_notify(&self) {}

    pub fn inner_position(&self) -> Result<PhysicalPosition<i32>, NotSupportedError> {
        Ok((0, 0).into())
    }

    pub fn outer_position(&self) -> Result<PhysicalPosition<i32>, NotSupportedError> {
        Ok((0, 0).into())
    }

    pub fn set_outer_position(&self, _position: Position) {}

    pub fn inner_size(&self) -> PhysicalSize<u32> {
        let state = OHOS_QUEUE
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        PhysicalSize::new(state.width, state.height)
    }

    pub fn request_inner_size(&self, _size: Size) -> Option<PhysicalSize<u32>> {
        Some(self.inner_size())
    }

    pub fn outer_size(&self) -> PhysicalSize<u32> {
        self.inner_size()
    }

    pub fn set_min_inner_size(&self, _min_size: Option<Size>) {}
    pub fn set_max_inner_size(&self, _max_size: Option<Size>) {}
    pub fn resize_increments(&self) -> Option<PhysicalSize<u32>> {
        None
    }
    pub fn set_resize_increments(&self, _increments: Option<Size>) {}

    pub fn set_title(&self, title: &str) {
        *self
            .title
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = title.to_owned();
    }

    pub fn title(&self) -> String {
        self.title
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    pub fn set_transparent(&self, _transparent: bool) {}
    pub fn set_blur(&self, _blur: bool) {}
    pub fn set_visible(&self, _visible: bool) {}
    pub fn is_visible(&self) -> Option<bool> {
        Some(true)
    }
    pub fn set_resizable(&self, _resizable: bool) {}
    pub fn is_resizable(&self) -> bool {
        true
    }
    pub fn set_enabled_buttons(&self, _buttons: WindowButtons) {}
    pub fn enabled_buttons(&self) -> WindowButtons {
        WindowButtons::all()
    }
    pub fn set_minimized(&self, _minimized: bool) {}
    pub fn is_minimized(&self) -> Option<bool> {
        Some(false)
    }
    pub fn set_maximized(&self, _maximized: bool) {}
    pub fn is_maximized(&self) -> bool {
        true
    }
    pub fn set_fullscreen(&self, _fullscreen: Option<Fullscreen>) {}
    pub fn fullscreen(&self) -> Option<Fullscreen> {
        Some(Fullscreen::Borderless(Some(MonitorHandle)))
    }
    pub fn set_decorations(&self, _decorations: bool) {}
    pub fn is_decorated(&self) -> bool {
        false
    }
    pub fn set_window_level(&self, _level: WindowLevel) {}
    pub fn set_window_icon(&self, _window_icon: Option<crate::icon::Icon>) {}
    pub fn set_ime_cursor_area(&self, _position: Position, _size: Size) {}
    pub fn set_ime_allowed(&self, allowed: bool) {
        super::set_ime_allowed(allowed);
    }
    pub fn set_ime_purpose(&self, _purpose: ImePurpose) {}
    pub fn focus_window(&self) {}
    pub fn has_focus(&self) -> bool {
        OHOS_QUEUE
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .focused
    }
    pub fn request_user_attention(&self, _request_type: Option<UserAttentionType>) {}
    pub fn set_theme(&self, _theme: Option<Theme>) {}
    pub fn theme(&self) -> Option<Theme> {
        None
    }
    pub fn set_content_protected(&self, _protected: bool) {}
    pub fn set_cursor(&self, _cursor: Cursor) {}
    pub fn set_cursor_position(&self, _position: Position) -> Result<(), ExternalError> {
        Err(ExternalError::NotSupported(NotSupportedError::new()))
    }
    pub fn set_cursor_grab(&self, _mode: CursorGrabMode) -> Result<(), ExternalError> {
        Err(ExternalError::NotSupported(NotSupportedError::new()))
    }
    pub fn set_cursor_visible(&self, _visible: bool) {}
    pub fn drag_window(&self) -> Result<(), ExternalError> {
        Err(ExternalError::NotSupported(NotSupportedError::new()))
    }
    pub fn drag_resize_window(&self, _direction: ResizeDirection) -> Result<(), ExternalError> {
        Err(ExternalError::NotSupported(NotSupportedError::new()))
    }
    pub fn show_window_menu(&self, _position: Position) {}
    pub fn set_cursor_hittest(&self, _hittest: bool) -> Result<(), ExternalError> {
        Err(ExternalError::NotSupported(NotSupportedError::new()))
    }
    pub fn reset_dead_keys(&self) {}

    #[inline]
    pub fn maybe_queue_on_main(&self, f: impl FnOnce(&Self) + Send + 'static) {
        f(self);
    }

    #[inline]
    pub fn maybe_wait_on_main<R: Send>(&self, f: impl FnOnce(&Self) -> R + Send) -> R {
        f(self)
    }

    pub fn raw_window_handle_rwh_06(
        &self,
    ) -> Result<rwh_06::RawWindowHandle, rwh_06::HandleError> {
        let ptr = OHOS_QUEUE
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .native_window as *mut c_void;
        let non_null = NonNull::new(ptr).ok_or(rwh_06::HandleError::Unavailable)?;
        Ok(rwh_06::RawWindowHandle::OhosNdk(
            rwh_06::OhosNdkWindowHandle::new(non_null),
        ))
    }

    pub fn raw_display_handle_rwh_06(
        &self,
    ) -> Result<rwh_06::RawDisplayHandle, rwh_06::HandleError> {
        Ok(rwh_06::RawDisplayHandle::Ohos(rwh_06::OhosDisplayHandle::new()))
    }
}
