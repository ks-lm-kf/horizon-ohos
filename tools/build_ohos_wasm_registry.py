"""Scan Horizon's official registry index and compile compatible mods to Wasm `.hmod`.

Used both locally and by `.github/workflows/build-wasm-mods.yml` to publish
precompiled, ABI-matched `mod.wasm` `.hmod` packages + `ohos-wasm-index.json`
to GitHub Releases (`wasm-mods-v1`), so HarmonyOS devices can install and run
compatible mods inside Wasmtime Pulley64 without running `rustc` on the phone.

Status values in `ohos-wasm-index.json`:
  - `ready`: directly runnable on HarmonyOS (content/pack/shader or compiled Wasm)
  - `needs_build`: pure mod_api Rust mod not compiled in this run (or transient failure)
  - `unsupported`: requires [[native.mixin]], http/websocket, or native-only hooks
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import urllib.request
import zipfile

REGISTRY_ENVELOPE_URL = "https://dl.playhorizon.dev/dist/registry.json"
DEFAULT_RELEASE_BASE = (
    "https://github.com/ks-lm-kf/horizon-ohos/releases/download/wasm-mods-v1"
)
ALLOWED_PREFIXES = (
    "https://github.com/",
    "https://objects.githubusercontent.com/",
    "https://release-assets.githubusercontent.com/",
    "https://dl.playhorizon.dev/",
)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fetch_bytes(url: str, timeout: int = 90) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "HorizonOHOS-WasmCI/0.1"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def fetch_official_index() -> dict:
    env_json = json.loads(fetch_bytes(REGISTRY_ENVELOPE_URL).decode("utf-8"))
    payload = json.loads(base64.b64decode(env_json["payload"]).decode("utf-8"))
    index_meta = payload["index"]
    sha = index_meta["sha256"]
    bases = payload.get("bases") or ["https://dl.playhorizon.dev/mods/{tag}/{file}"]
    url = bases[0].replace("{tag}", "objects").replace("{file}", sha)
    raw = fetch_bytes(url)
    if sha256_bytes(raw) != sha:
        raise RuntimeError(f"Registry index SHA-256 mismatch: expected {sha}")
    return json.loads(raw.decode("utf-8"))


def classify_archive(hmod_path: pathlib.Path) -> tuple[str, str, str]:
    """Return (classification, mod_id, reason).

    classification in {"content", "rust_wasm", "wabt_wasm", "unsupported"}.
    """
    with zipfile.ZipFile(hmod_path) as zf:
        names = zf.namelist()
        if "horizon-mod.toml" not in names:
            return "unsupported", "", "missing horizon-mod.toml"
        manifest = zf.read("horizon-mod.toml").decode("utf-8", errors="replace")
        id_m = re.search(r'^id\s*=\s*["\']([a-zA-Z0-9_-]+)["\']', manifest, re.M)
        mod_id = id_m.group(1) if id_m else ""
        if "[[native.mixin]]" in manifest or "[[mixin]]" in manifest:
            return "unsupported", mod_id, "[[native.mixin]] requires rebuilding game binary"
        if re.search(r"^\s*http\s*=", manifest, re.M):
            return "unsupported", mod_id, "native-only [native] http capability"
        if re.search(r"^\s*websocket\s*=", manifest, re.M):
            return "unsupported", mod_id, "native-only [native] websocket capability"
        if "Cargo.toml" in names and "src/lib.rs" in names:
            src_all = ""
            for n in names:
                if n.endswith(".rs") and not n.endswith("/"):
                    try:
                        src_all += zf.read(n).decode("utf-8", errors="ignore") + "\n"
                    except Exception:
                        pass
            if "clipboard_text" in src_all or "set_clipboard_text" in src_all:
                return "rust_wasm", mod_id, "uses clipboard (check sdk)"
            return "rust_wasm", mod_id, ""
        if "mod.wasm" in names:
            return "wabt_wasm", mod_id, "precompiled wasm without Rust source"
        return "content", mod_id, ""


def stage_and_build(
    src_hmod: pathlib.Path,
    out_hmod: pathlib.Path,
    upstream: pathlib.Path,
    tool: pathlib.Path,
    active_dir: pathlib.Path,
) -> tuple[bool, str]:
    with zipfile.ZipFile(src_hmod) as zf:
        names = zf.namelist()
        manifest_text = zf.read("horizon-mod.toml").decode("utf-8")
        active_dir.mkdir(parents=True, exist_ok=True)
        for child in list(active_dir.iterdir()):
            if child.name == "target":
                continue
            if child.is_dir():
                shutil.rmtree(child)
            else:
                child.unlink()
        for name in names:
            if name in ("mod.wasm", "uses.json", "Cargo.lock") or name.endswith("/"):
                continue
            rel = pathlib.PurePosixPath(name)
            if rel.is_absolute() or ".." in rel.parts:
                return False, f"unsafe path: {name}"
            dst = active_dir.joinpath(*rel.parts)
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(zf.read(name))

    rel_api = os.path.relpath(upstream / "crates" / "horizon-mod-api", active_dir).replace("\\", "/")
    cargo_path = active_dir / "Cargo.toml"
    cargo = cargo_path.read_text(encoding="utf-8")
    cargo = re.sub(
        r'(horizon-mod-api\s*=\s*\{[^}]*path\s*=\s*)"[^"]+"',
        rf'\1"{rel_api}"',
        cargo,
    )
    cargo = re.sub(r"^\[package\.metadata\.horizon\][^\[]*", "", cargo, flags=re.M | re.S)
    if "[workspace]" not in cargo:
        cargo = cargo.rstrip() + "\n\n[workspace]\n"
    cargo_path.write_text(cargo, encoding="utf-8")

    hm_path = active_dir / "horizon-mod.toml"
    hm_lines = []
    skip = False
    for line in manifest_text.splitlines():
        s = line.strip()
        if s.startswith("[") and s.endswith("]"):
            sec = s.strip("[]").strip()
            skip = (
                sec == "wasm"
                or sec.startswith("wasm.")
                or sec == "native"
                or sec.startswith("native.")
            )
            if skip:
                continue
        if not skip:
            hm_lines.append(line)
    hm_path.write_text("\n".join(hm_lines).rstrip() + "\n", encoding="utf-8")

    out_dir = active_dir / "target" / "horizon-mod"
    if out_dir.exists():
        for old in out_dir.glob("*.hmod"):
            old.unlink()

    res = subprocess.run(
        [str(tool), "build", "--wasm"],
        cwd=str(active_dir),
        capture_output=True,
        text=True,
        timeout=300,
    )
    if res.returncode != 0:
        combined = (res.stderr or "") + "\n" + (res.stdout or "")
        lines = [ln.strip() for ln in combined.splitlines() if ln.strip()]
        interesting = [
            ln for ln in lines
            if ln.startswith("error[") or (ln.startswith("error:") and "Cargo group build failed" not in ln and "could not compile" not in ln)
        ]
        pick = interesting[:2] if interesting else lines[-3:]
        msg = " | ".join(pick)[:240]
        return False, msg or f"build exited {res.returncode}"

    candidates = list(out_dir.glob("*.hmod"))
    if not candidates:
        return False, "no .hmod emitted"
    out_hmod.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(candidates[0], out_hmod)
    return True, ""


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--upstream", required=True)
    parser.add_argument("--tool", required=True)
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--release-base", default=DEFAULT_RELEASE_BASE)
    parser.add_argument("--prev-index", default="")
    parser.add_argument("--batch-limit", type=int, default=40)
    parser.add_argument("--kind", default="all", choices=["all", "mod", "native-mod"])
    parser.add_argument("--retry-failed", action="store_true")
    args = parser.parse_args()

    upstream = pathlib.Path(args.upstream).resolve()
    tool = pathlib.Path(args.tool).resolve()
    out_dir = pathlib.Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    work_dl = out_dir / "_dl"
    work_dl.mkdir(parents=True, exist_ok=True)
    active_dir = upstream / "target" / "ohos-wasm-builds" / "_active"

    prev_entries: dict[str, dict] = {}
    if args.prev_index and pathlib.Path(args.prev_index).is_file():
        prev_json = json.loads(pathlib.Path(args.prev_index).read_text(encoding="utf-8"))
        for k, v in prev_json.get("entries", {}).items():
            prev_entries[k] = v

    upstream_commit = subprocess.check_output(
        ["git", "-C", str(upstream), "rev-parse", "HEAD"], text=True
    ).strip()

    index = fetch_official_index()
    entries: dict[str, dict] = {}
    built_count = 0

    for proj in index.get("projects", []):
        pid = proj.get("id", "")
        kind = proj.get("kind", "")
        versions = proj.get("versions") or []
        if not pid or not versions:
            continue
        ver = versions[0]
        fmeta = ver.get("file") or {}
        if not isinstance(fmeta, dict):
            continue
        vstr = str(ver.get("version", ""))
        url = str(fmeta.get("url", ""))
        src_sha = str(fmeta.get("sha256", "")).lower()

        if kind in ("resourcepack", "datapack", "shader", "shaderpack"):
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "src_sha256": src_sha,
                "status": "ready",
                "mode": "direct",
                "reason": "",
            }
            continue

        if kind not in ("mod", "native-mod"):
            continue
        if args.kind != "all" and kind != args.kind:
            if pid in prev_entries:
                entries[pid] = prev_entries[pid]
            continue

        prev = prev_entries.get(pid)
        if (
            prev
            and prev.get("src_sha256") == src_sha
            and prev.get("upstream_commit") == upstream_commit
            and (
                prev.get("status") in ("ready", "unsupported")
                or (
                    not args.retry_failed
                    and prev.get("status") == "needs_build"
                    and prev.get("reason") != "queued for next workflow batch"
                )
            )
        ):
            entries[pid] = prev
            continue

        if not any(url.startswith(p) for p in ALLOWED_PREFIXES):
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "unsupported",
                "mode": "none",
                "reason": "untrusted download host",
            }
            continue

        if built_count >= args.batch_limit:
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "needs_build",
                "mode": "wasm_build",
                "reason": "queued for next workflow batch",
            }
            continue

        dl_path = work_dl / f"{pid}.hmod"
        try:
            raw = fetch_bytes(url, timeout=90)
            if src_sha and sha256_bytes(raw) != src_sha:
                raise RuntimeError("source sha256 mismatch")
            dl_path.write_bytes(raw)
        except Exception as exc:
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "needs_build",
                "mode": "wasm_build",
                "reason": f"download failed: {exc}"[:200],
            }
            continue

        try:
            cls, real_id, reason = classify_archive(dl_path)
        except Exception as exc:
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "unsupported",
                "mode": "none",
                "reason": f"invalid archive: {exc}"[:200],
            }
            continue

        if cls == "content":
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "mod_id": real_id or pid,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "ready",
                "mode": "direct",
                "reason": "content-only",
            }
            continue

        if cls == "unsupported":
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "mod_id": real_id or pid,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "unsupported",
                "mode": "none",
                "reason": reason,
            }
            continue

        if cls == "wabt_wasm":
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "mod_id": real_id or pid,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "needs_build",
                "mode": "wabt_compat",
                "reason": reason,
            }
            continue

        built_count += 1
        safe_name = f"{pid}-{re.sub(r'[^a-zA-Z0-9._-]', '_', vstr)}.hmod"
        out_hmod = out_dir / safe_name
        print(f"[{built_count}/{args.batch_limit}] Building {pid} ({kind} {vstr}) ...", flush=True)
        try:
            ok, err_msg = stage_and_build(dl_path, out_hmod, upstream, tool, active_dir)
        except subprocess.TimeoutExpired:
            ok, err_msg = False, "build timed out (300s)"
        if ok:
            data = out_hmod.read_bytes()
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "mod_id": real_id or pid,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "ready",
                "mode": "hosted_wasm",
                "file": safe_name,
                "url": f"{args.release_base.rstrip('/')}/{safe_name}",
                "size": len(data),
                "sha256": sha256_bytes(data),
                "reason": "",
            }
        else:
            entries[pid] = {
                "kind": kind,
                "version": vstr,
                "mod_id": real_id or pid,
                "src_sha256": src_sha,
                "upstream_commit": upstream_commit,
                "status": "unsupported" if "native" in err_msg.lower() else "needs_build",
                "mode": "wasm_build",
                "reason": err_msg,
            }
        dl_path.unlink(missing_ok=True)

    shutil.rmtree(work_dl, ignore_errors=True)
    summary = {"ready": 0, "needs_build": 0, "unsupported": 0}
    for e in entries.values():
        s = e.get("status", "needs_build")
        summary[s] = summary.get(s, 0) + 1

    out_index = {
        "schema": 1,
        "upstream_commit": upstream_commit,
        "summary": summary,
        "entries": entries,
    }
    (out_dir / "ohos-wasm-index.json").write_text(
        json.dumps(out_index, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )
    print(f"Summary: {summary}", flush=True)


if __name__ == "__main__":
    main()
