"""Companion auto-compile HTTP daemon for Horizon HarmonyOS.

When configured in the phone launcher (`Settings -> Wasm 自动转码编译服务`),
tapping Install on a Horizon Registry `mod` or pure-mod_api `native-mod` sends
its URL + SHA-256 here. The server downloads via PC network, builds an
ABI-matched `mod.wasm` `.hmod` against the local game tree (using the warm
shared staging cache), caches outputs by SHA-256, and streams the `.hmod` back
to the phone — no HAP rebuild or re-signing required.

Usage:
    python D:\\horizon-ohos\\tools\\wasm-build-server.py --port 8787
    # USB shortcut: hdc rport tcp:8787 tcp:8787  -> use http://127.0.0.1:8787 on phone
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import pathlib
import sys
import threading
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ALLOWED_PREFIXES = (
    "https://github.com/",
    "https://objects.githubusercontent.com/",
    "https://release-assets.githubusercontent.com/",
    "https://dl.playhorizon.dev/",
)
CACHE_DIR = pathlib.Path(r"D:\horizon-ohos\upstream\horizon\target\ohos-wasm-cache")
MAX_BYTES = 128 * 1024 * 1024
BUILD_LOCK = threading.Lock()

_SPEC = importlib.util.spec_from_file_location(
    "build_wasm_hmod", pathlib.Path(__file__).with_name("build-wasm-hmod.py")
)
assert _SPEC and _SPEC.loader
_BUILDER = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_BUILDER)


def _is_allowed(url: str) -> bool:
    return any(url.startswith(p) for p in ALLOWED_PREFIXES)


def _sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


class Handler(BaseHTTPRequestHandler):
    def _send_json(self, status: int, body: dict) -> None:
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:
        if self.path == "/health":
            self._send_json(
                200,
                {"ok": True, "builder": "horizon-ohos-wasm", "rustc": "1.99.1"},
            )
            return
        self._send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        if self.path != "/build":
            self._send_json(404, {"error": "Not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > 16384:
                self._send_json(400, {"code": "BAD_REQUEST", "error": "Invalid payload size"})
                return
            req = json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception as exc:
            self._send_json(400, {"code": "BAD_JSON", "error": str(exc)})
            return

        url = str(req.get("url", "")).strip()
        expected_sha = str(req.get("sha256", "")).strip().lower()
        mod_hint = str(req.get("id", "mod")).strip()
        if not _is_allowed(url):
            self._send_json(400, {"code": "UNTRUSTED_HOST", "error": f"Disallowed host: {url}"})
            return
        if len(expected_sha) != 64:
            self._send_json(400, {"code": "MISSING_SHA256", "error": "SHA-256 required"})
            return

        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        src_path = CACHE_DIR / f"{expected_sha}.src.hmod"
        out_path = CACHE_DIR / f"{expected_sha}.wasm.hmod"
        meta_path = CACHE_DIR / f"{expected_sha}.meta.json"

        with BUILD_LOCK:
            if out_path.is_file() and meta_path.is_file():
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                data = out_path.read_bytes()
                self._send_hmod(data, meta["mod_id"], meta["wasm_sha256"])
                return

            try:
                http_req = urllib.request.Request(url, headers={"User-Agent": "HorizonOHOS-Builder/0.1"})
                with urllib.request.urlopen(http_req, timeout=120) as resp:
                    buf = resp.read(MAX_BYTES + 1)
                if len(buf) > MAX_BYTES:
                    self._send_json(413, {"code": "TOO_LARGE", "error": "Archive exceeds limit"})
                    return
                src_path.write_bytes(buf)
                actual_sha = _sha256_file(src_path)
                if actual_sha != expected_sha:
                    src_path.unlink(missing_ok=True)
                    self._send_json(422, {"code": "SHA256_MISMATCH", "error": "Source SHA-256 mismatch"})
                    return
            except Exception as exc:
                self._send_json(502, {"code": "DOWNLOAD_FAILED", "error": str(exc)})
                return

            try:
                mod_id, _ = _BUILDER.build_wasm_hmod(src_path, out_path)
                data = out_path.read_bytes()
                wasm_sha = hashlib.sha256(data).hexdigest()
                meta_path.write_text(
                    json.dumps({"mod_id": mod_id, "wasm_sha256": wasm_sha}),
                    encoding="utf-8",
                )
                self._send_hmod(data, mod_id, wasm_sha)
            except _BUILDER.BuildError as exc:
                if exc.code == "CONTENT_ONLY":
                    data = src_path.read_bytes()
                    self._send_hmod(data, mod_hint, expected_sha)
                    return
                self._send_json(422, {"code": exc.code, "error": str(exc)})
            except Exception as exc:
                self._send_json(500, {"code": "BUILD_ERROR", "error": str(exc)})

    def _send_hmod(self, data: bytes, mod_id: str, sha256_hex: str) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Horizon-Mod-Id", mod_id)
        self.send_header("X-Horizon-Wasm-Sha256", sha256_hex)
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt: str, *args) -> None:
        print(f"[wasm-builder] {fmt % args}", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8787)
    args = parser.parse_args()
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"Horizon OHOS Wasm builder listening on http://{args.host}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.", flush=True)


if __name__ == "__main__":
    main()
