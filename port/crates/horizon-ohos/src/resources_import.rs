//! Safe zip importer for player-prepared `resources/26.3` archives on HarmonyOS NEXT.
//!
//! Security & correctness:
//!   - Rejects path traversal (`..`, absolute paths, drive letters, backslashes).
//!   - Automatically detects and strips an outer wrapper directory around `horizon-resources.json`.
//!   - Validates `horizon-resources.json` exists and parses as JSON after extraction.
//!   - Extracts on a background thread with live progress reported to ArkTS.

use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{LazyLock, Mutex};

use serde_json::json;
use zip::ZipArchive;

#[derive(Clone, Debug, Default)]
struct ImportState {
    phase: String,
    message: String,
    error: String,
}

static STATE: LazyLock<Mutex<ImportState>> = LazyLock::new(|| {
    Mutex::new(ImportState {
        phase: String::from("idle"),
        ..Default::default()
    })
});
static RUNNING: AtomicBool = AtomicBool::new(false);
static DONE: AtomicUsize = AtomicUsize::new(0);
static TOTAL: AtomicUsize = AtomicUsize::new(0);

fn set_state(phase: &str, message: impl Into<String>, error: impl Into<String>) {
    if let Ok(mut s) = STATE.lock() {
        s.phase = phase.to_owned();
        s.message = message.into();
        s.error = error.into();
    }
}

pub fn get_state_json() -> String {
    let (phase, message, error) = STATE
        .lock()
        .map(|s| (s.phase.clone(), s.message.clone(), s.error.clone()))
        .unwrap_or_else(|_| (String::from("error"), String::new(), String::from("lock error")));
    json!({
        "phase": phase,
        "done": DONE.load(Ordering::Relaxed),
        "total": TOTAL.load(Ordering::Relaxed),
        "message": message,
        "error": error,
    })
    .to_string()
}

fn sanitize_relative(raw: &str) -> Option<PathBuf> {
    if raw.contains('\\') || raw.contains('\0') {
        return None;
    }
    let path = Path::new(raw);
    if path.is_absolute() {
        return None;
    }
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::Normal(part) => out.push(part),
            Component::CurDir => {}
            _ => return None,
        }
    }
    if out.as_os_str().is_empty() {
        None
    } else {
        Some(out)
    }
}

fn find_manifest_prefix(archive: &mut ZipArchive<File>) -> Result<PathBuf, String> {
    for i in 0..archive.len() {
        let entry = archive
            .by_index(i)
            .map_err(|e| format!("Failed reading zip entry {i}: {e}"))?;
        if entry.is_dir() || is_symlink_entry(&entry) {
            continue;
        }
        let Ok(name) = entry.name() else {
            continue;
        };
        let Some(rel) = sanitize_relative(&name) else {
            continue;
        };
        if rel.file_name().and_then(|n| n.to_str()) == Some("horizon-resources.json") {
            let prefix = rel.parent().map(Path::to_path_buf).unwrap_or_default();
            return Ok(prefix);
        }
    }
    Err("No horizon-resources.json found inside the selected archive.".into())
}

fn run_import_with_cleanup(home_dir: &Path, zip_path: &Path) -> Result<String, String> {
    let result = run_import(home_dir, zip_path);
    // Remove only the launcher's staging copy so we never delete user files.
    if zip_path.parent() == Some(home_dir)
        && zip_path.file_name().and_then(|n| n.to_str()) == Some("import_tmp.zip")
    {
        let _ = fs::remove_file(zip_path);
    }
    result
}

pub fn start_import_zip(home_dir: PathBuf, zip_path: PathBuf) -> i32 {
    if RUNNING.swap(true, Ordering::SeqCst) {
        return 0;
    }
    DONE.store(0, Ordering::Relaxed);
    TOTAL.store(0, Ordering::Relaxed);
    set_state("scanning", "Inspecting selected archive...", "");

    let spawned = std::thread::Builder::new()
        .name("HorizonResImport".into())
        .spawn(move || {
            let res = run_import_with_cleanup(&home_dir, &zip_path);
            match res {
                Ok(msg) => set_state("done", msg, ""),
                Err(err) => set_state("error", "", err),
            }
            RUNNING.store(false, Ordering::SeqCst);
        });
    if spawned.is_err() {
        RUNNING.store(false, Ordering::SeqCst);
        set_state("error", "", "Failed spawning import thread.");
        return -1;
    }
    0
}

