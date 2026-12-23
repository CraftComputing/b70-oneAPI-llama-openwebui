#!/usr/bin/env bash
#
# b70-install.sh — auto-install for the B70 local AI stack
#
# What it installs (no Docker, all repo/source):
#   1. Build toolchain + Vulkan libraries (Ubuntu 26.04)
#   2. GPU access (render/video groups) + Vulkan verification
#   3. llama.cpp built from source (Vulkan backend)
#   4. Qwen4-35B-A3B Q8_0 + MTP draft + mmproj (~48 GB, resumable)
#   5. llama-server as a systemd service (:8080, 64K ctx, 1 slot)
#   6. Open WebUI (uv + CPython 3.12 venv) as a systemd service (:3000)
#   7. oneAPI 2026.x + coherent Battlemage Level-Zero runtime (opt-in: --with-oneapi)
#
# Properties:
#   - Idempotent: safe to re-run; already-completed steps are skipped.
#   - Resumable: model downloads continue where they left off (curl -C -).
#   - Fail-fast: set -euo pipefail + ERR trap reports the failing step.
#
# Usage:
#   ./b70-install.sh [--skip-model] [--with-oneapi] [--rebuild]
#
# Exit codes:
#   0 success · 1 failure · 2 bad usage · 3 re-login required (re-run after)
#
# Notes:
#   - Run as a regular user with sudo (NOT as root).
#   - Tuned for the reference box: 2× Intel Arc Pro B70 (64 GiB VRAM),
#     Xeon 128-core. On different hardware, review the llama-server
#     flags in step 6 (context/slots) before running.

set -euo pipefail

# ── flags ─────────────────────────────────────────────────────────────
SKIP_MODEL=0
WITH_ONEAPI=0
REBUILD=0

for arg in "$@"; do
  case "$arg" in
    --skip-model)  SKIP_MODEL=1 ;;
    --with-oneapi) WITH_ONEAPI=1 ;;
    --rebuild)     REBUILD=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: b70-install.sh [options]
  --skip-model    skip the ~48 GB model download
  --with-oneapi   also install oneAPI + Intel GPU runtime (off by default)
  --rebuild       force rebuild of llama.cpp even if it already exists
  -h, --help      this help
EOF
      exit 0 ;;
    *) echo "Unknown option: $arg (try --help)" >&2; exit 2 ;;
  esac
done

if [ "$(id -u)" -eq 0 ]; then
  echo "Run as a regular user with sudo — not as root." >&2
  exit 2
fi

# ── error trap + logging ──────────────────────────────────────────────
STEP="startup"
trap 'echo; echo "✗ FAILED at line ${LINENO} (step: ${STEP})" >&2' ERR
LOG_FILE="$HOME/b70-install.log"
exec > >(tee -a "$LOG_FILE") 2>&1

banner() { printf '\n================ %s ================\n' "$*"; }

# ── fixed locations & paths ───────────────────────────────────────────
OPT_DIR="$HOME/opt"
LLAMA_DIR="$OPT_DIR/llama.cpp"
MODEL_DIR="$HOME/models/qwen4-35b-a3b"
OWUI_DIR="$OPT_DIR/open-webui"
OWUI_VENV="$OWUI_DIR/venv"
HF_BASE="https://huggingface.co/ggml-org/Qwen4-35B-A3B-GGUF/resolve/main"

export PATH="$HOME/.local/bin:$PATH"
export DEBIAN_FRONTEND=noninteractive

# ── 0. preflight ──────────────────────────────────────────────────────
banner "0. Preflight"
. /etc/os-release
echo "OS:       $PRETTY_NAME"
echo "User:     $USER"
echo "RAM:      $(awk '/MemTotal/{printf "%.0f GiB", $2/1048576}' /proc/meminfo)"
echo "Disk free:$(df -h "$HOME" | awk 'NR==2{print $4" on "$6}')"
echo "PCIe GPUs:"
lspci | grep -iE 'vga|3d|display' | sed 's/^/    /' || echo "    (none found — expecting Intel Arc GPUs!)"
[ -n "$(command -v sudo)" ] || { echo "sudo not available"; exit 1; }
MEM_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
[ "$MEM_KB" -ge 32768000 ] || echo "⚠ Warning: less than 32 GiB RAM"
DISK_KB=$(df -Pk "$HOME" | awk 'NR==2{print $4}')
[ "$DISK_KB" -ge 102400000 ] || echo "⚠ Warning: less than ~100 GB free disk"
echo "Prompting for sudo password now (once)..."
sudo -v

# ── 1. toolchain + vulkan ─────────────────────────────────────────────
banner "1. Build toolchain + Vulkan libraries"
# Note: on Ubuntu 26.04 there is no 'vulkan-headers' package (merged into
# libvulkan-dev) — do not add it (gotcha G1).
sudo apt-get update
sudo apt-get install -y \
  git build-essential cmake ninja-build pkg-config curl \
  mesa-utils vulkan-tools libvulkan-dev

