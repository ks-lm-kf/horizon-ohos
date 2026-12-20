//! Official Mojang resource downloader for Horizon on HarmonyOS NEXT.
//!
//! Mirrors upstream `launcher/src/mojang.rs`:
//!   - Refuses to download unless a verified Minecraft: Java Edition owner is signed in.
//!   - Fetches `version_manifest_v2.json` from Mojang and checks the pinned 26.3 hashes
//!     from `research-lock.json`.
//!   - Downloads version JSON, client jar, asset index, and asset objects into
//!     `filesDir/horizon/minecraft/` with SHA-1 + size verification, resumable skipping,
//!     and cancellation support.
//!   - Does NOT bundle or embed any Mojang files.

use std::fs;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

use serde_json::{Value, json};
use sha1::{Digest, Sha1};

use crate::auth;

const VERSION_MANIFEST_URL: &str =
    "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json";
const OBJECTS_BASE_URL: &str = "https://resources.download.minecraft.net";
const RESEARCH_LOCK_JSON: &str = include_str!("../../../research-lock.json");
const ASSET_WORKERS: usize = 8;

#[derive(Clone, Debug)]
struct DlFile {
    url: String,
    sha1: String,
    size: Option<u64>,
    path: PathBuf,
}

#[derive(Clone, Debug)]
struct Pins {
    version: String,
    client_sha1: String,
    accepted_manifests: Vec<String>,
}

fn read_pins() -> Result<Pins, String> {
    let lock: Value = serde_json::from_str(RESEARCH_LOCK_JSON)
        .map_err(|e| format!("Invalid embedded research-lock.json: {e}"))?;
    let mc = &lock["minecraft"];
    let version = mc["version"]
        .as_str()
        .ok_or("research-lock.json missing minecraft.version")?
        .to_owned();
    let client_sha1 = mc["client_sha1"]
        .as_str()
        .ok_or("research-lock.json missing minecraft.client_sha1")?
        .to_owned();
    let mut accepted_manifests = Vec::new();
    if let Some(m) = mc["manifest_sha1"].as_str() {
        accepted_manifests.push(m.to_owned());
    }
    if let Some(arr) = mc["accepted_manifest_sha1"].as_array() {
        for v in arr {
            if let Some(s) = v.as_str() {
                accepted_manifests.push(s.to_owned());
            }
        }
    }
    Ok(Pins {
        version,
        client_sha1,
        accepted_manifests,
    })
}

fn agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(15))
        .timeout_read(Duration::from_secs(60))
        .timeout_write(Duration::from_secs(15))
        .build()
}

fn sha1_hex(bytes: &[u8]) -> String {
    let digest = Sha1::digest(bytes);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn sha1_file(path: &Path) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    let mut hasher = Sha1::new();
    let mut buf = [0u8; 65536];
    loop {
        let n = file.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    Some(digest.iter().map(|b| format!("{b:02x}")).collect())
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("{}: {e}", parent.display()))?;
    }
    let tmp = path.with_extension("part");
    fs::write(&tmp, bytes).map_err(|e| format!("{}: {e}", tmp.display()))?;
    fs::rename(&tmp, path).map_err(|e| format!("{}: {e}", path.display()))
}

fn fetch_bytes(http: &ureq::Agent, url: &str) -> Result<Vec<u8>, String> {
    let resp = http
        .get(url)
        .call()
        .map_err(|e| format!("GET {url} failed: {e}"))?;
    let mut out = Vec::new();
    resp.into_reader()
        .read_to_end(&mut out)
        .map_err(|e| format!("Read {url} failed: {e}"))?;
    Ok(out)
}

fn fetch_verified(http: &ureq::Agent, file: &DlFile) -> Result<Vec<u8>, String> {
    let bytes = fetch_bytes(http, &file.url)?;
    if let Some(expected) = file.size
        && bytes.len() as u64 != expected
    {
        return Err(format!(
            "{} size mismatch: got {} expected {expected}",
            file.url,
            bytes.len()
        ));
    }
    let actual = sha1_hex(&bytes);
    if !file.sha1.is_empty() && actual != file.sha1 {
        return Err(format!(
            "{} sha1 mismatch: got {actual} expected {}",
            file.url, file.sha1
        ));
    }
    Ok(bytes)
}

