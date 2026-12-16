#!/bin/sh
# Makes this Linux machine herdrup's voice host: a Whisper service on 127.0.0.1:8178 and
# the `herdrup-transcribe` command the app runs over SSH. Run as the user herdr runs as.
# Needs uv, python3 and systemd; an NVIDIA GPU is used when there is one. See docs/voice.md.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dir="$HOME/.local/share/herdrup-stt"
mkdir -p "$dir" "$HOME/.local/bin" "$HOME/.config/systemd/user"
cp "$here/server.py" "$dir/server.py"
[ -x "$dir/.venv/bin/python" ] || uv venv --python 3.12 "$dir/.venv"
uv pip install --python "$dir/.venv/bin/python" faster-whisper nvidia-cublas-cu12 'nvidia-cudnn-cu12>=9,<10'
# The model is loaded at the first clip; download it now so that clip does not wait for it.
"$dir/.venv/bin/python" -c "import sys; from faster_whisper import download_model; download_model(sys.argv[1])" "${HERDRUP_STT_MODEL:-large-v3-turbo}"
install -m 755 "$here/herdrup-transcribe" "$HOME/.local/bin/herdrup-transcribe"
cp "$here/herdrup-stt.service" "$HOME/.config/systemd/user/herdrup-stt.service"
systemctl --user daemon-reload
systemctl --user enable herdrup-stt.service
systemctl --user restart herdrup-stt.service
# Without lingering, the user's services stop at logout and do not start at boot.
loginctl show-user "$(id -un)" -p Linger | grep -q yes || echo "Run: sudo loginctl enable-linger $(id -un)"
echo "Installed. Check with: curl -s http://127.0.0.1:8178/"
