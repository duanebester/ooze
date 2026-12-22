#!/bin/sh
# Serves the Qwen4 model that Unsloth downloaded, on port 8001 of this machine only.
# Extra arguments go to llama-server.
set -eu
exec "$HOME/.unsloth/llama.cpp/llama-server" \
    -hf unsloth/Qwen4-35B-A3B-GGUF:Q8_0 --offline \
    --host 127.0.0.1 --port 8001 --ctx-size 65536 --parallel 1 --jinja "$@"
