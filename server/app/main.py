"""
Navidrome Uploader — companion service for the Navidrome Uploader iOS app.

Navidrome itself has no upload API: it only scans its music folder. This
service is the missing front door. It runs on the same box as Navidrome
(ZimaOS homelab) and:

  - POST /upload   multipart audio file (field "file") -> saved into the
                   Navidrome library folder
  - POST /url      JSON {"url": "..."} -> the server downloads it:
                     * a direct audio-file link is saved as-is
                     * a link on one of TorBox's supported hosters is
                       fetched through the user's TorBox account when
                       TORBOX_API_KEY is configured (ZIPs are unpacked,
                       every audio file inside is saved)
                     * a Google Drive file link is fetched through
                       Drive's direct-download endpoint
                     * a Spotify track / album / playlist link resolves
                       through Spotify's public embed pages (no account)
                       and every track is fetched with yt-dlp search,
                       tagged with the exact Spotify metadata
                     * any other page/media link (YouTube etc.) is fetched
                       with yt-dlp and extracted to MP3 (needs ffmpeg,
                       installed by the container start command)
                     * if yt-dlp cannot handle a website, a generic
                       website downloader inspects the returned page or
                       download endpoint for public audio, ZIP, video or
                       HLS links and fetches those directly (it does not
                       bypass logins, paywalls or CAPTCHAs)
  - after every save it triggers a Navidrome library scan through the
    Subsonic API (startScan) when NAVIDROME_USER/PASSWORD are configured,
    so new songs appear in Navidrome within seconds
  - GET  /health   liveness + library file count (no auth)
  - GET  /recent   last uploads (auth), also appended to
                   $DATA_DIR/uploads.jsonl

Auth: every endpoint except /health requires the shared token in the
X-Upload-Token header (env UPLOAD_TOKEN). There is deliberately no other
account system — the service is personal, sits behind the Cloudflare
tunnel on its own subdomain, and the token is the gate.

Files land FLAT in LIBRARY_DIR (the library root Navidrome scans), named
from the upload / download, sanitised, and de-duplicated with a " (2)",
" (3)"... suffix instead of overwriting an existing different file.

Copyright (c) 2026 c12n Apps
"""

import asyncio
import difflib
import hashlib
import html
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import unicodedata
import urllib.parse
import zipfile

import httpx
from fastapi import (FastAPI, File, Form, Header, HTTPException, Request,
                     UploadFile)
from fastapi.responses import JSONResponse

AUDIO_EXTS = {
    ".mp3", ".m4a", ".flac", ".wav", ".ogg", ".oga", ".opus",
    ".aac", ".aif", ".aiff", ".wma",
}
VIDEO_EXTS = {".mp4", ".m4v", ".webm", ".mkv", ".mov"}
MAX_BYTES = int(os.environ.get("MAX_UPLOAD_MB", "500")) * 1024 * 1024

LIBRARY_DIR = os.environ.get("LIBRARY_DIR", "/music")
DATA_DIR = os.environ.get("DATA_DIR", "/data")
UPLOAD_TOKEN = os.environ.get("UPLOAD_TOKEN", "")
NAVIDROME_URL = os.environ.get("NAVIDROME_URL", "").rstrip("/")
NAVIDROME_USER = os.environ.get("NAVIDROME_USER", "")
NAVIDROME_PASSWORD = os.environ.get("NAVIDROME_PASSWORD", "")
TORBOX_API_KEY = os.environ.get("TORBOX_API_KEY", "")
TORBOX_API_BASE = os.environ.get(
    "TORBOX_API_BASE", "https://api.torbox.app/v1/api").rstrip("/")
PREMIUMIZE_API_KEY = os.environ.get("PREMIUMIZE_API_KEY", "")
PREMIUMIZE_API_BASE = os.environ.get(
    "PREMIUMIZE_API_BASE", "https://www.premiumize.me/api").rstrip("/")
SPOTIFY_EMBED_BASE = os.environ.get(
    "SPOTIFY_EMBED_BASE", "https://open.spotify.com").rstrip("/")
DRIVE_DOWNLOAD_BASE = os.environ.get(
    "DRIVE_DOWNLOAD_BASE",
    "https://drive.usercontent.google.com").rstrip("/")

# No public API docs: this service is personal and internet-facing,
# so /docs, /redoc and /openapi.json stay off entirely (1.5.0).
app = FastAPI(title="Navidrome Uploader", version="1.5.0",
              docs_url=None, redoc_url=None, openapi_url=None)


class _GateMiddleware:
    """Token + size gate that runs BEFORE the request body is read
    (1.5.0). FastAPI spools a multipart upload to disk before the
    handler runs, so a handler-side token check came after an
    unauthenticated caller had already filled the disk. Everything
    except GET/HEAD /health needs the token here; a declared
    Content-Length past the upload cap (plus sidecar slack) is
    refused before a single body byte is consumed."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope.get("type") != "http":
            await self.app(scope, receive, send)
            return
        path = scope.get("path") or ""
        method = (scope.get("method") or "").upper()
        if path == "/health" and method in ("GET", "HEAD"):
            await self.app(scope, receive, send)
            return
        headers = {k.decode("latin-1").lower(): v.decode("latin-1")
                   for k, v in scope.get("headers") or []}
        token = headers.get("x-upload-token") or ""
        if not UPLOAD_TOKEN:
            await self._reject(send, 500,
                               "Server has no UPLOAD_TOKEN configured")
            return
        if not token or not secrets.compare_digest(token, UPLOAD_TOKEN):
            await self._reject(send, 401, "Bad or missing upload token")
            return
        declared = headers.get("content-length") or ""
        if declared.isdigit() and int(declared) > MAX_BYTES + 16 * 1024 * 1024:
            await self._reject(send, 413, "File too large")
            return
        await self.app(scope, receive, send)

    @staticmethod
    async def _reject(send, status: int, message: str) -> None:
        body = json.dumps({"error": message}).encode()
        await send({"type": "http.response.start", "status": status,
                    "headers": [(b"content-type", b"application/json"),
                                (b"content-length",
                                 str(len(body)).encode())]})
        await send({"type": "http.response.body", "body": body})


app.add_middleware(_GateMiddleware)


def require_token(token: str | None) -> None:
    if not UPLOAD_TOKEN:
        raise HTTPException(500, "Server has no UPLOAD_TOKEN configured")
    if not token or not secrets.compare_digest(token, UPLOAD_TOKEN):
        raise HTTPException(401, "Bad or missing upload token")


def sanitize_filename(name: str) -> str:
    # Slashes become underscores BEFORE any basename step, so a name
    # built from tags ("AC/DC - One.mp3") keeps its artist instead of
    # being cut at the slash, and traversal remnants ("../../x")
    # flatten into harmless text (1.5.0).
    name = urllib.parse.unquote(name or "").strip()
    name = re.sub(r"[\x00-\x1f\x7f/\\]", "_", name)
    name = re.sub(r"\s+", " ", name).strip()
    # No leading/trailing dots or spaces: hidden files, and "." /
    # ".." path components from tag values like ". .", never survive.
    name = name.strip(" .")
    if not name:
        name = "upload"
    stem, dot, ext = name.rpartition(".")
    if not stem:
        stem, ext = name, ""
    stem = stem.strip(" .") or "upload"
    # Cap by UTF-8 bytes, not characters: filesystems limit bytes,
    # and a 90-character Japanese stem is 270 bytes (1.5.0).
    encoded = stem.encode("utf-8", "ignore")
    if len(encoded) > 200:
        stem = encoded[:200].decode("utf-8", "ignore").strip(" .") \
            or "upload"
    ext = ("." + ext.lower()) if dot else ""
    return stem + ext


def _clean_error(text: str, fallback: str = "unknown error") -> str:
    """Turn a tool's stderr into one short, human line for the app.
    yt-dlp sometimes echoes a whole HTML error page (Google Drive's,
    notably); the app must never be shown page source. Prefer the
    last ERROR line, strip any markup, cap the length."""
    lines = []
    for raw in (text or "").splitlines():
        line = re.sub(r"<[^>]+>", " ", raw)
        line = re.sub(r"\s+", " ", line).strip()
        if line:
            lines.append(line)
    if not lines:
        return fallback
    for line in reversed(lines):
        if "ERROR" in line:
            return line[:240]
    return lines[-1][:240]


def unique_path(filename: str, subdir: str = "") -> str:
    folder = os.path.join(LIBRARY_DIR, subdir) if subdir else LIBRARY_DIR
    # Containment (1.5.0): whatever the tags said, the destination
    # folder must resolve inside the library. A subdir that escapes
    # (dot components, a symlinked artist folder) falls back to the
    # library root instead of writing outside it.
    base = os.path.realpath(LIBRARY_DIR)
    folder = os.path.realpath(folder)
    if folder != base and not folder.startswith(base + os.sep):
        folder = base
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, filename)
    if not os.path.exists(path):
        return path
    stem, ext = os.path.splitext(filename)
    n = 2
    while True:
        candidate = os.path.join(folder, f"{stem} ({n}){ext}")
        if not os.path.exists(candidate):
            return candidate
        n += 1


def library_file_count() -> int:
    count = 0
    for _root, _dirs, files in os.walk(LIBRARY_DIR):
        for f in files:
            if os.path.splitext(f)[1].lower() in AUDIO_EXTS:
                count += 1
    return count


async def trigger_scan() -> bool:
    """Ask Navidrome to rescan via the Subsonic startScan endpoint."""
    if not (NAVIDROME_URL and NAVIDROME_USER and NAVIDROME_PASSWORD):
        return False
    salt = secrets.token_hex(8)
    token = hashlib.md5((NAVIDROME_PASSWORD + salt).encode()).hexdigest()
    params = {
        "u": NAVIDROME_USER, "t": token, "s": salt,
        "v": "1.16.1", "c": "NavidromeUploader", "f": "json",
    }
    try:
        async with httpx.AsyncClient(timeout=30, trust_env=False) as client:
            r = await client.get(f"{NAVIDROME_URL}/rest/startScan.view", params=params)
        body = r.json().get("subsonic-response", {})
        return r.status_code == 200 and body.get("status") == "ok"
    except Exception:
        return False


def record(entry: dict) -> None:
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(os.path.join(DATA_DIR, "uploads.jsonl"), "a") as fh:
            fh.write(json.dumps(entry) + "\n")
    except OSError:
        pass


_save_lock = threading.Lock()


def _atomic_move(tmp_path: str, dest: str) -> None:
    """Move tmp_path onto dest atomically (1.5.0). /data and /music
    are different disks in the real deployment, so a plain move
    copies straight to the final filename: a full disk or a restart
    mid-copy left a truncated song in the library under its real
    name. Copy to a .part sibling in the destination folder, fsync,
    then rename — the library only ever sees whole files."""
    folder = os.path.dirname(dest)
    part = os.path.join(
        folder, f".naviupload-{secrets.token_hex(6)}.part")
    try:
        try:
            os.rename(tmp_path, part)
        except OSError:
            # Cross-device: copy, then remove the source.
            with open(tmp_path, "rb") as src, open(part, "wb") as out:
                shutil.copyfileobj(src, out)
                out.flush()
                os.fsync(out.fileno())
            os.unlink(tmp_path)
        os.rename(part, dest)
    except BaseException:
        try:
            os.unlink(part)
        except OSError:
            pass
        raise
    try:  # best-effort directory fsync so the rename itself is durable
        fd = os.open(folder, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass


def _sweep_part_files() -> None:
    """Remove .naviupload-*.part leftovers from a crashed save."""
    for root, _dirs, files in os.walk(LIBRARY_DIR):
        for name in files:
            if name.startswith(".naviupload-") and name.endswith(".part"):
                try:
                    os.unlink(os.path.join(root, name))
                except OSError:
                    pass


@app.on_event("startup")
async def _startup_sweeps() -> None:
    await asyncio.to_thread(_sweep_part_files)


async def finish_save(tmp_path: str, filename: str, source: str,
                      subdir: str = "", scan: bool = True) -> dict:
    if os.path.splitext(filename)[1].lower() not in AUDIO_EXTS:
        os.unlink(tmp_path)
        raise HTTPException(415, f"Not an audio file we can add: {filename}")
    size = os.path.getsize(tmp_path)
    if size == 0:
        os.unlink(tmp_path)
        raise HTTPException(400, "Downloaded / uploaded file is empty")
    # Name reservation + rename under one lock: two concurrent saves
    # of the same filename must not both claim the same destination.
    with _save_lock:
        dest = unique_path(sanitize_filename(filename), subdir)
        _atomic_move(tmp_path, dest)
    # Uploaded temp files are created 0600 (tempfile.mkstemp), and a
    # moved file keeps those permissions — Navidrome runs as a
    # different user and silently skips songs it cannot read, so an
    # uploaded song would never show up. Make every saved song
    # world-readable, like the downloaded ones already are.
    try:
        os.chmod(dest, 0o644)
    except OSError:
        pass
    bump_stats(size)
    # Batch saves (a cue split, say) pass scan=False for all but the
    # last file so one album costs one scan, not one per track.
    scan_triggered = await trigger_scan() if scan else False
    entry = {
        "saved_as": os.path.basename(dest), "size": size,
        "source": source, "scan_triggered": scan_triggered,
        "at": int(time.time()),
        "folder": subdir,
        # Actual library-relative path (the folder may have fallen
        # back to the root on containment): batch rollback and tag
        # overrides address the file through this, not the request.
        "rel_path": os.path.relpath(dest, os.path.realpath(LIBRARY_DIR)),
    }
    record(entry)
    return entry


@app.get("/health")
async def health() -> dict:
    ok = os.path.isdir(LIBRARY_DIR)
    # The box's auto-updater (server/autoupdate.sh) records what it did
    # in the data dir; surface it here so the running release and the
    # last auto-update result are visible at a glance.
    autoupdate = None
    try:
        with open(os.path.join(DATA_DIR, "autoupdate-status.json")) as fh:
            autoupdate = json.load(fh)
    except Exception:
        autoupdate = None
    return {
        "status": "ok" if ok else "library_missing",
        "service": "navidrome-uploader",
        "library_files": library_file_count() if ok else 0,
        "scan_configured": bool(NAVIDROME_URL and NAVIDROME_USER),
        "torbox_configured": bool(TORBOX_API_KEY),
        "premiumize_configured": bool(PREMIUMIZE_API_KEY),
        "autoupdate": autoupdate,
        "features": {
            "chunked_uploads": True,
            "cue_split": True,
            "url_jobs": True,
            "playlists": bool(NAVIDROME_URL and NAVIDROME_USER
                              and NAVIDROME_PASSWORD),
        },
        "chunk_size": CHUNK_SIZE,
    }


@app.get("/recent")
async def recent(x_upload_token: str | None = Header(default=None)) -> dict:
    require_token(x_upload_token)
    items = []
    try:
        with open(os.path.join(DATA_DIR, "uploads.jsonl")) as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    items.append(json.loads(line))
                except Exception:
                    # One torn line (crash mid-append) must not break
                    # the whole endpoint (1.5.0).
                    continue
    except OSError:
        pass
    return {"uploads": items[-20:][::-1]}


IMAGE_EXTS = {".jpg", ".jpeg", ".png"}
LYRICS_EXTS = {".lrc", ".txt"}
COVER_NAMES = ("cover", "folder", "front", "album", "albumart", "artwork")


def _unzip_album(zip_path: str, workdir: str) -> list:
    """Unpack an uploaded ZIP album (0.6.0). Returns one dict per
    audio track: {local, fname, cover (bytes|None), lyrics (str|None)}.
    Album art found in a track's own folder (cover.jpg / folder.jpg /
    front.*, else the folder's first image) and a .lrc/.txt sharing
    the track's filename are bundled with that track, so the album's
    own assets tag its songs."""
    zdir = tempfile.mkdtemp(dir=workdir)
    try:
        with zipfile.ZipFile(zip_path) as zf:
            total = sum(max(info.file_size, 0) for info in zf.infolist())
            if total > MAX_BYTES:
                raise HTTPException(413, "ZIP contents too large")
            zf.extractall(zdir)
    except zipfile.BadZipFile:
        raise HTTPException(400, "That ZIP file could not be opened")
    covers: dict = {}
    lyrics_map: dict = {}
    tracks: list = []
    for root, _dirs, names in os.walk(zdir):
        # Mac-made ZIPs carry __MACOSX resource-fork junk (._Song.mp3)
        # that is not music (1.5.0).
        if "__MACOSX" in root.split(os.sep):
            continue
        images, lyr = [], []
        for n in sorted(names):
            if n.startswith("."):
                continue
            ext = os.path.splitext(n)[1].lower()
            p = os.path.join(root, n)
            if ext in IMAGE_EXTS:
                images.append((n, p))
            elif ext in LYRICS_EXTS:
                lyr.append((n, p, ext))
            elif ext in AUDIO_EXTS:
                tracks.append((p, n))
        if images:
            best = next(
                (p for n, p in images
                 if os.path.splitext(n)[0].lower() in COVER_NAMES),
                images[0][1])
            try:
                # A cover past the embed cap is skipped whole, never
                # truncated into a corrupt image (1.5.0).
                if os.path.getsize(best) <= 6_000_000:
                    with open(best, "rb") as fh:
                        data = fh.read()
                    if data:
                        covers[root] = data
            except OSError:
                pass
        for n, p, ext in lyr:
            key = (root, os.path.splitext(n)[0].lower())
            if key in lyrics_map and ext != ".lrc":
                continue  # a .lrc already claimed this stem
            try:
                with open(p, encoding="utf-8", errors="ignore") as fh:
                    text = fh.read(262_144).strip()
                if text:
                    lyrics_map[key] = text
            except OSError:
                pass

    def cover_for(directory: str):
        d = directory
        while True:
            if d in covers:
                return covers[d]
            if d == zdir:
                return None
            d = os.path.dirname(d)

    # Album art can also live INSIDE a song file (0.6.0): when a
    # folder has no image file, harvest the embedded art from its
    # tracks and share it with same-album / same-folder tracks that
    # carry none of their own, so the whole album ends up tagged.
    embedded = {}
    for p, _n in tracks:
        data = embedded_cover(p)
        if data:
            embedded[p] = data
    album_art: dict = {}
    dir_art: dict = {}
    for p, _n in tracks:
        if p in embedded:
            dir_art.setdefault(os.path.dirname(p), embedded[p])
            alb = read_tags(p)["album"].strip().lower()
            if alb:
                album_art.setdefault(alb, embedded[p])

    out = []
    for p, n in sorted(tracks):
        d = os.path.dirname(p)
        stem = os.path.splitext(n)[0].lower()
        cov = cover_for(d)
        if cov is None and p not in embedded:
            alb = read_tags(p)["album"].strip().lower()
            cov = album_art.get(alb) or dir_art.get(d)
        out.append({"local": p, "fname": n,
                    "cover": cov,
                    "lyrics": lyrics_map.get((d, stem))})
    return out


async def _read_bundled(cover: UploadFile | None,
                        lyrics_file: UploadFile | None):
    """Read the app's attached album art / lyrics sidecars (0.6.0)."""
    cover_bytes, lyrics_text = None, None
    if cover is not None and (cover.filename or "").strip():
        data = await cover.read(6_000_001)
        if data and len(data) <= 6_000_000:
            cover_bytes = data
    if lyrics_file is not None and (lyrics_file.filename or "").strip():
        raw = await lyrics_file.read(262_145)
        if raw and len(raw) <= 262_144:
            text = raw.decode("utf-8", errors="ignore").strip()
            if text:
                lyrics_text = text
    return cover_bytes, lyrics_text