fn safe_relative(path: &str) -> Result<PathBuf, String> {
    let ok = !path.contains('\\')
        && Path::new(path)
            .components()
            .all(|c| matches!(c, Component::Normal(_)));
    ok.then(|| PathBuf::from(path))
        .ok_or_else(|| format!("Unsafe relative path: {path}"))
}

#[derive(Clone, Debug, Default)]
struct DlState {
    phase: String,
    message: String,
    error: String,
}

static STATE: LazyLock<Mutex<DlState>> = LazyLock::new(|| {
    Mutex::new(DlState {
        phase: String::from("idle"),
        ..Default::default()
    })
});
static RUNNING: AtomicBool = AtomicBool::new(false);
static CANCEL: AtomicBool = AtomicBool::new(false);
static DONE_FILES: AtomicUsize = AtomicUsize::new(0);
static TOTAL_FILES: AtomicUsize = AtomicUsize::new(0);
static BYTES_DONE: AtomicU64 = AtomicU64::new(0);

fn set_state(phase: &str, message: impl Into<String>, error: impl Into<String>) {
    if let Ok(mut s) = STATE.lock() {
        s.phase = phase.to_owned();
        s.message = message.into();
        s.error = error.into();
    }
}

pub fn get_state_json(home_dir: &Path) -> String {
    let (phase, message, error) = STATE
        .lock()
        .map(|s| (s.phase.clone(), s.message.clone(), s.error.clone()))
        .unwrap_or_else(|_| (String::from("error"), String::new(), String::from("lock error")));
    let resources_ready = home_dir
        .join("resources")
        .join("26.3")
        .join("horizon-resources.json")
        .is_file();
    let mojang_ready = home_dir
        .join("minecraft")
        .join("versions")
        .join("26.3")
        .join("26.3.jar")
        .is_file();
    json!({
        "phase": phase,
        "done": DONE_FILES.load(Ordering::Relaxed),
        "total": TOTAL_FILES.load(Ordering::Relaxed),
        "bytes_done": BYTES_DONE.load(Ordering::Relaxed),
        "message": message,
        "error": error,
        "mojang_ready": mojang_ready,
        "resources_ready": resources_ready,
    })
    .to_string()
}

pub fn cancel() {
    CANCEL.store(true, Ordering::SeqCst);
}

pub fn start(home_dir: PathBuf) -> i32 {
    if !auth::has_verified_owner() {
        set_state(
            "error",
            "",
            "Please sign in with a Microsoft account that owns Minecraft: Java Edition first.",
        );
        return -1;
    }
    if RUNNING.swap(true, Ordering::SeqCst) {
        return 0;
    }
    CANCEL.store(false, Ordering::SeqCst);
    DONE_FILES.store(0, Ordering::Relaxed);
    TOTAL_FILES.store(0, Ordering::Relaxed);
    BYTES_DONE.store(0, Ordering::Relaxed);
    set_state("manifest", "Fetching Mojang version manifest...", "");

    let spawned = std::thread::Builder::new()
        .name("HorizonMojangDL".into())
        .spawn(move || {
            let res = run_download(&home_dir);
            match res {
                Ok(()) => set_state(
                    "done",
                    "Official Minecraft 26.3 files downloaded and SHA-1 verified.",
                    "",
                ),
                Err(msg) if msg == "cancelled" => {
                    set_state("cancelled", "Download cancelled (resume supported).", "")
                }
                Err(msg) => set_state("error", "", msg),
            }
            RUNNING.store(false, Ordering::SeqCst);
        });

    if spawned.is_err() {
        RUNNING.store(false, Ordering::SeqCst);
        set_state("error", "", "Failed spawning download thread.");
        return -1;
    }
    0
}

