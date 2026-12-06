from __future__ import annotations

import ipaddress
import json
import mimetypes
import os
import re
import socket
import stat
import subprocess
import sys
from functools import partial
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote

from .i18n import t

_CLIENT_DISCONNECT_ERRORS = (
    BrokenPipeError,
    ConnectionResetError,
    ConnectionAbortedError,
    TimeoutError,
)

_BENCHMARK_NET = ipaddress.ip_network("198.18.0.0/15")
_CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
_VIRTUAL_IFACE_PREFIXES = (
    "lo",
    "utun",
    "tun",
    "tap",
    "ppp",
    "awdl",
    "llw",
    "gif",
    "stf",
    "anpi",
    "ap",
    "bridge",
    "vmnet",
    "vboxnet",
    "docker",
    "veth",
    "tailscale",
    "wg",
    "feth",
    "ipsec",
)
_IFACE_HEADER_RE = re.compile(r"^([a-zA-Z0-9_.-]+):\s+flags=.*<([^>]*)>")
_INET_IP_RE = re.compile(r"^\s+inet\s+(\d+\.\d+\.\d+\.\d+)\b")


def _is_usable_lan_ip(ip_str: str) -> bool:
    """判断 IPv4 地址是否为可用于局域网直连的非虚拟/非回环地址。"""
    try:
        ip = ipaddress.IPv4Address(ip_str)
    except ValueError:
        return False
    if (
        ip.is_loopback
        or ip.is_link_local
        or ip.is_unspecified
        or ip.is_multicast
        or ip in _BENCHMARK_NET
        or ip in _CGNAT_NET
    ):
        return False
    return True


def _iface_sort_key(item: tuple[str, str]) -> tuple[int, int, str, str]:
    iface, ip = item
    if iface == "en0":
        return (0, 0, iface, ip)
    match = re.fullmatch(r"en(\d+)", iface)
    if match:
        return (1, int(match.group(1)), iface, ip)
    return (2, 0, iface, ip)


