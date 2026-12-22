"""1.5.0 audit fixes: regression checks for the bugs Claude's
Opus 5.6 Max audit found (verified against the code before fixing).

Covers: chunk-session cap ignoring finished receipts, duplicate
matching that keeps Arabic titles and "(Live)" distinct, playlist
creation parameter name (stub in test_playlists.py), session sweep
by last activity, torn /recent lines, auth-before-body + no public
docs, SSRF guard, filename sanitising (slashes, byte cap, dot
components), m4a "3/12" track tags, symlink-safe delete, and the
async /url job mode.
"""
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from http.server import HTTPServer, SimpleHTTPRequestHandler

TMP = tempfile.mkdtemp(prefix="navi-audit150-")
LIB = os.path.join(TMP, "music")
DATA = os.path.join(TMP, "data")
os.makedirs(LIB)
os.makedirs(DATA)
TOK = "test" + "-token-" + "123"
os.environ.update(ALLOW_PRIVATE_URLS="1",
                  LIBRARY_DIR=LIB, DATA_DIR=DATA, UPLOAD_TOKEN=TOK,
                  NAVIDROME_URL="", NAVIDROME_USER="",
                  NAVIDROME_PASSWORD="",
                  TORBOX_API_KEY="", PREMIUMIZE_API_KEY="")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..",
                                "server", "app"))

FIXTURE = os.path.join(TMP, "fixture.mp3")
subprocess.run(["ffmpeg", "-y", "-f", "lavfi", "-i",
                "sine=frequency=440:duration=2", "-codec:a",
                "libmp3lame", FIXTURE], capture_output=True, check=True)
SONG = open(FIXTURE, "rb").read()

from fastapi.testclient import TestClient  # noqa: E402
import main  # noqa: E402

# Context manager: keeps the app event loop alive so async /url
# jobs can run between requests, like uvicorn does.
client = TestClient(main.app, raise_server_exceptions=False)
client.__enter__()
H = {"X-Upload-Token": TOK}
failures = []


def check(name, cond, extra=""):
    print(("PASS " if cond else "FAIL ") + name
          + (f" — {extra}" if extra and not cond else ""))
    if not cond:
        failures.append(name)


# --- filename sanitising -------------------------------------------------
check("AC/DC keeps artist", main.sanitize_filename("AC/DC - One.mp3")
      == "AC_DC - One.mp3", main.sanitize_filename("AC/DC - One.mp3"))
check("dot components never survive",
      main.sanitize_filename(". .") not in (".", "..")
      and main.sanitize_filename("..") not in (".", ".."))
long_name = main.sanitize_filename("あ" * 90 + ".mp3")
check("stem capped by bytes",
      len(long_name.encode()) <= 204, str(len(long_name.encode())))
check("arabic dup key preserved",
      main._dup_key_part("الفاتحة") != main._dup_key_part("البقرة")
      and main._dup_key_part("الفاتحة") != "")
check("live version key differs",
      main._dup_key_part("Song") != main._dup_key_part("Song (Live)"))
check("feat bracket still dropped",
      main._dup_key_part("Song (feat. X)") == main._dup_key_part("Song"))