# ── 2. GPU access ─────────────────────────────────────────────────────
banner "2. GPU access (render/video groups)"
# Gotcha G2: without render+video, Vulkan sees only llvmpipe.
if id -nG | grep -qw render && id -nG | grep -qw video; then
  echo "OK: $USER is in render + video"
else
  echo "Adding $USER to render + video groups..."
  sudo usermod -aG render,video "$USER"
  cat <<'EOF'
✗ The render/video groups were just added, but group membership only
  takes effect in a NEW login session.

  Log out and back in (or open a fresh SSH session), then RE-RUN this
  script. It is idempotent — completed work will be skipped.
EOF
  exit 3
fi

# ── 3. verify vulkan ──────────────────────────────────────────────────
banner "3. Verify Vulkan sees the GPU(s)"
NONCPU_GPUS=$(vulkaninfo --summary 2>/dev/null | grep -E "GPU[0-9]:" | grep -vc llvmpipe || true)
echo "Non-CPU Vulkan devices: $NONCPU_GPUS"
if [ "${NONCPU_GPUS:-0}" -lt 1 ]; then
  echo "✗ No GPU visible to Vulkan (gotcha G2: check render/video groups + re-login)"
  exit 1
fi

# ── 4. build llama.cpp ────────────────────────────────────────────────
banner "4. llama.cpp (Vulkan backend, from source)"
if [ -x "$LLAMA_DIR/build/bin/llama-cli" ] && [ "$REBUILD" -eq 0 ]; then
  echo "OK: already built — $("$LLAMA_DIR/build/bin/llama-cli" --version 2>/dev/null | head -1)"
else
  [ -d "$LLAMA_DIR/.git" ] || git clone --depth 1 https://github.com/ggml-org/llama.cpp "$LLAMA_DIR"
  (
    cd "$LLAMA_DIR"
    cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_VULKAN=ON -DGGML_CPU=ON
    cmake --build build -j"$(nproc)" --config Release
  )
  "$LLAMA_DIR/build/bin/llama-cli" --version
fi

# ── 5. model download ─────────────────────────────────────────────────
banner "5. Model: Qwen4-35B-A3B Q8_0 + MTP draft + mmproj (~48 GB)"
if [ "$SKIP_MODEL" -eq 1 ]; then
  echo "Skipped (--skip-model)"
else
  mkdir -p "$MODEL_DIR"
  for f in \
    Qwen4-35B-A3B-Q8_0-00001-of-00003.gguf \
    Qwen4-35B-A3B-Q8_0-00002-of-00003.gguf \
    Qwen4-35B-A3B-Q8_0-00003-of-00003.gguf \
    mtp-Qwen4-35B-A3B-Q4_0.gguf \
    mmproj-Qwen4-35B-A3B-Q8_0.gguf
  do
    if [ -s "$MODEL_DIR/$f" ]; then
      echo "OK: $f already present"
    else
      echo "Downloading $f (resumable)..."
      curl -C - -L --fail --retry 3 -o "$MODEL_DIR/$f" "$HF_BASE/$f"
    fi
  done
fi

# ── 6. llama-server service ───────────────────────────────────────────
banner "6. llama-server service (:8080)"
sudo tee /etc/systemd/system/llama-server.service >/dev/null <<EOF
[Unit]
Description=llama.cpp server - Qwen4-35B-A3B Q8_0 on Intel Arc (Vulkan)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER
Group=$(id -gn)
WorkingDirectory=$LLAMA_DIR/build/bin
Environment=HOME=$HOME
ExecStart=$LLAMA_DIR/build/bin/llama-server -m $MODEL_DIR/Qwen4-35B-A3B-Q8_0-00001-of-00003.gguf --spec-type draft-mtp -md $MODEL_DIR/mtp-Qwen4-35B-A3B-Q4_0.gguf --spec-draft-n-max 3 --mmproj $MODEL_DIR/mmproj-Qwen4-35B-A3B-Q8_0.gguf -ngl 999 -c 65536 -np 1 -t 16 --host 0.0.0.0 --port 8080
Restart=on-failure
RestartSec=10
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now llama-server.service

echo "Waiting for model load + health (up to 120 s)..."
SERVER_OK=""
for i in $(seq 1 60); do
  if curl -sf http://127.0.0.1:8080/health 2>/dev/null | grep -q ok; then SERVER_OK=1; break; fi
  sleep 2
done
if [ -z "$SERVER_OK" ]; then
  echo "✗ llama-server did not become healthy. Last journal lines:"
  journalctl -u llama-server -n 25 --no-pager || true
  exit 1
fi
echo "OK: llama-server healthy"

# ── 7. Open WebUI ─────────────────────────────────────────────────────
banner "7. Open WebUI (native venv, :3000)"
mkdir -p "$OWUI_DIR"
if ! command -v uv >/dev/null 2>&1; then
  echo "Installing uv..."
  curl -LsSf https://astral.sh/uv/install.sh | sh
