#!/usr/bin/env python3
"""VeloDive's voice: keeps Caramel-2 (naklecha/caramel-2) loaded and streams speech on 127.0.0.1.

Run with Caramel-2's own Python:  ~/models/caramel-2/.venv/bin/python velodive_voice_server.py
VeloDive starts it itself when "Speak replies" is on (CaramelSpeaker.swift); the log goes to
~/Library/Logs/VeloDive/caramel-server.log.

GET  /health   {"status": "ok" | "loading", "voices": [...], "rate": 48000}
POST /speak    {"text": "...", "voice": "caramel-2-female"}
               -> raw little-endian 32-bit float, 48 kHz mono samples, one sentence at a time
                  (each made with Caramel-2's recommended settings: the first after about 1-3 s,
                  the next made while one plays). A newer /speak, or closing the connection, stops it.
"""
import json
import os
import queue
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(os.environ.get("CARAMEL_DIR", Path.home() / "models" / "caramel-2"))
sys.path.insert(0, str(ROOT))
os.chdir(ROOT)

import mlx.core as mx  # noqa: E402
import numpy as np  # noqa: E402
import caramel  # noqa: E402

PORT = int(os.environ.get("VELODIVE_VOICE_PORT", "9932"))
RATE = caramel.SAMPLE_RATE
# Caramel-2's recommended settings, as its own `generate` (and caramel.py's command line) uses
# them: 16 flow steps, four takes of every sentence keeping the cleanest, and its loudness step
# (-16 LUFS with a peak limiter). Its quick streaming mode (7 steps, one take, no loudness step)
# made the male voice sound broken (21 Dec 2026). A sentence starts playing once it is made; the
# next one is made while it plays. VELODIVE_VOICE_TAKES=1 is about twice as fast.
STEPS = int(os.environ.get("VELODIVE_VOICE_STEPS", "16"))
TAKES = max(1, min(4, int(os.environ.get("VELODIVE_VOICE_TAKES", "4"))))
SEED = 697
GAP = np.zeros(int(RATE * 0.12), dtype="<f4")      # between sentences

engine = None
ready = threading.Event()
latest = 0           # bumped by every /speak: an older one stops at its next chunk
latest_lock = threading.Lock()
# MLX works only on the thread that loaded the model ("There is no Stream(cpu, 0) in current
# thread" on any other): one worker thread loads it and makes every line; requests hand it jobs
# and stream what it puts in their own queue.
jobs = queue.Queue()


def log(msg):
    print(time.strftime("%H:%M:%S ") + msg, flush=True)


def render(text, voice):
    """One sentence the way caramel.py makes it: TAKES takes, the cleanest kept, mastered."""
    cands = engine._patches_batch(text, voice, SEED, STEPS, "normal", "cosine125_180", TAKES)
    decoded = []
    for patches, stopped in cands:
        wav = engine.vocoder.decode(patches)
        decoded.append((np.array(patches.astype(mx.float32), dtype=np.float32), wav, stopped))
    best = caramel._score_candidates(decoded, engine.voices[voice]["vec"], RATE) if len(decoded) > 1 else 0
    out = caramel._master_audio(decoded[best][1], RATE)
    mx.clear_cache()
    return np.asarray(out, dtype=np.float32).reshape(-1)


def worker():
    global engine
    t = time.time()
    engine = caramel.CaramelEngine()
    for v in caramel.VOICES:                    # compiles the steps once, for every voice
        render("Hi.", v)
    ready.set()
    log(f"Caramel-2 ready in {time.time() - t:.1f} s")
    while True:
        job = jobs.get()
        try:
            job()
        except Exception as e:                  # the job reports its own errors; never stop the worker
            log(f"job failed: {e!r}")


def pieces(text):
    """Short pieces, one sentence each (Caramel-2 makes most mistakes on long text)."""
    out = []
    for s in re.split(r"(?<=[.!?])\s+", text.strip()):
        words = s.split()
        while len(words) > 30:
            cut = next((i + 1 for i in range(12, 30) if words[i].endswith((",", ";", ":"))), 24)
            out.append(" ".join(words[:cut]))
            words = words[cut:]
        if words:
            out.append(" ".join(words))
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._json(200, {"status": "ok" if ready.is_set() else "loading",
                             "voices": list(caramel.VOICES), "rate": RATE})
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self):
        global latest
        # Read the body first, whatever the answer: a keep-alive connection must not keep it.
        try:
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n) if n > 0 else b""
        except Exception:
            raw = b""
        if self.path != "/speak":
            self._json(404, {"error": "not found"})
            return
        if not ready.is_set():
            self._json(503, {"error": "loading"})
            return
        try:
            body = json.loads(raw or b"{}")
        except Exception:
            self._json(400, {"error": "bad json"})
            return
        text = str(body.get("text", "")).strip()[:3000]
        voice = body.get("voice") if body.get("voice") in caramel.VOICES else caramel.VOICES[0]
        if not text:
            self._json(400, {"error": "no text"})
            return
        with latest_lock:
            latest += 1
            mine = latest
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("X-Sample-Rate", str(RATE))
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def send(samples):
            data = np.clip(np.asarray(samples, dtype=np.float32).reshape(-1), -1, 1).astype("<f4").tobytes()
            self.wfile.write(f"{len(data):X}\r\n".encode() + data + b"\r\n")
            self.wfile.flush()

        out = queue.Queue()
        gone = threading.Event()                # VeloDive closed the connection

        def make():
            try:
                for i, piece in enumerate(pieces(text)):
                    if mine != latest or gone.is_set():
                        break
                    if i:
                        out.put(GAP)
                    out.put(render(piece, voice))
            except Exception as e:
                out.put(e)
            out.put(None)

        t0 = time.time()
        first = None
        jobs.put(make)
        try:
            while True:
                item = out.get()
                if item is None:
                    break
                if isinstance(item, Exception):
                    log(f"couldn't say it ({voice}): {item!r}")
                    break
                if first is None:
                    first = time.time() - t0
                send(item)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            log(f"spoke {len(text.split())} words ({voice}); first sound after {first or 0:.2f} s, done in {time.time() - t0:.1f} s"
                + ("" if mine == latest else "; replaced by a newer line"))
        except (BrokenPipeError, ConnectionResetError):
            gone.set()
            log("stopped: VeloDive closed the connection")


def main():
    threading.Thread(target=worker, daemon=True).start()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    log(f"listening on 127.0.0.1:{PORT}, loading Caramel-2 from {ROOT}")
    server.serve_forever()


if __name__ == "__main__":
    main()