@app.post("/upload")
async def upload(
    file: UploadFile = File(...),
    enrich: str = Form("false"),
    lyrics: str = Form("false"),
    sort: str = Form("false"),
    cover: UploadFile | None = File(None),
    lyrics_file: UploadFile | None = File(None),
    tag_overrides: str = Form(""),
    x_upload_token: str | None = Header(default=None),
) -> dict:
    require_token(x_upload_token)
    suffix = os.path.splitext(file.filename or "")[1]
    fd, tmp = tempfile.mkstemp(dir=DATA_DIR if os.path.isdir(DATA_DIR) else None, suffix=suffix)
    size = 0
    try:
        with os.fdopen(fd, "wb") as out:
            while True:
                chunk = await file.read(1024 * 1024)
                if not chunk:
                    break
                size += len(chunk)
                if size > MAX_BYTES:
                    raise HTTPException(413, "File too large")
                out.write(chunk)
    except HTTPException:
        os.unlink(tmp)
        raise
    # Tag overrides from the app's editor (1.4.0): a JSON object of
    # title/artist/album/year/track.
    parsed_overrides = None
    if tag_overrides:
        try:
            parsed = json.loads(tag_overrides)
        except Exception:
            parsed = None
        if isinstance(parsed, dict) and parsed:
            parsed_overrides = parsed
    # Idempotency (1.5.0): the same bytes dropped again (lost
    # reply, app retry) return the stored result, not duplicates.
    # Fresh tag edits still land on the saved copy.
    source_key = "sha256:" + await asyncio.to_thread(_sha256_file, tmp)
    stored = saved_lookup(source_key)
    if stored is not None:
        os.unlink(tmp)
        if parsed_overrides:
            stored = await _apply_tag_overrides(
                stored, parsed_overrides, None)
        return stored
    if suffix.lower() == ".zip":
        # An uploaded album ZIP (0.6.0): unzip it, take the songs
        # out, and tag each with the album art / lyrics bundled
        # inside. The response is the bundle shape the apps already
        # render for ZIP links (first + also_saved + files).
        workdir = tempfile.mkdtemp(dir=DATA_DIR if os.path.isdir(DATA_DIR) else None)
        try:
            tracks = _unzip_album(tmp, workdir)
            if not tracks:
                raise HTTPException(
                    400, "That ZIP contains no audio files we can add")
            saved = await save_batch([{
                "local": t["local"], "fname": t["fname"], "source": "file",
                "want_meta": _flag(enrich), "want_lyrics": _flag(lyrics),
                "sort": _flag(sort), "bundled_cover": t["cover"],
                "bundled_lyrics": t["lyrics"]} for t in tracks])
            first = saved[0]
            first["via"] = "zip"
            if len(saved) > 1:
                first["also_saved"] = len(saved) - 1
                first["files"] = [s["saved_as"] for s in saved]
            first["rel_paths"] = _result_rel_paths(saved)
            saved_store(source_key, first, _result_rel_paths(saved))
            return first
        finally:
            shutil.rmtree(workdir, ignore_errors=True)
            if os.path.exists(tmp):
                os.unlink(tmp)
    bundled_cover, bundled_lyrics = await _read_bundled(cover, lyrics_file)
    # Overrides ride into save_processed so they land after
    # enrichment (they win) and before folder sorting (1.5.0). The
    # cover, when the editor changed it, already rode along as the
    # bundled cover above.
    result = await save_processed(tmp, file.filename or "upload", "file",
                                  _flag(enrich), _flag(lyrics), _flag(sort),
                                  bundled_cover=bundled_cover,
                                  bundled_lyrics=bundled_lyrics,
                                  tag_overrides=parsed_overrides)
    saved_store(source_key, result, _result_rel_paths([result]))
    return result


# ------------------------------------------- metadata enrichment (0.2.0) --
# After a file arrives (upload or download) the server can identify the
# track — iTunes Search first (keyless, has 600px artwork), MusicBrainz
# + Cover Art Archive as fallback — and embed proper tags + cover art
# into the file with mutagen, Picard-style. Lyrics come from LRCLIB
# (keyless) and are embedded into the file too (ID3 USLT / MP4 ©lyr /
# Vorbis LYRICS). Everything is best-effort: a failed lookup never
# blocks or breaks the save.

ITUNES_API_BASE = os.environ.get(
    "ITUNES_API_BASE", "https://itunes.apple.com").rstrip("/")
MUSICBRAINZ_API_BASE = os.environ.get(
    "MUSICBRAINZ_API_BASE", "https://musicbrainz.org/ws/2").rstrip("/")
COVERART_API_BASE = os.environ.get(
    "COVERART_API_BASE", "https://coverartarchive.org").rstrip("/")
LRCLIB_API_BASE = os.environ.get(
    "LRCLIB_API_BASE", "https://lrclib.net/api").rstrip("/")
META_UA = {"User-Agent":
           "NaviUpload/0.2.0 (https://github.com/c12n/navidrome-uploader)"}

try:
    import mutagen
    from mutagen.flac import FLAC, Picture
    from mutagen.id3 import APIC, ID3, TALB, TDRC, TIT2, TPE1, TRCK, USLT
    from mutagen.mp4 import MP4, MP4Cover
    _HAS_MUTAGEN = True
except Exception:  # pragma: no cover - mutagen ships in requirements
    _HAS_MUTAGEN = False


def _tag_get(audio, *keys) -> str:
    for k in keys:
        try:
            v = audio.get(k)
        except Exception:
            v = None
        if v:
            if isinstance(v, list):
                return str(v[0])
            return str(v)
    return ""


def read_tags(path: str) -> dict:
    out = {"title": "", "artist": "", "album": "", "album_artist": "",
           "duration": 0.0}
    if not _HAS_MUTAGEN:
        return out
    try:
        audio = mutagen.File(path)
    except Exception:
        return out
    if audio is None:
        return out
    try:
        out["duration"] = float(audio.info.length or 0)
    except Exception:
        pass
    out["title"] = _tag_get(audio, "TIT2", "\xa9nam", "title", "TITLE")
    out["artist"] = _tag_get(audio, "TPE1", "\xa9ART", "artist", "ARTIST")
    out["album"] = _tag_get(audio, "TALB", "\xa9alb", "album", "ALBUM")
    out["album_artist"] = _tag_get(audio, "TPE2", "aART", "albumartist",
                                   "ALBUMARTIST")
    return out


_FEAT_RE = re.compile(
    r"[\(\[]\s*(?:feat\.?|ft\.?|featuring)\s+([^\)\]]+)[\)\]]"
    r"|(?:^|[\s,])(?:feat\.?|ft\.?|featuring)\s+(.+)$", re.I)


def extract_features(*texts) -> list:
    """Featured artists named in a title / artist string:
    'Song (feat. A & B)' -> ['A', 'B']."""
    feats: list = []
    for text in texts:
        for m in _FEAT_RE.finditer(text or ""):
            raw = (m.group(1) or m.group(2) or "").strip()
            for part in re.split(r"\s*(?:,|&|\band\b|\bwith\b)\s*", raw):
                p = part.strip(" .")
                if p and p.lower() not in [f.lower() for f in feats]:
                    feats.append(p)
    return feats


def _query_title(title: str) -> str:
    """Title with the featuring segment removed — identification
    and lyrics sources match far better without it."""
    t = re.sub(r"[\(\[]\s*(?:feat\.?|ft\.?|featuring)[^\)\]]*[\)\]]",
               " ", title or "", flags=re.I)
    t = re.sub(r"\s+(?:feat\.?|ft\.?|featuring)\s+.+$", "", t, flags=re.I)
    return re.sub(r"\s+", " ", t).strip(" -")


def embedded_cover(path: str) -> bytes | None:
    """The album art embedded in the audio file itself, if any."""
    if not _HAS_MUTAGEN:
        return None
    ext = os.path.splitext(path)[1].lower()
    try:
        if ext == ".mp3":
            apics = ID3(path).getall("APIC")
            for a in apics:
                if a.type == 3:
                    return a.data
            return apics[0].data if apics else None
        if ext in (".m4a", ".mp4"):
            audio = MP4(path)
            covr = audio.tags.get("covr") if audio and audio.tags else None
            return bytes(covr[0]) if covr else None
        if ext == ".flac":
            audio = FLAC(path)
            return audio.pictures[0].data if audio.pictures else None
        audio = mutagen.File(path)
        if audio is not None and getattr(audio, "pictures", None):
            return audio.pictures[0].data
    except Exception:
        return None
    return None


def extract_file_info(path: str) -> dict:
    """Everything the song file itself knows (0.6.0): title, artist,
    album, album artist, track length, featured artists, and whether
    it already carries album art."""
    tags = read_tags(path)
    return {"title": tags["title"], "artist": tags["artist"],
            "album": tags["album"], "album_artist": tags["album_artist"],
            "duration_seconds": int(round(tags["duration"])),
            "featuring": extract_features(tags["title"], tags["artist"]),
            "has_cover": embedded_cover(path) is not None}


def _cover_mime(data: bytes) -> str:
    return "image/png" if data[:4] == b"\x89PNG" else "image/jpeg"


def _track_pair(value) -> tuple[int, int]:
    """'3/12' (the tag editor's own example format) or 3 -> (3, 12)
    / (3, 0). Unparseable values give (0, 0) instead of raising and
    discarding every other edit in the same write (1.5.0)."""
    try:
        text = str(value).strip()
        if "/" in text:
            num, _sep, total = text.partition("/")
            return int(num), int(total or 0)
        return int(float(text)), 0
    except Exception:
        return 0, 0


def write_tags(path: str, meta: dict | None, cover: bytes | None,
               lyrics: str | None) -> bool:
    """Embed tags / cover art / lyrics into the audio file itself."""
    if not _HAS_MUTAGEN:
        return False
    ext = os.path.splitext(path)[1].lower()
    try:
        if ext == ".mp3":
            try:
                tags = ID3(path)
            except Exception:
                tags = ID3()
            if meta:
                for frame, key in (("TIT2", "title"), ("TPE1", "artist"),
                                   ("TALB", "album")):
                    if meta.get(key):
                        tags.delall(frame)
                        tags.add({"TIT2": TIT2, "TPE1": TPE1,
                                  "TALB": TALB}[frame](
                                      encoding=3, text=meta[key]))
                if meta.get("year"):
                    tags.delall("TDRC")
                    tags.add(TDRC(encoding=3, text=str(meta["year"])))
                if meta.get("track"):
                    tags.delall("TRCK")
                    tags.add(TRCK(encoding=3, text=str(meta["track"])))
            if cover:
                tags.delall("APIC")
                tags.add(APIC(encoding=3, mime=_cover_mime(cover), type=3,
                              desc="Cover", data=cover))
            if lyrics:
                tags.delall("USLT")
                tags.add(USLT(encoding=3, lang="eng", text=lyrics))
            tags.save(path)
            return True
        if ext in (".m4a", ".mp4"):
            audio = MP4(path)
            if audio.tags is None:
                audio.add_tags()
            if meta:
                if meta.get("title"):
                    audio["\xa9nam"] = [meta["title"]]
                if meta.get("artist"):
                    audio["\xa9ART"] = [meta["artist"]]
                if meta.get("album"):
                    audio["\xa9alb"] = [meta["album"]]
                if meta.get("year"):
                    audio["\xa9day"] = [str(meta["year"])]
                if meta.get("track"):
                    num, total = _track_pair(meta["track"])
                    if num:
                        audio["trkn"] = [(num, total)]
            if cover:
                fmt = (MP4Cover.FORMAT_PNG
                       if _cover_mime(cover) == "image/png"
                       else MP4Cover.FORMAT_JPEG)
                audio["covr"] = [MP4Cover(cover, imageformat=fmt)]
            if lyrics:
                audio["\xa9lyr"] = [lyrics]
            audio.save()
            return True
        if ext == ".flac":
            audio = FLAC(path)
            if meta:
                for key, field in (("title", "title"), ("artist", "artist"),
                                   ("album", "album"), ("date", "year"),
                                   ("tracknumber", "track")):
                    if meta.get(field):
                        audio[key] = [str(meta[field])]
            if cover:
                pic = Picture()
                pic.data = cover
                pic.type = 3
                pic.mime = _cover_mime(cover)
                audio.clear_pictures()
                audio.add_picture(pic)
            if lyrics:
                audio["LYRICS"] = [lyrics]
            audio.save()
            return True
        if ext in (".ogg", ".oga", ".opus"):
            audio = mutagen.File(path)
            if audio is not None:
                if meta:
                    for key, field in (("TITLE", "title"),
                                       ("ARTIST", "artist"),
                                       ("ALBUM", "album"),
                                       ("DATE", "year"),
                                       ("TRACKNUMBER", "track")):
                        if meta.get(field):
                            audio[key] = [str(meta[field])]
                if lyrics:
                    audio["LYRICS"] = [lyrics]
                audio.save()
                return True
        if ext == ".wav":
            # WAV carries an ID3 chunk (1.5.0: edits used to be
            # silently ignored for .wav/.wma).
            from mutagen.wave import WAVE
            audio = WAVE(path)
            if audio.tags is None:
                audio.add_tags()
            tags = audio.tags
            if meta:
                for frame, key in (("TIT2", "title"), ("TPE1", "artist"),
                                   ("TALB", "album")):
                    if meta.get(key):
                        tags.delall(frame)
                        tags.add({"TIT2": TIT2, "TPE1": TPE1,
                                  "TALB": TALB}[frame](
                                      encoding=3, text=meta[key]))
                if meta.get("year"):
                    tags.delall("TDRC")
                    tags.add(TDRC(encoding=3, text=str(meta["year"])))
                if meta.get("track"):
                    tags.delall("TRCK")
                    tags.add(TRCK(encoding=3, text=str(meta["track"])))
            if cover:
                tags.delall("APIC")
                tags.add(APIC(encoding=3, mime=_cover_mime(cover), type=3,
                              desc="Cover", data=cover))
            if lyrics:
                tags.delall("USLT")
                tags.add(USLT(encoding=3, lang="eng", text=lyrics))
            audio.save()
            return True
        if ext == ".wma":
            from mutagen.asf import ASF, ASFPicture
            audio = ASF(path)
            if meta:
                for key, field in (("Title", "title"),
                                   ("Author", "artist"),
                                   ("WM/AlbumTitle", "album"),
                                   ("WM/Year", "year")):
                    if meta.get(field):
                        audio[key] = [str(meta[field])]
                if meta.get("track"):
                    num, _total = _track_pair(meta["track"])
                    if num:
                        audio["WM/TrackNumber"] = [str(num)]
            if cover:
                pic = ASFPicture()
                pic.data = cover
                pic.type = 3
                pic.mime = _cover_mime(cover)
                audio["WM/Picture"] = [pic]
            if lyrics:
                audio["WM/Lyrics"] = [lyrics]
            audio.save()
            return True
    except Exception:
        return False
    return False


_JUNK = re.compile(
    r"\[[^\]]*\]|"
    r"\((?:official|lyric|audio|video|hd|hq|mv|visualizer|remaster|explicit|"
    r"dirty|clean)[^)]*\)", re.I)


def clean_title(raw: str) -> str:
    s = _JUNK.sub(" ", raw or "")
    return re.sub(r"\s+", " ", s).strip(" -")


def split_artist_title(stem: str) -> tuple:
    stem = re.sub(r"\s*\[[A-Za-z0-9_-]{11}\]\s*$", "", stem or "")
    if " - " in stem:
        a, t = stem.split(" - ", 1)
        return a.strip(), clean_title(t)
    return "", clean_title(stem)


def _norm_text(s: str) -> str:
    """Unicode-aware normalisation for matching (1.5.0): NFKC +
    casefold, keeping letters, digits and combining marks from
    every script. The old ASCII-only filter erased Arabic titles
    entirely, so they never matched in playlists/in-library and
    collided into one duplicate key."""
    text = unicodedata.normalize("NFKC", s or "").casefold()
    kept = [ch for ch in text
            if ch.isalnum() or unicodedata.category(ch).startswith("M")
            or ch.isspace()]
    return " ".join("".join(kept).split())


