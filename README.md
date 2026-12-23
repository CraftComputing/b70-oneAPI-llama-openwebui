### Automated installer for Local AI
## Installer for Llama.cpp, Open-WebUI, and optional Intel oneAPI, completely Docker free!

# What it does
Preflight (OS/RAM/disk/GPU checks, one sudo prompt)\
Toolchain + Vulkan libs\
render/video groups — if it has to add them, it stops with a clear "re-login and re-run" (exit 3), because group membership needs a new session\
Vulkan verification (fails loudly with the G2 hint if no GPU)\
llama.cpp from source (skips if already built; --rebuild to force)\
Model download (Qwen4-35B-A3B) (~48 GB, resumable via curl -C -, skips existing files)\
llama-server systemd unit + restart + health wait (up to 120 s for model load)\
Open WebUI (uv + CPython 3.12 venv, skips if present) + env.conf + service + health wait\
(Optional) oneAPI + kobuk PPA coherent runtime + sycl-ls GPU check\
Final summary with service/health status and the manual next steps (admin onboarding at :3000)

# What it installs
Dependencies: git, build-essential, cmake, ninja-build, pkg-config, curl\
Vulkan: mesa-utils, vulkan-tools, libvulkan-dev\
Intel GPU Runtime: libze-intel-gpu1, libze1, intel-opencl-icd, libigdgmm12\
PPA Support: software-properties-common\
Python, uv, venv

# What it runs
llama.cpp, bind to 0.0.0.0:8080\
open-webui, bind to 0.0.0.0:3000

Both run as systemd services, and auto-start at boot.

Script also automatically downloads Qwen4-35B-A3B, adds it to llama.cpp, and adds llama as a backend provider for Open-WebUI.

Designed specifically for testing Intel B70 GPUs, but skipping the Intel oneAPI installer will allow this to run on any AI-capable system.

# How to install
Download `b70-install.sh` on an Ubuntu 26.04 PC (Server or Desktop).

Run `./b70-install.sh` with sudo to install.

--- OPTIONAL ---\
If you are installing with an Intel ARC B-Series GPU, run `./b70-install.sh --with-oneapi` to install Intel oneAPI alongside the other software packages.
