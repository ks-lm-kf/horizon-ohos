"""Rebuild a Horizon Wasm or pure-mod_api native-mod .hmod against the local game tree.

Uses a shared staging directory (`_active`) so `target/horizon-mod` (std,
horizon-mod-api, horizon-mod-runtime) stays warm across subsequent builds.
No HAP rebuild or re-signing is needed: the output .hmod runs directly inside
the embedded Wasmtime Pulley64 interpreter on HarmonyOS NEXT.

Usage:
    python D:\\horizon-ohos\\tools\\build-wasm-hmod.py <input.hmod> <output.hmod>
"""
from __future__ import annotations

import pathlib
import re
import shutil
import subprocess
import sys
import zipfile

UPSTREAM = pathlib.Path(r"D:\horizon-ohos\upstream\horizon")
TOOL = UPSTREAM / "target" / "release" / "cargo-horizon-mod.exe"
ACTIVE_DIR = UPSTREAM / "target" / "ohos-wasm-builds" / "_active"


class BuildError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


def inspect_and_stage(src_hmod: pathlib.Path, work_dir: pathlib.Path) -> str:
    with zipfile.ZipFile(src_hmod) as zf:
        names = zf.namelist()
        if "horizon-mod.toml" not in names:
            raise BuildError("INVALID_ARCHIVE", "Missing horizon-mod.toml")
        manifest_text = zf.read("horizon-mod.toml").decode("utf-8")
        if "[[native.mixin]]" in manifest_text or "[[mixin]]" in manifest_text:
            raise BuildError(
                "MIXIN_REQUIRES_HAP_REBUILD",
                "Mod uses [[native.mixin]] source injection; requires rebuilding signed HAP",
            )
        if re.search(r"^\s*http\s*=", manifest_text, re.M) or re.search(
            r"^\s*websocket\s*=", manifest_text, re.M
        ):
            raise BuildError(
                "NATIVE_CAP_ONLY",
                "Mod requests native-only http/websocket capability; blocked in Wasm sandbox",
            )
        id_match = re.search(r'^id\s*=\s*["\']([a-zA-Z0-9_-]+)["\']', manifest_text, re.M)
        if not id_match:
            raise BuildError("INVALID_MANIFEST", "Could not find id in horizon-mod.toml")
        mod_id = id_match.group(1)

        has_rust = "Cargo.toml" in names and "src/lib.rs" in names
        if not has_rust:
            raise BuildError("CONTENT_ONLY", "No Rust source found; treat as content-only .hmod")

        work_dir.mkdir(parents=True, exist_ok=True)
        # Preserve work_dir/target for warm incremental builds; wipe previous source files.
        for child in list(work_dir.iterdir()):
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
                raise BuildError("UNSAFE_PATH", f"Unsafe archive path: {name}")
            dst = work_dir.joinpath(*rel.parts)
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(zf.read(name))

    # Rewrite Cargo.toml to point at local game tree's horizon-mod-api
    cargo_path = work_dir / "Cargo.toml"
    cargo = cargo_path.read_text(encoding="utf-8")
    cargo = re.sub(
        r'(horizon-mod-api\s*=\s*\{[^}]*path\s*=\s*)"[^"]+"',
        r'\1"../../../crates/horizon-mod-api"',
        cargo,
    )
    cargo = re.sub(r"^\[package\.metadata\.horizon\][^\[]*", "", cargo, flags=re.M | re.S)
    if "[workspace]" not in cargo:
        cargo = cargo.rstrip() + "\n\n[workspace]\n"
    cargo_path.write_text(cargo, encoding="utf-8")

    # Strip old [wasm] / [native] sections so cargo-horizon-mod packs a fresh wasm .hmod
    hm_path = work_dir / "horizon-mod.toml"
    hm_lines = []
    skip_section = False
    for line in manifest_text.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            sec = stripped.strip("[]").strip()
            skip_section = sec in ("wasm", "native")
            if skip_section:
                continue
        if not skip_section:
            hm_lines.append(line)
    hm_path.write_text("\n".join(hm_lines).rstrip() + "\n", encoding="utf-8")
    return mod_id


def build_wasm_hmod(src_hmod: pathlib.Path, out_hmod: pathlib.Path) -> tuple[str, int]:
    if not src_hmod.is_file():
        raise BuildError("NOT_FOUND", f"Input not found: {src_hmod}")
    if not TOOL.is_file():
        raise BuildError("NO_TOOL", f"cargo-horizon-mod not found: {TOOL}")

    mod_id = inspect_and_stage(src_hmod, ACTIVE_DIR)
    out_dir = ACTIVE_DIR / "target" / "horizon-mod"
    if out_dir.exists():
        for old in out_dir.glob("*.hmod"):
            old.unlink()

    res = subprocess.run([str(TOOL), "build", "--wasm"], cwd=str(ACTIVE_DIR))
    if res.returncode != 0:
        raise BuildError("BUILD_FAILED", f"cargo-horizon-mod exited with {res.returncode}")

    built_candidates = list(out_dir.glob("*.hmod"))
    if not built_candidates:
        raise BuildError("NO_OUTPUT", "No .hmod produced in target/horizon-mod")
    out_hmod.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(built_candidates[0], out_hmod)
    return mod_id, out_hmod.stat().st_size


def main() -> None:
    if len(sys.argv) != 3:
        print("Usage: build-wasm-hmod.py <input.hmod> <output.hmod>", file=sys.stderr)
        sys.exit(2)
    try:
        mod_id, size = build_wasm_hmod(
            pathlib.Path(sys.argv[1]).resolve(),
            pathlib.Path(sys.argv[2]).resolve(),
        )
        print(f"OK: {mod_id} -> {sys.argv[2]} ({size} bytes)")
    except BuildError as exc:
        print(f"ERROR [{exc.code}]: {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
