//! Multiplexes all `pthread_key_*` calls inside `libhorizon_ohos.so` onto one OS `pthread_key_t`.
//!
//! OpenHarmony's musl defines `PTHREAD_KEYS_MAX = 128` process-wide, shared across ArkEtsVm, FFRT,
//! IPC, DGLES, OHAudio, and Rust's `std::sys::thread_local::key::racy::LazyKey`. Full Horizon
//! gameplay crosses 128 keys when entering a world and aborts in `LazyKey::lazy_init` (and breaks
//! ArkEtsVm's sigchain key creation).
//!
//! Linked strictly into `libhorizon_ohos.so` via `-Wl,--wrap=pthread_key_*`, so other shared
//! libraries in the process are completely unaffected and keep 127 of the 128 OS keys free.
//!
//! Constraints:
//!   - Must NOT use `thread_local!`, `std::sync::Mutex`, `log::*`, or Rust global allocator.
//!   - Hot path (`__wrap_pthread_getspecific`) is completely lock-free.

#![cfg(target_env = "ohos")]

use std::ffi::{c_int, c_uint, c_void};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};

type PthreadKey = c_uint;
type DtorFn = Option<unsafe extern "C" fn(*mut c_void)>;

const MAX_KEYS: usize = 2048;
const INITIAL_CAP: usize = 128;
const PTHREAD_DESTRUCTOR_ITERATIONS: usize = 4;
const EAGAIN: c_int = 11;
const ENOMEM: c_int = 12;
const EINVAL: c_int = 22;
const UNINIT_KEY: PthreadKey = u32::MAX;

unsafe extern "C" {
    fn __real_pthread_key_create(key: *mut PthreadKey, dtor: DtorFn) -> c_int;
    fn __real_pthread_getspecific(key: PthreadKey) -> *mut c_void;
    fn __real_pthread_setspecific(key: PthreadKey, value: *const c_void) -> c_int;
    fn calloc(nmemb: usize, size: usize) -> *mut c_void;
    fn realloc(ptr: *mut c_void, size: usize) -> *mut c_void;
    fn free(ptr: *mut c_void);
}

#[repr(C)]
#[derive(Clone, Copy)]
struct SlotEntry {
    generation: u64,
    val: *mut c_void,
}

#[repr(C)]
struct ThreadTable {
    cap: usize,
    entries: *mut SlotEntry,
}

struct SpinLock(AtomicBool);

impl SpinLock {
    const fn new() -> Self {
        Self(AtomicBool::new(false))
    }

    #[inline]
    fn lock(&self) -> SpinGuard<'_> {
        while self
            .0
            .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            while self.0.load(Ordering::Relaxed) {
                std::hint::spin_loop();
            }
        }
        SpinGuard(self)
    }
}

struct SpinGuard<'a>(&'a SpinLock);

impl Drop for SpinGuard<'_> {
    #[inline]
    fn drop(&mut self) {
        self.0.0.store(false, Ordering::Release);
    }
}

struct PoolState {
    in_use: [bool; MAX_KEYS],
    free_list: [u16; MAX_KEYS],
    free_len: usize,
    high_water: usize,
    active: usize,
    peak: usize,
}

impl PoolState {
    const fn new() -> Self {
        Self {
            in_use: [false; MAX_KEYS],
            free_list: [0; MAX_KEYS],
            free_len: 0,
            high_water: 0,
            active: 0,
            peak: 0,
        }
    }
}

static MASTER_KEY: AtomicU32 = AtomicU32::new(UNINIT_KEY);
static MASTER_INIT_LOCK: SpinLock = SpinLock::new();
static POOL_LOCK: SpinLock = SpinLock::new();
static mut POOL: PoolState = PoolState::new();
static SLOT_GEN: [AtomicU64; MAX_KEYS] = [const { AtomicU64::new(0) }; MAX_KEYS];
static SLOT_DTOR: [AtomicUsize; MAX_KEYS] = [const { AtomicUsize::new(0) }; MAX_KEYS];
static PEAK_KEYS: AtomicUsize = AtomicUsize::new(0);
static ACTIVE_KEYS: AtomicUsize = AtomicUsize::new(0);

#[inline]
pub fn stats() -> (usize, usize) {
    (
        ACTIVE_KEYS.load(Ordering::Relaxed),
        PEAK_KEYS.load(Ordering::Relaxed),
    )
}

