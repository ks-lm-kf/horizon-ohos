fn main() {
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("ohos") {
        // OpenHarmony musl enforces PTHREAD_KEYS_MAX = 128 process-wide (shared with ArkEtsVm,
        // FFRT, DGLES, and OHAudio). Multiplex all `libhorizon_ohos.so` pthread TLS keys onto a
        // single OS key so Rust's `thread_local!` (`LazyKey`) cannot exhaust the process limit.
        for sym in [
            "pthread_key_create",
            "pthread_key_delete",
            "pthread_getspecific",
            "pthread_setspecific",
        ] {
            println!("cargo:rustc-link-arg-cdylib=-Wl,--wrap={sym}");
        }
    }
}