# --- duplicate finder: different surahs are not copies -------------------
def put(rel, data):
    path = os.path.join(LIB, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as fh:
        fh.write(data)
    return path


def tag(path, title, artist):
    main.write_tags(path, {"title": title, "artist": artist}, None, None)


p1 = put("a/01.mp3", SONG)
tag(p1, "الفاتحة", "Mishary Alafasy")
p2 = put("a/02.mp3", SONG)
tag(p2, "البقرة", "Mishary Alafasy")
p3 = put("a/03.mp3", SONG)
tag(p3, "الفاتحة", "Mishary Alafasy")
result = main.find_duplicates()
groups = result["groups"]
check("only the true duplicate pair groups",
      len(groups) == 1 and len(groups[0]["files"]) == 2,
      json.dumps(groups, ensure_ascii=False))

# --- delete: symlink copy must not delete the target ---------------------
target = put("keep/real.mp3", SONG)
link = os.path.join(LIB, "keep", "copy.mp3")
os.symlink(target, link)
r = client.post("/delete", headers=H, json={"files": ["keep/copy.mp3"]})
check("symlink deleted, target kept",
      r.status_code == 200 and not os.path.lexists(link)
      and os.path.exists(target), r.text)

# --- chunk cap: finished receipts do not count ---------------------------
chunk_root = os.path.join(DATA, "chunks")
os.makedirs(chunk_root, exist_ok=True)
for i in range(8):
    sid = f"{i:032x}"
    os.makedirs(os.path.join(chunk_root, sid), exist_ok=True)
    with open(os.path.join(chunk_root, sid, "meta.json"), "w") as fh:
        json.dump({"filename": "x.mp3", "size": 1, "received": 1,
                   "created": time.time(), "touched": time.time(),
                   "state": "done", "ext": ".mp3",
                   "result": {"saved_as": "x.mp3"}}, fh)
r = client.post("/upload/init", headers=H,
                json={"filename": "new.mp3", "size": 10})
check("init succeeds past 8 finished receipts",
      r.status_code == 200, r.text)

# --- sweep by last activity, not creation --------------------------------
sid = "f" * 32
os.makedirs(os.path.join(chunk_root, sid), exist_ok=True)
with open(os.path.join(chunk_root, sid, "meta.json"), "w") as fh:
    json.dump({"filename": "x.mp3", "size": 1, "received": 0,
               "created": time.time() - 48 * 3600,
               "touched": time.time() - 3600,
               "state": "receiving", "ext": ".mp3"}, fh)
main._chunk_sweep()
check("paused session survives sweep",
      os.path.isdir(os.path.join(chunk_root, sid)))

# --- torn /recent line -----------------------------------------------------
with open(os.path.join(DATA, "uploads.jsonl"), "a") as fh:
    fh.write('{"saved_as": "torn.mp3", "si\n')
    fh.write(json.dumps({"saved_as": "good.mp3"}) + "\n")
r = client.get("/recent", headers=H)
check("recent survives torn line",
      r.status_code == 200
      and any(u.get("saved_as") == "good.mp3"
              for u in r.json()["uploads"]), r.text)

# --- auth before body + no public docs ------------------------------------
r = client.post("/upload", files={"file": ("x.mp3", io.BytesIO(SONG))})
check("unauthenticated upload 401", r.status_code == 401, r.text)
r = client.get("/docs", headers=H)
check("docs disabled", r.status_code == 404, str(r.status_code))
r = client.get("/openapi.json", headers=H)
check("openapi disabled", r.status_code == 404, str(r.status_code))

# --- SSRF guard -------------------------------------------------------------
saved_env = os.environ.pop("ALLOW_PRIVATE_URLS", None)
try:
    check("loopback is private", main._host_is_private("127.0.0.1"))
    check("lan is private", main._host_is_private("192.168.1.10"))
    check("tailscale is private", main._host_is_private("100.121.90.87"))
    check("public ip is not private",
          not main._host_is_private("8.8.8.8"))
    r = client.post("/url", headers=H,
                    json={"url": "http://127.0.0.1:8911/reboot?x=song.mp3"})
    check("private url refused", r.status_code == 400, r.text)
finally:
    if saved_env is not None:
        os.environ["ALLOW_PRIVATE_URLS"] = saved_env

# --- m4a track "3/12" -------------------------------------------------------
m4a = os.path.join(TMP, "song.m4a")
subprocess.run(["ffmpeg", "-y", "-f", "lavfi", "-i",
                "sine=frequency=440:duration=1", "-codec:a", "aac",
                m4a], capture_output=True, check=True)
ok = main.write_tags(m4a, {"title": "T", "track": "3/12"}, None, None)
from mutagen.mp4 import MP4  # noqa: E402
check("m4a 3/12 track written",
      ok and MP4(m4a).tags.get("trkn") == [(3, 12)],
      str(MP4(m4a).tags))

# --- async /url job ---------------------------------------------------------
serve_dir = os.path.join(TMP, "serve")
os.makedirs(serve_dir)
with open(os.path.join(serve_dir, "job.mp3"), "wb") as fh:
    fh.write(SONG)
handler = lambda *a, **kw: SimpleHTTPRequestHandler(  # noqa: E731
    *a, directory=serve_dir, **kw)
httpd = HTTPServer(("127.0.0.1", 0), handler)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{httpd.server_port}/job.mp3"
r = client.post("/url", headers=H, json={"url": url, "async": True})
check("async job accepted", r.status_code == 200
      and r.json().get("job_id"), r.text)
job_id = r.json()["job_id"]
state = {}
for _ in range(50):
    r = client.get(f"/url/status?job_id={job_id}", headers=H)
    state = r.json()
    if state.get("state") != "running":
        break
    time.sleep(0.2)
check("async job completes",
      state.get("state") == "done"
      and state["result"]["saved_as"] == "job.mp3", json.dumps(state))
r = client.post("/url", headers=H, json={"url": url})
check("same link again returns stored result",
      r.status_code == 200 and r.json().get("already_saved") is True,
      r.text)
httpd.shutdown()

print()
if failures:
    print(f"{len(failures)} FAILURES: {failures}")
    sys.exit(1)
print("ALL 1.5.0 AUDIT CHECKS PASSED")
