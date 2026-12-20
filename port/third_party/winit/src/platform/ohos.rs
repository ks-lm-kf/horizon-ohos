//! # OpenHarmony / HarmonyOS NEXT
//!
//! Bridges HarmonyOS ArkUI `XComponent` surface and input events into `winit`.

use std::ffi::c_void;

use crate::keyboard::{Key, KeyCode};

/// Touch event phase reported by `OH_NativeXComponent`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OhosTouchPhase {
    Down,
    Move,
    Up,
    Cancel,
}

/// Mouse event button reported by `OH_NativeXComponent` or ArkTS.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OhosMouseButton {
    Left,
    Right,
    Middle,
    Back,
    Forward,
}

/// Notify winit that the `XComponent` surface was created or replaced.
///
/// # Safety
/// `native_window` must be a valid `OHNativeWindow*` pointer while the surface is live.
pub unsafe fn set_surface(native_window: *mut c_void, width: u32, height: u32, scale_factor: f64) {
    unsafe { crate::platform_impl::push_surface_created(native_window, width, height, scale_factor) };
}

/// Notify winit that the `XComponent` surface changed size or backing pointer.
///
/// # Safety
/// `native_window` must be a valid `OHNativeWindow*` pointer (or null to keep existing).
pub unsafe fn resize_surface(
    native_window: *mut c_void,
    width: u32,
    height: u32,
    scale_factor: f64,
) {
    unsafe { crate::platform_impl::push_surface_changed(native_window, width, height, scale_factor) };
}

/// Notify winit that the `XComponent` surface was destroyed.
pub fn clear_surface() {
    crate::platform_impl::push_surface_destroyed();
}

/// Push a touch event from `OH_NativeXComponent` into the winit event loop.
pub fn push_touch(phase: OhosTouchPhase, id: u64, x: f64, y: f64) {
    crate::platform_impl::push_touch_event(phase, id, x, y);
}

/// Push relative pointer/camera motion (e.g. touch-look drag or mouse).
pub fn push_mouse_motion(dx: f64, dy: f64) {
    crate::platform_impl::push_mouse_motion_event(dx, dy);
}

/// Push absolute cursor movement within the `XComponent`.
pub fn push_cursor_moved(x: f64, y: f64) {
    crate::platform_impl::push_cursor_moved_event(x, y);
}

/// Push a mouse button press/release.
pub fn push_mouse_button(button: OhosMouseButton, pressed: bool) {
    crate::platform_impl::push_mouse_button_event(button, pressed);
}

/// Push a keyboard press/release with optional logical key text.
pub fn push_key(physical: KeyCode, logical: Key, pressed: bool, repeat: bool, text: Option<String>) {
    crate::platform_impl::push_key_event(physical, logical, pressed, repeat, text);
}

/// Push committed IME text.
pub fn push_text(text: String) {
    crate::platform_impl::push_text_event(text);
}

/// Push window focus state.
pub fn set_focus(focused: bool) {
    crate::platform_impl::push_focus_event(focused);
}

/// Request that the winit event loop exit cleanly.
pub fn request_exit() {
    crate::platform_impl::push_exit_event();
}

/// Wake the winit event loop to deliver a redraw / idle iteration.
pub fn request_redraw() {
    crate::platform_impl::push_redraw_event();
}

/// Whether the game currently has a text input field focused and wants the OS IME shown.
pub fn is_ime_allowed() -> bool {
    crate::platform_impl::is_ime_allowed()
}

/// Update the current soft keyboard height in physical pixels reported by HarmonyOS (`0` when hidden).
pub fn set_keyboard_height_px(height_px: u32) {
    crate::platform_impl::set_keyboard_height_px(height_px);
}

/// Current soft keyboard height in physical pixels reported by HarmonyOS (`0` when hidden).
pub fn keyboard_height_px() -> u32 {
    crate::platform_impl::keyboard_height_px()
}