fi
if [ -x "$OWUI_VENV/bin/open-webui" ]; then
  echo "OK: Open WebUI already installed in venv"
else
  # System Python may be 3.13+/3.14; open-webui needs >=3.11,<3.13 (gotcha G4)
  uv venv --python 3.12 "$OWUI_VENV"
  uv pip install --python "$OWUI_VENV/bin/python" open-webui
fi

cat > "$OWUI_DIR/env.conf" <<'EOF'
export OPENAI_API_BASE_URL=http://127.0.0.1:8080/v1
export OPENAI_API_KEY=***
export WEBUI_NAME="B70 Local AI"
export ENABLE_OLLAMA_API=false
export ENABLE_OPENAI_API=true
EOF

sudo tee /etc/systemd/system/open-webui.service >/dev/null <<EOF
[Unit]
Description=Open WebUI (native venv install)
After=network-online.target llama-server.service
Wants=llama-server.service

[Service]
Type=simple
User=$USER
Group=$(id -gn)
WorkingDirectory=$OWUI_DIR
Environment=HOME=$HOME
ExecStart=/bin/bash -c '. $OWUI_DIR/env.conf; exec $OWUI_VENV/bin/open-webui serve --host 0.0.0.0 --port 3000'
Restart=on-failure
RestartSec=10
TimeoutStartSec=120

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now open-webui.service

echo "Waiting for Open WebUI health (up to 60 s)..."
OWUI_OK=""
for i in $(seq 1 30); do
  if curl -sf http://127.0.0.1:3000/health 2>/dev/null | grep -q true; then OWUI_OK=1; break; fi
  sleep 2
done
if [ -z "$OWUI_OK" ]; then
  echo "✗ Open WebUI did not become healthy. Last journal lines:"
  journalctl -u open-webui -n 25 --no-pager || true
  exit 1
fi
echo "OK: Open WebUI healthy"

# ── 8. oneAPI + GPU runtime (opt-in) ──────────────────────────────────
banner "8. oneAPI + Battlemage Level-Zero runtime (optional)"
if [ "$WITH_ONEAPI" -ne 1 ]; then
  echo "Skipped (opt-in: pass --with-oneapi to install)"
else
  sudo apt-get install -y software-properties-common
  sudo mkdir -p /etc/apt/keyrings
  if [ ! -f /etc/apt/keyrings/intel-oneapi.gpg ]; then
    curl -fsSL https://apt.repos.intel.com/intel-gpg-keys/GPG-PUB-KEY-INTEL-SW-PRODUCTS.PUB \
      | gpg --dearmor | sudo tee /etc/apt/keyrings/intel-oneapi.gpg >/dev/null
  fi
  echo "deb [signed-by=/etc/apt/keyrings/intel-oneapi.gpg] https://apt.repos.intel.com/oneapi all main" \
    | sudo tee /etc/apt/sources.list.d/oneAPI.list >/dev/null
  # Gotcha G7: the kobuk PPA carries the coherent Level-Zero/gmmlib set
  # for this kernel generation (Intel's own 26.05.x pair is not).
  sudo add-apt-repository -y ppa:kobuk-team/intel-graphics
  sudo apt-get update
  sudo apt-get install -y \
    intel-oneapi-toolkit libze-intel-gpu1 libze1 intel-opencl-icd libigdgmm12
  # oneAPI's setvars.sh references unset env vars (e.g. OCL_ICD_FILENAMES),
  # which dies under `set -u` — source it in a relaxed subshell, non-fatal.
  (
    set +eu
    # shellcheck disable=SC1091
    . /opt/intel/oneapi/setvars.sh
    SYCL_GPUS=$(sycl-ls 2>/dev/null | grep -c "level_zero:gpu" || true)
    echo "sycl-ls level_zero GPUs: $SYCL_GPUS (expect 2)"
    [ "${SYCL_GPUS:-0}" -ge 1 ] || echo "⚠ No SYCL GPU visible — see runbook gotcha G7"
  ) || echo "⚠ oneAPI setvars.sh could not be sourced — sycl-ls check skipped (gotcha G7)"
fi

# ── 9. summary ────────────────────────────────────────────────────────
banner "9. Summary"
echo "llama-server: $(systemctl is-active llama-server.service)  (enabled: $(systemctl is-enabled llama-server.service))"
echo "open-webui:   $(systemctl is-active open-webui.service)  (enabled: $(systemctl is-enabled open-webui.service))"
echo "API health:   $(curl -s http://127.0.0.1:8080/health)"
echo "UI health:    $(curl -s http://127.0.0.1:3000/health)"
cat <<EOF

✅ Install complete. Full log: $LOG_FILE

Next steps (manual, one-time):
  1. Open http://<this-host>:3000 in a browser and create the
     administrator account (onboarding screen).
  2. If the model picker is empty while the connection shows "verified",
     apply runbook gotcha G8 (openai.enable in webui.db).
  3. API endpoint: http://<this-host>:8080/v1   (any key, e.g. "local")
EOF
