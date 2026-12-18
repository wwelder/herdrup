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
it through its SSH connection. A clip comes back in about half a second. The model is loaded
by the first clip (about 2.5 s more) and dropped 30 minutes after the last, so the GPU is
free while nobody dictates; the idle process keeps about 0.4 GB of it (its CUDA context).

### Set up a voice host

On a Linux machine with `uv`, `python3` and systemd, as the user herdr runs as:

```sh
git clone https://github.com/wwelder/herdrup && sh herdrup/scripts/voice-host/install.sh
loginctl show-user "$USER" -p Linger   # must say yes, or: sudo loginctl enable-linger "$USER"
```

It installs `~/.local/share/herdrup-stt/` (the server and its venv),
`~/.local/bin/herdrup-transcribe` and `~/.config/systemd/user/herdrup-stt.service`, enabled,
so it starts at boot. At each start it fetches the model it is set to (1.6 GB) into
`~/.cache/huggingface` if it is not there yet. With an NVIDIA GPU it takes about 2.3 GB of it while loaded; without
one, or when the GPU is full, it runs on the CPU.

Check it:

```sh
curl -s http://127.0.0.1:8178/                      # ok large-v3-turbo loaded|unloaded (503 while the model downloads, or with why the download failed)
head -c 64000 /dev/zero | herdrup-transcribe        # silence: an empty line, exit 0
~/.local/share/herdrup-stt/.venv/bin/python ~/.local/share/herdrup-stt/server.py --check   # also: a job given up on is dropped; a clip waits for the download, and is told if it failed
journalctl --user -u herdrup-stt -n 20
```

Tune it with `Environment=` lines in the unit, then
`systemctl --user daemon-reload && systemctl --user restart herdrup-stt`:

| Variable | Default | For |
|---|---|---|
| `HERDRUP_STT_LANGUAGES` | `en,zh` | The languages spoken. A short clip is only ever heard as one of these. Empty: any language. |
| `HERDRUP_STT_VOCABULARY` | herdr, herdrup, Gram, … | Names Whisper should spell this way. |
| `HERDRUP_STT_MODEL` | `large-v3-turbo` | Any faster-whisper model. |
| `HERDRUP_STT_IDLE` | `1800` | Seconds the model stays loaded after the last clip. |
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

## Live calls in Gram

On iPhone, iPad and Mac Catalyst, the green phone beside the speaker starts a two-way
call with an agy orchestrator when its herdr server supports live calls. Allow microphone
access when prompted. Tap the call pill or banner to reopen the controls, even if the
original tab is gone. **Type** needs the original conversation. **End** stops your mic
immediately. If the app can't confirm hang-up, the call may still be active on the host.

The device uses voice processing for echo cancellation. It sends 16 kHz mono PCM over
SSH through `herdr voice-attach` to the call host on the orchestrator's machine. That
host bridges the audio to agy's live mic and speaker. Replies stream back over the same
link at agy's speaker rate (usually 24 kHz). This path bypasses the dictation and
read-aloud services. The mic starts muted at the source and opens on attachment.
Mute, an interruption or loss of the link silences the input. The host supplies silence
while the app tries to reconnect for up to 30 seconds.

## Replies read aloud

The speaker over Gram's conversation reads each reply the orchestrator on screen finishes,
from the moment it is switched on: the prose of the final answer, without code, tables or
links, up to about two minutes. While it is on, a dictation is sent as soon as the mic stops,
so a conversation needs no tap but the mic. (Not with Claude's own voice, above: its words
go into Claude's prompt, where Return sends them. A stop that is not a tap on the mic, such as
leaving the page or the time limit, leaves the words in the field.) Replies play through the device's speaker or
headphones. Switching it off stops the one playing.

Starting a [live call](#live-calls-in-gram) drops queued and playing speech, suspends
the read-aloud listener and disables dictation. The speaker setting stays unchanged. When
the call ends, Gram starts a new listener if enabled. It skips replies completed during
the call.

The speech is made on a **speaking host**, found the way the voice host is: the app asks
every saved machine for `herdrup-speak` and remembers the one that answers
(`speech.machine`). Contract: text on stdin, WAV on stdout (the app keeps at most 32 MB);
`herdrup-speak --warm` only starts loading the voice and returns, and must print a line
starting with `ok`: a machine is taken as the speaker only on that answer. Switching the
speaker on sends `--warm`.

What is a new reply is the machine's to say: while the page is shown, the app fetches every
3 s what herdr appended to the agent's transcript after its cursor, and reads each turn that
ended `done` after listening began, once, however many ended meanwhile. herdr numbers each
conversation's turn ends (`turn_end.seq`) and reports its clock on every page (`now_unix_ms`):
listening begins at herdr's clock at the first page read minus the time the phone has listened.
So a restart after a lost cursor or a failed fetch reads what it missed, a new conversation in
the same pane is followed from its start, an old one resumed there is not read again, and an
agent without a transcript yet is asked again until it has one.

With an older herdr (no `seq`), only what its `after` pages bring is read: a restart, a
conversation switch or a fresh agent's first answers are not.
Leaving the page, or switching the speaker off, drops what is queued and playing at once.

Ours is **penthouse** (RTX 3090): Qwen3-TTS (`Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice`, voice
`serena`, Chinese and English) served by vLLM in the Docker container `qwen-tts` on
`127.0.0.1:8091`. The 3090 is shared, so the model is not kept loaded. A small always-on
service, `herdrup-speak.service` on `127.0.0.1:8094`, starts the container for the first
request and stops it 30 minutes after the last, which frees all 9 GB it takes. A reply comes
in about a second while it is loaded; **the first after a quiet half hour waits about 3.5
minutes** (measured 215 s: vLLM compiles and captures the model's graphs at every start).
Switching the speaker on starts that load, so it is usually done before a reply comes.
A timer checks the service every 5 minutes and restarts it if it does not answer.

### Set up a speaking host

On a Linux machine with Docker, an NVIDIA GPU and the `qwen-tts` container (see the comment
in `scripts/speak-host/install.sh`), as a user in the `docker` group:

```sh
sh herdrup/scripts/speak-host/install.sh   # also sets the container to not start at boot
echo "Hello" | herdrup-speak > /tmp/hello.wav
python3 ~/.local/share/herdrup-speak/speak-warm.py --check   # the load/stop rules, without Docker
curl -s http://127.0.0.1:8094/             # ok loaded|loading|stopped
journalctl --user -u herdrup-speak -n 20
```

Tune it with `Environment=` lines in `herdrup-speak.service`: `HERDRUP_TTS_IDLE` (seconds,
default 1800), `HERDRUP_TTS_VOICE` (default `serena`; also vivian, ryan, aiden, …),
`HERDRUP_TTS_CONTAINER`, `HERDRUP_TTS_UPSTREAM`. To keep the model loaded instead, set
`HERDRUP_TTS_IDLE=31536000` (a year); the first request after a reboot still loads it.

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