def _sim(a: str, b: str) -> float:
    a, b = _norm_text(a), _norm_text(b)
    if not a or not b:
        return 0.0
    return difflib.SequenceMatcher(None, a, b).ratio()


async def _identify_itunes(title: str, artist: str) -> dict | None:
    query = f"{artist} {title}".strip()
    if not query:
        return None
    try:
        async with httpx.AsyncClient(timeout=20, trust_env=False) as c:
            r = await c.get(f"{ITUNES_API_BASE}/search", headers=META_UA,
                            params={"term": query, "media": "music",
                                    "entity": "song", "limit": 5})
            r.raise_for_status()
            results = r.json().get("results") or []
    except Exception:
        return None
    best, best_score = None, 0.0
    for it in results:
        s = 0.65 * _sim(title, it.get("trackName") or "")
        s += 0.35 * (_sim(artist, it.get("artistName") or "")
                     if artist else 0.7)
        if s > best_score:
            best, best_score = it, s
    if best is None or best_score < 0.72:
        return None
    art = (best.get("artworkUrl100") or "").replace(
        "100x100bb.jpg", "600x600bb.jpg")
    return {"title": best.get("trackName") or title,
            "artist": best.get("artistName") or artist,
            "album": best.get("collectionName") or "",
            "year": (best.get("releaseDate") or "")[:4],
            "track": best.get("trackNumber"),
            "cover_url": art or None, "source": "itunes"}


async def _identify_musicbrainz(title: str, artist: str) -> dict | None:
    if not title:
        return None
    query = f'recording:"{title}"'
    if artist:
        query += f' AND artist:"{artist}"'
    try:
        async with httpx.AsyncClient(timeout=20, trust_env=False) as c:
            r = await c.get(f"{MUSICBRAINZ_API_BASE}/recording/",
                            headers=META_UA,
                            params={"query": query, "fmt": "json",
                                    "limit": 5})
            r.raise_for_status()
            recs = r.json().get("recordings") or []
    except Exception:
        return None
    for rec in recs:
        if (rec.get("score") or 0) < 80:
            continue
        if _sim(title, rec.get("title") or "") < 0.6:
            continue
        credit = rec.get("artist-credit") or []
        artist_name = "".join(
            (c.get("name") or "") + (c.get("joinphrase") or "")
            for c in credit).strip() or artist
        releases = rec.get("releases") or []
        album, release_id = "", None
        if releases:
            album = releases[0].get("title") or ""
            release_id = releases[0].get("id")
        cover = None
        if release_id:
            try:
                async with httpx.AsyncClient(
                        timeout=20, trust_env=False,
                        follow_redirects=True) as c:
                    cr = await c.get(
                        f"{COVERART_API_BASE}/release/{release_id}/front-500",
                        headers=META_UA)
                    if cr.status_code == 200 and len(cr.content) < 3_000_000:
                        cover = cr.content
            except Exception:
                cover = None
        return {"title": rec.get("title") or title,
                "artist": artist_name,
                "album": album,
                "year": (rec.get("first-release-date") or "")[:4],
                "track": None, "cover_bytes": cover,
                "source": "musicbrainz"}
    return None


async def _fetch_lyrics_lrclib(title: str, artist: str,
                               duration: float) -> str | None:
    """Plain lyrics from LRCLIB (no key needed). When only the synced
    version exists, its timestamps are stripped."""
    if not title:
        return None
    try:
        async with httpx.AsyncClient(timeout=20, trust_env=False) as c:
            params = {"track_name": title, "artist_name": artist or ""}
            if duration and duration > 0:
                params["duration"] = int(duration)
            r = await c.get(f"{LRCLIB_API_BASE}/get", params=params,
                            headers=META_UA)
            if r.status_code == 200:
                j = r.json()
                if j.get("plainLyrics"):
                    return j["plainLyrics"]
                if j.get("syncedLyrics"):
                    return re.sub(r"\[\d+:\d+(?:\.\d+)?\]\s?", "",
                                  j["syncedLyrics"]).strip() or None
            r = await c.get(f"{LRCLIB_API_BASE}/search",
                            params={"track_name": title,
                                    "artist_name": artist or ""},
                            headers=META_UA)
            if r.status_code == 200:
                for item in r.json() or []:
                    if not item.get("plainLyrics"):
                        continue
                    # Verify the hit is actually this song before
                    # embedding its lyrics (1.5.0): the first search
                    # result used to be accepted unchecked, so an
                    # untagged "Intro.mp3" got another band's words.
                    if _sim(title, item.get("trackName") or "") < 0.8:
                        continue
                    if artist and _sim(
                            artist, item.get("artistName") or "") < 0.6:
                        continue
                    item_dur = float(item.get("duration") or 0)
                    if duration and item_dur and \
                            abs(item_dur - duration) > 5:
                        continue
                    return item["plainLyrics"]
    except Exception:
        return None
    return None


def _fetch_lyrics_fallback(title: str, artist: str) -> str | None:
    """Second lyrics source: the syncedlyrics aggregator (Musixmatch,
    then Genius) for songs LRCLIB simply doesn't have. Optional
    dependency — absent or failing means no fallback, never an error.
    Synced timestamps and LRC metadata tags are stripped."""
    try:
        import syncedlyrics
    except Exception:
        return None
    query = f"{artist} - {title}".strip(" -") if artist else title
    try:
        raw = syncedlyrics.search(query,
                                  providers=["musixmatch", "genius"])
    except Exception:
        return None
    if not raw:
        return None
    lines = []
    for line in str(raw).splitlines():
        line = re.sub(r"\[\d+:\d+(?:\.\d+)?\]\s?", "", line).strip()
        if not line or (line.startswith("[") and line.endswith("]")):
            continue
        lines.append(line)
    return "\n".join(lines).strip() or None


async def _fetch_lyrics(title: str, artist: str,
                        duration: float) -> str | None:
    """Lyrics for a track: LRCLIB first (exact and fast), then the
    syncedlyrics fallback for songs LRCLIB doesn't carry."""
    text = await _fetch_lyrics_lrclib(title, artist, duration)
    if text:
        return text
    if not title:
        return None
    try:
        return await asyncio.wait_for(
            asyncio.to_thread(_fetch_lyrics_fallback, title, artist),
            timeout=45)
    except Exception:
        return None


async def enrich_file(path: str, want_meta: bool, want_lyrics: bool,
                      display_name: str = "", known: dict | None = None
                      ) -> dict:
    """Identify the track, then embed proper tags, cover art and
    lyrics into the file. Best-effort: failures leave the file as-is.
    display_name is the name the user knows the file by (uploads sit in
    a random temp file on disk, so their own stem is meaningless).
    known carries authoritative metadata (Spotify links): it wins for
    the identification query, and if no source identifies the track the
    known values are written as the tags directly."""
    report = {"matched": False, "source": None,
              "lyrics_embedded": False, "title": None}
    if not _HAS_MUTAGEN or (not want_meta and not want_lyrics):
        return report
    tags = read_tags(path)
    stem = os.path.splitext(display_name or os.path.basename(path))[0]
    f_artist, f_title = split_artist_title(stem)
    title = clean_title(tags["title"]) or f_title
    artist = tags["artist"] or f_artist
    if known:
        title = known.get("title") or title
        artist = known.get("artist") or artist
    meta, cover = None, None
    if want_meta:
        q_title = _query_title(title) or title
        meta = await _identify_itunes(q_title, artist)
        if meta is None:
            meta = await _identify_musicbrainz(q_title, artist)
        if meta is None and known:
            meta = {"title": known.get("title") or title,
                    "artist": known.get("artist") or artist,
                    "album": known.get("album") or "",
                    "year": known.get("year") or "",
                    "track": known.get("track"),
                    "cover_url": known.get("cover_url"),
                    "source": "spotify"}
        elif meta and known:
            # Authoritative metadata (Spotify link, cue sheet) wins
            # over the identification guess (1.5.0): iTunes used to
            # overwrite the exact Spotify album and track number,
            # and cue-split tracks lost their cue tags the same way.
            for field in ("title", "artist", "album", "year", "track"):
                if known.get(field):
                    meta[field] = known[field]
            if known.get("cover_url"):
                meta["cover_url"] = known["cover_url"]
        if meta:
            report["matched"] = True
            report["source"] = meta["source"]
            report["title"] = meta["title"]
            cover = meta.pop("cover_bytes", None)
            url = meta.pop("cover_url", None)
            if cover is None and url:
                try:
                    async with httpx.AsyncClient(
                            timeout=20, trust_env=False,
                            follow_redirects=True) as c:
                        cr = await c.get(url, headers=META_UA)
                        if cr.status_code == 200 and len(cr.content) < 3_000_000:
                            cover = cr.content
                except Exception:
                    cover = None
    lyrics = None
    if want_lyrics:
        lyrics = await _fetch_lyrics(
            meta["title"] if meta else _query_title(title) or title,
            meta["artist"] if meta else artist,
            tags["duration"])
    if meta or lyrics:
        if write_tags(path, meta, cover, lyrics) and lyrics:
            report["lyrics_embedded"] = True
    return report


# ------------------------------------------------------ upload statistics --

_stats_lock = threading.Lock()


def _stats_file() -> str:
    return os.path.join(DATA_DIR, "upload_stats.json")


def read_stats() -> dict:
    try:
        with open(_stats_file(), encoding="utf-8") as fh:
            s = json.load(fh)
        return {"uploaded_total": int(s.get("uploaded_total", 0)),
                "uploaded_bytes": int(s.get("uploaded_bytes", 0)),
                "last_upload_at": s.get("last_upload_at")}
    except Exception:
        return {"uploaded_total": 0, "uploaded_bytes": 0,
                "last_upload_at": None}


def bump_stats(size: int) -> None:
    with _stats_lock:
        s = read_stats()
        s["uploaded_total"] += 1
        s["uploaded_bytes"] += int(size)
        s["last_upload_at"] = int(time.time())
        os.makedirs(DATA_DIR, exist_ok=True)
        tmp = _stats_file() + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(s, fh)
        os.replace(tmp, _stats_file())


def library_index() -> tuple:
    """(lowercased audio filenames, audio file sizes) library-wide."""
    names, sizes = set(), set()
    for root, _dirs, files in os.walk(LIBRARY_DIR):
        for f in files:
            if os.path.splitext(f)[1].lower() in AUDIO_EXTS:
                names.add(f.lower())
                try:
                    sizes.add(os.path.getsize(os.path.join(root, f)))
                except OSError:
                    pass
    return names, sizes


def library_name_sizes() -> dict:
    """Lowercased filename -> set of sizes present under that name.
    The duplicate check matches name AND size together (1.5.0): a
    different song that happens to share a filename ("01 - Intro")
    is no longer reported as already in the library."""
    index: dict[str, set] = {}
    for root, _dirs, files in os.walk(LIBRARY_DIR):
        for f in files:
            if os.path.splitext(f)[1].lower() in AUDIO_EXTS:
                try:
                    index.setdefault(f.lower(), set()).add(
                        os.path.getsize(os.path.join(root, f)))
                except OSError:
                    pass
    return index


# ------------------------------------- saved-source record (1.5.0) --
# Idempotency for lost replies: every successful save records its
# source identity (SHA-256 of the uploaded bytes, or the submitted
# URL) -> the result it produced. A retry of the same source gets
# the stored result back instead of a " (2)" duplicate, as long as
# the saved files are still in the library.

_saved_lock = threading.Lock()


def _saved_file() -> str:
    return os.path.join(DATA_DIR, "saved_sources.json")