def _list_physical_lan_ips() -> list[tuple[str, str]]:
    """通过 ifconfig 枚举活跃物理网卡上的可用 IPv4 地址，排除代理 TUN/虚拟网卡。"""
    try:
        output = subprocess.check_output(
            ["ifconfig"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
    except Exception:
        return []

    candidates: list[tuple[str, str]] = []
    current_iface: str | None = None
    current_usable_iface = False

    for line in output.splitlines():
        header = _IFACE_HEADER_RE.match(line)
        if header:
            current_iface = header.group(1)
            flags = set(header.group(2).split(","))
            is_virtual = current_iface.startswith(_VIRTUAL_IFACE_PREFIXES)
            current_usable_iface = (
                not is_virtual
                and "UP" in flags
                and "RUNNING" in flags
                and "LOOPBACK" not in flags
                and "POINTOPOINT" not in flags
            )
            continue

        if not current_usable_iface or current_iface is None:
            continue

        inet_match = _INET_IP_RE.match(line)
        if inet_match:
            ip_str = inet_match.group(1)
            if _is_usable_lan_ip(ip_str):
                candidates.append((current_iface, ip_str))

    candidates.sort(key=_iface_sort_key)
    deduped: list[tuple[str, str]] = []
    seen_ips: set[str] = set()
    for iface, ip_str in candidates:
        if ip_str not in seen_ips:
            seen_ips.add(ip_str)
            deduped.append((iface, ip_str))
    return deduped


def detect_local_ip() -> str:
    physical = _list_physical_lan_ips()
    if physical:
        return physical[0][1]

    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            ip_str = s.getsockname()[0]
            if _is_usable_lan_ip(ip_str):
                return ip_str
    except Exception:
        pass
    return "127.0.0.1"


def _entity_tag(info: os.stat_result) -> str:
    modified_seconds, modified_ns = divmod(info.st_mtime_ns, 1_000_000_000)
    changed_seconds, changed_ns = divmod(info.st_ctime_ns, 1_000_000_000)
    return f'"{info.st_dev}-{info.st_ino}-{info.st_size}-{modified_seconds}-{modified_ns}-{changed_seconds}-{changed_ns}"'


def _remote_chapters(child: Path, book_id: str, chapters: list[dict]) -> list[dict]:
    chapters_out = []
    for ch in chapters:
        audio_rel = ch.get("audio_file", "")
        align_rel = ch.get("alignment_file", "")
        audio_path = child / audio_rel
        align_path = child / align_rel
        try:
            info = audio_path.stat() if audio_rel else None
        except FileNotFoundError:
            info = None
        audio_bytes = info.st_size if info and stat.S_ISREG(info.st_mode) else 0
        readable = bool(align_rel) and align_path.is_file()
        ready = audio_bytes > 0 and readable and int(ch.get("duration_ms", 0)) > 0
        chapters_out.append(
            {
                "id": ch["id"],
                "index": ch["index"],
                "title": ch["title"],
                "kind": ch["kind"],
                "audio_url": f"/books/{book_id}/{audio_rel}",
                "alignment_url": f"/books/{book_id}/{align_rel}",
                "duration_ms": int(ch.get("duration_ms", 0)),
                "char_count": int(ch.get("char_count", 0)),
                "sentence_count": int(ch.get("sentence_count", 0)),
                "audio_bytes": audio_bytes,
                "audio_etag": _entity_tag(info) if ready else None,
                "ready": ready,
                "readable": readable,
            }
        )
    return chapters_out


def scan_audiobooks(audiobooks_dir: Path) -> list[dict]:
    books: list[dict] = []
    if not audiobooks_dir.exists():
        return books

    for child in sorted(audiobooks_dir.iterdir()):
        if not child.is_dir():
            continue
        manifest_path = child / "book.json"
        if not manifest_path.exists():
            continue
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except Exception:
            continue

        book_id = manifest.get("book_id") or child.name
        cover_img = manifest.get("cover_image")
        cover_url = f"/books/{book_id}/{cover_img}" if cover_img and (child / cover_img).exists() else None

        chapters_out = _remote_chapters(child, book_id, manifest.get("chapters", []))
        ready = [chapter for chapter in chapters_out if chapter["ready"]]
        voice_versions = []
        for version in manifest.get("voice_versions", []):
            chapters = [chapter for chapter in _remote_chapters(child, book_id, version["chapters"])
                        if chapter["ready"]]
            if chapters:
                voice_versions.append({"id": version["id"], "label": version["label"], "chapters": chapters})

        vp = manifest.get("voice_profile") or {}
        books.append(
            {
                "book_id": book_id,
                "title": manifest.get("title", book_id),
                "author": manifest.get("author", "未知作者"),
                "author_gender": manifest.get("author_gender", "unknown"),
                "cover_url": cover_url,
                "book_json_url": f"/books/{book_id}/book.json",
                "total_chapters": len(chapters_out),
                "ready_chapters": len(ready),
                "total_duration_ms": sum(chapter["duration_ms"] for chapter in ready),
                "total_bytes": sum(chapter["audio_bytes"] for chapter in ready),
                "voice_mode": vp.get("mode", "custom_voice"),
                "chapters": chapters_out,
                "voice_versions": voice_versions,
            }
        )
    return books


class AudiobookHTTPHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 30

    def __init__(self, *args, audiobooks_dir: Path, **kwargs) -> None:
        self.audiobooks_dir = audiobooks_dir.resolve()
        super().__init__(*args, **kwargs)

    def log_message(self, format: str, *args) -> None:
        print(f"[serve] {self.address_string()} - {format % args}", flush=True)

    def handle(self) -> None:
        try:
            super().handle()
        except _CLIENT_DISCONNECT_ERRORS:
            self.close_connection = True

    def _send_json(self, payload: object, status: int = 200) -> None:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(raw)
        except _CLIENT_DISCONNECT_ERRORS:
            self.close_connection = True

    def _serve_file_with_range(self, file_path: Path) -> None:
        try:
            if not file_path.is_file():
                raise FileNotFoundError(file_path)
            handle = file_path.open("rb")
        except (FileNotFoundError, IsADirectoryError):
            self._send_json({"error": "Not found"}, status=404)
            return

        with handle:
            info = os.fstat(handle.fileno())
            size = info.st_size
            tag = _entity_tag(info)
            ctype, _ = mimetypes.guess_type(str(file_path))
            if file_path.suffix.lower() == ".m4a":
                ctype = "audio/mp4"
            elif file_path.suffix.lower() == ".json":
                ctype = "application/json; charset=utf-8"

            start, end = 0, size - 1
            status = HTTPStatus.OK
            range_header = self.headers.get("Range")
            if range_header and range_header.lower().startswith("bytes=") and self.headers.get("If-Range", tag) == tag:
                spec = range_header[6:].strip().split(",")[0]
                start_str, separator, end_str = spec.partition("-")
                try:
                    if not separator:
                        raise ValueError
                    if not start_str:
                        start = max(0, size - int(end_str))
                    else:
                        start = int(start_str)
                        if end_str:
                            end = min(int(end_str), end)
                    if start < 0 or start >= size or end < start:
                        raise ValueError
                except ValueError:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                status = HTTPStatus.PARTIAL_CONTENT

            length = end - start + 1
            try:
                self.send_response(status)
                self.send_header("Content-Type", ctype or "application/octet-stream")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("ETag", tag)
                self.send_header("Content-Length", str(length))
                if status == HTTPStatus.PARTIAL_CONTENT:
                    self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                self.end_headers()
                if self.command != "HEAD":
                    handle.seek(start)
                    remaining = length
                    while remaining:
                        data = handle.read(min(512 * 1024, remaining))
                        if not data:
                            self.close_connection = True
                            break
                        self.wfile.write(data)
                        remaining -= len(data)
            except _CLIENT_DISCONNECT_ERRORS:
                self.close_connection = True

    def do_HEAD(self) -> None:
        self.do_GET()

    def do_GET(self) -> None:
        path = unquote(self.path.split("?", 1)[0])
        if path in ("/", "/health"):
            self._send_json({"ok": True, "service": "YuTing Library Server"})
            return
        if path == "/api/books":
            self._send_json({"books": scan_audiobooks(self.audiobooks_dir)})
            return
        if path.startswith("/books/"):
            rel = path[len("/books/") :]
            target = (self.audiobooks_dir / rel).resolve()
            if not target.is_relative_to(self.audiobooks_dir):
                self._send_json({"error": "Forbidden"}, status=403)
                return
            self._serve_file_with_range(target)
            return
        self._send_json({"error": "Not found"}, status=404)


class QuietThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request: object, client_address: object) -> None:
        _, exc, _ = sys.exc_info()
        if isinstance(exc, _CLIENT_DISCONNECT_ERRORS):
            return
        super().handle_error(request, client_address)


def run_server(audiobooks_dir: Path, host: str = "0.0.0.0", port: int = 8765) -> None:
    resolved = audiobooks_dir.resolve()
    handler = partial(AudiobookHTTPHandler, audiobooks_dir=resolved)
    server = QuietThreadingHTTPServer((host, port), handler)
    candidates = _list_physical_lan_ips()
    local_ip = candidates[0][1] if candidates else detect_local_ip()
    print(t("server.started"), flush=True)
    print(t("server.dir", path=resolved), flush=True)
    print(t("server.local_url", port=port), flush=True)
    print(t("server.lan_url", ip=local_ip, port=port), flush=True)
    if len(candidates) > 1:
        backups = ", ".join(f"http://{ip}:{port} ({iface})" for iface, ip in candidates[1:])
        print(t("server.backup_urls", urls=backups), flush=True)
    print(t("server.ctrl_c"), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
