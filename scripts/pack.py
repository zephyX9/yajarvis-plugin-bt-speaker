#!/usr/bin/env python3
"""Собрать релизные jarvis-plugin.zip и SHA256SUMS из папки plugin/.

Запуск:
    python scripts/pack.py

Результат:
    dist/jarvis-plugin.zip
    dist/SHA256SUMS

Архив детерминированный: одинаковые файлы дают одинаковый SHA256.
В ZIP попадают только файлы из plugin/; служебные файлы и README пропускаются.
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "plugin"
OUT = ROOT / "dist"
ZIP_NAME = "jarvis-plugin.zip"
ZIP_DATE = (1980, 1, 1, 0, 0, 0)
MAX_ZIP = 24 * 1024 * 1024
MAX_UNPACKED = 48 * 1024 * 1024
MAX_LUA = 512 * 1024

SKIP_DIRS = {".git", ".github", ".idea", ".vscode", "__pycache__", "__MACOSX", ".pytest_cache"}
SKIP_FILES = {".DS_Store", "Thumbs.db", "desktop.ini", "SHA256SUMS", "SHA256SUMS.txt"}
SKIP_SUFFIXES = (".zip", ".pyc", ".pyo", ".md")


def collect() -> dict[str, bytes]:
    if not SRC.is_dir():
        raise SystemExit(f"Нет папки пакета: {SRC}")
    files: dict[str, bytes] = {}
    for root, dirs, names in os.walk(SRC, followlinks=False):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(names):
            path = Path(root) / name
            rel = path.relative_to(SRC).as_posix()
            if name in SKIP_FILES or name.startswith("._") or name.lower().endswith(SKIP_SUFFIXES):
                continue
            if path.is_symlink() or not path.is_file():
                raise SystemExit(f"В пакете допустимы только обычные файлы: {rel}")
            files[rel] = path.read_bytes()
    return files


def validate(files: dict[str, bytes]) -> dict:
    raw = files.get("plugin.json")
    if raw is None:
        raise SystemExit("В plugin/ нет plugin.json")
    if len(raw) > 256 * 1024:
        raise SystemExit("plugin.json больше 256 КБ")
    try:
        manifest = json.loads(raw)
    except (json.JSONDecodeError, UnicodeDecodeError) as e:
        raise SystemExit(f"plugin.json не JSON: {e}")
    if manifest.get("kind") != "lua":
        raise SystemExit("pack.py умеет собирать только Lua-плагины (kind=lua)")
    main = manifest.get("main")
    if not isinstance(main, str) or not main or main not in files:
        raise SystemExit(f"main={main!r} не найден в plugin/")
    if manifest.get("live_page") is True:
        blob = b"".join(d for n, d in files.items() if n.endswith(".lua"))
        if b"page_render" not in blob:
            raise SystemExit("live_page=true, но в Lua-коде нет page_render")
    lua_total = sum(len(d) for n, d in files.items() if n.endswith(".lua"))
    if lua_total > MAX_LUA:
        raise SystemExit(f"Lua-кода {lua_total} байт > 512 КБ")
    total = sum(len(d) for d in files.values())
    if total > MAX_UNPACKED:
        raise SystemExit(f"Распакованный пакет {total} байт > 48 МБ")
    return manifest


def build_zip(files: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for rel in sorted(files):
            info = zipfile.ZipInfo(rel, date_time=ZIP_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            zf.writestr(info, files[rel], compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    return buf.getvalue()


def main() -> int:
    files = collect()
    manifest = validate(files)
    data = build_zip(files)
    if len(data) > MAX_ZIP:
        raise SystemExit(f"ZIP {len(data)} байт > 24 МБ")
    digest = hashlib.sha256(data).hexdigest()

    OUT.mkdir(parents=True, exist_ok=True)
    zip_path = OUT / ZIP_NAME
    zip_path.write_bytes(data)
    sums_path = OUT / "SHA256SUMS"
    sums_path.write_text(f"{digest}  {ZIP_NAME}\n", encoding="utf-8")

    print(f"Манифест: {manifest.get('id')} {manifest.get('version')} ({manifest.get('name')})")
    for rel in sorted(files):
        print(f"  + {rel} ({len(files[rel])} байт)")
    print(f"[OK] {zip_path} — {len(data)} байт, SHA256 {digest}")
    print(f"[OK] {sums_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