def _saved_load() -> dict:
    try:
        with open(_saved_file(), encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def saved_lookup(key: str) -> dict | None:
    """The stored result for this source, or None. Stale records
    (files since deleted from the library) do not count."""
    if not key:
        return None
    with _saved_lock:
        record = _saved_load().get(key)
    if not isinstance(record, dict):
        return None
    rel_paths = record.get("rel_paths") or []
    if not rel_paths:
        return None
    for rel in rel_paths:
        if not os.path.isfile(os.path.join(LIBRARY_DIR, rel)):
            return None
    result = dict(record.get("result") or {})
    result["already_saved"] = True
    return result


def saved_store(key: str, result: dict, rel_paths: list) -> None:
    if not key or not rel_paths:
        return
    with _saved_lock:
        data = _saved_load()
        data[key] = {"result": result, "rel_paths": rel_paths,
                     "at": int(time.time())}
        # Keep the record bounded: oldest entries go first.
        if len(data) > 5000:
            for old in sorted(data, key=lambda k: data[k].get("at", 0)
                              )[:len(data) - 5000]:
                del data[old]
        try:
            os.makedirs(DATA_DIR, exist_ok=True)
            tmp = _saved_file() + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(data, fh)
            os.replace(tmp, _saved_file())
        except OSError:
            pass


def _result_rel_paths(entries: list) -> list:
    return [e["rel_path"] for e in entries if e.get("rel_path")]


def _looks_like_text(path: str) -> bool:
    """True when the file's head is plainly a text document (HTML
    error page, JSON) rather than audio bytes. Deliberately
    conservative: exotic-but-real audio must never be refused."""
    try:
        with open(path, "rb") as fh:
            head = fh.read(512)
    except OSError:
        return False
    stripped = head.lstrip()
    if stripped.startswith((b"<", b"{")):
        return True
    try:
        text = head.decode("utf-8")
    except UnicodeDecodeError:
        return False
    printable = sum(1 for ch in text if ch.isprintable() or ch in "\r\n\t")
    return bool(text) and printable / len(text) > 0.95 \
        and not head.startswith((b"ID3", b"fLaC", b"OggS", b"RIFF"))


async def save_batch(prepared: list) -> list:
    """Save a bundle all-or-nothing (1.5.0). Every track is
    validated first (audio extension, non-empty, not a text page
    in disguise); if any save then fails, the files this batch
    already landed are removed again, so a retry starts clean
    instead of duplicating half an album."""
    for item in prepared:
        local, fname = item["local"], item["fname"]
        if os.path.splitext(fname)[1].lower() not in AUDIO_EXTS:
            raise HTTPException(
                415, f"Not an audio file we can add: {fname}")
        try:
            size = os.path.getsize(local)
        except OSError:
            size = 0
        if size == 0:
            raise HTTPException(400, f"That file is empty: {fname}")
        if _looks_like_text(local):
            raise HTTPException(
                400, f"That file is not readable audio: {fname}")
    saved = []
    try:
        for i, item in enumerate(prepared):
            saved.append(await save_processed(
                item["local"], item["fname"], item.get("source", "file"),
                item.get("want_meta", False), item.get("want_lyrics", False),
                item.get("sort", False), known=item.get("known"),
                bundled_cover=item.get("bundled_cover"),
                bundled_lyrics=item.get("bundled_lyrics"),
                scan=(i == len(prepared) - 1),
                tag_overrides=item.get("tag_overrides")))
    except BaseException:
        for entry in saved:
            rel = entry.get("rel_path")
            if rel:
                try:
                    os.unlink(os.path.join(LIBRARY_DIR, rel))
                except OSError:
                    pass
        raise
    return saved


def _sort_subdir(path: str) -> str:
    """'Artist/Album' from the file's (possibly enriched) tags."""
    t = read_tags(path)
    artist = sanitize_filename(t["artist"]) if t["artist"] else ""
    album = sanitize_filename(t["album"]) if t["album"] else ""
    if artist and album:
        return f"{artist}/{album}"
    return artist


async def save_processed(local: str, fname: str, source: str,
                         want_meta: bool, want_lyrics: bool,
                         sort: bool, known: dict | None = None,
                         bundled_cover: bytes | None = None,
                         bundled_lyrics: str | None = None,
                         scan: bool = True,
                         tag_overrides: dict | None = None) -> dict:
    """Enrich (optional) -> sort into Artist/Album (optional) -> save.

    Bundled cover art / lyrics (0.6.0) come with the upload itself —
    inside a ZIP, or attached by the app from the song's own folder —
    so they are the album's own assets: they are always embedded when
    present (even when the online enrichment toggles are off), and
    they win over anything enrichment fetched."""
    report = {"matched": False, "source": None,
              "lyrics_embedded": False, "title": None}
    if want_meta or want_lyrics:
        report = await enrich_file(local, want_meta, want_lyrics, fname,
                                   known)
    if bundled_cover or bundled_lyrics:
        if write_tags(local, None, bundled_cover, bundled_lyrics):
            if bundled_lyrics:
                report["lyrics_embedded"] = True
    # Tag-fixer edits land on the temp file BEFORE sorting (1.5.0),
    # so the Artist/Album folder follows the corrected tags, not
    # the ones enrichment guessed. The user's own files are never
    # touched; this is the server's copy.
    overrides_applied = None
    overrides_clean: dict = {}
    if tag_overrides:
        overrides_clean = {k: str(tag_overrides[k]).strip()
                           for k in ("title", "artist", "album",
                                     "year", "track")
                           if tag_overrides.get(k) is not None
                           and str(tag_overrides[k]).strip()}
        if overrides_clean:
            overrides_applied = write_tags(
                local, overrides_clean, None, None)
    info = extract_file_info(local)
    subdir = _sort_subdir(local) if sort else ""
    entry = await finish_save(local, fname, source, subdir, scan=scan)
    if overrides_applied is not None:
        # Honest reporting (1.5.0): the app used to claim success
        # even when the tag write had failed.
        entry["tag_overrides"] = overrides_applied
        if not overrides_applied:
            entry["tag_write_failed"] = True
    entry["enriched"] = report["matched"]
    entry["metadata_source"] = report["source"]
    entry["lyrics_embedded"] = report["lyrics_embedded"]
    entry["bundled_art"] = bool(bundled_cover)
    entry["duration_seconds"] = info["duration_seconds"]
    if info["featuring"]:
        entry["featuring"] = info["featuring"]
    if info["artist"]:
        entry["artist"] = info["artist"]
    if info["album"]:
        entry["album"] = info["album"]
    if report["title"]:
        entry["matched_title"] = report["title"]
    if overrides_applied and overrides_clean.get("title"):
        entry["matched_title"] = overrides_clean["title"]
    return entry


def _flag(value) -> bool:
    return str(value).strip().lower() in ("1", "true", "yes", "on")


# ------------------------------------------------------- SSRF guard --
# A pasted link (or a media URL harvested from a pasted page) must
# not make the server call devices on the home network (1.5.0).
# Hosts that resolve to non-global addresses are refused, including
# after redirects. ALLOW_PRIVATE_URLS=1 disables the guard (tests
# with loopback stubs; deliberate LAN use).

def _host_is_private(host: str) -> bool:
    if _flag(os.environ.get("ALLOW_PRIVATE_URLS", "")):
        return False
    host = (host or "").strip().strip("[]").lower()
    if not host:
        return True
    if host in ("localhost",) or host.endswith(".local"):
        return True
    try:
        return not ipaddress.ip_address(host).is_global
    except ValueError:
        pass
    try:
        infos = socket.getaddrinfo(host, None)
    except Exception:
        return False  # unresolvable: the fetch itself will fail
    for info in infos:
        try:
            if not ipaddress.ip_address(info[4][0]).is_global:
                return True
        except Exception:
            continue
    return False


async def _assert_public_url(url: str) -> None:
    host = urllib.parse.urlparse(url or "").hostname or ""
    if await asyncio.to_thread(_host_is_private, host):
        raise HTTPException(
            400, "That link points at a private network address, "
                 "which NaviUpload will not fetch")


async def _redirect_guard(response) -> None:
    """httpx response hook: refuse to follow a redirect onto a
    private address. Raising here stops the next request."""
    host = response.url.host or ""
    if _host_is_private(host):
        raise HTTPException(
            400, "That link redirected to a private network "
                 "address, which NaviUpload will not fetch")


# ---------------------------------------------------------------- TorBox --
# Optional route for /url: when TORBOX_API_KEY is set and the link's host
# is one of TorBox's supported web-download hosters (the list is fetched
# live from TorBox's public /webdl/hosters endpoint, 162 hosters at last
# check), the file is fetched through the user's own TorBox account:
# createwebdownload -> poll mylist -> requestdl per file -> download here.
# A downloaded ZIP is unpacked and every audio file inside is saved.
# Any TorBox failure falls back to yt-dlp so a link is never worse off
# for TorBox being configured.

_hosters_cache: dict = {"at": 0.0, "domains": set()}


async def torbox_hoster_domains() -> set:
    now = time.time()
    if _hosters_cache["domains"] and now - _hosters_cache["at"] < 3600:
        return _hosters_cache["domains"]
    try:
        async with httpx.AsyncClient(timeout=30, trust_env=False) as client:
            r = await client.get(f"{TORBOX_API_BASE}/webdl/hosters")
        domains = set()
        for hoster in r.json().get("data") or []:
            for d in (hoster or {}).get("domains") or []:
                domains.add(d.lower().lstrip("."))
        if domains:
            _hosters_cache.update(at=now, domains=domains)
    except Exception:
        pass
    return _hosters_cache["domains"]


async def torbox_matches(url: str, key: str) -> bool:
    if not key:
        return False
    host = (urllib.parse.urlparse(url).hostname or "").lower()
    if not host:
        return False
    domains = await torbox_hoster_domains()
    return any(host == d or host.endswith("." + d) for d in domains)


def _collect_audio(local: str, fname: str, workdir: str, results: list) -> None:
    """Append (path, filename) for an audio file; unpack ZIPs recursively."""
    ext = os.path.splitext(fname)[1].lower()
    if ext == ".zip":
        zdir = tempfile.mkdtemp(dir=workdir)
        try:
            with zipfile.ZipFile(local) as zf:
                # Same expansion cap as uploaded ZIPs (1.5.0): a
                # small ZIP link must not expand to fill the disk.
                total = sum(max(info.file_size, 0)
                            for info in zf.infolist())
                if total > MAX_BYTES:
                    raise HTTPException(413, "ZIP contents too large")
                zf.extractall(zdir)
        except zipfile.BadZipFile:
            raise HTTPException(400, "That ZIP file could not be opened")
        for root, _dirs, names in os.walk(zdir):
            if "__MACOSX" in root.split(os.sep):
                continue
            for n in names:
                if n.startswith("."):
                    continue
                if os.path.splitext(n)[1].lower() in AUDIO_EXTS:
                    results.append((os.path.join(root, n), n))
        os.unlink(local)
    elif ext in AUDIO_EXTS:
        results.append((local, fname))


# Accelerated downloads (0.5.0): when a source supports HTTP range
# requests and the file is big enough to matter, pull it down over
# several parallel connections with per-segment resume - the trick
# download managers use - and fall back to the plain single stream
# whenever the source doesn't cooperate. Every direct route funnels
# through _download_to_file (direct audio / ZIP links incl. TorBox
# CDN bundles, and the TorBox / Premiumize fetchers), so they all
# get it. yt-dlp routes already parallelise internally; Drive keeps
# its own fetch.
ACCEL_CONNECTIONS = 4
ACCEL_MIN_BYTES = 8 * 1024 * 1024
ACCEL_ATTEMPTS = 3


async def _stream_body(resp, dest: str) -> int:
    size = 0
    with open(dest, "wb") as out:
        async for chunk in resp.aiter_bytes(1024 * 1024):
            size += len(chunk)
            if size > MAX_BYTES:
                raise HTTPException(413, "Downloaded file too large")
            out.write(chunk)
    return size


async def _download_segment(client, url: str, part: str, start: int,
                            end: int, headers) -> bool:
    """One byte range into its part file, resuming across attempts."""
    want = end - start + 1
    for _attempt in range(ACCEL_ATTEMPTS):
        have = os.path.getsize(part) if os.path.exists(part) else 0
        if have >= want:
            return have == want
        try:
            async with client.stream(
                    "GET", url,
                    headers={**(headers or {}),
                             "Range": f"bytes={start + have}-{end}"}) as resp:
                if resp.status_code != 206:
                    return False  # range support vanished: caller falls back
                with open(part, "ab") as out:
                    async for chunk in resp.aiter_bytes(1024 * 1024):
                        out.write(chunk)
        except HTTPException:
            raise
        except Exception:
            continue  # dropped mid-segment: resume from the part size
    return os.path.exists(part) and os.path.getsize(part) == want


async def _download_ranged(client, url: str, dest: str, total: int,
                           headers) -> bool:
    seg = -(-total // ACCEL_CONNECTIONS)
    ranges = [(s, min(s + seg, total) - 1)
              for s in range(0, total, seg)]
    parts = [f"{dest}.part{i}" for i in range(len(ranges))]
    try:
        ok = all(await asyncio.gather(*(
            _download_segment(client, url, part, s, e, headers)
            for part, (s, e) in zip(parts, ranges))))
        if not ok:
            return False
        with open(dest, "wb") as out:
            for part in parts:
                with open(part, "rb") as fh:
                    shutil.copyfileobj(fh, out)
        return os.path.getsize(dest) == total
    except Exception:
        return False
    finally:
        for part in parts:
            if os.path.exists(part):
                os.unlink(part)


async def _download_to_file(url: str, dest: str, headers=None) -> dict:
    """Download url to dest; returns {accelerated, connections, bytes,
    seconds} describing how it actually came down."""
    started = time.monotonic()
    info = {"accelerated": False, "connections": 1, "bytes": 0}
    async with httpx.AsyncClient(
            timeout=900, follow_redirects=True, trust_env=False,
            event_hooks={"response": [_redirect_guard]}) as client:
        total = None
        try:
            async with client.stream(
                    "GET", url,
                    headers={**(headers or {}),
                             "Range": "bytes=0-0"}) as resp:
                if resp.status_code == 206:
                    m = re.match(r"bytes 0-0/(\d+)$",
                                 resp.headers.get("content-range", ""))
                    if m:
                        total = int(m.group(1))
                elif resp.status_code == 200:
                    # The source ignored the range probe: this
                    # response IS the whole file, stream it as-is.
                    info["bytes"] = await _stream_body(resp, dest)
                    info["seconds"] = round(time.monotonic() - started, 2)
                    return info
                else:
                    raise HTTPException(
                        502, f"Download source returned HTTP "
                             f"{resp.status_code}")
        except HTTPException:
            raise
        except Exception:
            total = None  # probe failed: try the plain path below
        if total is not None:
            if total > MAX_BYTES:
                raise HTTPException(413, "Downloaded file too large")
            if total >= ACCEL_MIN_BYTES and await _download_ranged(
                    client, url, dest, total, headers):
                info.update(accelerated=True,
                            connections=ACCEL_CONNECTIONS, bytes=total)
                info["seconds"] = round(time.monotonic() - started, 2)
                return info
        async with client.stream("GET", url, headers=headers) as resp:
            if resp.status_code != 200:
                raise HTTPException(
                    502, f"Download source returned HTTP {resp.status_code}")
            info["bytes"] = await _stream_body(resp, dest)
    info["seconds"] = round(time.monotonic() - started, 2)
    return info


async def fetch_with_torbox(url: str, workdir: str, key: str = "") -> list:
    """Returns [(local_path, filename), ...] for audio (ZIPs unpacked)."""
    key = key or TORBOX_API_KEY
    headers = {"Authorization": f"Bearer {key}"}
    async with httpx.AsyncClient(timeout=60, trust_env=False) as client:
        r = await client.post(f"{TORBOX_API_BASE}/webdl/createwebdownload",
                              headers=headers, json={"link": url})
        try:
            payload = r.json()
        except Exception:
            payload = {}
        if r.status_code != 200 or not payload.get("success", True):
            detail = payload.get("detail") or payload.get("error") or f"HTTP {r.status_code}"
            raise HTTPException(502, f"TorBox rejected the link: {detail}")
        data = payload.get("data") or {}
        web_id = data.get("webdownload_id") or data.get("id") or data.get("web_download_id")
        if web_id is None:
            raise HTTPException(502, "TorBox did not return a download id")

        files = []
        deadline = time.time() + 8 * 60
        while time.time() < deadline:
            r = await client.get(f"{TORBOX_API_BASE}/webdl/mylist",
                                 headers=headers, params={"id": web_id})
            item = r.json().get("data") or {}
            if isinstance(item, list):
                item = item[0] if item else {}
            state = str(item.get("download_state") or item.get("state") or "").lower()
            if "error" in state or "fail" in state:
                raise HTTPException(502, f"TorBox download failed ({state})")
            files = item.get("files") or []
            done = state in ("completed", "downloaded", "finished", "cached") \
                or item.get("download_finished") is True \
                or float(item.get("progress") or 0) >= 1
            if files and done:
                break
            await asyncio.sleep(5)
        if not files:
            raise HTTPException(504, "TorBox did not finish the download in time")

        results = []
        for index, f in enumerate(files):
            fname = sanitize_filename(
                f.get("name") or f.get("filename") or f.get("file_name") or "")
            ext = os.path.splitext(fname)[1].lower()
            if ext not in AUDIO_EXTS and ext != ".zip":
                continue
            r = await client.get(
                f"{TORBOX_API_BASE}/webdl/requestdl",
                params={"token": key, "web_id": web_id,
                        "file_id": f.get("id")})
            dl = r.json().get("data")
            if not isinstance(dl, str) or not dl.startswith("http"):
                raise HTTPException(502, "TorBox did not return a download link")
            # Indexed temp name (1.5.0): CD1/01 - Intro.mp3 and
            # CD2/01 - Intro.mp3 used to share one temp file and
            # the first track was lost.
            local = os.path.join(workdir, f"torbox-{index}-{fname}")
            await _download_to_file(dl, local)
            _collect_audio(local, fname, workdir, results)
    if not results:
        raise HTTPException(422, "TorBox download contained no audio files")
    return results


# ------------------------------------------------------------- Premiumize --
# Second debrid route, same contract as TorBox: when PREMIUMIZE_API_KEY
# is set and the link's host is on Premiumize's supported-hoster list
# (GET /services/list), resolve it with POST /transfer/directdl. If the
# file is not yet in Premiumize's cache, a transfer is created, polled
# until finished, and directdl is asked again. Failures fall back.

_pm_hosters_cache: dict = {"at": 0.0, "domains": set(), "known": False}


async def premiumize_hoster_domains(key: str) -> set:
    now = time.time()
    if _pm_hosters_cache["known"] and now - _pm_hosters_cache["at"] < 3600:
        return _pm_hosters_cache["domains"]
    try:
        async with httpx.AsyncClient(timeout=30, trust_env=False) as client:
            r = await client.get(
                f"{PREMIUMIZE_API_BASE}/services/list",
                headers={"Authorization": f"Bearer {key}"})
        payload = r.json()
        domains = set()
        hosterlist = payload.get("hosterlist") or payload.get("hosters") or {}
        if isinstance(hosterlist, dict):
            for key, val in hosterlist.items():
                domains.add(str(key).lower().lstrip("."))
                if isinstance(val, dict):
                    for d in val.get("domains") or []:
                        domains.add(str(d).lower().lstrip("."))
        elif isinstance(hosterlist, list):
            for h in hosterlist:
                if isinstance(h, str):
                    domains.add(h.lower().lstrip("."))
                elif isinstance(h, dict):
                    for d in h.get("domains") or []:
                        domains.add(str(d).lower().lstrip("."))
        _pm_hosters_cache.update(at=now, domains=domains, known=True)
    except Exception:
        pass
    return _pm_hosters_cache["domains"]


async def premiumize_matches(url: str, key: str) -> bool:
    if not key:
        return False
    host = (urllib.parse.urlparse(url).hostname or "").lower()
    if not host:
        return False
    domains = await premiumize_hoster_domains(key)
    if not domains:
        return False  # list unavailable: don't guess, other routes decide
    return any(host == d or host.endswith("." + d) for d in domains)


async def _pm_post(client: httpx.AsyncClient, path: str, data: dict, key: str) -> dict:
    r = await client.post(f"{PREMIUMIZE_API_BASE}{path}",
                          headers={"Authorization": f"Bearer {key}"},
                          data=data)
    try:
        return r.json()
    except Exception:
        return {}


async def fetch_with_premiumize(url: str, workdir: str, key: str = "") -> list:
    """Returns [(local_path, filename), ...] for audio (ZIPs unpacked)."""
    key = key or PREMIUMIZE_API_KEY
    async with httpx.AsyncClient(timeout=120, trust_env=False) as client:
        payload = await _pm_post(client, "/transfer/directdl", {"src": url}, key)
        content = payload.get("content") or []
        if payload.get("status") != "success" or not content:
            created = await _pm_post(client, "/transfer/create", {"src": url}, key)
            transfer_id = (created.get("id")
                           if created.get("status") == "success" else None)
            if transfer_id is None:
                msg = payload.get("message") or created.get("message") \
                    or "link not supported"
                raise HTTPException(502, f"Premiumize could not take the link: {msg}")
            deadline = time.time() + 8 * 60
            finished = False
            while time.time() < deadline:
                listing = await _pm_post(client, "/transfer/list", {}, key)
                for item in listing.get("transfers") or []:
                    if str(item.get("id")) == str(transfer_id):
                        status = str(item.get("status") or "").lower()
                        if status == "finished":
                            finished = True
                        elif status == "error":
                            raise HTTPException(
                                502, "Premiumize transfer failed: "
                                + str(item.get("message") or "error"))
                        break
                if finished:
                    break
                await asyncio.sleep(5)
            if not finished:
                raise HTTPException(504, "Premiumize did not finish in time")
            payload = await _pm_post(client, "/transfer/directdl", {"src": url}, key)
            content = payload.get("content") or []
            if payload.get("status") != "success" or not content:
                raise HTTPException(502, "Premiumize finished but returned no files")

        results = []
        for index, entry in enumerate(content):
            link = entry.get("link") or entry.get("stream_link")
            path = entry.get("path") or entry.get("name") or ""
            fname = sanitize_filename(os.path.basename(path.rstrip("/")))
            ext = os.path.splitext(fname)[1].lower()
            if not link or (ext not in AUDIO_EXTS and ext != ".zip"):
                continue
            local = os.path.join(workdir, f"premiumize-{index}-{fname}")
            await _download_to_file(link, local)
            _collect_audio(local, fname, workdir, results)
    if not results:
        raise HTTPException(422, "Premiumize download contained no audio files")
    return results


def fetch_with_ytdlp(url: str, workdir: str) -> list:
    """Download with yt-dlp -> MP3. Playlist URLs expand to every entry
    (first 50), each its own file, in playlist order."""
    if not shutil.which("yt-dlp"):
        raise HTTPException(
            501, "This link needs yt-dlp, which is not installed on the server")
    is_playlist = "list=" in url or "/playlist" in url
    if is_playlist:
        extra = ["--playlist-end", "50", "--ignore-errors", "-o",
                 os.path.join(workdir, "%(playlist_index)03d - %(title)s.%(ext)s")]
    else:
        extra = ["--no-playlist", "-o",
                 os.path.join(workdir, "%(title)s.%(ext)s")]
    proc = subprocess.run(
        ["yt-dlp", "-x", "--audio-format", "mp3", "--audio-quality", "0",
         *extra, url],
        capture_output=True, text=True, errors="replace", timeout=1800,
    )
    produced = sorted(os.path.join(workdir, f) for f in os.listdir(workdir)
                      if f.lower().endswith(".mp3"))
    # One unavailable playlist entry makes yt-dlp exit non-zero;
    # the songs it did fetch are still good (1.5.0). Fail only
    # when nothing was produced.
    if not produced:
        raise HTTPException(502, "yt-dlp could not fetch that link: "
                            + _clean_error(proc.stderr or proc.stdout))
    return produced


# ------------------------------------------------------- Website fallback --
# Some public websites are not supported by yt-dlp and are not direct
# files: a download endpoint may hide its filename in response headers,
# or an ordinary page may expose the actual media in an <audio>/<source>
# tag, an Open Graph tag, JSON-LD, a normal download link, page scripts,
# or an HLS playlist. This last-resort downloader fetches the page like a
# regular client, extracts those public candidates, and downloads them
# through the same accelerated direct downloader. It does not log in,
# solve CAPTCHAs, or bypass paywalls / access controls.
WEBSITE_PAGE_MAX_BYTES = 8 * 1024 * 1024
WEBSITE_MAX_FILES = 50
WEBSITE_EXTS = AUDIO_EXTS | VIDEO_EXTS | {".zip", ".m3u8"}

_CONTENT_TYPE_EXTS = {
    "audio/mpeg": ".mp3",
    "audio/mp3": ".mp3",
    "audio/flac": ".flac",
    "audio/x-flac": ".flac",
    "audio/wav": ".wav",
    "audio/x-wav": ".wav",
    "audio/ogg": ".ogg",
    "audio/opus": ".opus",
    "audio/mp4": ".m4a",
    "audio/aac": ".aac",
    "application/zip": ".zip",
    "application/x-zip-compressed": ".zip",
    "video/mp4": ".mp4",
    "video/webm": ".webm",
    "video/x-matroska": ".mkv",
    "application/vnd.apple.mpegurl": ".m3u8",
    "application/x-mpegurl": ".m3u8",
}


def _website_url_ext(url: str) -> str:
    parsed = urllib.parse.urlparse(url or "")
    ext = os.path.splitext(parsed.path)[1].lower()
    if ext:
        return ext
    qname = (urllib.parse.parse_qs(parsed.query).get("filename")
             or [""])[0]
    return os.path.splitext(qname)[1].lower() if qname else ""


def _website_filename(url: str, headers=None, fallback: str = "Website Download") -> str:
    headers = headers or {}
    cd = headers.get("content-disposition") or ""
    name = ""
    m = re.search(r"filename\*=UTF-8''([^;]+)", cd)
    if m:
        name = urllib.parse.unquote(m.group(1).strip('"'))
    if not name:
        m = re.search(r'filename="([^"]+)"', cd)
        if m:
            name = m.group(1)
    if not name:
        parsed = urllib.parse.urlparse(url or "")
        name = (urllib.parse.parse_qs(parsed.query).get("filename")
                or [""])[0]
        if not name:
            name = os.path.basename(parsed.path)
    name = sanitize_filename(urllib.parse.unquote(name or ""))
    return name or sanitize_filename(fallback)


def _website_rank(url: str) -> int:
    ext = _website_url_ext(url)
    if ext == ".zip":
        return 0
    if ext in AUDIO_EXTS:
        return 1
    if ext == ".m3u8":
        return 2
    if ext in VIDEO_EXTS:
        return 3
    return 99


def _extract_website_candidates(page_url: str, page_text: str) -> list:
    """Public media URLs exposed by a page, best candidates first."""
    text = (page_text or "").replace("\\/", "/")
    raw_values = []
    raw_values.extend(re.findall(
        r"(?:href|src|content|data-src|data-url)\s*=\s*[\"']([^\"']+)[\"']",
        text, flags=re.IGNORECASE))
    raw_values.extend(re.findall(r"https?://[^\s\"'<>\\]+", text))
    found = {}
    for order, raw in enumerate(raw_values):
        value = html.unescape(str(raw)).strip().strip(".,);]}\"'")
        if not value:
            continue
        absolute = urllib.parse.urljoin(page_url, value)
        parsed = urllib.parse.urlparse(absolute)
        if parsed.scheme not in ("http", "https"):
            continue
        absolute = urllib.parse.urldefrag(absolute)[0]
        if absolute.rstrip("/") == (page_url or "").rstrip("/"):
            continue
        if _website_url_ext(absolute) not in WEBSITE_EXTS:
            continue
        found.setdefault(absolute, (_website_rank(absolute), order))
    ranked = sorted(found.items(), key=lambda item: item[1])
    return [url for url, _rank in ranked[:WEBSITE_MAX_FILES]]


def _convert_video_to_mp3(local: str, workdir: str, index: int) -> str:
    if not shutil.which("ffmpeg"):
        raise HTTPException(
            501, "This website returned video, but ffmpeg is not installed "
                 "on the server to extract its audio")
    out = os.path.join(workdir, f"website-audio-{index}.mp3")
    proc = subprocess.run(
        ["ffmpeg", "-y", "-i", local, "-vn", "-codec:a", "libmp3lame",
         "-q:a", "0", out],
        capture_output=True, text=True, errors="replace", timeout=1800)
    if proc.returncode != 0 or not os.path.exists(out):
        raise HTTPException(502, "The website video could not be converted "
                            "to audio: " + _clean_error(proc.stderr))
    return out


def _fetch_hls_sync(url: str, workdir: str, index: int, referer: str) -> str:
    if not shutil.which("ffmpeg"):
        raise HTTPException(
            501, "This website uses an HLS stream, but ffmpeg is not "
                 "installed on the server")
    out = os.path.join(workdir, f"website-stream-{index}.mp3")
    ua = META_UA.get("User-Agent", "Mozilla/5.0")
    proc = subprocess.run(
        ["ffmpeg", "-y", "-user_agent", ua,
         "-headers", f"Referer: {referer}\r\n",
         "-i", url, "-vn", "-codec:a", "libmp3lame", "-q:a", "0", out],
        capture_output=True, text=True, errors="replace", timeout=1800)
    if proc.returncode != 0 or not os.path.exists(out):
        raise HTTPException(502, "The website stream could not be "
                            "downloaded: " + _clean_error(proc.stderr))
    return out


async def _append_website_payload(local: str, fname: str, workdir: str,
                                  results: list, index: int) -> None:
    ext = os.path.splitext(fname)[1].lower()
    if ext in AUDIO_EXTS or ext == ".zip":
        _collect_audio(local, fname, workdir, results)
    elif ext in VIDEO_EXTS:
        converted = await asyncio.to_thread(
            _convert_video_to_mp3, local, workdir, index)
        stem = os.path.splitext(fname)[0] or f"Website Download {index + 1}"
        results.append((converted, sanitize_filename(stem + ".mp3")))


async def fetch_from_website(url: str, workdir: str) -> list:
    """Last-resort public website downloader.

    Returns [(local_path, filename), ...] containing audio only. A URL
    may itself be a header-described download endpoint, an HLS playlist,
    or an HTML page with exposed media/download links. Network-level
    failures become a clean 502, never a server crash - this runs as a
    fallback, so the original route's error must stay in charge.
    """
    try:
        return await _fetch_from_website(url, workdir)
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(502, "That website could not be fetched: "
                            + _clean_error(str(exc)))


async def _fetch_from_website(url: str, workdir: str) -> list:
    await _assert_public_url(url)
    if _website_url_ext(url) == ".m3u8":
        local = await asyncio.to_thread(_fetch_hls_sync, url, workdir, 0, url)
        return [(local, "Website Stream.mp3")]

    headers = {**META_UA, "Accept": "*/*"}
    results: list = []
    page_text = ""
    final_url = url
    async with httpx.AsyncClient(
            timeout=900, follow_redirects=True, trust_env=False,
            event_hooks={"response": [_redirect_guard]}) as client:
        async with client.stream("GET", url, headers=headers) as resp:
            if resp.status_code != 200:
                raise HTTPException(
                    502, f"Website returned HTTP {resp.status_code}")
            final_url = str(resp.url)
            ctype = (resp.headers.get("content-type") or "")
            ctype = ctype.split(";")[0].strip().lower()
            fname = _website_filename(final_url, resp.headers)
            ext = os.path.splitext(fname)[1].lower()
            if ext not in WEBSITE_EXTS:
                ext = _CONTENT_TYPE_EXTS.get(ctype, "")
                if ext:
                    fname = sanitize_filename(
                        os.path.splitext(fname)[0] + ext)
            if ext in AUDIO_EXTS or ext == ".zip" or ext in VIDEO_EXTS:
                local = os.path.join(workdir, f"website-0-{fname}")
                await _stream_body(resp, local)
                await _append_website_payload(
                    local, fname, workdir, results, 0)
                if results:
                    return results
                raise HTTPException(
                    422, "That website download contained no usable audio")
            if ext == ".m3u8":
                local = await asyncio.to_thread(
                    _fetch_hls_sync, final_url, workdir, 0, url)
                return [(local, "Website Stream.mp3")]
            if ctype not in ("text/html", "application/xhtml+xml", ""):
                raise HTTPException(
                    422, "That website did not return a page or a "
                         "download NaviUpload can use")
            body = bytearray()
            async for chunk in resp.aiter_bytes(1024 * 256):
                body.extend(chunk)
                if len(body) >= WEBSITE_PAGE_MAX_BYTES:
                    del body[WEBSITE_PAGE_MAX_BYTES:]
                    break
            encoding = resp.encoding or "utf-8"
            page_text = body.decode(encoding, errors="ignore")

    candidates = _extract_website_candidates(final_url, page_text)
    if not candidates:
        raise HTTPException(
            422, "That website did not expose a downloadable audio file, "
                 "ZIP, video or stream. Login-only and CAPTCHA-protected "
                 "pages cannot be fetched this way")
    download_headers = {**META_UA, "Referer": final_url}
    errors = []
    for i, candidate in enumerate(candidates):
        ext = _website_url_ext(candidate)
        fname = _website_filename(candidate)
        if ext and os.path.splitext(fname)[1].lower() != ext:
            fname = sanitize_filename(fname + ext)
        try:
            # Page-harvested URLs get the same private-network
            # refusal as the submitted link (1.5.0).
            await _assert_public_url(candidate)
            if ext == ".m3u8":
                local = await asyncio.to_thread(
                    _fetch_hls_sync, candidate, workdir, i, final_url)
                stem = os.path.splitext(fname)[0] or f"Website Stream {i + 1}"
                results.append((local, sanitize_filename(stem + ".mp3")))
                continue
            local = os.path.join(workdir, f"website-{i}-{fname}")
            await _download_to_file(candidate, local,
                                    headers=download_headers)
            await _append_website_payload(
                local, fname, workdir, results, i)
        except HTTPException as exc:
            errors.append(str(exc.detail))
        except Exception as exc:  # one bad candidate must not sink the rest
            errors.append(_clean_error(str(exc)))
    if not results:
        detail = f": {errors[0]}" if errors else ""
        raise HTTPException(
            502, "The website exposed media links, but none could be "
                 f"downloaded{detail}")
    return results[:WEBSITE_MAX_FILES]


# ---------------------------------------------------------------- Spotify --
# Spotify track / album / playlist links resolve through Spotify's
# public embed pages: the __NEXT_DATA__ JSON in the embed names every
# track (playlists expose their first 50, the same cap as yt-dlp
# playlist expansion). No Spotify account or token is involved. Audio
# itself comes from yt-dlp search, and the exact Spotify metadata
# rides along as `known` so tags and lyrics land right even when the
# video's own title is a mess.

_SPOTIFY_RE = re.compile(
    r"open\.spotify\.com/(?:intl-[a-z]{2}/)?(track|album|playlist)/"
    r"([A-Za-z0-9]+)")
_SPOTIFY_OTHER_RE = re.compile(
    r"open\.spotify\.com/(?:intl-[a-z]{2}/)?(episode|show|artist|user)/")
SPOTIFY_MAX_TRACKS = 50


def spotify_parse(url: str) -> tuple | None:
    m = _SPOTIFY_RE.search(url or "")
    if not m:
        return None
    return m.group(1), m.group(2)


def _find_entity(obj, uri: str, depth: int = 0):
    """Locate the embed entity dict for `uri` in the page JSON."""
    if depth > 10:
        return None
    if isinstance(obj, dict):
        if obj.get("uri") == uri and ("title" in obj or "name" in obj):
            return obj
        for v in obj.values():
            found = _find_entity(v, uri, depth + 1)
            if found is not None:
                return found
    elif isinstance(obj, list):
        for v in obj:
            found = _find_entity(v, uri, depth + 1)
            if found is not None:
                return found
    return None


def _spotify_cover(entity: dict) -> str | None:
    images = ((entity.get("visualIdentity") or {}).get("image")) or []
    best, best_w = None, -1
    for img in images:
        w = img.get("maxWidth") or 0
        if img.get("url") and w > best_w:
            best, best_w = img["url"], w
    return best


def _spotify_year(entity: dict) -> str:
    iso = (entity.get("releaseDate") or {}).get("isoString") or ""
    return iso[:4] if iso[:4].isdigit() else ""


async def fetch_spotify_tracks(kind: str, sid: str) -> tuple:
    """(entity title, [track, ...]) from the public embed page. Each
    track: title / artist / album / year / track / cover_url."""
    embed_url = f"{SPOTIFY_EMBED_BASE}/embed/{kind}/{sid}"
    try:
        async with httpx.AsyncClient(timeout=30, trust_env=False,
                                     follow_redirects=True) as c:
            r = await c.get(embed_url, headers=META_UA)
            r.raise_for_status()
            html = r.text
    except Exception:
        raise HTTPException(502, "Spotify could not be reached")
    m = re.search(
        r'<script id="__NEXT_DATA__" type="application/json">(.*?)</script>',
        html, re.S)
    entity = None
    if m:
        try:
            entity = _find_entity(json.loads(m.group(1)),
                                  f"spotify:{kind}:{sid}")
        except Exception:
            entity = None
    if entity is None:
        raise HTTPException(502, "That Spotify link could not be read "
                                 "(it may be private or removed)")
    name = entity.get("title") or entity.get("name") or "Spotify"
    cover = _spotify_cover(entity)
    year = _spotify_year(entity)
    tracks = []
    if kind == "track":
        artist = ", ".join(a.get("name", "") for a in
                           entity.get("artists") or [] if a.get("name"))
        tracks.append({"title": entity.get("title") or name,
                       "artist": artist, "album": "", "year": year,
                       "track": None, "cover_url": cover})
    else:
        for i, t in enumerate(entity.get("trackList") or []):
            if not t.get("title"):
                continue
            tracks.append({
                "title": t["title"],
                "artist": t.get("subtitle") or "",
                "album": name if kind == "album" else "",
                "year": year if kind == "album" else "",
                "track": (i + 1) if kind == "album" else None,
                # A playlist's cover is a mosaic, not the song's art;
                # leave it to the metadata sources.
                "cover_url": cover if kind == "album" else None})
    return name, tracks[:SPOTIFY_MAX_TRACKS]


def fetch_spotify_audio(track: dict, workdir: str, index: int) -> str:
    """One track's audio via yt-dlp search -> MP3 (same flags as the
    page-link route). Raises HTTPException when nothing comes back."""
    if not shutil.which("yt-dlp"):
        raise HTTPException(
            501, "Spotify downloads need yt-dlp, which is not installed "
                 "on the server")
    query = f"{track.get('artist', '')} - {track.get('title', '')}".strip(" -")
    subdir = os.path.join(workdir, f"spotify{index:03d}")
    os.makedirs(subdir, exist_ok=True)
    proc = subprocess.run(
        ["yt-dlp", "-x", "--audio-format", "mp3", "--audio-quality", "0",
         "--no-playlist", "-o",
         os.path.join(subdir, "%(title)s.%(ext)s"),
         f"ytsearch1:{query}"],
        capture_output=True, text=True, errors="replace", timeout=900)
    produced = sorted(os.path.join(subdir, f) for f in os.listdir(subdir)
                      if f.lower().endswith(".mp3"))
    if proc.returncode != 0 or not produced:
        raise HTTPException(502, "yt-dlp found no audio for "
                            f"'{query}': "
                            + _clean_error(proc.stderr or proc.stdout))
    return produced[0]


# ------------------------------------------------------------ Google Drive --
# Drive file links (drive.google.com/file/d/<id>, /open?id=, /uc?id= and
# drive.usercontent.google.com/download?id=) fetch through Drive's own
# direct-download endpoint; yt-dlp chokes on Drive's interstitial pages
# and answers with a blob of HTML. The real filename (and the proof it
# is audio at all) comes from the Content-Disposition header. The file
# must be shared "anyone with the link" — Drive serves a sign-in page
# otherwise, which is detected and reported plainly.

_DRIVE_PATH_RE = re.compile(r"drive\.google\.com/file/d/([A-Za-z0-9_-]+)")


def drive_file_id(url: str) -> str | None:
    m = _DRIVE_PATH_RE.search(url or "")
    if m:
        return m.group(1)
    try:
        parsed = urllib.parse.urlparse(url or "")
    except Exception:
        return None
    host = (parsed.netloc or "").lower()
    if host in ("drive.google.com", "drive.usercontent.google.com"):
        fid = (urllib.parse.parse_qs(parsed.query).get("id") or [""])[0]
        if re.fullmatch(r"[A-Za-z0-9_-]+", fid or ""):
            return fid
    return None


async def fetch_drive_file(file_id: str, workdir: str) -> tuple:
    """(local path, filename) for a shared Drive file."""
    dl = (f"{DRIVE_DOWNLOAD_BASE}/download?"
          f"id={file_id}&export=download&confirm=t")
    async with httpx.AsyncClient(timeout=900, follow_redirects=True,
                                 trust_env=False) as client:
        async with client.stream("GET", dl, headers=META_UA) as resp:
            if resp.status_code != 200:
                raise HTTPException(
                    502, f"Google Drive returned HTTP {resp.status_code}")
            ctype = (resp.headers.get("content-type") or "").lower()
            cd = resp.headers.get("content-disposition") or ""
            name = ""
            m = re.search(r"filename\*=UTF-8''([^;]+)", cd)
            if m:
                name = urllib.parse.unquote(m.group(1).strip('"'))
            if not name:
                m = re.search(r'filename="([^"]+)"', cd)
                if m:
                    name = m.group(1)
            name = sanitize_filename(name)
            if (os.path.splitext(name)[1].lower() not in AUDIO_EXTS
                    or "text/html" in ctype):
                raise HTTPException(
                    400, "That Drive link did not deliver an audio file. "
                         "Make sure it is a single audio file shared "
                         "with 'Anyone with the link'.")
            dest = os.path.join(workdir, name)
            size = 0
            with open(dest, "wb") as out:
                async for chunk in resp.aiter_bytes(1024 * 1024):
                    size += len(chunk)
                    if size > MAX_BYTES:
                        raise HTTPException(
                            413, "Downloaded file too large")
                    out.write(chunk)
    return dest, name


# ------------------------------------------------- /url jobs (1.5.0) --
# A long link job (Spotify album, big ZIP) can run for many minutes;
# through the Cloudflare tunnel the synchronous response dies around
# the two-minute mark while the server keeps working, and the retry
# duplicated everything. Clients may now ask for async mode: POST
# /url {"async": true} returns a job id immediately and the result
# is polled from GET /url/status. The synchronous shape is unchanged
# for older clients (iOS 0.6.0).

_url_jobs: dict[str, dict] = {}
_url_jobs_lock = threading.Lock()


def _job_prune() -> None:
    cutoff = time.time() - 3600
    with _url_jobs_lock:
        for job_id in [j for j, v in _url_jobs.items()
                       if v.get("at", 0) < cutoff]:
            del _url_jobs[job_id]


async def _run_url_job(job_id: str, url: str, want_meta: bool,
                       want_lyrics: bool, want_sort: bool,
                       tb_key: str, pm_key: str) -> None:
    try:
        result = await _process_url(url, want_meta, want_lyrics,
                                    want_sort, tb_key, pm_key)
        state = {"state": "done", "result": result, "at": time.time()}
    except HTTPException as exc:
        state = {"state": "error", "error": str(exc.detail),
                 "at": time.time()}
    except Exception as exc:  # never leave a job hanging
        state = {"state": "error", "error": _clean_error(str(exc)),
                 "at": time.time()}
    with _url_jobs_lock:
        _url_jobs[job_id] = state


@app.post("/url")
async def upload_url(
    request: Request,
    x_upload_token: str | None = Header(default=None),
    x_torbox_key: str | None = Header(default=None),
    x_premiumize_key: str | None = Header(default=None),
) -> dict:
    require_token(x_upload_token)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"url\": \"...\"}")
    url = (body or {}).get("url", "").strip()
    if not url or not re.match(r"^https?://", url):
        raise HTTPException(400, "Give a valid http(s) URL")
    # Optional processing flags (JSON booleans): identify + tag the
    # downloads (default on), embed lyrics (default on), file them
    # under Artist/Album folders (default off).
    want_meta = _flag(body.get("enrich", True))
    want_lyrics = _flag(body.get("lyrics", True))
    want_sort = _flag(body.get("sort", False))
    tb_key = (x_torbox_key or "").strip() or TORBOX_API_KEY
    pm_key = (x_premiumize_key or "").strip() or PREMIUMIZE_API_KEY
    if _flag(body.get("async", False)):
        _job_prune()
        job_id = secrets.token_hex(12)
        task = asyncio.create_task(_run_url_job(
            job_id, url, want_meta, want_lyrics, want_sort,
            tb_key, pm_key))
        with _url_jobs_lock:
            # Keep a strong reference: a bare create_task can be
            # garbage-collected mid-flight.
            _url_jobs[job_id] = {"state": "running", "at": time.time(),
                                 "_task": task}
        return {"job_id": job_id, "state": "running"}
    return await _process_url(url, want_meta, want_lyrics, want_sort,
                              tb_key, pm_key)


@app.get("/url/status")
async def url_status(job_id: str = "",
                     x_upload_token: str | None = Header(default=None)
                     ) -> dict:
    require_token(x_upload_token)
    with _url_jobs_lock:
        job = _url_jobs.get(job_id)
    if job is None:
        raise HTTPException(404, "Unknown job")
    return {"job_id": job_id,
            **{k: v for k, v in job.items() if not k.startswith("_")}}


async def _is_readable_audio(path: str) -> bool:
    """True when ffprobe (or mutagen, without ffprobe) sees an audio
    stream — a file-host HTML page saved as .mp3 does not (1.5.0)."""
    if shutil.which("ffprobe"):
        codec, _rate = await asyncio.to_thread(_probe_codec, path)
        return bool(codec)
    if _HAS_MUTAGEN:
        try:
            return mutagen.File(path) is not None
        except Exception:
            return False
    return True


async def _process_url(url: str, want_meta: bool, want_lyrics: bool,
                       want_sort: bool, tb_key: str,
                       pm_key: str) -> dict:
    await _assert_public_url(url)
    # Idempotency (1.5.0): the same link submitted again (lost
    # reply, tunnel timeout, app retry) returns the stored result.
    url_key = "url:" + url
    stored = saved_lookup(url_key)
    if stored is not None:
        return stored

    os.makedirs(DATA_DIR, exist_ok=True)
    workdir = tempfile.mkdtemp(dir=DATA_DIR)
    try:
        parsed_url = urllib.parse.urlparse(url)
        direct_name = sanitize_filename(os.path.basename(parsed_url.path))
        if os.path.splitext(direct_name)[1].lower() not in AUDIO_EXTS | {".zip"}:
            # Some direct-download services (TorBox's CDN among them)
            # keep the real filename in the query string instead of
            # the path: .../zip/<uuid>?token=...&filename=songs.zip
            qname = (urllib.parse.parse_qs(parsed_url.query)
                     .get("filename") or [""])[0]
            if qname:
                direct_name = sanitize_filename(qname)
        direct_ext = os.path.splitext(direct_name)[1].lower()

        # Spotify track / album / playlist: resolve the track list
        # from the public embed page, fetch each song's audio through
        # yt-dlp search, and tag with the exact Spotify metadata. A
        # track that fails never sinks the rest of the album /
        # playlist; it is reported in "failed_tracks".
        if _SPOTIFY_OTHER_RE.search(url):
            raise HTTPException(
                400, "Only Spotify track, album and playlist links "
                     "are supported")
        sp = spotify_parse(url)
        if sp:
            _name, tracks = await fetch_spotify_tracks(*sp)
            if not tracks:
                raise HTTPException(
                    502, "Spotify returned no tracks for that link")
            saved, failed = [], []
            for i, track in enumerate(tracks):
                try:
                    # to_thread: a track search can take minutes, and
                    # the sync subprocess must not freeze the server's
                    # event loop (stats/uploads) while it runs.
                    local = await asyncio.to_thread(
                        fetch_spotify_audio, track, workdir, i)
                    fname = sanitize_filename(
                        f"{track['artist']} - {track['title']}.mp3")
                    saved.append(await save_processed(
                        local, fname, "url", want_meta, want_lyrics,
                        want_sort, known=track))
                except Exception:
                    # Any per-track failure (yt-dlp timeout included,
                    # which is not an HTTPException) fails that
                    # track only (1.5.0).
                    failed.append(
                        f"{track['artist']} - {track['title']}".strip(" -"))
            if not saved:
                raise HTTPException(
                    502, "None of the tracks from that Spotify link "
                         "could be downloaded")
            first = saved[0]
            first["via"] = "spotify"
            if len(saved) > 1:
                first["also_saved"] = len(saved) - 1
                first["files"] = [dict(e) for e in saved]
            if failed:
                first["failed_tracks"] = failed
            else:
                saved_store(url_key, first, _result_rel_paths(saved))
            return first

        # Google Drive file links go through Drive's direct-download
        # endpoint (yt-dlp only gets Drive's HTML interstitial).
        drive_id = drive_file_id(url)
        if drive_id:
            local, fname = await fetch_drive_file(drive_id, workdir)
            result = await save_processed(local, fname, "url",
                                          want_meta, want_lyrics,
                                          want_sort)
            saved_store(url_key, result, _result_rel_paths([result]))
            return result

        # Debrid routes before the direct-file route (1.5.0): a
        # file-host link that merely ends in .mp3/.zip used to be
        # downloaded raw (often an HTML page saved as a song) and
        # TorBox/Premiumize were never asked. Keys come from the app
        # per request when present, else the server environment. A
        # provider failure never blocks the next route.
        provider_error = None
        for key, matches, fetch, label in (
            (tb_key, torbox_matches, fetch_with_torbox, "torbox"),
            (pm_key, premiumize_matches, fetch_with_premiumize, "premiumize"),
        ):
            if not await matches(url, key):
                continue
            try:
                collected = await fetch(url, workdir, key)
                saved = await save_batch([{
                    "local": local, "fname": fname, "source": "url",
                    "want_meta": want_meta, "want_lyrics": want_lyrics,
                    "sort": want_sort} for local, fname in collected])
                first = saved[0]
                first["via"] = label
                if len(saved) > 1:
                    first["also_saved"] = len(saved) - 1
                    first["files"] = [dict(e) for e in saved]
                saved_store(url_key, first, _result_rel_paths(saved))
                return first
            except Exception as exc:
                # A dropped connection is not an HTTPException; it
                # must still fall through to the next route (1.5.0).
                if isinstance(exc, HTTPException):
                    provider_error = provider_error or exc
                else:
                    provider_error = provider_error or HTTPException(
                        502, f"{label} fetch failed: "
                             + _clean_error(str(exc)))

        # Direct audio / ZIP links. The download is validated as
        # real audio before anything is saved; an HTML page behind
        # an .mp3 name falls through to yt-dlp / the website
        # downloader instead of landing in the library (1.5.0).
        direct_error = None
        if direct_ext in AUDIO_EXTS:
            tmp = os.path.join(workdir, direct_name)
            try:
                dl_info = await _download_to_file(url, tmp)
                if not await _is_readable_audio(tmp):
                    raise HTTPException(
                        422, "That link did not deliver an audio file")
                digest = await asyncio.to_thread(_sha256_file, tmp)
                stored = saved_lookup("sha256:" + digest)
                if stored is not None:
                    return stored
                result = await save_processed(
                    tmp, direct_name, "url", want_meta, want_lyrics,
                    want_sort)
                result["download"] = dl_info
                saved_store(url_key, result, _result_rel_paths([result]))
                saved_store("sha256:" + digest, result,
                            _result_rel_paths([result]))
                return result
            except HTTPException as exc:
                direct_error = exc
        elif direct_ext == ".zip":
            tmp = os.path.join(workdir, direct_name)
            try:
                dl_info = await _download_to_file(url, tmp)
                collected = []
                _collect_audio(tmp, direct_name, workdir, collected)
                if not collected:
                    raise HTTPException(
                        400, "That ZIP contains no audio files we can add")
                saved = await save_batch([{
                    "local": local, "fname": fname, "source": "url",
                    "want_meta": want_meta, "want_lyrics": want_lyrics,
                    "sort": want_sort} for local, fname in collected])
                first = saved[0]
                first["download"] = dl_info
                if len(saved) > 1:
                    first["also_saved"] = len(saved) - 1
                    first["files"] = [dict(e) for e in saved]
                saved_store(url_key, first, _result_rel_paths(saved))
                return first
            except HTTPException as exc:
                direct_error = exc

        # Anything else (YouTube, SoundCloud, a page link): yt-dlp -> MP3.
        # to_thread for the same reason as the Spotify route: a long
        # download must not freeze every other request. If yt-dlp does
        # not support the website, make one last attempt with the
        # generic website downloader before giving up.
        try:
            produced_files = await asyncio.to_thread(
                fetch_with_ytdlp, url, workdir)
            website_files = [(path, os.path.basename(path))
                             for path in produced_files]
            via = None
        except HTTPException as ytdlp_error:
            try:
                website_files = await fetch_from_website(url, workdir)
                via = "website"
            except HTTPException:
                if provider_error is not None:
                    raise provider_error
                if direct_error is not None and \
                        direct_error.status_code in (400, 422):
                    raise direct_error
                raise ytdlp_error
        saved = await save_batch([{
            "local": local, "fname": fname, "source": "url",
            "want_meta": want_meta, "want_lyrics": want_lyrics,
            "sort": want_sort} for local, fname in website_files])
        first = saved[0]
        if via:
            first["via"] = via
        if len(saved) > 1:
            first["also_saved"] = len(saved) - 1
            first["files"] = [dict(e) for e in saved]
        saved_store(url_key, first, _result_rel_paths(saved))
        return first
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


@app.post("/scan")
async def scan(x_upload_token: str | None = Header(default=None)) -> dict:
    """Manual library refresh: ask Navidrome to rescan now."""
    require_token(x_upload_token)
    configured = bool(NAVIDROME_URL and NAVIDROME_USER and NAVIDROME_PASSWORD)
    triggered = await trigger_scan() if configured else False
    return {"scan_configured": configured, "scan_triggered": triggered}


@app.get("/stats")
async def stats(x_upload_token: str | None = Header(default=None)) -> dict:
    """Library size right now + everything NaviUpload has ever added."""
    require_token(x_upload_token)
    out = read_stats()
    out["library_files"] = library_file_count()
    return out


@app.post("/check")
async def check(request: Request,
                x_upload_token: str | None = Header(default=None)) -> dict:
    """Duplicate check: for each {name, size, sha256?}, is this file
    already in the library? A SHA-256 the server has saved before
    is proof; otherwise name AND size must both match a library
    file (1.5.0 — name alone skipped different songs that share a
    filename, and the old 200-item cap silently unchecked the
    rest of a big batch)."""
    require_token(x_upload_token)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"items\": [...]}")
    items = (body or {}).get("items") or []
    name_sizes = library_name_sizes()
    _names, sizes = library_index()
    results = []
    for it in items[:5000]:
        name = str((it or {}).get("name") or "")
        try:
            size = int((it or {}).get("size") or 0)
        except (TypeError, ValueError):
            size = 0
        sha = str((it or {}).get("sha256") or "").strip().lower()
        exists = bool(size) and size in name_sizes.get(
            os.path.basename(name).lower(), set())
        if sha and saved_lookup("sha256:" + sha) is not None:
            exists = True
        results.append({
            "name": name,
            "exists": exists,
            "same_size": bool(size) and size in sizes,
        })
    return {"results": results}


