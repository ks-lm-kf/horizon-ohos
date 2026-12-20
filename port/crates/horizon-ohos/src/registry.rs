//! Cryptographically verified Horizon signed registry refresh using upstream
//! `horizon-release-sign` (`Anchor::built_in()` Ed25519 root chain, `roles-*.json`
//! rotation, rollback epoch/seq checkpoint, and pinned index SHA-256 verification).

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

use horizon_release_sign::{
    dist,
    dist_store::{self, Anchor},
    sha256_hex,
};
use serde_json::json;

const MAX_INDEX_BYTES: u64 = 8 << 20;

#[derive(Clone, Debug, Default)]
struct RegistryState {
    phase: String,
    epoch: u64,
    seq: u64,
    message: String,
    error: String,
    verified: bool,
}

static STATE: LazyLock<Mutex<RegistryState>> = LazyLock::new(|| {
    Mutex::new(RegistryState {
        phase: String::from("idle"),
        ..Default::default()
    })
});
static RUNNING: AtomicBool = AtomicBool::new(false);

fn set_state(
    phase: &str,
    verified: bool,
    epoch: u64,
    seq: u64,
    message: impl Into<String>,
    error: impl Into<String>,
) {
    if let Ok(mut s) = STATE.lock() {
        s.phase = phase.to_owned();
        s.verified = verified;
        s.epoch = epoch;
        s.seq = seq;
        s.message = message.into();
        s.error = error.into();
    }
}

pub fn get_state_json() -> String {
    STATE
        .lock()
        .map(|s| {
            json!({
                "phase": s.phase,
                "verified": s.verified,
                "epoch": s.epoch,
                "seq": s.seq,
                "message": s.message,
                "error": s.error,
            })
            .to_string()
        })
        .unwrap_or_else(|_| {
            json!({
                "phase": "error",
                "verified": false,
                "epoch": 0,
                "seq": 0,
                "message": "",
                "error": "state lock error"
            })
            .to_string()
        })
}

pub fn start_sync(home_dir: PathBuf) -> i32 {
    if RUNNING.swap(true, Ordering::SeqCst) {
        return 0;
    }
    set_state(
        "verifying",
        false,
        0,
        0,
        "Verifying Ed25519 roles & registry.json...",
        "",
    );
    let spawned = std::thread::Builder::new()
        .name("HorizonRegSync".into())
        .spawn(move || {
            match run_sync(&home_dir) {
                Ok((epoch, seq, size)) => set_state(
                    "done",
                    true,
                    epoch,
                    seq,
                    format!("Ed25519 verified (epoch={epoch}, seq={seq}, {size} B)"),
                    "",
                ),
                Err(err) => set_state("error", false, 0, 0, "", err),
            }
            RUNNING.store(false, Ordering::SeqCst);
        });
    if spawned.is_err() {
        RUNNING.store(false, Ordering::SeqCst);
        set_state("error", false, 0, 0, "", "Failed spawning registry thread.");
        return -1;
    }
    0
}

fn fetch_capped(agent: &ureq::Agent, url: &str, cap: usize) -> Result<Vec<u8>, String> {
    let resp = agent
        .get(url)
        .timeout(Duration::from_secs(20))
        .call()
        .map_err(|e| format!("{url}: {e}"))?;
    if resp.status() != 200 {
        return Err(format!("{url}: HTTP {}", resp.status()));
    }
    let mut bytes = Vec::new();
    resp.into_reader()
        .take(cap as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("{url}: {e}"))?;
    if bytes.len() > cap {
        return Err(format!("{url}: response exceeded {cap} bytes"));
    }
    Ok(bytes)
}

fn run_sync(home_dir: &Path) -> Result<(u64, u64, usize), String> {
    let records = home_dir.join("registry.dist");
    let anchor = Anchor::built_in();
    dist_store::private_dir(&records, &anchor)?;

    let built_in: Vec<String> = horizon_addresses::DIST_BASES
        .iter()
        .map(|s| (*s).to_owned())
        .collect();
    let agent = ureq::AgentBuilder::new()
        .redirects(2)
        .timeout_connect(Duration::from_secs(10))
        .build();

    let refreshed = dist_store::refresh(&records, &anchor, &built_in, |url, cap| {
        fetch_capped(&agent, url, cap)
    })?;

    if !refreshed.snapshot.refused.is_empty() {
        crate::hilog_raw(
            crate::LOG_WARN,
            &format!(
                "Registry refresh refused {} envelope(s): {:?}",
                refreshed.snapshot.refused.len(),
                refreshed.snapshot.refused
            ),
        );
    }

    let list = refreshed.snapshot.list(dist::Kind::Registry)?;
    let registry = refreshed.snapshot.registry()?;
    let pin = &registry.index;
    if pin.size > MAX_INDEX_BYTES {
        return Err("Signed registry index exceeds 8 MiB limit".into());
    }

    let mut index_bytes: Option<Vec<u8>> = None;
    let mut last_err = String::new();
    for base in &registry.bases {
        let url = dist::fill(base, "objects", &pin.sha256);
        match fetch_capped(&agent, &url, pin.size as usize) {
            Ok(bytes) => {
                if bytes.len() as u64 == pin.size && sha256_hex(&bytes) == pin.sha256 {
                    index_bytes = Some(bytes);
                    break;
                }
                last_err = format!("{url}: signed size/sha256 mismatch");
            }
            Err(e) => {
                last_err = e;
            }
        }
    }
    let bytes = index_bytes.ok_or_else(|| {
        if last_err.is_empty() {
            "No mirror supplied a valid signed registry index".to_owned()
        } else {
            last_err
        }
    })?;

    // Validate JSON parses cleanly before replacing cache.
    let _: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|e| format!("Invalid registry index JSON: {e}"))?;

    let cache_dir = home_dir.join("cache");
    fs::create_dir_all(&cache_dir).map_err(|e| format!("mkdir cache: {e}"))?;
    let tmp = cache_dir.join(".registry_index.json.part");
    let final_path = cache_dir.join("registry_index.json");
    fs::write(&tmp, &bytes).map_err(|e| format!("write tmp index: {e}"))?;
    fs::rename(&tmp, &final_path).map_err(|e| format!("rename index: {e}"))?;

    let meta_path = cache_dir.join("registry_verified.json");
    let meta = json!({
        "verified": true,
        "epoch": list.epoch,
        "seq": list.seq,
        "issued_at": list.issued_at,
        "sha256": pin.sha256,
        "size": pin.size,
        "roles_end": format!("{:?}", refreshed.roles),
    });
    let _ = fs::write(meta_path, meta.to_string());

    Ok((list.epoch, list.seq, bytes.len()))
}