fn is_symlink_entry<R: Read>(entry: &zip::read::ZipFile<'_, R>) -> bool {
    entry
        .unix_mode()
        .is_some_and(|mode| (mode & 0o170000) == 0o120000)
}

fn run_import(home_dir: &Path, zip_path: &Path) -> Result<String, String> {
    let file = File::open(zip_path).map_err(|e| format!("Cannot open archive: {e}"))?;
    let mut archive = ZipArchive::new(file).map_err(|e| format!("Invalid zip archive: {e}"))?;
    let prefix = find_manifest_prefix(&mut archive)?;

    let target_dir = home_dir.join("resources").join("26.3");
    let staging_dir = home_dir.join("resources").join(".import_tmp");
    let backup_dir = home_dir.join("resources").join(".import_old");
    if staging_dir.exists() {
        let _ = fs::remove_dir_all(&staging_dir);
    }
    if backup_dir.exists() {
        let _ = fs::remove_dir_all(&backup_dir);
    }
    fs::create_dir_all(&staging_dir).map_err(|e| format!("mkdir staging failed: {e}"))?;

    let total = archive.len();
    TOTAL.store(total, Ordering::Relaxed);
    set_state("extracting", format!("Extracting resources (0/{total})..."), "");

    let mut extracted = 0usize;
    let mut skipped_unsafe = 0usize;
    for i in 0..total {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("Failed reading zip entry {i}: {e}"))?;
        if is_symlink_entry(&entry) {
            skipped_unsafe += 1;
            continue;
        }
        let Ok(name) = entry.name() else {
            skipped_unsafe += 1;
            continue;
        };
        let Some(rel) = sanitize_relative(&name) else {
            skipped_unsafe += 1;
            continue;
        };
        let stripped = if prefix.as_os_str().is_empty() {
            rel
        } else {
            let Ok(s) = rel.strip_prefix(&prefix) else {
                continue;
            };
            s.to_path_buf()
        };
        if stripped.as_os_str().is_empty() {
            continue;
        }
        let dest = staging_dir.join(&stripped);
        if entry.is_dir() {
            fs::create_dir_all(&dest).map_err(|e| format!("{}: {e}", dest.display()))?;
        } else {
            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent).map_err(|e| format!("{}: {e}", parent.display()))?;
            }
            let mut out = File::create(&dest).map_err(|e| format!("{}: {e}", dest.display()))?;
            io::copy(&mut entry, &mut out).map_err(|e| format!("{}: {e}", dest.display()))?;
            extracted += 1;
        }
        let done = i + 1;
        DONE.store(done, Ordering::Relaxed);
        if done % 50 == 0 || done == total {
            set_state("extracting", format!("Extracting resources ({done}/{total})..."), "");
        }
    }

    let manifest_path = staging_dir.join("horizon-resources.json");
    let mut manifest_text = String::new();
    File::open(&manifest_path)
        .and_then(|mut f| f.read_to_string(&mut manifest_text))
        .map_err(|e| format!("Missing horizon-resources.json after extract: {e}"))?;
    let _: serde_json::Value = serde_json::from_str(&manifest_text)
        .map_err(|e| format!("Invalid horizon-resources.json: {e}"))?;

    let had_old = target_dir.exists();
    if had_old {
        fs::rename(&target_dir, &backup_dir)
            .map_err(|e| format!("Failed staging old resources: {e}"))?;
    }
    if let Err(err) = fs::rename(&staging_dir, &target_dir) {
        if had_old {
            let _ = fs::rename(&backup_dir, &target_dir);
        }
        return Err(format!("Failed moving extracted resources: {err}"));
    }
    if backup_dir.exists() {
        let _ = fs::remove_dir_all(&backup_dir);
    }

    if skipped_unsafe > 0 {
        Ok(format!(
            "Imported {extracted} prepared resource files (skipped {skipped_unsafe} unsafe entries)."
        ))
    } else {
        Ok(format!("Imported {extracted} prepared resource files."))
    }
}
