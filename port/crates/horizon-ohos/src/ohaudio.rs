//! Safe-callback wrapper around HarmonyOS NDK `OHAudio` (`libohaudio.so`).
//!
//! Kept inside `horizon-ohos` so `horizon-client-render` retains `#![forbid(unsafe_code)]`.

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};

static FIRST_CALLBACK_LOGGED: AtomicBool = AtomicBool::new(false);

const AUDIOSTREAM_TYPE_RENDERER: i32 = 1;
const AUDIOSTREAM_SAMPLE_F32LE: i32 = 4;
const AUDIOSTREAM_ENCODING_TYPE_RAW: i32 = 0;
const AUDIOSTREAM_USAGE_GAME: i32 = 11;
const AUDIOSTREAM_LATENCY_MODE_FAST: i32 = 1;
const AUDIOSTREAM_SUCCESS: i32 = 0;
const AUDIO_DATA_CALLBACK_RESULT_VALID: i32 = 0;

pub const SAMPLE_RATE: u32 = 48_000;
pub const CHANNELS: u16 = 2;

enum OpaqueBuilder {}
enum OpaqueRenderer {}

type OnWriteDataFn = unsafe extern "C" fn(
    renderer: *mut OpaqueRenderer,
    user_data: *mut c_void,
    audio_data: *mut c_void,
    audio_data_size: i32,
) -> i32;

#[link(name = "ohaudio")]
unsafe extern "C" {
    fn OH_AudioStreamBuilder_Create(builder: *mut *mut OpaqueBuilder, kind: i32) -> i32;
    fn OH_AudioStreamBuilder_Destroy(builder: *mut OpaqueBuilder) -> i32;
    fn OH_AudioStreamBuilder_SetSamplingRate(builder: *mut OpaqueBuilder, rate: i32) -> i32;
    fn OH_AudioStreamBuilder_SetChannelCount(builder: *mut OpaqueBuilder, count: i32) -> i32;
    fn OH_AudioStreamBuilder_SetSampleFormat(builder: *mut OpaqueBuilder, fmt: i32) -> i32;
    fn OH_AudioStreamBuilder_SetEncodingType(builder: *mut OpaqueBuilder, enc: i32) -> i32;
    fn OH_AudioStreamBuilder_SetLatencyMode(builder: *mut OpaqueBuilder, mode: i32) -> i32;
    fn OH_AudioStreamBuilder_SetRendererInfo(builder: *mut OpaqueBuilder, usage: i32) -> i32;
    fn OH_AudioStreamBuilder_SetRendererWriteDataCallback(
        builder: *mut OpaqueBuilder,
        cb: OnWriteDataFn,
        user_data: *mut c_void,
    ) -> i32;
    fn OH_AudioStreamBuilder_GenerateRenderer(
        builder: *mut OpaqueBuilder,
        renderer: *mut *mut OpaqueRenderer,
    ) -> i32;
    fn OH_AudioRenderer_Start(renderer: *mut OpaqueRenderer) -> i32;
    fn OH_AudioRenderer_Stop(renderer: *mut OpaqueRenderer) -> i32;
    fn OH_AudioRenderer_Release(renderer: *mut OpaqueRenderer) -> i32;
}

type RenderCallback = Box<dyn FnMut(&mut [f32]) + Send>;

pub struct OhAudioStream {
    renderer: *mut OpaqueRenderer,
    user_data: *mut RenderCallback,
}

// SAFETY: Renderer is stopped and released on Drop before freeing callback state.
unsafe impl Send for OhAudioStream {}
unsafe impl Sync for OhAudioStream {}

impl Drop for OhAudioStream {
    fn drop(&mut self) {
        unsafe {
            if !self.renderer.is_null() {
                let _ = OH_AudioRenderer_Stop(self.renderer);
                let _ = OH_AudioRenderer_Release(self.renderer);
                self.renderer = std::ptr::null_mut();
            }
            if !self.user_data.is_null() {
                drop(Box::from_raw(self.user_data));
                self.user_data = std::ptr::null_mut();
            }
        }
    }
}

