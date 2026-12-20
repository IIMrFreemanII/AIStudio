#!/bin/zsh
# The GPU server with fake models and a scripted LLM, for the smoke checks that need one (--smoke-welcome,
# --smoke-studio-agent, --smoke-movie, --smoke-characters, --smoke-object3d*, --smoke-prompt-engine-fake, …):
#   scripts/fake-gpu-server.sh [port]        then   AIStudio --smoke-studio-agent http://127.0.0.1:<port>
# No GPU and no torch: the base dependencies and the CPU mesh tools, in a throwaway uv environment (no lock file),
# with its data and models in a temporary folder. --smoke-studio-agent needs the cloud's GPU sizes:
#   AISTUDIO_LLM_SIZING=cloud scripts/fake-gpu-server.sh
set -euo pipefail
port=${1:-8199}
dir=$(mktemp -d "${TMPDIR:-/tmp}/aistudio-fake-gpu.XXXXXX")
cd "${0:A:h}/../server/gpu"
export AISTUDIO_FAKE_MODELS=1 AISTUDIO_FAKE_LLM=1
exec uv run --no-project --with-editable '.[mesh]' python -m aistudio_gpu serve --no-auth --port "$port" \
    --data "$dir/data" --models "$dir/models"