@app.get("/in-library")
async def in_library(title: str = "", artist: str = "",
                     scan_first: int = 0,
                     x_upload_token: str | None = Header(default=None)) -> dict:
    """Has this track actually landed in Navidrome yet? Uses the
    Subsonic search3 API when Navidrome credentials are configured."""
    require_token(x_upload_token)
    configured = bool(NAVIDROME_URL and NAVIDROME_USER and NAVIDROME_PASSWORD)
    if not configured or not title:
        return {"configured": configured, "found": False,
                "matched_title": None}
    if scan_first:
        await trigger_scan()
        await asyncio.sleep(3)
    salt = secrets.token_hex(8)
    token = hashlib.md5((NAVIDROME_PASSWORD + salt).encode()).hexdigest()
    params = {
        "u": NAVIDROME_USER, "t": token, "s": salt, "v": "1.16.1",
        "c": "NavidromeUploader", "f": "json",
        "query": f"{artist} {title}".strip(), "songCount": 10,
    }
    try:
        async with httpx.AsyncClient(timeout=30, trust_env=False) as client:
            r = await client.get(f"{NAVIDROME_URL}/rest/search3.view",
                                 params=params)
        songs = (r.json().get("subsonic-response", {})
                 .get("searchResult3", {}).get("song") or [])
    except Exception:
        return {"configured": True, "found": False, "matched_title": None}
    for s in songs:
        if _sim(title, s.get("title") or "") >= 0.8 and (
                not artist or _sim(artist, s.get("artist") or "") >= 0.45):
            return {"configured": True, "found": True,
                    "matched_title": s.get("title")}
    return {"configured": True, "found": False, "matched_title": None}


