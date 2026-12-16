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
import http.client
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
# Held while the container starts or stops, so a stop never cuts into a start or a request.
starting = threading.Lock()
active = 0  # requests being answered; changed under `starting`
attempts = 0  # loads finished so far, and whether the last one worked: a caller that waited
last_ok = True  # on someone else's attempt takes its outcome instead of trying again
stale = False  # a failed load left the container running under another request: stopped when that ends


def docker(*args):
    try:
        return subprocess.run(["docker", *args], capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as error:
        return subprocess.CompletedProcess(args, 1, "", str(error))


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


def load(before=None, own=0):
    """Starts the container if it is stopped and waits until the model answers. One attempt
    at a time: who waited on another's attempt takes its outcome, so no caller waits longer
    than LOAD_LIMIT. `before` is the count of attempts when the caller arrived: a request
    reads it before it waits to be admitted, so an attempt under way then (a warm-up) is
    joined, not followed by a second. A failed attempt stops the container, so the next
    caller starts afresh, but never under another request: `own` is the caller's own count
    in `active`."""
    global used, attempts, last_ok, stale
    used = time.monotonic()
    if before is None:
        before = attempts
    with starting:
        if healthy():
            return True
        if attempts != before:
            return last_ok and healthy()
        last_ok = attempt()
        stale = False
        if not last_ok and running():
            if active <= own:
                docker("stop", "-t", "30", CONTAINER)
            else:
                stale = True
        attempts += 1  # counted once it is over, so who waited on it sees it changed
        return last_ok


def attempt():
    """One load, under `starting`."""
    if not running():
        started = docker("start", CONTAINER)
        if started.returncode != 0:
            print(f"docker start failed: {started.stderr.strip()}", file=sys.stderr, flush=True)
            return False
    deadline = time.monotonic() + LOAD_LIMIT
    while time.monotonic() < deadline:
        if healthy():
            return True
        if not running():
            print("the container stopped while loading", file=sys.stderr, flush=True)
            return False
        time.sleep(1)
    print(f"the model did not answer within {LOAD_LIMIT} s", file=sys.stderr, flush=True)
    return False


def admit():
    """Counts a request in; with the model loaded, it is not stopped until `leave`."""
    global active
    with starting:
        active += 1


def leave():
    """Counts a request out. The last one out stops a container a failed load left running under
    it, unless the model answers by now."""
    global active, used, stale
    with starting:
        active -= 1
        used = time.monotonic()
        if stale and active == 0:
            stale = False
            if not healthy() and running():
                docker("stop", "-t", "30", CONTAINER)


def stop_when_idle():
    while True:
        time.sleep(min(60, IDLE))
        with starting:
            if active or time.monotonic() - used < IDLE or not running():
                continue
            stopped = docker("stop", "-t", "30", CONTAINER)
        if stopped.returncode == 0:
            print("stopped after idle", file=sys.stderr, flush=True)
        else:
            print(f"docker stop failed, trying again: {stopped.stderr.strip()}", file=sys.stderr, flush=True)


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
        if self.path == "/warm":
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
        before = attempts  # before admission, which waits for an attempt under way
        admit()
        try:
            self.speak(text, before)
        finally:
            leave()

    def speak(self, text, before):
        if not load(before, own=1):
            self.reply(503, f"The voice model did not start. Check: docker logs {CONTAINER}\n")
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
        try:
            self.reply(200, audio, "audio/wav")
        except OSError:  # the caller went away
            pass

    def log_message(self, *_):
        pass


def demo():
    """`speak-warm.py --check`, with a stand-in for Docker: a request in flight is never
    stopped under it, an idle model is, a container that dies while loading fails at once,
    and one that never answers is stopped at LOAD_LIMIT, with whoever waited on that attempt
    told at the same time instead of trying again."""
    global IDLE, LOAD_LIMIT, docker, healthy
    box = {"running": False, "stops": 0, "start": "works"}

    def fake(*args):
        if args[0] == "start":
            box["running"] = box["start"] != "dies"
        elif args[0] == "stop":
            box["running"] = False
            box["stops"] += 1
        return subprocess.CompletedProcess(args, 0, "true" if box["running"] else "false", "")

    docker, IDLE, LOAD_LIMIT = fake, 1, 2
    healthy = lambda: box["running"] and box["start"] == "works"
    threading.Thread(target=stop_when_idle, daemon=True).start()
    admit()
    assert load(), "the model did not load"
    time.sleep(2.5)
    assert box["running"], "stopped under a request"
    leave()
    time.sleep(2.5)
    assert not box["running"] and box["stops"] == 1, "not stopped when idle"

    box["start"] = "dies"
    began = time.monotonic()
    assert not load() and time.monotonic() - began < 1, "waited on a container that died"

    box["start"] = "hangs"
    first = threading.Thread(target=load)
    first.start()
    time.sleep(0.2)
    began = time.monotonic()
    assert not load(), "a load that never answered worked"
    waited = time.monotonic() - began
    first.join()
    assert waited < LOAD_LIMIT + 0.5, f"waited {waited:.1f} s: tried again after the first attempt"
    assert not box["running"], "a container that never answered was left running"

    # Through the handler, as herdrup-speak calls it: a /speak sent while a warm-up's attempt
    # is under way joins it, and fails with it, instead of starting a second.
    upstream = ThreadingHTTPServer(("127.0.0.1", 0), Voice)
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    for each in (upstream, server):
        threading.Thread(target=each.serve_forever, daemon=True).start()
    global UPSTREAM
    UPSTREAM = f"http://127.0.0.1:{upstream.server_port}"

    def post(path, body=b""):
        connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
        connection.request("POST", path, body=body)
        response = connection.getresponse()
        return response.status, response.read()

    box["starts"] = 0
    original = fake

    def counting(*args):
        if args[0] == "start":
            box["starts"] += 1
        return original(*args)

    docker = counting
    assert post("/warm")[0] == 202
    time.sleep(0.2)
    began = time.monotonic()
    status, _ = post("/speak", "hello".encode())
    waited = time.monotonic() - began
    assert status == 503, f"a /speak behind a failed warm-up answered {status}"
    assert box["starts"] == 1 and waited < LOAD_LIMIT + 0.5, f"{box['starts']} attempts, {waited:.1f} s"

    box["start"] = "works"
    status, audio = post("/speak", "hello".encode())
    assert status == 200 and audio == Voice.audio, f"speech answered {status}"
    assert box["starts"] == 2

    # A failed attempt never stops the container under another request.
    box["running"] = True
    stops = box["stops"]
    admit()
    box["start"] = "hangs"
    healthy = lambda: False
    assert not load(own=0)
    assert box["stops"] == stops, "stopped under a request"
    leave()
    assert box["stops"] == stops + 1 and not box["running"], "a hung container outlived the request"
    server.shutdown()
    upstream.shutdown()
    print("ok")


class Voice(BaseHTTPRequestHandler):
    """A stand-in for the model's speech endpoint in `--check`."""
    audio = b"RIFF-stand-in"

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        self.send_response(200)
        self.send_header("Content-Length", str(len(self.audio)))
        self.end_headers()
        self.wfile.write(self.audio)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        demo()
        sys.exit()
    threading.Thread(target=stop_when_idle, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