unsafe extern "C" fn on_write_data(
    _renderer: *mut OpaqueRenderer,
    user_data: *mut c_void,
    audio_data: *mut c_void,
    audio_data_size: i32,
) -> i32 {
    if user_data.is_null() || audio_data.is_null() || audio_data_size <= 0 {
        return AUDIO_DATA_CALLBACK_RESULT_VALID;
    }
    let samples_len = (audio_data_size as usize) / std::mem::size_of::<f32>();
    if samples_len == 0 {
        return AUDIO_DATA_CALLBACK_RESULT_VALID;
    }
    let slice = unsafe { std::slice::from_raw_parts_mut(audio_data.cast::<f32>(), samples_len) };
    let cb = unsafe { &mut *user_data.cast::<RenderCallback>() };
    cb(slice);
    if !FIRST_CALLBACK_LOGGED.swap(true, Ordering::Relaxed) {
        log::info!("OHAudio: first audio callback rendered {samples_len} samples");
    }
    AUDIO_DATA_CALLBACK_RESULT_VALID
}

pub fn open(cb: RenderCallback) -> Result<Box<dyn Send + Sync>, Box<dyn std::error::Error + Send + Sync>> {
    if std::env::var_os("HORIZON_NO_AUDIO").is_some() {
        return Err("audio disabled by HORIZON_NO_AUDIO".into());
    }
    let mut builder: *mut OpaqueBuilder = std::ptr::null_mut();
    let rc = unsafe { OH_AudioStreamBuilder_Create(&mut builder, AUDIOSTREAM_TYPE_RENDERER) };
    if rc != AUDIOSTREAM_SUCCESS || builder.is_null() {
        return Err(format!("OHAudio builder create failed ({rc})").into());
    }
    let user_data = Box::into_raw(Box::new(cb));
    let setup_rc = unsafe {
        let mut r = OH_AudioStreamBuilder_SetSamplingRate(builder, SAMPLE_RATE as i32);
        if r == AUDIOSTREAM_SUCCESS {
            r = OH_AudioStreamBuilder_SetChannelCount(builder, i32::from(CHANNELS));
        }
        if r == AUDIOSTREAM_SUCCESS {
            r = OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_F32LE);
        }
        if r == AUDIOSTREAM_SUCCESS {
            r = OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
        }
        if r == AUDIOSTREAM_SUCCESS {
            r = OH_AudioStreamBuilder_SetLatencyMode(builder, AUDIOSTREAM_LATENCY_MODE_FAST);
        }
        if r == AUDIOSTREAM_SUCCESS {
            r = OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_GAME);
        }
        if r == AUDIOSTREAM_SUCCESS {
            r = OH_AudioStreamBuilder_SetRendererWriteDataCallback(
                builder,
                on_write_data,
                user_data.cast::<c_void>(),
            );
        }
        r
    };
    if setup_rc != AUDIOSTREAM_SUCCESS {
        unsafe {
            let _ = OH_AudioStreamBuilder_Destroy(builder);
            drop(Box::from_raw(user_data));
        }
        return Err(format!("OHAudio builder setup failed ({setup_rc})").into());
    }
    let mut renderer: *mut OpaqueRenderer = std::ptr::null_mut();
    let gen_rc = unsafe { OH_AudioStreamBuilder_GenerateRenderer(builder, &mut renderer) };
    unsafe {
        let _ = OH_AudioStreamBuilder_Destroy(builder);
    }
    if gen_rc != AUDIOSTREAM_SUCCESS || renderer.is_null() {
        unsafe { drop(Box::from_raw(user_data)) };
        return Err(format!("OHAudio generate renderer failed ({gen_rc})").into());
    }
    let start_rc = unsafe { OH_AudioRenderer_Start(renderer) };
    if start_rc != AUDIOSTREAM_SUCCESS {
        unsafe {
            let _ = OH_AudioRenderer_Release(renderer);
            drop(Box::from_raw(user_data));
        }
        return Err(format!("OHAudio start failed ({start_rc})").into());
    }
    log::info!("OHAudio: stream started ({SAMPLE_RATE} Hz, {CHANNELS} ch, f32, FAST)");
    Ok(Box::new(OhAudioStream {
        renderer,
        user_data,
    }))
}
