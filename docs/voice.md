# Voice

The mic on an agent's page (Agents, Chat, Gram) turns speech into text for that agent. Where
the words are recognized depends on the machine, and only one machine needs any setup.

| The page's machine and agent | What the mic does |
|---|---|
| A Claude agent on a machine with PulseAudio or PipeWire (`pactl`, `pacat`) and Claude Code's `/voice` on | Claude's own voice: the audio plays into a virtual mic on that machine and Claude Code writes the words into its prompt. Return sends them. |
| Anything else: a Mac, a machine with no audio server, a federated pane, Codex, omp, a page opened with a draft | The recording goes over SSH to the **voice host**, which transcribes it. The words land in the reply field; Send sends them. |
| No saved machine reachable over SSH (a guest pane, a local socket) | On-device dictation. |

So a new machine needs nothing for voice. It works as soon as the phone has the machine and
the voice host saved.

## The voice host

One saved machine runs speech to text for all of them. The app finds it by itself: at the
first dictation it asks the page's machine, then every saved machine, for the command
`herdrup-transcribe`, and remembers the machine that answers (`voice.machine` in the app's
defaults).

Contract: `herdrup-transcribe <bytes>` reads that many bytes of 16 kHz mono s16le PCM on
stdin and prints the words. The app keeps stdin open until the answer, so the end of input
means the phone gave up or lost its connection: before the last byte the recording is cut
off and must not be transcribed, and after it the work under way should be dropped. (Without
the argument, ours takes all of stdin as the audio, for checks by hand.)
It must be on the SSH account's `PATH` or in `~/.local/bin`. Any machine that provides the
command is a voice host, whatever is behind it.

Ours is **r2** (Linux, RTX 4090): Whisper `large-v3-turbo` through faster-whisper, as a
systemd user service on `127.0.0.1:8178`. Nothing listens on the network; the phone reaches
it through its SSH connection. A clip comes back in about half a second.

### Set up a voice host

On a Linux machine with `uv`, `python3` and systemd, as the user herdr runs as:

```sh
git clone https://github.com/wwelder/herdrup && sh herdrup/scripts/voice-host/install.sh
loginctl show-user "$USER" -p Linger   # must say yes, or: sudo loginctl enable-linger "$USER"
```

It installs `~/.local/share/herdrup-stt/` (the server and its venv),
`~/.local/bin/herdrup-transcribe` and `~/.config/systemd/user/herdrup-stt.service`, enabled,
so it starts at boot. The first start downloads the model (1.6 GB) into
`~/.cache/huggingface`. With an NVIDIA GPU it takes about 2.3 GB of it; without one, or
when the GPU is full at start, it runs on the CPU.

Check it:

```sh
curl -s http://127.0.0.1:8178/                      # ok large-v3-turbo
head -c 64000 /dev/zero | herdrup-transcribe        # silence: an empty line, exit 0
~/.local/share/herdrup-stt/.venv/bin/python ~/.local/share/herdrup-stt/server.py --check   # also: a job given up on is dropped
journalctl --user -u herdrup-stt -n 20
```

Tune it with `Environment=` lines in the unit, then
`systemctl --user daemon-reload && systemctl --user restart herdrup-stt`:

| Variable | Default | For |
|---|---|---|
| `HERDRUP_STT_LANGUAGES` | `en,zh` | The languages spoken. A short clip is only ever heard as one of these. Empty: any language. |
| `HERDRUP_STT_VOCABULARY` | herdr, herdrup, Gram, … | Names Whisper should spell this way. |
| `HERDRUP_STT_MODEL` | `large-v3-turbo` | Any faster-whisper model. |
| `HERDRUP_STT_PORT` | `8178` | The loopback port. Change the default in `~/.local/bin/herdrup-transcribe` to match: a command run over SSH does not see the unit's environment. |

Remove it:

```sh
systemctl --user disable --now herdrup-stt
rm -rf ~/.local/share/herdrup-stt ~/.local/bin/herdrup-transcribe ~/.config/systemd/user/herdrup-stt.service
systemctl --user daemon-reload
```

### Move it to another machine

Install it there and remove it from the old one. The app notices on the next dictation: the
old machine answers "not here" and the search runs again.

## When the mic says something

| Note | Cause |
|---|---|
| "None of your machines transcribes voice yet." | No saved machine has `herdrup-transcribe`, or the voice host is not saved on this device. |
| "The speech-to-text service is not running on …" | `systemctl --user start herdrup-stt` on that machine. |
| "Claude Code is not listening. Turn its voice on with /voice, in insert mode." | Claude's own voice (first row above) is off in that session. |
| "Couldn't reach the machine that transcribes voice." | The voice host did not answer within half a minute plus the clip's length, or the connection dropped. |

While a machine transcribes, the mic is a spinner. Tap it to give up on that recording: the
attempt's SSH connection is closed, `herdrup-transcribe` sees its input end and hangs up on
the service, and the service drops the job: at once while it waits for the model, and at the
end of the 30 seconds of audio it is decoding otherwise (about a second on r2).

## Checking the path without a microphone

A Debug build takes its recording from a file: launch with the environment variable
`HERDR_DEBUG_VOICE_PCM=<path to 16 kHz mono s16le PCM>`, tap the mic twice (start, stop),
and the file's words arrive in the reply field through the same path. Make a clip with:

```sh
say -o clip.wav --data-format=LEI16@16000 "voice test" && ffmpeg -i clip.wav -f s16le -ac 1 -ar 16000 clip.pcm
```