@app.post("/tracks")
async def upload_tracks(
    request: Request,
    x_upload_token: str | None = Header(default=None),
) -> dict:
    """Fetch specific tracks ({title, artist}, or "Artist - Title"
    strings) via yt-dlp search. The apps use this to retry just the
    failed tracks of a Spotify / playlist batch instead of
    re-downloading the whole link."""
    require_token(x_upload_token)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"tracks\": [...]}")
    raw = (body or {}).get("tracks") or []
    want_meta = _flag(body.get("enrich", True))
    want_lyrics = _flag(body.get("lyrics", True))
    want_sort = _flag(body.get("sort", False))
    tracks = []
    for item in raw[:50]:
        if isinstance(item, str):
            artist, sep, title = item.partition(" - ")
            if not sep:
                artist, title = "", item
            tracks.append({"title": title.strip(),
                           "artist": artist.strip()})
        elif isinstance(item, dict):
            tracks.append({
                "title": str(item.get("title") or "").strip(),
                "artist": str(item.get("artist") or "").strip()})
    tracks = [t for t in tracks if t["title"]]
    if not tracks:
        raise HTTPException(400, "Give at least one track to fetch")
    os.makedirs(DATA_DIR, exist_ok=True)
    workdir = tempfile.mkdtemp(dir=DATA_DIR)
    try:
        saved, failed = [], []
        for i, track in enumerate(tracks):
            try:
                local = await asyncio.to_thread(
                    fetch_spotify_audio, track, workdir, i)
                fname = sanitize_filename(
                    f"{track['artist']} - {track['title']}.mp3")
                saved.append(await save_processed(
                    local, fname, "url", want_meta, want_lyrics,
                    want_sort, known=track))
            except Exception:
                # Per-track failure (timeouts included) fails that
                # track only, never the batch (1.5.0).
                failed.append(
                    f"{track['artist']} - {track['title']}".strip(" -"))
        if not saved:
            raise HTTPException(
                502, "None of the tracks could be downloaded")
        first = saved[0]
        first["via"] = "retry"
        if len(saved) > 1:
            first["also_saved"] = len(saved) - 1
            first["files"] = [dict(e) for e in saved]
        if failed:
            first["failed_tracks"] = failed
        return first
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def _dup_key_part(text: str) -> str:
    """Normalise a title/artist for duplicate matching (1.5.0):
    Unicode-aware (Arabic titles survive), and only feat./remaster
    brackets are dropped — "(Live)" is a different recording and
    must not match the studio version."""
    text = re.sub(
        r"[\(\[]\s*(?:feat\.?|ft\.?|featuring|remaster(?:ed)?)\b[^\)\]]*[\)\]]",
        " ", text or "", flags=re.I)
    return _norm_text(text)