#[inline]
fn ensure_master_key() -> Result<PthreadKey, c_int> {
    let existing = MASTER_KEY.load(Ordering::Acquire);
    if existing != UNINIT_KEY {
        return Ok(existing);
    }
    let _guard = MASTER_INIT_LOCK.lock();
    let existing = MASTER_KEY.load(Ordering::Relaxed);
    if existing != UNINIT_KEY {
        return Ok(existing);
    }
    let mut key: PthreadKey = 0;
    let rc = unsafe { __real_pthread_key_create(&mut key, Some(destroy_thread_table)) };
    if rc != 0 {
        return Err(rc);
    }
    MASTER_KEY.store(key, Ordering::Release);
    Ok(key)
}

unsafe extern "C" fn destroy_thread_table(raw: *mut c_void) {
    if raw.is_null() {
        return;
    }
    let Ok(master) = ensure_master_key() else {
        return;
    };
    let table_ptr = raw.cast::<ThreadTable>();
    // Re-attach table while running destructors so recursive get/set calls see this thread's slots.
    unsafe {
        let _ = __real_pthread_setspecific(master, raw);
    }

    for _ in 0..PTHREAD_DESTRUCTOR_ITERATIONS {
        let mut ran_any = false;
        let cap = unsafe { (*table_ptr).cap };
        for idx in 0..cap {
            let entry_ptr = unsafe { (*table_ptr).entries.add(idx) };
            let entry = unsafe { *entry_ptr };
            if entry.val.is_null() {
                continue;
            }
            let global_gen = SLOT_GEN[idx].load(Ordering::Acquire);
            if (global_gen & 1) == 0 || entry.generation != global_gen {
                unsafe {
                    (*entry_ptr).val = std::ptr::null_mut();
                }
                continue;
            }
            let dtor_addr = SLOT_DTOR[idx].load(Ordering::Acquire);
            if dtor_addr == 0 {
                continue;
            }
            unsafe {
                (*entry_ptr).val = std::ptr::null_mut();
            }
            let dtor: unsafe extern "C" fn(*mut c_void) =
                unsafe { std::mem::transmute::<usize, unsafe extern "C" fn(*mut c_void)>(dtor_addr) };
            unsafe {
                dtor(entry.val);
            }
            ran_any = true;
        }
        if !ran_any {
            break;
        }
    }

    unsafe {
        let _ = __real_pthread_setspecific(master, std::ptr::null());
        if !(*table_ptr).entries.is_null() {
            free((*table_ptr).entries.cast::<c_void>());
        }
        free(raw);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn __wrap_pthread_key_create(key_out: *mut PthreadKey, dtor: DtorFn) -> c_int {
    if key_out.is_null() {
        return EINVAL;
    }
    if let Err(rc) = ensure_master_key() {
        return rc;
    }

    let (idx, active, peak) = {
        let _guard = POOL_LOCK.lock();
        let pool = unsafe { &mut *(&raw mut POOL) };
        let idx = if pool.free_len > 0 {
            pool.free_len -= 1;
            pool.free_list[pool.free_len] as usize
        } else if pool.high_water < MAX_KEYS {
            let i = pool.high_water;
            pool.high_water += 1;
            i
        } else {
            return EAGAIN;
        };
        pool.in_use[idx] = true;
        pool.active += 1;
        if pool.active > pool.peak {
            pool.peak = pool.active;
        }
        (idx, pool.active, pool.peak)
    };

    ACTIVE_KEYS.store(active, Ordering::Relaxed);
    PEAK_KEYS.store(peak, Ordering::Relaxed);

    let dtor_addr = dtor.map_or(0usize, |f| f as usize);
    SLOT_DTOR[idx].store(dtor_addr, Ordering::Release);
    // Odd generation marks an active slot; even marks deleted/free to prevent ABA and stale reads.
    let prev = SLOT_GEN[idx].load(Ordering::Relaxed);
    let next = (prev & !1).wrapping_add(1);
    SLOT_GEN[idx].store(next, Ordering::Release);

    // Return 1-based synthetic key so 0 is never handed out.
    unsafe {
        *key_out = (idx as PthreadKey) + 1;
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn __wrap_pthread_key_delete(key: PthreadKey) -> c_int {
    let Some(idx) = key.checked_sub(1).map(|v| v as usize) else {
        return EINVAL;
    };
    if idx >= MAX_KEYS {
        return EINVAL;
    }

    let active = {
        let _guard = POOL_LOCK.lock();
        let pool = unsafe { &mut *(&raw mut POOL) };
        if !pool.in_use[idx] {
            return EINVAL;
        }
        SLOT_DTOR[idx].store(0, Ordering::Release);
        let prev = SLOT_GEN[idx].load(Ordering::Relaxed);
        SLOT_GEN[idx].store((prev | 1).wrapping_add(1), Ordering::Release);
        pool.in_use[idx] = false;
        pool.free_list[pool.free_len] = idx as u16;
        pool.free_len += 1;
        pool.active = pool.active.saturating_sub(1);
        pool.active
    };
    ACTIVE_KEYS.store(active, Ordering::Relaxed);
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn __wrap_pthread_getspecific(key: PthreadKey) -> *mut c_void {
    let Some(idx) = key.checked_sub(1).map(|v| v as usize) else {
        return std::ptr::null_mut();
    };
    if idx >= MAX_KEYS {
        return std::ptr::null_mut();
    }
    let master = MASTER_KEY.load(Ordering::Acquire);
    if master == UNINIT_KEY {
        return std::ptr::null_mut();
    }
    let raw = unsafe { __real_pthread_getspecific(master) };
    if raw.is_null() {
        return std::ptr::null_mut();
    }
    let table = unsafe { &*raw.cast::<ThreadTable>() };
    if idx >= table.cap {
        return std::ptr::null_mut();
    }
    let entry = unsafe { *table.entries.add(idx) };
    let global_gen = SLOT_GEN[idx].load(Ordering::Acquire);
    if (global_gen & 1) == 0 || entry.generation != global_gen {
        return std::ptr::null_mut();
    }
    entry.val
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn __wrap_pthread_setspecific(key: PthreadKey, value: *const c_void) -> c_int {
    let Some(idx) = key.checked_sub(1).map(|v| v as usize) else {
        return EINVAL;
    };
    if idx >= MAX_KEYS {
        return EINVAL;
    }
    let master = match ensure_master_key() {
        Ok(m) => m,
        Err(rc) => return rc,
    };
    let global_gen = SLOT_GEN[idx].load(Ordering::Acquire);
    if (global_gen & 1) == 0 {
        return EINVAL;
    }

    let mut raw = unsafe { __real_pthread_getspecific(master) };
    if raw.is_null() {
        if value.is_null() {
            return 0;
        }
        let table_ptr = unsafe { calloc(1, std::mem::size_of::<ThreadTable>()) }.cast::<ThreadTable>();
        if table_ptr.is_null() {
            return ENOMEM;
        }
        let cap = INITIAL_CAP.max(idx + 1).min(MAX_KEYS);
        let entries = unsafe { calloc(cap, std::mem::size_of::<SlotEntry>()) }.cast::<SlotEntry>();
        if entries.is_null() {
            unsafe { free(table_ptr.cast::<c_void>()) };
            return ENOMEM;
        }
        unsafe {
            (*table_ptr).cap = cap;
            (*table_ptr).entries = entries;
        }
        let rc = unsafe { __real_pthread_setspecific(master, table_ptr.cast::<c_void>()) };
        if rc != 0 {
            unsafe {
                free(entries.cast::<c_void>());
                free(table_ptr.cast::<c_void>());
            }
            return rc;
        }
        raw = table_ptr.cast::<c_void>();
    }

    let table = unsafe { &mut *raw.cast::<ThreadTable>() };
    if idx >= table.cap {
        let mut new_cap = table.cap.max(INITIAL_CAP);
        while new_cap <= idx {
            new_cap = (new_cap * 2).min(MAX_KEYS);
        }
        let new_bytes = new_cap * std::mem::size_of::<SlotEntry>();
        let new_entries = unsafe { realloc(table.entries.cast::<c_void>(), new_bytes) }.cast::<SlotEntry>();
        if new_entries.is_null() {
            return ENOMEM;
        }
        unsafe {
            std::ptr::write_bytes(new_entries.add(table.cap), 0, new_cap - table.cap);
        }
        table.entries = new_entries;
        table.cap = new_cap;
    }

    unsafe {
        *table.entries.add(idx) = SlotEntry {
            generation: global_gen,
            val: value.cast_mut(),
        };
    }
    0
}
