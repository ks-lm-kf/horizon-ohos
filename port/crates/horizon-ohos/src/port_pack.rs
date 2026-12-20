//! On-device Java mod content conversion (`horizon-port-pack::carry`) and
//! safe Modrinth `.mrpack` modpack importer into isolated instances.
//!
//! No JVM is used or bundled: Java bytecode (`.class` / Mixins) is counted and
//! left out; assets, models, blockstates, textures, lang, recipes, loot tables,
//! and tags convert natively to Horizon content mods (`horizon-mods/<id>/`).

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

use horizon_port_pack::{carry, jar};
use serde_json::{Value, json};
use sha1::Digest as _;
use zip::ZipArchive;

const MAX_DOWNLOAD_BYTES: u64 = 64 << 20;
const ALLOWED_CDN_PREFIX: &str = "https://cdn.modrinth.com/";

#[derive(Clone, Debug, Default)]
struct PortState {
    phase: String,
    kind: String, // "jar" | "mrpack"
    message: String,
    error: String,
    report_json: String,
}

static STATE: LazyLock<Mutex<PortState>> = LazyLock::new(|| {
    Mutex::new(PortState {
        phase: String::from("idle"),
        ..Default::default()
    })
});
static RUNNING: AtomicBool = AtomicBool::new(false);

fn set_state(
    phase: &str,
    kind: &str,
    message: impl Into<String>,
    error: impl Into<String>,
    report_json: impl Into<String>,
) {
    if let Ok(mut s) = STATE.lock() {
        s.phase = phase.to_owned();
        s.kind = kind.to_owned();
        s.message = message.into();
        s.error = error.into();
        s.report_json = report_json.into();
    }
}