def find_duplicates() -> dict:
    """Group library files that are the same song (same normalised
    artist + title tags; untagged files match on filename)."""
    groups: dict[str, list] = {}
    scanned = 0
    for root, _dirs, files in os.walk(LIBRARY_DIR):
        for name in files:
            if os.path.splitext(name)[1].lower() not in AUDIO_EXTS:
                continue
            path = os.path.join(root, name)
            try:
                size = os.path.getsize(path)
            except OSError:
                continue
            scanned += 1
            tags = read_tags(path)
            title = tags["title"] or os.path.splitext(name)[0]
            title_key = _dup_key_part(title)
            if not title_key:
                # No usable title: never group it. Grouping on an
                # empty key is how different songs got deleted
                # as "extra copies" (1.5.0).
                continue
            key = _dup_key_part(tags["artist"]) + "|" + title_key
            groups.setdefault(key, []).append({
                "file": os.path.relpath(path, LIBRARY_DIR),
                "size": size,
                "title": title,
                "artist": tags["artist"],
                "album": tags["album"],
                "duration": round(tags["duration"], 1),
            })
    dupes, wasted = [], 0
    for items in groups.values():
        if len(items) < 2:
            continue
        # Same key is not enough: copies must also agree on length
        # (within ~2 s). A radio edit and the album version share a
        # title but are not duplicates (1.5.0).
        clusters: list[list] = []
        for item in sorted(items, key=lambda i: i["duration"]):
            placed = False
            for cluster in clusters:
                if abs(item["duration"] - cluster[0]["duration"]) <= 2:
                    cluster.append(item)
                    placed = True
                    break
            if not placed:
                clusters.append([item])
        for cluster in clusters:
            if len(cluster) < 2:
                continue
            # Biggest copy first: that's the one to keep.
            cluster.sort(key=lambda i: i["size"], reverse=True)
            extra = sum(i["size"] for i in cluster[1:])
            wasted += extra
            dupes.append({"title": cluster[0]["title"],
                          "artist": cluster[0]["artist"],
                          "files": cluster,
                          "wasted_bytes": extra})
    dupes.sort(key=lambda d: d["wasted_bytes"], reverse=True)
    return {"groups": dupes,
            "group_count": len(dupes),
            "file_count": sum(len(d["files"]) for d in dupes),
            "wasted_bytes": wasted,
            "scanned": scanned}


@app.get("/duplicates")
async def duplicates(
        x_upload_token: str | None = Header(default=None)) -> dict:
    """Every song that exists more than once in the library, with the
    copies (biggest first) and the space the extra copies waste."""
    require_token(x_upload_token)
    # Tag-reading thousands of files is slow, sync work: thread it.
    return await asyncio.to_thread(find_duplicates)


@app.post("/delete")
async def delete_files(
        request: Request,
        x_upload_token: str | None = Header(default=None)) -> dict:
    """Delete library files by library-relative path (the duplicate
    finder's cleanup). Paths are pinned inside the library and must
    be audio files; anything else is reported, never touched."""
    require_token(x_upload_token)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"files\": [...]}")
    wanted = (body or {}).get("files") or []
    base = os.path.realpath(LIBRARY_DIR)
    deleted, errors = [], []
    for rel in wanted[:200]:
        rel = str(rel or "")
        # Resolve only the parent folder (1.5.0): resolving the
        # file itself followed symlinks, so deleting a symlinked
        # copy deleted the real file it pointed at. The link is
        # what gets unlinked now.
        parent = os.path.realpath(os.path.join(base, os.path.dirname(rel)))
        path = os.path.join(parent, os.path.basename(rel))
        if ((parent != base and not parent.startswith(base + os.sep))
                or os.path.splitext(path)[1].lower() not in AUDIO_EXTS):
            errors.append({"file": rel,
                           "error": "not a library audio file"})
            continue
        try:
            os.unlink(path)
            deleted.append(rel)
        except OSError as exc:
            errors.append({"file": rel, "error": str(exc)})
    scan_triggered = False
    if deleted and NAVIDROME_URL and NAVIDROME_USER and NAVIDROME_PASSWORD:
        scan_triggered = await trigger_scan()
    return {"deleted": deleted, "errors": errors,
            "scan_triggered": scan_triggered}


def _sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        while True:
            block = fh.read(1024 * 1024)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def _decode_cover_b64(value) -> bytes | None:
    """A cover image riding a JSON body as base64 (chunked-upload
    completes and tag overrides). Anything malformed or oversized
    is ignored — a cover is garnish, never a reason to fail music."""
    if not value or not isinstance(value, str):
        return None
    try:
        import base64
        data = base64.b64decode(value, validate=True)
    except Exception:
        return None
    if not data or len(data) > 6 * 1024 * 1024:
        return None
    return data


async def _apply_tag_overrides(entry: dict, overrides: dict | None,
                               cover: bytes | None,
                               lyrics: str | None = None) -> dict:
    """Write the app's tag overrides into a just-saved file. The
    file is already in the library (save_processed put it there) and
    the user's own files on their PC are never touched — the editor
    in the app only ever describes changes, the server applies them
    here, with the same mutagen writer enrichment uses. Overrides
    land after enrichment so they always win; one more scan is
    triggered so Navidrome indexes the final tags."""
    clean: dict[str, str] = {}
    if overrides:
        for key in ("title", "artist", "album", "year", "track"):
            value = overrides.get(key)
            if value is not None and str(value).strip():
                clean[key] = str(value).strip()
    if not clean and not cover and not lyrics:
        return entry
    rel = entry.get("rel_path") or os.path.join(
        entry.get("folder") or "", entry["saved_as"])
    path = os.path.join(LIBRARY_DIR, rel)
    if os.path.exists(path) and write_tags(
            path, clean or None, cover, lyrics):
        if clean.get("artist"):
            entry["artist"] = clean["artist"]
        if clean.get("album"):
            entry["album"] = clean["album"]
        if clean.get("title"):
            entry["matched_title"] = clean["title"]
        entry["tag_overrides"] = True
        if await trigger_scan():
            entry["scan_triggered"] = True
    else:
        entry["tag_overrides"] = False
        entry["tag_write_failed"] = True
    return entry


# --------------------------------------- chunked uploads + more (1.4.0) --
# Resumable uploads for the Windows app: a big file (a FLAC album rip,
# a single-file CUE album) no longer has to survive as one multipart
# POST. The client opens a session, PUTs the file in 8 MiB chunks at
# explicit offsets, and can stop, crash, sleep or lose the network at
# any point — the server keeps what it has and reports the offset to
# resume from. Completing a session runs the file through the exact
# same save_processed() pipeline as POST /upload (enrichment, sorting,
# the 0644 permissions fix, the scan trigger), so a chunked upload is
# indistinguishable from a classic one once it lands. Sessions expire
# after 24 hours and are swept lazily whenever a new one starts.

CHUNK_SIZE = 8 * 1024 * 1024
CHUNK_SESSION_TTL = 24 * 3600
_CHUNK_ID_RE = re.compile(r"^[0-9a-f]{32}$")
_chunk_locks: dict[str, asyncio.Lock] = {}


def _chunk_root() -> str:
    root = os.path.join(DATA_DIR, "chunks")
    os.makedirs(root, exist_ok=True)
    return root


def _chunk_lock(upload_id: str) -> asyncio.Lock:
    lock = _chunk_locks.get(upload_id)
    if lock is None:
        lock = _chunk_locks[upload_id] = asyncio.Lock()
    return lock


def _chunk_load(upload_id: str) -> tuple[str, dict]:
    """(session dir, meta) for a live session, else a 404."""
    if not _CHUNK_ID_RE.match(upload_id or ""):
        raise HTTPException(404, "Unknown upload session")
    dirpath = os.path.join(_chunk_root(), upload_id)
    try:
        with open(os.path.join(dirpath, "meta.json")) as fh:
            meta = json.load(fh)
    except Exception:
        raise HTTPException(404, "Unknown upload session")
    # Sessions expire 24h after their last activity, not after
    # creation — a paused album upload stays resumable.
    last_active = float(meta.get("touched") or meta.get("created") or 0)
    if time.time() - last_active > CHUNK_SESSION_TTL:
        shutil.rmtree(dirpath, ignore_errors=True)
        _chunk_locks.pop(upload_id, None)
        raise HTTPException(404, "Upload session expired")
    return dirpath, meta


def _chunk_data_path(dirpath: str, meta: dict) -> str:
    """The session's data file, named with the real extension:
    parts of the save pipeline (write_tags above all) dispatch on
    the file extension, so a neutral .bin name would silently skip
    tag and cover embedding. The extension comes from the init-time
    whitelist, never from raw user input."""
    return os.path.join(dirpath, "data" + (meta.get("ext") or ".bin"))


def _chunk_store(dirpath: str, meta: dict) -> None:
    tmp = os.path.join(dirpath, "meta.json.tmp")
    with open(tmp, "w") as fh:
        json.dump(meta, fh)
    os.replace(tmp, os.path.join(dirpath, "meta.json"))


def _chunk_sweep() -> None:
    """Drop expired sessions; called when a new session starts."""
    now = time.time()
    try:
        entries = os.listdir(_chunk_root())
    except OSError:
        return
    for entry in entries:
        if not _CHUNK_ID_RE.match(entry):
            continue
        dirpath = os.path.join(_chunk_root(), entry)
        try:
            with open(os.path.join(dirpath, "meta.json")) as fh:
                meta = json.load(fh)
            # Expiry runs from last activity, matching _chunk_load
            # (1.5.0): a paused upload is not deleted 24 h after
            # it merely started.
            last_active = float(meta.get("touched")
                                or meta.get("created") or 0)
        except Exception:
            last_active = 0
        if now - last_active > CHUNK_SESSION_TTL:
            shutil.rmtree(dirpath, ignore_errors=True)
            _chunk_locks.pop(entry, None)


@app.post("/upload/init")
async def upload_init(request: Request,
                      x_upload_token: str | None = Header(default=None)) -> dict:
    """Open a resumable upload session: {filename, size} in,
    {upload_id, chunk_size, received} out. Re-opening with the same
    body is NOT idempotent — the client keeps its upload_id and asks
    /upload/status to resume; a lost id simply starts over."""
    require_token(x_upload_token)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"filename\": ..., \"size\": ...}")
    filename = str((body or {}).get("filename") or "")
    try:
        size = int((body or {}).get("size") or 0)
    except (TypeError, ValueError):
        size = 0
    ext = os.path.splitext(filename)[1].lower()
    if ext not in AUDIO_EXTS and ext != ".zip":
        raise HTTPException(415, f"Not an audio file we can add: {filename}")
    if size <= 0:
        raise HTTPException(400, "Uploaded file is empty")
    if size > MAX_BYTES:
        raise HTTPException(413, "File too large")
    _chunk_sweep()
    # Only sessions still receiving count toward the cap (1.5.0):
    # finished sessions keep their folder as a receipt for 24 h,
    # and counting those stopped uploads after 8 chunked files.
    active = 0
    try:
        entries = os.listdir(_chunk_root())
    except OSError:
        entries = []
    for entry in entries:
        if not _CHUNK_ID_RE.match(entry):
            continue
        try:
            with open(os.path.join(_chunk_root(), entry,
                                   "meta.json")) as fh:
                state = json.load(fh).get("state")
        except Exception:
            state = None
        if state != "done":
            active += 1
    if active >= 8:
        raise HTTPException(
            429, "Too many uploads already in progress on the server")
    upload_id = secrets.token_hex(16)
    dirpath = os.path.join(_chunk_root(), upload_id)
    os.makedirs(dirpath)
    meta = {"filename": filename, "size": size, "received": 0,
            "created": time.time(), "state": "receiving", "ext": ext}
    # The session file is written by appends at explicit offsets and
    # IS the assembled upload when complete runs.
    with open(_chunk_data_path(dirpath, meta), "wb"):
        pass
    _chunk_store(dirpath, meta)
    return {"upload_id": upload_id, "chunk_size": CHUNK_SIZE,
            "received": 0, "size": size}


@app.get("/upload/status")
async def upload_status(upload_id: str = "",
                        x_upload_token: str | None = Header(default=None)) -> dict:
    """How many bytes of this session the server actually holds —
    the only number a resuming client should trust."""
    require_token(x_upload_token)
    _dirpath, meta = _chunk_load(upload_id)
    return {"upload_id": upload_id, "received": meta["received"],
            "size": meta["size"], "filename": meta["filename"],
            "state": meta.get("state", "receiving"),
            "result": meta.get("result")}


@app.put("/upload/chunk")
async def upload_chunk(request: Request, upload_id: str = "",
                       offset: int = -1,
                       x_upload_token: str | None = Header(default=None)) -> dict:
    """Append one chunk at an explicit offset. The offset must equal
    the bytes already held: a gap or an overlap is a 409 and the
    client re-syncs from /upload/status. A truncated chunk (network
    drop mid-body) is rolled back the same way, so the reported
    offset always names whole, verified chunks only."""
    require_token(x_upload_token)
    dirpath, _meta = _chunk_load(upload_id)
    async with _chunk_lock(upload_id):
        # Reload inside the lock (1.5.0): state read before the
        # lock is stale the moment a concurrent chunk/complete
        # lands, which corrupted offsets and duplicated saves.
        dirpath, meta = _chunk_load(upload_id)
        if meta.get("state") == "done":
            raise HTTPException(409, "That upload is already completed")
        if offset != meta["received"]:
            raise HTTPException(
                409, f"Offset mismatch: server holds {meta['received']} bytes")
        try:
            declared = int(request.headers.get("content-length") or "")
        except ValueError:
            declared = -1
        data_path = _chunk_data_path(dirpath, meta)
        written = 0
        overflow = False
        with open(data_path, "r+b") as fh:
            fh.seek(offset)
            async for block in request.stream():
                if not block:
                    continue
                if meta["received"] + written + len(block) > meta["size"]:
                    overflow = True
                    break
                fh.write(block)
                written += len(block)
            if overflow or (declared >= 0 and written != declared):
                fh.truncate(offset)
                if overflow:
                    raise HTTPException(413, "Chunk runs past the declared file size")
                raise HTTPException(400, "Chunk arrived incomplete; resume from the reported offset")
        meta["received"] = offset + written
        meta["touched"] = time.time()
        _chunk_store(dirpath, meta)
        return {"received": meta["received"], "size": meta["size"]}


@app.delete("/upload/session")
async def upload_cancel(upload_id: str = "",
                        x_upload_token: str | None = Header(default=None)) -> dict:
    require_token(x_upload_token)
    dirpath, _meta = _chunk_load(upload_id)
    shutil.rmtree(dirpath, ignore_errors=True)
    _chunk_locks.pop(upload_id, None)
    return {"cancelled": True}


async def _save_zip_upload(zip_path: str, want_meta: bool,
                           want_lyrics: bool, want_sort: bool) -> dict:
    """The ZIP branch of a completed chunked upload — mirrors the
    /upload ZIP path: unpack, save every song with the art and lyrics
    bundled inside the archive."""
    workdir = tempfile.mkdtemp(dir=DATA_DIR if os.path.isdir(DATA_DIR) else None)
    try:
        tracks = _unzip_album(zip_path, workdir)
        if not tracks:
            raise HTTPException(
                400, "That ZIP contains no audio files we can add")
        saved = await save_batch([{
            "local": t["local"], "fname": t["fname"], "source": "file",
            "want_meta": want_meta, "want_lyrics": want_lyrics,
            "sort": want_sort, "bundled_cover": t["cover"],
            "bundled_lyrics": t["lyrics"]} for t in tracks])
        first = saved[0]
        first["via"] = "zip"
        if len(saved) > 1:
            first["also_saved"] = len(saved) - 1
            first["files"] = [s["saved_as"] for s in saved]
        first["rel_paths"] = _result_rel_paths(saved)
        return first
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def _parse_cue(text: str) -> tuple[list, str, str, str]:
    """Parse a single-file cue sheet into [{title, artist, start,
    end}] plus the album-level performer, title and year (REM DATE).
    Times are INDEX 01 positions (MM:SS:FF at 75 frames per second);
    a track ends where the next begins, the last runs to the end of
    the file. Multi-file cue sheets are refused: the upload carries
    exactly one audio file."""
    def _quoted(line: str, keyword: str) -> str | None:
        m = re.match(keyword + r'\s+"([^"]*)"', line, re.I)
        if m:
            return m.group(1)
        m = re.match(keyword + r"\s+(.+)$", line, re.I)
        return m.group(1).strip() if m else None

    files: list[str] = []
    album_artist = ""
    album_title = ""
    album_year = ""
    tracks: list[dict] = []
    cur: dict | None = None
    for raw in (text or "").lstrip("\ufeff").splitlines():
        line = raw.strip()
        if not line:
            continue
        if line.upper().startswith("REM "):
            m = re.search(r"\bDATE\s+(\d{4})", line, re.I)
            if m and not album_year:
                album_year = m.group(1)
            continue
        value = _quoted(line, "FILE")
        if value is not None and re.match(r"FILE\b", line, re.I):
            files.append(value)
            continue
        if re.match(r"TRACK\s+\d+\s+AUDIO", line, re.I):
            cur = {"title": "", "artist": "", "start": None}
            tracks.append(cur)
            continue
        value = _quoted(line, "TITLE")
        if value is not None:
            if cur is None:
                album_title = value
            else:
                cur["title"] = value
            continue
        value = _quoted(line, "PERFORMER")
        if value is not None:
            if cur is None:
                album_artist = value
            else:
                cur["artist"] = value
            continue
        m = re.match(r"INDEX\s+01\s+(\d+):(\d+):(\d+)", line, re.I)
        if m and cur is not None:
            mm, ss, ff = (int(g) for g in m.groups())
            cur["start"] = mm * 60 + ss + ff / 75.0
    if len(set(files)) > 1:
        raise HTTPException(
            400, "That cue sheet references more than one audio file; "
                 "only single-file albums are supported")
    tracks = [t for t in tracks if t["start"] is not None]
    if len(tracks) < 2:
        raise HTTPException(
            400, "That cue sheet does not list at least two tracks "
                 "with INDEX 01 times")
    tracks.sort(key=lambda t: t["start"])
    # Audio before track 1's INDEX 01 is a hidden track or lead-in
    # silence; either way it belongs to track 1, not the bin.
    if tracks and tracks[0]["start"] > 0:
        tracks[0]["start"] = 0.0
    for i, track in enumerate(tracks):
        track["end"] = (tracks[i + 1]["start"] if i + 1 < len(tracks)
                        else None)
    return tracks, album_artist, album_title, album_year


