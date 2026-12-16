#!/bin/sh
# Makes this machine herdrup's speaking host: the `herdrup-speak` command the app runs over
# SSH, and a small service that starts the Qwen3-TTS container for a request and stops it
# after 30 idle minutes. Run as a user in the docker group. See docs/voice.md.
# The container must exist; penthouse's was made with (pick the GPU by its UUID):
#   docker create --name qwen-tts --gpus device=GPU-<uuid> --ipc host -p 127.0.0.1:8091:8091 \
#     -v "$HOME/qwen-tts/hf:/root/.cache/huggingface" --entrypoint vllm vllm/vllm-omni:v0.32.0 \
#     serve Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice --omni --host 0.0.0.0 --port 8091
# This sets it to not start at boot: the service starts it when it is needed.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dir="$HOME/.local/share/herdrup-speak"
mkdir -p "$dir" "$HOME/.local/bin" "$HOME/.config/systemd/user"
cp "$here/speak-warm.py" "$dir/speak-warm.py"
install -m 755 "$here/herdrup-speak" "$HOME/.local/bin/herdrup-speak"
for unit in herdrup-speak.service herdrup-speak-health.service herdrup-speak-health.timer; do
  cp "$here/$unit" "$HOME/.config/systemd/user/$unit"
done
docker update --restart=no "${HERDRUP_TTS_CONTAINER:-qwen-tts}" >/dev/null
systemctl --user daemon-reload
systemctl --user enable herdrup-speak.service herdrup-speak-health.timer
systemctl --user restart herdrup-speak.service herdrup-speak-health.timer
loginctl show-user "$(id -un)" -p Linger | grep -q yes || echo "Run: sudo loginctl enable-linger $(id -un)"
echo "Installed. Check: echo hello | herdrup-speak > /tmp/hello.wav"