fn run_download(home_dir: &Path) -> Result<(), String> {
    let pins = read_pins()?;
    let mc_dir = home_dir.join("minecraft");
    let ver_dir = mc_dir.join("versions").join(&pins.version);
    let manifest_path = ver_dir.join(format!("{}.json", pins.version));
    let client_path = ver_dir.join(format!("{}.jar", pins.version));
    let http = agent();

    if CANCEL.load(Ordering::SeqCst) {
        return Err("cancelled".into());
    }

    // 1. Version JSON (check existing SHA-1 first for resume).
    let manifest_bytes = if manifest_path.is_file()
        && sha1_file(&manifest_path).is_some_and(|h| pins.accepted_manifests.contains(&h))
    {
        fs::read(&manifest_path).map_err(|e| format!("{}: {e}", manifest_path.display()))?
    } else {
        let idx_bytes = fetch_bytes(&http, VERSION_MANIFEST_URL)?;
        let idx: Value = serde_json::from_slice(&idx_bytes)
            .map_err(|e| format!("Invalid version_manifest_v2.json: {e}"))?;
        let entry = idx["versions"]
            .as_array()
            .and_then(|arr| arr.iter().find(|v| v["id"].as_str() == Some(&pins.version)))
            .ok_or_else(|| format!("Version {} not found in Mojang manifest", pins.version))?;
        let url = entry["url"]
            .as_str()
            .ok_or("Version manifest entry missing url")?;
        let sha1 = entry["sha1"].as_str().unwrap_or("");
        let body = fetch_bytes(&http, url)?;
        let got_sha1 = sha1_hex(&body);
        if !sha1.is_empty() && got_sha1 != sha1 {
            return Err(format!(
                "Version JSON sha1 mismatch: got {got_sha1} expected {sha1}"
            ));
        }
        write_atomic(&manifest_path, &body)?;
        body
    };
    let manifest: Value = serde_json::from_slice(&manifest_bytes)
        .map_err(|e| format!("Invalid {}.json: {e}", pins.version))?;

    // 2. Client JAR.
    if CANCEL.load(Ordering::SeqCst) {
        return Err("cancelled".into());
    }
    set_state("client_jar", format!("Downloading Minecraft {} client jar...", pins.version), "");
    if sha1_file(&client_path).as_deref() != Some(pins.client_sha1.as_str()) {
        let client_meta = &manifest["downloads"]["client"];
        let file = DlFile {
            url: client_meta["url"]
                .as_str()
                .ok_or("Version JSON missing downloads.client.url")?
                .to_owned(),
            sha1: pins.client_sha1.clone(),
            size: client_meta["size"].as_u64(),
            path: client_path.clone(),
        };
        let bytes = fetch_verified(&http, &file)?;
        BYTES_DONE.fetch_add(bytes.len() as u64, Ordering::Relaxed);
        write_atomic(&client_path, &bytes)?;
    }

    // 3. Asset Index.
    if CANCEL.load(Ordering::SeqCst) {
        return Err("cancelled".into());
    }
    set_state("asset_index", "Downloading asset index...", "");
    let ai = &manifest["assetIndex"];
    let ai_id = ai["id"].as_str().ok_or("Version JSON missing assetIndex.id")?;
    let ai_file = DlFile {
        url: ai["url"]
            .as_str()
            .ok_or("Version JSON missing assetIndex.url")?
            .to_owned(),
        sha1: ai["sha1"].as_str().unwrap_or("").to_owned(),
        size: ai["size"].as_u64(),
        path: mc_dir
            .join("assets/indexes")
            .join(safe_relative(&format!("{ai_id}.json"))?),
    };
    let ai_bytes = if sha1_file(&ai_file.path).as_deref() == Some(ai_file.sha1.as_str())
        && !ai_file.sha1.is_empty()
    {
        fs::read(&ai_file.path).map_err(|e| format!("{}: {e}", ai_file.path.display()))?
    } else {
        let bytes = fetch_verified(&http, &ai_file)?;
        BYTES_DONE.fetch_add(bytes.len() as u64, Ordering::Relaxed);
        write_atomic(&ai_file.path, &bytes)?;
        bytes
    };

    // 4. Assets objects (deduped, parallel, resumable).
    let index_json: Value =
        serde_json::from_slice(&ai_bytes).map_err(|e| format!("Invalid asset index JSON: {e}"))?;
    let objects_map = index_json["objects"]
        .as_object()
        .ok_or("Asset index missing objects")?;
    let mut unique: std::collections::BTreeMap<String, Option<u64>> =
        std::collections::BTreeMap::new();
    for obj in objects_map.values() {
        if let Some(hash) = obj["hash"].as_str()
            && hash.len() == 40
            && hash.bytes().all(|b| b.is_ascii_hexdigit())
        {
            unique.insert(hash.to_owned(), obj["size"].as_u64());
        }
    }
    let files: Vec<DlFile> = unique
        .into_iter()
        .map(|(hash, size)| {
            let rel = format!("{}/{}", &hash[..2], hash);
            DlFile {
                url: format!("{OBJECTS_BASE_URL}/{rel}"),
                sha1: hash,
                size,
                path: mc_dir.join("assets/objects").join(rel),
            }
        })
        .collect();

    TOTAL_FILES.store(files.len(), Ordering::Relaxed);
    DONE_FILES.store(0, Ordering::Relaxed);
    set_state(
        "assets",
        format!("Downloading official assets (0/{})...", files.len()),
        "",
    );

    let next = AtomicUsize::new(0);
    let errors = AtomicUsize::new(0);
    let first_err: Mutex<Option<String>> = Mutex::new(None);
    let worker_count = ASSET_WORKERS.min(files.len().max(1));

    std::thread::scope(|scope| {
        for _ in 0..worker_count {
            let files_ref = &files;
            let next_ref = &next;
            let errors_ref = &errors;
            let first_err_ref = &first_err;
            scope.spawn(move || {
                let worker_http = agent();
                while let Some(file) = files_ref.get(next_ref.fetch_add(1, Ordering::Relaxed)) {
                    if CANCEL.load(Ordering::SeqCst) {
                        break;
                    }
                    let already_ok = sha1_file(&file.path).as_deref() == Some(file.sha1.as_str());
                    if !already_ok {
                        let mut got = fetch_verified(&worker_http, file);
                        for _ in 0..2 {
                            if got.is_ok() || CANCEL.load(Ordering::SeqCst) {
                                break;
                            }
                            got = fetch_verified(&worker_http, file);
                        }
                        match got.and_then(|bytes| {
                            let len = bytes.len() as u64;
                            write_atomic(&file.path, &bytes)?;
                            Ok(len)
                        }) {
                            Ok(len) => {
                                BYTES_DONE.fetch_add(len, Ordering::Relaxed);
                            }
                            Err(e) => {
                                errors_ref.fetch_add(1, Ordering::Relaxed);
                                if let Ok(mut guard) = first_err_ref.lock()
                                    && guard.is_none()
                                {
                                    *guard = Some(e);
                                }
                            }
                        }
                    }
                    let done = DONE_FILES.fetch_add(1, Ordering::Relaxed) + 1;
                    if done % 25 == 0 || done == files_ref.len() {
                        set_state(
                            "assets",
                            format!("Downloading official assets ({done}/{})...", files_ref.len()),
                            "",
                        );
                    }
                }
            });
        }
    });

    if CANCEL.load(Ordering::SeqCst) {
        return Err("cancelled".into());
    }
    let failed = errors.load(Ordering::Relaxed);
    if failed > 0 {
        let detail = first_err
            .into_inner()
            .ok()
            .flatten()
            .unwrap_or_default();
        return Err(format!("{failed} asset files failed (first: {detail})"));
    }
    Ok(())
}
