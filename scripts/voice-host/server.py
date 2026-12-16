#!/usr/bin/env python3
"""herdrup speech-to-text: POST 16 kHz mono s16le PCM, get the text back.

Listens on 127.0.0.1 only. The app reaches it through `herdrup-transcribe` over the SSH
connection it already has, so nothing new is open on the network.
"""
import gc
import http.client
import os
import select
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
from faster_whisper import WhisperModel, download_model

PORT = int(os.environ.get("HERDRUP_STT_PORT", "8178"))
MODEL = os.environ.get("HERDRUP_STT_MODEL", "large-v3-turbo")
# The languages spoken to it. Whisper hears a short clip as some third language now and
# then; with this list it only chooses among these. Empty means any language.
LANGUAGES = [code for code in os.environ.get("HERDRUP_STT_LANGUAGES", "en,zh").split(",") if code]
# Spelling hints: Whisper writes names the way its prompt does. The Chinese one also keeps
# the output in simplified characters.
VOCABULARY = os.environ.get(
    "HERDRUP_STT_VOCABULARY",
    "herdr, herdrup, Gram, Feed, Claude, Codex, TestFlight, GitHub, PR, worktree, r2, mini1, mini2, penthouse")
PROMPTS = {"zh": f"以下是普通话的句子，夹杂英文技术词汇，比如 {VOCABULARY}。"}
DEFAULT_PROMPT = f"Notes for coding agents: {VOCABULARY}."
MAX_BYTES = 32_000 * 600  # ten minutes of audio
# Seconds the model stays in memory after its last job. It is loaded by the first job after
# that (a few seconds), so the GPU is free while nobody dictates.
IDLE = int(os.environ.get("HERDRUP_STT_IDLE", "1800"))

model = None
used = time.monotonic()
# ponytail: one transcription at a time; one owner dictates one clip at a time.
lock = threading.Lock()


def load():
    """The model, loaded if it is not. Called with `lock` held."""
    global model
    if model is None:
        try:
            model = WhisperModel(model_path, device="cuda", compute_type="float16")
        except Exception as error:  # no GPU, or it is full
            print(f"GPU unavailable ({error}); transcribing on the CPU", file=sys.stderr, flush=True)
            model = WhisperModel(model_path, device="cpu", compute_type="int8")
    return model


# The model's files: fetched at start (the service's own HERDRUP_STT_MODEL), and again after a
# failed fetch, by the next clip. A clip waits for a fetch under way, and the service answers
# "ok" only once the files are there, so the first clip after a model change never races it.
fetched = threading.Event()
fetch_error = None
fetching = threading.Lock()
# What the model is loaded from: HERDRUP_STT_MODEL itself when it is a folder of a converted
# model on this machine, else the folder its download went to.
model_path = MODEL


def fetch():
    global fetch_error, model_path
    try:
        model_path = MODEL if os.path.isdir(MODEL) else download_model(MODEL)
        fetch_error = None
    except Exception as error:  # offline, or no such model
        fetch_error = str(error) or type(error).__name__
        print(f"model download failed: {fetch_error}", file=sys.stderr, flush=True)
    finally:
        fetched.set()


def refetch():
    """Starts fetching again after a failed fetch, unless one is under way."""
    with fetching:
        if fetched.is_set() and fetch_error is not None:
            fetched.clear()
            threading.Thread(target=fetch, daemon=True).start()


def unload_when_idle():
    """Drops the model IDLE seconds after the last job, which frees its GPU memory."""
    # ponytail: the process keeps its CUDA context (about 0.4 GB on r2's 4090) after the
    # model goes. Run the model in a child process if that much ever matters.
    global model
    while True:
        time.sleep(min(60, IDLE))
        with lock:
            if model is not None and time.monotonic() - used >= IDLE:
                model = None
                gc.collect()
                print("unloaded after idle", file=sys.stderr, flush=True)


def transcribe(pcm: bytes, gone=lambda: False):
    """What was said, or None once `gone()` says nobody waits for it any more. That is asked
    while the job waits for the model, and after every segment while it has it. Whisper
    decodes 30 s of audio at a go, so a job its caller gave up on holds the next one up for
    one such stretch at most: about a second on an RTX 4090 (measured: a clip sent right
    after giving up on six minutes of speech came back 1 to 2 s late, not 10)."""
    # ponytail: not killed mid-stretch. That takes inference in a process of its own, and on
    # a GPU reloading the model after a kill costs the next job more than the second it
    # saves. On a CPU a stretch takes many seconds: kill and reload there if that bites.
    audio = np.frombuffer(pcm[: len(pcm) & ~1], dtype=np.int16).astype(np.float32) / 32768
    if audio.size < 1600:  # under 0.1 s
        return ""
    while not lock.acquire(timeout=0.2):
        if gone():
            return None
    global used
    try:
        if gone():
            return None
        model = load()
        language = None
        if LANGUAGES:
            _, _, scores = model.detect_language(audio)
            scores = dict(scores)
            language = max(LANGUAGES, key=lambda code: scores.get(code, 0.0))
        # The VAD drops silence, which Whisper would otherwise turn into made-up words.
        segments, _ = model.transcribe(
            audio, language=language, vad_filter=True, condition_on_previous_text=False,
            initial_prompt=PROMPTS.get(language, DEFAULT_PROMPT))
        words = []
        if gone():  # left while the audio was prepared: decode nothing
            return None
        for segment in segments:  # a generator: decoding happens here, stretch by stretch
            words.append(segment.text)
            if gone():
                return None
        return "".join(words).strip()
    finally:
        used = time.monotonic()
        lock.release()