pub fn get_state_json() -> String {
    STATE
        .lock()
        .map(|s| {
            json!({
                "phase": s.phase,
                "kind": s.kind,
                "message": s.message,
                "error": s.error,
                "report": s.report_json,
            })
            .to_string()
        })
        .unwrap_or_else(|_| {
            json!({
                "phase": "error",
                "kind": "",
                "message": "",
                "error": "state lock error",
                "report": ""
            })
            .to_string()
        })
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

fn is_symlink_entry<R: Read>(entry: &zip::read::ZipFile<'_, R>) -> bool {
    entry
        .unix_mode()
        .is_some_and(|mode| (mode & 0o170000) == 0o120000)
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<(), String> {
    fs::create_dir_all(dst).map_err(|e| format!("mkdir {}: {e}", dst.display()))?;
    for entry in fs::read_dir(src).map_err(|e| format!("read_dir {}: {e}", src.display()))? {
        let entry = entry.map_err(|e| e.to_string())?;
        let from = entry.path();
        let to = dst.join(entry.file_name());
        if from.is_dir() {
            copy_dir_recursive(&from, &to)?;
        } else {
            fs::copy(&from, &to).map_err(|e| format!("copy {}: {e}", to.display()))?;
        }
    }
    Ok(())
}

fn enable_content_mod(game_dir: &Path, mod_id: &str) {
    let path = game_dir.join("horizon-mods.txt");
    let raw = fs::read_to_string(&path).unwrap_or_default();
    let key = format!("mod.{mod_id}");
    let mut seen = false;
    let mut lines: Vec<String> = Vec::new();
    for line in raw.lines() {
        let line = line.trim_end_matches('\r');
        if let Some((k, _)) = line.split_once(':')
            && k == key
        {
            lines.push(format!("{key}:true"));
            seen = true;
            continue;
        }
        if !line.is_empty() {
            lines.push(line.to_owned());
        }
    }
    if !seen {
        lines.push(format!("{key}:true"));
    }
    let _ = fs::write(&path, format!("{}\n", lines.join("\n")));
}

fn load_vanilla_blocks(resources_dir: &Path) -> Option<BTreeSet<String>> {
    let text = fs::read_to_string(resources_dir.join("facts.json")).ok()?;
    let val: Value = serde_json::from_str(&text).ok()?;
    let defaults = val.get("defaults")?.as_object()?;
    Some(defaults.keys().cloned().collect())
}

fn cleanup_staging_file(home_dir: &Path, path: &Path, expected_name: &str) {
    if path.parent() == Some(home_dir)
        && path.file_name().and_then(|n| n.to_str()) == Some(expected_name)
    {
        let _ = fs::remove_file(path);
    }
}

pub fn start_port_jar(home_dir: PathBuf, jar_path: PathBuf) -> i32 {
    if RUNNING.swap(true, Ordering::SeqCst) {
        return 0;
    }
    set_state("running", "jar", "Converting Java .jar content...", "", "");
    let spawned = std::thread::Builder::new()
        .name("HorizonPortJar".into())
        .spawn(move || {
            let res = run_port_jar(&home_dir, &jar_path);
            cleanup_staging_file(&home_dir, &jar_path, "port_tmp.jar");
            match res {
                Ok((msg, report)) => set_state("done", "jar", msg, "", report),
                Err(err) => set_state("error", "jar", "", err, ""),
            }
            RUNNING.store(false, Ordering::SeqCst);
        });
    if spawned.is_err() {
        RUNNING.store(false, Ordering::SeqCst);
        set_state("error", "jar", "", "Failed spawning jar port thread.", "");
        return -1;
    }
    0
}

fn run_port_jar(home_dir: &Path, jar_path: &Path) -> Result<(String, String), String> {
    let (_, game_dir) = crate::resolve_game_dir(home_dir);
    let mods_dir = game_dir.join("horizon-mods");
    fs::create_dir_all(&mods_dir).map_err(|e| format!("mkdir horizon-mods: {e}"))?;

    let info = jar::read(jar_path)?;
    if info.mod_id.is_empty() {
        return Err("No valid mod metadata (fabric.mod.json / mods.toml) found in jar.".into());
    }
    let folder = carry::folder_id(&info.mod_id)
        .ok_or_else(|| format!("Invalid mod id {:?} for Horizon content folder.", info.mod_id))?;

    let resources_dir = home_dir.join("resources").join("26.3");
    let vanilla = load_vanilla_blocks(&resources_dir);
    let allowed = |b: &str| vanilla.as_ref().is_none_or(|set| set.contains(b));
    let mod_id_owned = info.mod_id.clone();
    let loaded = |m: &str| m == "minecraft" || m == mod_id_owned;
    let in_pack = |m: &str| m == mod_id_owned;
    let pack = carry::Pack {
        loaded: &loaded,
        mods: &in_pack,
    };
    let conventions: BTreeMap<String, BTreeMap<String, Value>> = BTreeMap::new();

    let staging = mods_dir.join(".port_tmp");
    if staging.exists() {
        let _ = fs::remove_dir_all(&staging);
    }
    fs::create_dir_all(&staging).map_err(|e| format!("mkdir .port_tmp: {e}"))?;

    let report = carry::carry(jar_path, &info, &staging, None, &allowed, &pack, &conventions)?;
    let carry_src = staging.join("carry");
    if !carry_src.is_dir() || report.copied == 0 {
        let _ = fs::remove_dir_all(&staging);
        return Err(format!(
            "Mod {} ({}) contains no convertible content files ({} Java classes ignored).",
            info.name, info.mod_id, info.census.classes
        ));
    }

    let dest = mods_dir.join(&folder);
    if dest.exists() {
        let _ = fs::remove_dir_all(&dest);
    }
    if let Err(err) = copy_dir_recursive(&carry_src, &dest) {
        let _ = fs::remove_dir_all(&staging);
        return Err(err);
    }
    let _ = fs::remove_dir_all(&staging);
    enable_content_mod(&game_dir, &folder);

    let summary = json!({
        "mod_id": folder,
        "name": info.name,
        "version": info.version,
        "copied": report.copied,
        "blocks": report.blocks.len(),
        "items": report.items,
        "recipes_upgraded": report.recipes_upgraded,
        "loot_tables_upgraded": report.loot_tables_upgraded,
        "old_layout": report.old_layout,
        "folders_renamed": report.folders_renamed,
        "outside": report.outside.len(),
        "java_classes_ignored": info.census.classes,
        "mixins_ignored": info.census.mixin_configs,
    });
    let msg = format!(
        "Converted {} -> horizon-mods/{} ({} files, {} Java classes ignored)",
        info.name, folder, report.copied, info.census.classes
    );
    Ok((msg, summary.to_string()))
}

pub fn start_import_mrpack(home_dir: PathBuf, mrpack_path: PathBuf) -> i32 {
    if RUNNING.swap(true, Ordering::SeqCst) {
        return 0;
    }
    set_state("running", "mrpack", "Inspecting .mrpack archive...", "", "");
    let spawned = std::thread::Builder::new()
        .name("HorizonMrpack".into())
        .spawn(move || {
            let res = run_import_mrpack(&home_dir, &mrpack_path);
            cleanup_staging_file(&home_dir, &mrpack_path, "mrpack_tmp.mrpack");
            match res {
                Ok((msg, report)) => set_state("done", "mrpack", msg, "", report),
                Err(err) => set_state("error", "mrpack", "", err, ""),
            }
            RUNNING.store(false, Ordering::SeqCst);
        });
    if spawned.is_err() {
        RUNNING.store(false, Ordering::SeqCst);
        set_state("error", "mrpack", "", "Failed spawning mrpack thread.", "");
        return -1;
    }
    0
}

fn slugify_instance(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() {
            out.push((b as char).to_ascii_lowercase());
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
        if out.len() >= 32 {
            break;
        }
    }
    let trimmed = out.trim_matches('-').to_owned();
    if trimmed.is_empty() || trimmed == "default" {
        String::from("mrpack")
    } else {
        trimmed
    }
}

fn register_instance(home_dir: &Path, desired_name: &str) -> Result<(String, PathBuf), String> {
    let instances_path = home_dir.join("instances.json");
    let mut items: Vec<Value> = fs::read_to_string(&instances_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    let existing_ids: BTreeSet<String> = items
        .iter()
        .filter_map(|v| v.get("id").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let base_slug = slugify_instance(desired_name);
    let mut id = base_slug.clone();
    let mut suffix = 2u32;
    while existing_ids.contains(&id) {
        id = format!("{base_slug}-{suffix}");
        suffix += 1;
    }
    let inst_dir = home_dir.join("instances").join(&id);
    fs::create_dir_all(&inst_dir).map_err(|e| format!("mkdir instance: {e}"))?;
    crate::ensure_mobile_defaults(home_dir, &id, &inst_dir);

    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    items.push(json!({
        "id": id,
        "name": desired_name,
        "createdMs": now_ms
    }));
    let body = serde_json::to_string_pretty(&items).map_err(|e| e.to_string())?;
    fs::write(&instances_path, body).map_err(|e| format!("write instances.json: {e}"))?;
    let _ = fs::write(home_dir.join("selected_instance.txt"), &id);
    Ok((id, inst_dir))
}

fn sha512_hex(bytes: &[u8]) -> String {
    let digest = sha2::Sha512::digest(bytes);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn sha1_hex(bytes: &[u8]) -> String {
    let digest = sha1::Sha1::digest(bytes);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn is_blocked_override_ext(rel: &Path) -> bool {
    let Some(ext) = rel.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "jar" | "so" | "dll" | "exe" | "dylib" | "bat" | "sh" | "ps1"
    )
}

fn run_import_mrpack(home_dir: &Path, mrpack_path: &Path) -> Result<(String, String), String> {
    let file = File::open(mrpack_path).map_err(|e| format!("open mrpack: {e}"))?;
    let mut archive = ZipArchive::new(file).map_err(|e| format!("invalid mrpack zip: {e}"))?;

    let mut index_text = String::new();
    {
        let mut entry = archive
            .by_name("modrinth.index.json")
            .map_err(|_| "Missing modrinth.index.json inside .mrpack archive.".to_owned())?;
        entry
            .read_to_string(&mut index_text)
            .map_err(|e| format!("read modrinth.index.json: {e}"))?;
    }
    let index: Value = serde_json::from_str(index_text.trim_start_matches('\u{feff}'))
        .map_err(|e| format!("invalid modrinth.index.json: {e}"))?;
    let pack_name = index
        .get("name")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Imported Modpack")
        .to_owned();
    let mc_ver = index
        .pointer("/dependencies/minecraft")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();

    let (inst_id, inst_dir) = register_instance(home_dir, &pack_name)?;

    // Extract safe overrides/ and client-overrides/ (skipping executables/jars/symlinks).
    let mut overrides_extracted = 0usize;
    let mut overrides_skipped = 0usize;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).map_err(|e| e.to_string())?;
        if entry.is_dir() || is_symlink_entry(&entry) {
            continue;
        }
        let Ok(raw_name) = entry.name() else {
            continue;
        };
        let rest = raw_name
            .strip_prefix("overrides/")
            .or_else(|| raw_name.strip_prefix("client-overrides/"));
        let Some(rest) = rest else {
            continue;
        };
        let Some(rel) = sanitize_relative(rest) else {
            overrides_skipped += 1;
            continue;
        };
        if is_blocked_override_ext(&rel) {
            overrides_skipped += 1;
            continue;
        }
        let dest = inst_dir.join(&rel);
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
        }
        let mut out = File::create(&dest).map_err(|e| format!("create {}: {e}", dest.display()))?;
        io::copy(&mut entry, &mut out).map_err(|e| format!("write {}: {e}", dest.display()))?;
        overrides_extracted += 1;
    }

    // Download supported files[] (resourcepacks / shaderpacks / datapacks) from Modrinth CDN.
    let agent = ureq::AgentBuilder::new()
        .redirects(2)
        .timeout_connect(Duration::from_secs(10))
        .build();
    let files = index
        .get("files")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut downloaded = 0usize;
    let mut failed_dl = 0usize;
    let mut java_jars_listed = 0usize;

    for (idx, f) in files.iter().enumerate() {
        let raw_path = f.get("path").and_then(Value::as_str).unwrap_or("");
        let Some(rel) = sanitize_relative(raw_path) else {
            continue;
        };
        let top = rel
            .components()
            .next()
            .and_then(|c| c.as_os_str().to_str())
            .unwrap_or("");
        if top == "mods" || raw_path.ends_with(".jar") {
            java_jars_listed += 1;
            continue;
        }
        if !matches!(top, "resourcepacks" | "shaderpacks" | "datapacks") {
            continue;
        }
        let client_env = f
            .pointer("/env/client")
            .and_then(Value::as_str)
            .unwrap_or("required");
        if client_env == "unsupported" {
            continue;
        }
        let url = f
            .get("downloads")
            .and_then(Value::as_array)
            .and_then(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .find(|u| u.starts_with(ALLOWED_CDN_PREFIX))
            });
        let Some(url) = url else {
            failed_dl += 1;
            continue;
        };
        let expected_sha512 = f
            .pointer("/hashes/sha512")
            .and_then(Value::as_str)
            .map(str::to_ascii_lowercase);
        let expected_sha1 = f
            .pointer("/hashes/sha1")
            .and_then(Value::as_str)
            .map(str::to_ascii_lowercase);
        if expected_sha512.is_none() && expected_sha1.is_none() {
            failed_dl += 1;
            continue;
        }
        set_state(
            "running",
            "mrpack",
            format!("Downloading pack asset ({}/{})...", idx + 1, files.len()),
            "",
            "",
        );
        let resp = match agent.get(url).timeout(Duration::from_secs(40)).call() {
            Ok(r) if r.status() == 200 => r,
            _ => {
                failed_dl += 1;
                continue;
            }
        };
        let mut bytes = Vec::new();
        if resp
            .into_reader()
            .take(MAX_DOWNLOAD_BYTES + 1)
            .read_to_end(&mut bytes)
            .is_err()
            || bytes.len() as u64 > MAX_DOWNLOAD_BYTES
        {
            failed_dl += 1;
            continue;
        }
        let hash_ok = if let Some(exp) = expected_sha512.as_deref() {
            sha512_hex(&bytes) == exp
        } else if let Some(exp) = expected_sha1.as_deref() {
            sha1_hex(&bytes) == exp
        } else {
            false
        };
        if !hash_ok {
            failed_dl += 1;
            continue;
        }
        let dest = inst_dir.join(&rel);
        if let Some(parent) = dest.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let part = dest.with_extension("part");
        if fs::write(&part, &bytes).is_ok() && fs::rename(&part, &dest).is_ok() {
            downloaded += 1;
        } else {
            let _ = fs::remove_file(&part);
            failed_dl += 1;
        }
    }

    let report = json!({
        "instance_id": inst_id,
        "name": pack_name,
        "minecraft": mc_ver,
        "overrides_extracted": overrides_extracted,
        "overrides_skipped": overrides_skipped,
        "assets_downloaded": downloaded,
        "assets_failed": failed_dl,
        "java_jars_listed": java_jars_listed,
    });
    let msg = format!(
        "Imported \"{pack_name}\" -> {inst_id} ({overrides_extracted} overrides, {downloaded} packs, {java_jars_listed} Java .jar listed/skipped)"
    );
    Ok((msg, report.to_string()))
}
