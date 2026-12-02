#!/usr/bin/env python3
"""herdrup speech-to-text: POST 16 kHz mono s16le PCM, get the text back.

Listens on 127.0.0.1 only. The app reaches it through `herdrup-transcribe` over the SSH
connection it already has, so nothing new is open on the network.
"""
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
from faster_whisper import WhisperModel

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

try:
    model = WhisperModel(MODEL, device="cuda", compute_type="float16")
except Exception as error:  # no GPU, or it is full
    print(f"GPU unavailable ({error}); transcribing on the CPU", file=sys.stderr, flush=True)
    model = WhisperModel(MODEL, device="cpu", compute_type="int8")
# ponytail: one transcription at a time; one owner dictates one clip at a time.
lock = threading.Lock()


def transcribe(pcm: bytes) -> str:
    audio = np.frombuffer(pcm[: len(pcm) & ~1], dtype=np.int16).astype(np.float32) / 32768
    if audio.size < 1600:  # under 0.1 s
        return ""
    with lock:
        language = None
        if LANGUAGES:
            _, _, scores = model.detect_language(audio)
            scores = dict(scores)
            language = max(LANGUAGES, key=lambda code: scores.get(code, 0.0))
        # The VAD drops silence, which Whisper would otherwise turn into made-up words.
        segments, _ = model.transcribe(
            audio, language=language, vad_filter=True, condition_on_previous_text=False,
            initial_prompt=PROMPTS.get(language, DEFAULT_PROMPT))
        return "".join(segment.text for segment in segments).strip()


class Handler(BaseHTTPRequestHandler):
    def reply(self, status: int, text: str) -> None:
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        self.reply(200, f"ok {MODEL}\n")

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        if self.headers.get("X-Audio-Bytes") not in (None, str(length)):
            self.reply(400, "The recording arrived incomplete.\n")  # its sender has hung up
            return
        if not 0 < length <= MAX_BYTES:
            self.reply(413, "Send between 0.1 s and ten minutes of audio.\n")
            return
        try:
            self.reply(200, transcribe(self.rfile.read(length)) + "\n")
        except Exception as error:
            self.reply(500, f"Transcription failed: {error}\n")

    def log_message(self, *_) -> None:  # the journal needs no line per request
        pass


def demo() -> None:
    """`server.py --check`: silence gives no words, and the model answers."""
    assert transcribe(bytes(32_000)) == "", "silence must not transcribe to words"
    print("ok")


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        demo()
    else:
        ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
