use std::cell::Cell;
use std::marker::PhantomData;
use std::sync::mpsc;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::dpi::PhysicalPosition;
use crate::error::{EventLoopError, OsError as RootOsError};
use crate::event::{
    DeviceEvent, ElementState, Event, Ime, KeyEvent, MouseButton, StartCause, Touch, TouchPhase,
    WindowEvent,
};
use crate::event_loop::{self, ControlFlow, DeviceEvents};
use crate::keyboard::{KeyLocation, PhysicalKey};
use crate::platform::ohos::{OhosMouseButton, OhosTouchPhase};
use crate::window::{
    CustomCursor as RootCustomCursor, CustomCursorSource, Theme, WindowId as RootWindowId,
};

use super::{
    push_event, DeviceId, KeyEventExtra, MonitorHandle, OhosEvent, PlatformSpecificEventLoopAttributes,
    WindowId, OHOS_QUEUE,
};

const PRIMARY_WINDOW_ID: WindowId = WindowId(1);

pub struct EventLoop<T: 'static> {
    window_target: ActiveEventLoop,
    user_event_sender: mpsc::Sender<T>,
    user_event_receiver: mpsc::Receiver<T>,
    _marker: PhantomData<*mut ()>,
}

impl<T: 'static> EventLoop<T> {
    pub(crate) fn new(
        _attributes: &PlatformSpecificEventLoopAttributes,
    ) -> Result<Self, EventLoopError> {
        let (user_event_sender, user_event_receiver) = mpsc::channel();
        Ok(Self {
            window_target: ActiveEventLoop {
                exiting: Cell::new(false),
                control_flow: Cell::new(ControlFlow::Poll),
                device_event_filter: Cell::new(DeviceEvents::Never),
                _marker: PhantomData,
            },
            user_event_sender,
            user_event_receiver,
            _marker: PhantomData,
        })
    }

    pub fn window_target(&self) -> &event_loop::ActiveEventLoop {
        // SAFETY: `event_loop::ActiveEventLoop` is a transparent-like wrapper containing `p: ActiveEventLoop`.
        unsafe {
            &*((&self.window_target as *const ActiveEventLoop)
                .cast::<event_loop::ActiveEventLoop>())
        }
    }

    pub fn create_proxy(&self) -> EventLoopProxy<T> {
        EventLoopProxy {
            sender: Mutex::new(self.user_event_sender.clone()),
        }
    }

    pub fn run<F>(self, mut event_handler: F) -> Result<(), EventLoopError>
    where
        F: FnMut(Event<T>, &event_loop::ActiveEventLoop),
    {
        let Self {
            window_target,
            user_event_receiver,
            ..
        } = self;

        let target_ref: &event_loop::ActiveEventLoop = unsafe {
            &*((&window_target as *const ActiveEventLoop)
                .cast::<event_loop::ActiveEventLoop>())
        };

        event_handler(Event::NewEvents(StartCause::Init), target_ref);

        // If the XComponent surface is already attached before the game thread enters `run`,
        // emit `Resumed` immediately.
        let already_has_surface = {
            let state = OHOS_QUEUE
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.native_window != 0
        };
        if already_has_surface {
            event_handler(Event::Resumed, target_ref);
        }

        let mut wait_cancelled = false;
        let mut last_wait_start = Instant::now();
        let mut resume_deadline: Option<Instant> = None;

        loop {
            if window_target.exiting.get() {
                break;
            }

            let cause = match window_target.control_flow.get() {
                ControlFlow::Poll => StartCause::Poll,
                ControlFlow::Wait => StartCause::WaitCancelled {
                    start: last_wait_start,
                    requested_resume: None,
                },
                ControlFlow::WaitUntil(deadline) => {
                    if !wait_cancelled && Instant::now() >= deadline {
                        StartCause::ResumeTimeReached {
                            start: last_wait_start,
                            requested_resume: deadline,
                        }
                    } else {
                        StartCause::WaitCancelled {
                            start: last_wait_start,
                            requested_resume: resume_deadline,
                        }
                    }
                }
            };
            wait_cancelled = false;
            event_handler(Event::NewEvents(cause), target_ref);

            // Drain user events
            while let Ok(user_event) = user_event_receiver.try_recv() {
                event_handler(Event::UserEvent(user_event), target_ref);
            }

            // Drain OHOS platform events
            let (drained, redraw_pending) = {
                let mut state = OHOS_QUEUE
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let drained: Vec<OhosEvent> = state.events.drain(..).collect();
                let redraw = state.redraw_pending;
                state.redraw_pending = false;
                (drained, redraw)
            };

            let wid = RootWindowId(PRIMARY_WINDOW_ID);
            let did = crate::event::DeviceId(DeviceId);

            for ev in drained {
                match ev {
                    OhosEvent::SurfaceCreated { .. } => {
                        event_handler(Event::Resumed, target_ref);
                    }
                    OhosEvent::SurfaceChanged { width, height, scale_factor, .. } => {
                        let new_size = std::sync::Arc::new(std::sync::Mutex::new(
                            crate::dpi::PhysicalSize::new(width, height),
                        ));
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::ScaleFactorChanged {
                                    scale_factor,
                                    inner_size_writer: crate::event::InnerSizeWriter::new(
                                        std::sync::Arc::downgrade(&new_size),
                                    ),
                                },
                            },
                            target_ref,
                        );
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::Resized(crate::dpi::PhysicalSize::new(
                                    width, height,
                                )),
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::SurfaceDestroyed => {
                        event_handler(Event::Suspended, target_ref);
                    }
                    OhosEvent::Touch { phase, id, x, y } => {
                        let wphase = match phase {
                            OhosTouchPhase::Down => TouchPhase::Started,
                            OhosTouchPhase::Move => TouchPhase::Moved,
                            OhosTouchPhase::Up => TouchPhase::Ended,
                            OhosTouchPhase::Cancel => TouchPhase::Cancelled,
                        };
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::Touch(Touch {
                                    device_id: did,
                                    phase: wphase,
                                    location: PhysicalPosition::new(x, y),
                                    force: None,
                                    id,
                                }),
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::MouseMotion { dx, dy } => {
                        event_handler(
                            Event::DeviceEvent {
                                device_id: did,
                                event: DeviceEvent::MouseMotion { delta: (dx, dy) },
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::CursorMoved { x, y } => {
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::CursorMoved {
                                    device_id: did,
                                    position: PhysicalPosition::new(x, y),
                                },
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::MouseButton { button, pressed } => {
                        let wb = match button {
                            OhosMouseButton::Left => MouseButton::Left,
                            OhosMouseButton::Right => MouseButton::Right,
                            OhosMouseButton::Middle => MouseButton::Middle,
                            OhosMouseButton::Back => MouseButton::Back,
                            OhosMouseButton::Forward => MouseButton::Forward,
                        };
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::MouseInput {
                                    device_id: did,
                                    state: if pressed {
                                        ElementState::Pressed
                                    } else {
                                        ElementState::Released
                                    },
                                    button: wb,
                                },
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::Key {
                        physical,
                        logical,
                        pressed,
                        repeat,
                        text,
                    } => {
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::KeyboardInput {
                                    device_id: did,
                                    event: KeyEvent {
                                        physical_key: PhysicalKey::Code(physical),
                                        logical_key: logical.clone(),
                                        text: text.clone(),
                                        location: KeyLocation::Standard,
                                        state: if pressed {
                                            ElementState::Pressed
                                        } else {
                                            ElementState::Released
                                        },
                                        repeat,
                                        platform_specific: KeyEventExtra {
                                            key_without_modifiers: logical,
                                            text_with_all_modifiers: text,
                                        },
                                    },
                                    is_synthetic: false,
                                },
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::Text(text) => {
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::Ime(Ime::Commit(text)),
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::Focus(focused) => {
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::Focused(focused),
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::Redraw => {
                        event_handler(
                            Event::WindowEvent {
                                window_id: wid,
                                event: WindowEvent::RedrawRequested,
                            },
                            target_ref,
                        );
                    }
                    OhosEvent::Wake => {}
                    OhosEvent::Exit => {
                        window_target.exiting.set(true);
                    }
                }
            }

            if redraw_pending {
                event_handler(
                    Event::WindowEvent {
                        window_id: wid,
                        event: WindowEvent::RedrawRequested,
                    },
                    target_ref,
                );
            }

            event_handler(Event::AboutToWait, target_ref);

            if window_target.exiting.get() {
                break;
            }

            last_wait_start = Instant::now();
            match window_target.control_flow.get() {
                ControlFlow::Poll => {
                    resume_deadline = None;
                }
                ControlFlow::Wait => {
                    resume_deadline = None;
                    let guard = OHOS_QUEUE
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if guard.events.is_empty() && !guard.redraw_pending {
                        let _ = OHOS_QUEUE
                            .condvar
                            .wait_timeout(guard, Duration::from_millis(16));
                        wait_cancelled = true;
                    }
                }
                ControlFlow::WaitUntil(deadline) => {
                    resume_deadline = Some(deadline);
                    if let Some(dur) = deadline.checked_duration_since(Instant::now()) {
                        let guard = OHOS_QUEUE
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        if guard.events.is_empty() && !guard.redraw_pending {
                            let (_guard, res) = OHOS_QUEUE
                                .condvar
                                .wait_timeout(guard, dur)
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            drop(_guard);
                            wait_cancelled = !res.timed_out();
                        }
                    }
                }
            }
        }

        event_handler(Event::LoopExiting, target_ref);
        Ok(())
    }
}

pub struct ActiveEventLoop {
    exiting: Cell<bool>,
    control_flow: Cell<ControlFlow>,
    device_event_filter: Cell<DeviceEvents>,
    _marker: PhantomData<*mut ()>,
}

impl ActiveEventLoop {
    pub fn create_custom_cursor(&self, _source: CustomCursorSource) -> RootCustomCursor {
        RootCustomCursor {
            inner: crate::cursor::NoCustomCursor,
        }
    }

    pub fn available_monitors(&self) -> impl Iterator<Item = MonitorHandle> {
        std::iter::once(MonitorHandle)
    }

    pub fn primary_monitor(&self) -> Option<MonitorHandle> {
        Some(MonitorHandle)
    }

    pub fn listen_device_events(&self, allowed: DeviceEvents) {
        self.device_event_filter.set(allowed);
    }

    pub fn system_theme(&self) -> Option<Theme> {
        None
    }

    pub fn set_control_flow(&self, control_flow: ControlFlow) {
        self.control_flow.set(control_flow);
    }

    pub fn control_flow(&self) -> ControlFlow {
        self.control_flow.get()
    }

    pub fn exit(&self) {
        self.exiting.set(true);
    }

    pub fn exiting(&self) -> bool {
        self.exiting.get()
    }

    pub fn owned_display_handle(&self) -> OwnedDisplayHandle {
        OwnedDisplayHandle
    }

    pub fn raw_display_handle_rwh_06(
        &self,
    ) -> Result<rwh_06::RawDisplayHandle, rwh_06::HandleError> {
        Ok(rwh_06::RawDisplayHandle::Ohos(rwh_06::OhosDisplayHandle::new()))
    }

    pub fn create_proxy(&self) -> Result<(), RootOsError> {
        Ok(())
    }
}

pub struct EventLoopProxy<T: 'static> {
    sender: Mutex<mpsc::Sender<T>>,
}

impl<T: 'static> Clone for EventLoopProxy<T> {
    fn clone(&self) -> Self {
        Self {
            sender: Mutex::new(
                self.sender
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .clone(),
            ),
        }
    }
}

impl<T: 'static> EventLoopProxy<T> {
    pub fn send_event(&self, event: T) -> Result<(), event_loop::EventLoopClosed<T>> {
        self.sender
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .send(event)
            .map_err(|e| event_loop::EventLoopClosed(e.0))?;
        push_event(OhosEvent::Wake);
        Ok(())
    }
}

#[derive(Clone)]
pub struct OwnedDisplayHandle;

impl OwnedDisplayHandle {
    pub fn raw_display_handle_rwh_06(
        &self,
    ) -> Result<rwh_06::RawDisplayHandle, rwh_06::HandleError> {
        Ok(rwh_06::RawDisplayHandle::Ohos(rwh_06::OhosDisplayHandle::new()))
    }
}
