### Automated installer for Local AI
## Installer for Llama.cpp, Open-WebUI, and optional Intel oneAPI, completely Docker free!

# What it does
Preflight (OS/RAM/disk/GPU checks, one sudo prompt)
Toolchain + Vulkan libs
render/video groups — if it has to add them, it stops with a clear "re-login and re-run" (exit 3), because group membership needs a new session
Vulkan verification (fails loudly with the G2 hint if no GPU)
llama.cpp from source (skips if already built; --rebuild to force)
Model download (Qwen4-35B-A3B) (~48 GB, resumable via curl -C -, skips existing files)
llama-server systemd unit + restart + health wait (up to 120 s for model load)
Open WebUI (uv + CPython 3.12 venv, skips if present) + env.conf + service + health wait
(Optional) oneAPI + kobuk PPA coherent runtime + sycl-ls GPU check
Final summary with service/health status and the manual next steps (admin onboarding at :3000)