class Handler(BaseHTTPRequestHandler):
    def reply(self, status: int, text: str) -> None:
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if not fetched.is_set():
            self.reply(503, f"downloading {MODEL}\n")
        elif fetch_error is not None:
            self.reply(503, f"download of {MODEL} failed: {fetch_error}\n")
        else:
            self.reply(200, f"ok {MODEL} {'loaded' if model is not None else 'unloaded'}\n")

    def gone(self) -> bool:
        """The client hung up. It sends nothing after its request, so anything to read on
        its socket is the end of it."""
        try:
            readable, _, _ = select.select([self.connection], [], [], 0)
            return bool(readable) and self.connection.recv(1, socket.MSG_PEEK) == b""
        except OSError:
            return True

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        if not 0 < length <= MAX_BYTES:
            self.reply(413, "Send between 0.1 s and ten minutes of audio.\n")
            return
        pcm = self.rfile.read(length)
        if len(pcm) != length:  # the sender went away mid-upload
            return
        while not fetched.wait(0.2):  # the model's files are still downloading
            if self.gone():
                return
        if fetch_error is not None:
            error = fetch_error
            refetch()
            self.reply(503, f"The speech model {MODEL} could not be downloaded: {error}\n")
            return
        try:
            text = transcribe(pcm, self.gone)
        except Exception as error:
            self.reply(500, f"Transcription failed: {error}\n")
            return
        if text is not None:  # None: dropped, there is nobody to tell
            try:
                self.reply(200, text + "\n")
            except OSError:  # gone in this very moment
                pass

    def log_message(self, *_) -> None:  # the journal needs no line per request
        pass


def demo() -> None:
    """`server.py --check`: silence gives no words, and a job its caller gave up on is
    dropped, under way and in the queue, through `herdrup-transcribe` as the app runs it;
    and a clip waits for the model's download, and is told when it failed."""
    assert transcribe(bytes(32_000)) == "", "silence must not transcribe to words"
    noise = os.urandom(32_000 * 30)
    assert transcribe(noise, gone=lambda: True) is None, "a job nobody waits for ran to its end"

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    check_download(server)
    beside = os.path.join(os.path.dirname(os.path.abspath(__file__)), "herdrup-transcribe")
    wrapper = beside if os.path.exists(beside) else os.path.expanduser("~/.local/bin/herdrup-transcribe")

    def call(*count):
        """The wrapper with its input held open, the way the app's SSH channel holds it."""
        return subprocess.Popen(
            [sys.executable, wrapper, *count], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, env={**os.environ, "HERDRUP_STT_PORT": str(server.server_port)})

    silence = bytes(64_000)
    answered = call(str(len(silence)))
    answered.stdin.write(silence)
    answered.stdin.flush()
    assert answered.stdout.read() == b"\n" and answered.wait() == 0, "a counted recording got no answer"

    cut_off = call(str(len(silence)))
    cut_off.stdin.write(silence[:1000])
    cut_off.stdin.close()
    assert cut_off.wait() != 0 and cut_off.stdout.read() == b"", "a recording cut short was passed on"

    with lock:  # the model is busy, so the next job waits its turn
        idle = threading.active_count()
        queued = call(str(len(noise)))
        queued.stdin.write(noise)
        queued.stdin.flush()
        time.sleep(0.5)
        assert threading.active_count() == idle + 1, "the job never reached the service"
        queued.stdin.close()  # the caller gives up
        assert queued.wait(timeout=2) != 0
        time.sleep(0.5)
        assert threading.active_count() == idle, "a job its caller gave up on stayed in the queue"
    server.shutdown()
    print("ok")


def check_download(server) -> None:
    """A clip sent while the model downloads waits for it; a failed download is reported to
    the clip and on GET, and the next clip fetches again."""
    global download_model, MODEL, model_path
    real, outcomes = download_model, ["offline", None]
    # A model to download, whatever this host is configured with (a local folder skips it).
    configured, MODEL = MODEL, "large-v3-turbo"

    def stand_in(name):
        time.sleep(0.5)
        outcome = outcomes.pop(0)
        if outcome:
            raise OSError(outcome)
        return real(name)  # the real model's folder, for the rest of the check

    download_model = stand_in
    try:
        fetched.clear()
        threading.Thread(target=fetch, daemon=True).start()

        def ask(method, body=None):
            connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
            connection.request(method, "/", body=body)
            response = connection.getresponse()
            return response.status, response.read().decode()

        assert ask("GET")[0] == 503, "ok before the model's files were there"
        fetched.wait(5)
        status, note = ask("GET")
        assert status == 503 and "offline" in note, f"a failed download answered GET {status} {note!r}"
        status, note = ask("POST", bytes(3200))
        assert status == 503 and "offline" in note, f"a failed download answered a clip {status} {note!r}"
        # That clip fetched again; the next waits for that download, which works.
        assert ask("POST", bytes(3200)) == (200, "\n"), "a clip did not wait for the download"
        assert ask("GET")[0] == 200
    finally:
        download_model = real
        fetched.wait(5)
        MODEL = configured
        fetch()  # the configured model, as the service would load it


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        demo()
    else:
        # The model is loaded at the first clip; its files are fetched now.
        threading.Thread(target=fetch, daemon=True).start()
        threading.Thread(target=unload_when_idle, daemon=True).start()
        ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
