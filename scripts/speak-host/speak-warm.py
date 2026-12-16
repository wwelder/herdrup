#!/usr/bin/env python3
"""herdrup text-to-speech, loaded only while it is used.

The model runs in a Docker container (Qwen3-TTS under vLLM, `qwen-tts` on 127.0.0.1:8091)
whose GPU is shared with other work. This small service is what stays up: it starts the
container for the first request, keeps it while it is used, and stops it IDLE seconds after
the last one, which frees the GPU. Listens on 127.0.0.1 only; the app reaches it through
`herdrup-speak` over the SSH connection it already has.

    POST /speak   text (UTF-8) in, WAV out; waits while the model loads (minutes)
    POST /warm    starts loading, answers at once
    GET  /        "ok <state>", state = loaded | loading | stopped
"""
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("HERDRUP_TTS_PORT", "8094"))
CONTAINER = os.environ.get("HERDRUP_TTS_CONTAINER", "qwen-tts")
UPSTREAM = os.environ.get("HERDRUP_TTS_UPSTREAM", "http://127.0.0.1:8091")
MODEL = os.environ.get("HERDRUP_TTS_MODEL", "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice")
VOICE = os.environ.get("HERDRUP_TTS_VOICE", "serena")  # speaks Chinese and English
IDLE = int(os.environ.get("HERDRUP_TTS_IDLE", "1800"))
LOAD_LIMIT = 600  # seconds a load may take (measured: about 215 s on penthouse's 3090)
MAX_CHARS = 2000

used = time.monotonic()
starting = threading.Lock()


def docker(*args):
    return subprocess.run(["docker", *args], capture_output=True, text=True, timeout=120)


def running():
    return docker("inspect", "-f", "{{.State.Running}}", CONTAINER).stdout.strip() == "true"


def healthy():
    try:
        with urllib.request.urlopen(UPSTREAM + "/health", timeout=2) as response:
            return response.status == 200
    except (OSError, urllib.error.URLError):
        return False


def state():
    return "loaded" if healthy() else "loading" if running() else "stopped"


def load():
    """Starts the container if it is stopped and waits until the model answers. False when
    it did not within LOAD_LIMIT."""
    global used
    used = time.monotonic()
    with starting:
        if healthy():
            return True
        if not running():
            started = docker("start", CONTAINER)
            if started.returncode != 0:
                print(f"docker start failed: {started.stderr.strip()}", file=sys.stderr, flush=True)
                return False
        deadline = time.monotonic() + LOAD_LIMIT
        while time.monotonic() < deadline:
            if healthy():
                return True
            time.sleep(1)
        return False


def stop_when_idle():
    while True:
        time.sleep(min(60, IDLE))
        if time.monotonic() - used >= IDLE and not starting.locked() and running():
            docker("stop", "-t", "30", CONTAINER)
            print("stopped after idle", file=sys.stderr, flush=True)


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body, kind="text/plain; charset=utf-8"):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(200, f"ok {state()}\n")

    def do_POST(self):
        global used
        if self.path == "/warm":
            used = time.monotonic()
            threading.Thread(target=load, daemon=True).start()
            self.reply(202, f"ok {state()}\n")
            return
        if self.path != "/speak":
            self.reply(404, "POST /speak or /warm\n")
            return
        length = int(self.headers.get("Content-Length") or 0)
        text = self.rfile.read(length).decode("utf-8", "replace").strip()[:MAX_CHARS]
        if not text:
            self.reply(400, "Nothing to say.\n")
            return
        if not load():
            self.reply(503, "The voice model did not start. Check: docker logs qwen-tts\n")
            return
        request = urllib.request.Request(
            UPSTREAM + "/v1/audio/speech", method="POST",
            data=json.dumps({"model": MODEL, "input": text, "voice": VOICE, "response_format": "wav"}).encode(),
            headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=300) as response:
                audio = response.read()
        except (OSError, urllib.error.URLError) as error:
            self.reply(502, f"Speech failed: {error}\n")
            return
        finally:
            used = time.monotonic()
        try:
            self.reply(200, audio, "audio/wav")
        except OSError:  # the caller went away
            pass

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    threading.Thread(target=stop_when_idle, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