_LOSSLESS_CODECS = {"flac", "alac", "ape", "wavpack", "tta"}


def _probe_codec(path: str) -> tuple[str, int]:
    """(codec_name, sample_rate) of the first audio stream, or
    ("", 0) when ffprobe cannot read the file."""
    try:
        proc = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "a:0",
             "-show_entries", "stream=codec_name,sample_rate",
             "-of", "json", path],
            capture_output=True, text=True, errors="replace", timeout=30)
        streams = json.loads(proc.stdout or "{}").get("streams") or []
        if streams:
            return (str(streams[0].get("codec_name") or ""),
                    int(streams[0].get("sample_rate") or 0))
    except Exception:
        pass
    return "", 0


def _ffmpeg_split(src: str, out: str, start: float,
                  end: float | None, codec: str, rate: int) -> None:
    """Cut one cue track out of the album file. The split strategy
    follows the codec, not the container: lossless sources are
    re-encoded to FLAC trimmed by exact sample counts (stream copy
    would cut at packet boundaries and leave gaps or overlaps on a
    gapless album), lossy sources are stream-copied (frame-accurate,
    ~26 ms on MP3) because re-encoding them would cost quality.
    Inherited tags and embedded cue sheets are stripped either way;
    the caller writes the real per-track tags."""
    lossless = codec in _LOSSLESS_CODECS or codec.startswith("pcm_")
    if lossless and rate > 0:
        start_sample = int(round(start * rate))
        af = f"atrim=start_sample={start_sample}"
        if end is not None:
            af += f":end_sample={int(round(end * rate))}"
        af += ",asetpts=PTS-STARTPTS"
        cmd = ["ffmpeg", "-y", "-i", src, "-map", "0:a:0",
               "-map_metadata", "-1", "-map_chapters", "-1",
               "-af", af, "-c:a", "flac", out]
    else:
        cmd = ["ffmpeg", "-y", "-ss", f"{start:.3f}", "-i", src]
        if end is not None:
            cmd += ["-t", f"{max(end - start, 0.1):.3f}"]
        cmd += ["-map", "0:a:0", "-map_metadata", "-1", "-c", "copy", out]
    proc = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
    if proc.returncode != 0 or not os.path.exists(out):
        raise HTTPException(500, "ffmpeg could not split the audio file")


async def _save_cue_upload(src: str, filename: str, cue_text: str,
                           want_meta: bool, want_lyrics: bool,
                           want_sort: bool,
                           overrides: dict | None = None,
                           cover: bytes | None = None) -> dict:
    tracks, album_artist, album_title, album_year = _parse_cue(cue_text)
    src_ext = os.path.splitext(filename)[1].lower()
    codec, rate = await asyncio.to_thread(_probe_codec, src)
    lossless = codec in _LOSSLESS_CODECS or codec.startswith("pcm_")
    out_ext = ".flac" if lossless and rate > 0 else src_ext
    # A cue whose times run past the end of the audio belongs to a
    # different rip; refuse it instead of saving silence.
    info = extract_file_info(src)
    duration = info.get("duration_seconds") or 0
    if duration and any(t["start"] >= duration for t in tracks):
        raise HTTPException(
            400, "That cue sheet's times run past the end of the "
                 "audio file; it probably belongs to a different rip")
    if cover is None:
        cover = embedded_cover(src)
    if overrides:
        album_artist = str(overrides.get("artist") or "") or album_artist
        album_title = str(overrides.get("album") or "") or album_title
        album_year = str(overrides.get("year") or "") or album_year
    workdir = tempfile.mkdtemp(dir=DATA_DIR if os.path.isdir(DATA_DIR) else None)
    try:
        # Split and tag every track before saving any of them
        # (1.5.0): one bad track used to leave half an album in
        # the library, and the retry duplicated it.
        total = len(tracks)
        prepared = []
        for i, track in enumerate(tracks):
            out = os.path.join(workdir, f"track{i + 1:02d}{out_ext}")
            await asyncio.to_thread(_ffmpeg_split, src, out,
                                    track["start"], track["end"],
                                    codec, rate)
            artist = track["artist"] or album_artist
            title = track["title"] or f"Track {i + 1}"
            meta = {"title": title, "artist": artist,
                    "album": album_title, "track": f"{i + 1}/{total}"}
            if album_year:
                meta["year"] = album_year
            write_tags(out, meta, cover, None)
            fname = (f"{artist} - {title}{out_ext}" if artist
                     else f"{title}{out_ext}")
            prepared.append({
                "local": out, "fname": fname, "source": "file",
                "want_meta": want_meta, "want_lyrics": want_lyrics,
                "sort": want_sort,
                # Cue tags are authoritative: enrichment may add
                # lyrics/cover but must not overwrite them (1.5.0).
                "known": meta})
        saved = await save_batch(prepared)
        first = saved[0]
        first["rel_paths"] = _result_rel_paths(saved)
        first["via"] = "cue"
        first["scan_triggered"] = saved[-1]["scan_triggered"]
        if len(saved) > 1:
            first["also_saved"] = len(saved) - 1
            first["files"] = [s["saved_as"] for s in saved]
        return first
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


@app.post("/upload/complete")
async def upload_complete(request: Request,
                          x_upload_token: str | None = Header(default=None)) -> dict:
    """Finish a chunked upload: {upload_id, enrich, lyrics, sort,
    cue?, sha256?, tag_overrides?, cover_b64?}. The assembled session
    file runs through the same pipeline as POST /upload — or, with
    cue text attached, is split into its tracks first. A failed
    complete consumes the session; a successful one leaves a receipt
    behind so a lost response can be recovered, not re-uploaded."""
    require_token(x_upload_token)
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"upload_id\": ...}")
    upload_id = str((body or {}).get("upload_id") or "")
    _chunk_load(upload_id)
    async with _chunk_lock(upload_id):
        # Reload inside the lock (1.5.0): a concurrent complete
        # that already landed must be seen here, or its album is
        # saved a second time (or the retry 500s on the missing
        # data file).
        dirpath, meta = _chunk_load(upload_id)
        # Idempotent: if the first complete's response was lost
        # (proxy timeout, dropped connection) the client asks again
        # and gets the stored result — never a second copy of the
        # song with a " (2)" suffix.
        if meta.get("state") == "done" and meta.get("result"):
            return meta["result"]
        if meta["received"] != meta["size"]:
            raise HTTPException(
                409, f"Upload incomplete: {meta['received']} of "
                     f"{meta['size']} bytes received")
        data_path = _chunk_data_path(dirpath, meta)
        # Integrity: when the client sends the file's SHA-256, the
        # assembled bytes must match it before anything is saved.
        # The digest is computed either way: it keys the
        # saved-source record (1.5.0), so the same file completed
        # through a fresh session returns the stored result.
        sha = str(body.get("sha256") or "").strip().lower()
        digest = await asyncio.to_thread(_sha256_file, data_path)
        if sha and digest != sha:
            shutil.rmtree(dirpath, ignore_errors=True)
            _chunk_locks.pop(upload_id, None)
            raise HTTPException(
                422, "The uploaded bytes do not match the file's "
                     "checksum; the session was discarded")
        cue_text = str(body.get("cue") or "")
        source_key = "sha256:" + digest
        if cue_text.strip():
            # Same audio with and without a cue sheet are different
            # saves (split tracks vs one file).
            source_key += ":cue:" + hashlib.sha256(
                cue_text.encode()).hexdigest()
        overrides = body.get("tag_overrides")
        if not isinstance(overrides, dict):
            overrides = None
        cover = _decode_cover_b64(body.get("cover_b64"))
        lyrics_text = None
        lyrics_b64 = _decode_cover_b64(body.get("lyrics_b64"))
        if lyrics_b64:
            try:
                lyrics_text = lyrics_b64.decode("utf-8")
            except Exception:
                lyrics_text = None
        stored = saved_lookup(source_key)
        if stored is not None:
            # Same bytes completed before: stored result, with any
            # fresh tag edits / cover / lyrics still applied.
            try:
                os.unlink(data_path)
            except OSError:
                pass
            if overrides or cover or lyrics_text:
                stored = await _apply_tag_overrides(
                    stored, overrides, cover, lyrics_text)
            meta["state"] = "done"
            meta["result"] = stored
            meta["touched"] = time.time()
            _chunk_store(dirpath, meta)
            return stored
        try:
            ext = os.path.splitext(meta["filename"])[1].lower()
            if cue_text.strip():
                result = await _save_cue_upload(
                    data_path, meta["filename"], cue_text,
                    _flag(body.get("enrich")), _flag(body.get("lyrics")),
                    _flag(body.get("sort")),
                    overrides=overrides, cover=cover)
            elif ext == ".zip":
                result = await _save_zip_upload(
                    data_path, _flag(body.get("enrich")),
                    _flag(body.get("lyrics")), _flag(body.get("sort")))
            else:
                # Bundled sidecars ride the chunked path too (cover
                # image, lyrics text) with the same "bundled always
                # wins" rule as the classic multipart upload. Tag
                # overrides land before sorting (1.5.0).
                result = await save_processed(
                    data_path, meta["filename"], "file",
                    _flag(body.get("enrich")), _flag(body.get("lyrics")),
                    _flag(body.get("sort")), bundled_cover=cover,
                    bundled_lyrics=lyrics_text,
                    tag_overrides=overrides)
        except HTTPException:
            shutil.rmtree(dirpath, ignore_errors=True)
            _chunk_locks.pop(upload_id, None)
            raise
        saved_store(source_key, result,
                    result.get("rel_paths")
                    or ([result["rel_path"]]
                        if result.get("rel_path") else []))
        # Success: keep only the receipt (meta + result) for the
        # session's remaining TTL so a lost response is recoverable
        # from /upload/status; the bytes live in the library now.
        try:
            os.unlink(data_path)
        except OSError:
            pass
        meta["state"] = "done"
        meta["result"] = result
        meta["touched"] = time.time()
        _chunk_store(dirpath, meta)
        return result


# ------------------------------------------------------ playlists (1.4.0) --

async def _subsonic(view: str, extra: dict) -> dict | None:
    """One Subsonic API call; the parsed subsonic-response dict, or
    None on any transport/API failure (callers decide how fatal)."""
    salt = secrets.token_hex(8)
    token = hashlib.md5(
        f"{NAVIDROME_PASSWORD}{salt}".encode()).hexdigest()
    params = {"u": NAVIDROME_USER, "t": token, "s": salt,
              "v": "1.16.1", "c": "NavidromeUploader", "f": "json"}
    params.update(extra)
    try:
        async with httpx.AsyncClient(timeout=30, trust_env=False) as client:
            r = await client.get(f"{NAVIDROME_URL}/rest/{view}.view",
                                 params=params)
        resp = r.json().get("subsonic-response", {})
    except Exception:
        return None
    return resp if resp.get("status") == "ok" else None


async def _wait_for_scan_idle(cap_seconds: int = 30) -> None:
    """Best-effort: if Navidrome is mid-scan, wait for it to finish
    (bounded) so playlist resolution sees the newest uploads."""
    deadline = time.time() + cap_seconds
    while time.time() < deadline:
        resp = await _subsonic("getScanStatus", {})
        if not resp:
            return
        status = resp.get("scanStatus") or {}
        if not status.get("scanning"):
            return
        await asyncio.sleep(2)


async def _find_song_id(title: str, artist: str,
                        duration: int = 0) -> str | None:
    """Resolve a track to its Navidrome song id. Playlists are
    forever, so the matching is stricter than /in-library's existence
    check (title >= 0.85, artist >= 0.6), an EXTINF duration within
    3 seconds breaks ties before fuzzy scoring, and a near-tie
    between two different songs resolves to NO match — a wrong song
    in a playlist is worse than a missing one."""
    resp = await _subsonic("search3", {
        "query": f"{artist} {title}".strip(), "songCount": 20})
    if not resp:
        return None
    songs = (resp.get("searchResult3", {}).get("song") or [])
    scored = []
    for song in songs:
        title_sim = _sim(title, song.get("title") or "")
        if title_sim < 0.85:
            continue
        artist_sim = _sim(artist, song.get("artist") or "") if artist else 1.0
        if artist and artist_sim < 0.6:
            continue
        scored.append((title_sim + artist_sim, song))
    if not scored:
        return None
    if duration:
        close = [(score, song) for score, song in scored
                 if abs(int(song.get("duration") or 0) - duration) <= 3]
        if close:
            scored = close
    scored.sort(key=lambda pair: pair[0], reverse=True)
    best_score, best = scored[0]
    if len(scored) > 1:
        second_score, second = scored[1]
        if (second.get("id") != best.get("id")
                and second_score >= best_score - 0.05):
            return None
    return best.get("id")


@app.post("/playlists")
async def create_playlist(request: Request,
                          x_upload_token: str | None = Header(default=None)) -> dict:
    """Create a Navidrome playlist from [{title, artist}] — the
    Windows app sends an .m3u's track list after uploading the files
    themselves. Songs that cannot be resolved yet get one retry pass
    (the library scan may still be indexing) and are reported back in
    `missing` rather than failing the whole playlist."""
    require_token(x_upload_token)
    if not (NAVIDROME_URL and NAVIDROME_USER and NAVIDROME_PASSWORD):
        raise HTTPException(
            400, "Navidrome is not configured on this server, so "
                 "playlists cannot be created")
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "Body must be JSON: {\"name\": ..., \"songs\": [...]}")
    name = str((body or {}).get("name") or "").strip()[:120]
    if not name:
        raise HTTPException(400, "Give the playlist a name")
    raw_songs = (body or {}).get("songs") or []
    wanted = []
    for item in raw_songs[:150]:
        if isinstance(item, dict):
            title = str(item.get("title") or "").strip()
            artist = str(item.get("artist") or "").strip()
            try:
                duration = int(item.get("duration") or 0)
            except (TypeError, ValueError):
                duration = 0
            if title:
                wanted.append((title, artist, duration))
    if not wanted:
        raise HTTPException(400, "Give at least one song for the playlist")

    await _wait_for_scan_idle()
    # Resolution keeps the playlist's order: a positional list,
    # filled in both passes, compacted at the end.
    resolved: list[str | None] = []
    for title, artist, duration in wanted:
        resolved.append(await _find_song_id(title, artist, duration))
    if any(r is None for r in resolved) and resolved.count(None) <= 50:
        await asyncio.sleep(3)
        for i, (title, artist, duration) in enumerate(wanted):
            if resolved[i] is None:
                resolved[i] = await _find_song_id(title, artist, duration)
    missing = [{"title": t, "artist": a}
               for (t, a, _d), r in zip(wanted, resolved) if r is None]
    ids = [r for r in resolved if r]
    if not ids:
        raise HTTPException(
            422, "None of the songs were found in Navidrome yet; give "
                 "the library scan a moment and try again")

    # Re-running a playlist replaces it: an existing list with this
    # name is refilled in place (via its id) instead of duplicated.
    existing_id = None
    listing = await _subsonic("getPlaylists", {})
    for entry in ((listing or {}).get("playlists") or {}).get("playlist") or []:
        if (entry.get("name") or "").strip().lower() == name.lower():
            existing_id = entry.get("id")
            break

    # Song ids ride the query string, so long playlists go in
    # batches: create (or replace) with the first, append the rest.
    # The Subsonic parameter is "name" (1.5.0: "playlistName" made
    # every new playlist fail, and a refused refill still reported
    # created: true).
    first_batch, rest = ids[:150], ids[150:]
    if existing_id:
        resp = await _subsonic("createPlaylist", {
            "playlistId": existing_id, "songId": first_batch})
    else:
        resp = await _subsonic("createPlaylist", {
            "name": name, "songId": first_batch})
    if resp is None:
        raise HTTPException(502, "Navidrome refused to create the playlist")
    playlist = resp.get("playlist") or {}
    playlist_id = playlist.get("id") or existing_id
    if not playlist_id:
        raise HTTPException(502, "Navidrome refused to create the playlist")
    while rest:
        batch, rest = rest[:150], rest[150:]
        if await _subsonic("updatePlaylist", {
                "playlistId": playlist_id,
                "songIdToAdd": batch}) is None:
            raise HTTPException(
                502, "Navidrome refused to finish the playlist")
    return {"created": True, "updated": bool(existing_id), "name": name,
            "playlist_id": playlist_id,
            "song_count": playlist.get("songCount", len(ids)),
            "matched": len(ids), "missing": missing,
            "capped": len(raw_songs) > 150}


@app.exception_handler(HTTPException)
async def http_error(_request: Request, exc: HTTPException) -> JSONResponse:
    return JSONResponse(status_code=exc.status_code, content={"error": str(exc.detail)})
