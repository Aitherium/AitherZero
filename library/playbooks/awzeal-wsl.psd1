@{
    Name        = "awzeal-wsl"
    Description = "Stand up native Rust awzeal-d + CUDA/PLE libraries + verified AitherZeal-35B GGUF inside awnix WSL2, plus proper awsh v4 (awsh-tui + awdk) connected to the hosted Aitherium platform"
    Version     = "1.1.0"
    Author      = "AitherZero"
    Category    = "onboarding"

    # ==========================================================================
    # AITHERZEAL ON AWZEAL-D IN AWNIX WSL2 + AWSH V4 HOSTED CONNECT PLAYBOOK
    # ==========================================================================
    #
    # One-command, idempotent Windows -> awnix WSL2 setup for AitherZeal-35B on
    # native Rust `awzeal-d`, PLUS proper `awsh` v4 (`awsh-tui` + `awdk`) wired
    # to the hosted Aitherium platform (`gateway.aitherium.com` + `mcp.aitherium.com`):
    #
    #   1. Import clean `awnix` WSL2 distro via Windows Goodbye (`goodbyewindows.sh`)
    #      — zero Docker/podman, zero admin, SHA-256 verified, no unwanted background
    #      model downloads.
    #   2. Auto-detect GPU SM arch (e.g. `89` on RTX 40-series, `120` on RTX 50-series),
    #      install minimal CUDA 12.9 compiler/cuBLAS packages + Rust inside `awnix`,
    #      and build ONLY `libawzeal_qwen4_v2.so`, `libawzeal_ple_cache.so`, and
    #      `awzeal-d` into `/opt/awzeal`.
    #   3. Download, SHA-256 verify, and reassemble AitherZeal-35B GGUF weights
    #      (`128e` default for 16 GB VRAM cards; `256e`/`v3` for 24 GB+) onto `awnix`'s
    #      native ext4 filesystem (never `/mnt/c` 9p).
    #   4. Install proper `awsh` v4 (`awsh-tui` + `awdk` + persistent harness daemon
    #      `:8363` Windows / `:8362` WSL2) via `a30.run/awsh` + `a30.sh/awsh`, sign
    #      in via `adk login` (RFC 8628 browser device flow), sync `~/.aither/auth.json`
    #      (`0600`) into `awnix`, and wire `awsh` to the hosted Aitherium Platform
    #      Gateway (`https://gateway.aitherium.com/v1`) and MCP (`https://mcp.aitherium.com/mcp`).
    #   5. Live-verify Windows -> WSL2 `127.0.0.1` localhost forwarding, `batch=1`
    #      completions (`temperature=0.2`, `presence_penalty=1.0`, `AWZEAL_LOOP_STEER=1`),
    #      per-request EMNLP 2026 Eq. 4 routing (`moe_top_k=16`, `moe_eq4_rescale=true`),
    #      and clean `kill -TERM` VRAM unload.
    #
    # USAGE:
    #   # 16 GB NVIDIA GPU (sm_89) + 128E model + proper awsh connected to hosted platform
    #   Invoke-AitherPlaybook awzeal-wsl -Variables @{ Model = '128e'; CudaArchs = '89' }
    #
    #   # Auto-detect GPU SM arch, leave awzeal-d running on :8126 after proof
    #   Invoke-AitherPlaybook awzeal-wsl -Variables @{ KeepRunning = $true }
    #
    #   # Dry run (print every step and exact paths without mutating anything)
    #   Invoke-AitherPlaybook awzeal-wsl -DryRun
    # ==========================================================================

    Parameters = @{
        # WSL2 distro name to import and target.
        DistroName      = 'awnix'

        # Optional custom directory for the WSL2 ext4 virtual disk (empty = %LOCALAPPDATA%\awnix\wsl).
        InstallDir      = ''

        # CUDA SM architecture ('auto', '89', '120', or '89 120').
        CudaArchs       = 'auto'

        # awzeal-core git ref to build (branch, tag, or commit SHA).
        GitRef          = 'main'

        # Install prefix inside awnix (/opt/awzeal/bin/awzeal-d + /opt/awzeal/out-bonsai/*.so).
        Prefix          = '/opt/awzeal'

        # Model preset: '128e' (~5.5 GiB GPU weights, 16 GB cards), '256e'/'v2', or 'v3'.
        Model           = '128e'

        # Native ext4 directory inside awnix for GGUF weights (never /mnt/c).
        ModelDir        = '/var/lib/aither/models/aitherzeal-35b'

        # Loopback port for awzeal-d live verification.
        Port            = 8126

        # KV context window and concurrent slots for verification.
        MaxCtx          = 32768
        NSlots          = 1

        # Explicit PLE mode + RAM cap (prevents Auto flipping to full-RAM preload if .wslconfig > 24 GB).
        PleMode         = 'ssd-lru'
        PleCacheMb      = 512

        # Parallel part downloads for AitherZeal GGUF reassembly.
        ParallelJobs    = 4

        # Install proper awsh v4 (awsh-tui + awdk) and connect to hosted Aitherium platform.
        InstallAwsh     = $true

        # Default awsh provider: 'hosted' (gateway.aitherium.com + mcp.aitherium.com) or 'local' (127.0.0.1:<Port>).
        AwshProvider    = 'hosted'

        # Default model ID configured in awsh (~/.aither/tui/config.yaml).
        AwshModel       = 'aitherzeal-35b'

        # Skip interactive browser `adk login` during awsh setup (e.g. headless CI).
        SkipLogin       = $false

        # Leave awzeal-d running after live verification passes (default: false = proves clean VRAM unload).
        KeepRunning     = $false

        # Skip live startup/inference verification step (e.g. headless build-only).
        SkipVerify      = $false

        # Force clean rebuild of awzeal-d and CUDA/PLE shared libraries.
        ForceRebuild    = $false

        # Preview every step without mutating disk or network.
        DryRun          = $false
    }

    Prerequisites = @(
        "Windows 10/11 x86_64 with WSL2 enabled (wsl --install --no-distribution) OR native Linux"
        "NVIDIA GPU with current Windows Game Ready / Studio driver (never install a Linux driver inside WSL2)"
        "At least 45 GB free disk space on the drive holding %LOCALAPPDATA%\awnix\wsl (for awnix + CUDA toolkit + 20 GB model + reassembly headroom)"
        "Network egress to goodbyewindows.sh, a30.run, a30.sh, github.com, developer.download.nvidia.com, sh.rustup.rs, gateway.aitherium.com, and mcp.aitherium.com"
    )

    Sequence = @(
        @{
            Name            = "Install awnix WSL2 Distro (Windows Goodbye)"
            Script          = "32-onboarding/3274_Install-Awnix"
            Description     = "Import clean SHA-256-verified awnix WSL2 distro via goodbyewindows.sh (zero Docker/podman)"
            Parameters      = @{
                DistroName = '$DistroName'
                InstallDir = '$InstallDir'
                DryRun     = '$DryRun'
            }
            ContinueOnError = $false
        }
        @{
            Name            = "Build awzeal-d + CUDA/PLE Libraries inside awnix"
            Script          = "32-onboarding/3275_Install-AwzealInAwnix"
            Description     = "Install minimal CUDA 12.9 compiler/cuBLAS + Rust and build libawzeal_qwen4_v2.so, libawzeal_ple_cache.so, and awzeal-d"
            Parameters      = @{
                DistroName   = '$DistroName'
                CudaArchs    = '$CudaArchs'
                GitRef       = '$GitRef'
                Prefix       = '$Prefix'
                ForceRebuild = '$ForceRebuild'
                DryRun       = '$DryRun'
            }
            ContinueOnError = $false
        }
        @{
            Name            = "Fetch & Verify AitherZeal-35B GGUF on Native ext4"
            Script          = "32-onboarding/3276_Fetch-AitherZealModel"
            Description     = "Parallel-download, SHA-256 verify, and reassemble AitherZeal GGUF directly on awnix ext4 disk"
            Parameters      = @{
                Model        = '$Model'
                DistroName   = '$DistroName'
                ModelDir     = '$ModelDir'
                ParallelJobs = '$ParallelJobs'
                DryRun       = '$DryRun'
            }
            ContinueOnError = $false
        }
        @{
            Name            = "Install Proper awsh v4 & Connect to Hosted Aitherium Platform"
            Script          = "32-onboarding/3278_Install-AwshAndConnectHosted"
            Description     = "Install awsh-tui + awdk via a30.run/awsh + a30.sh/awsh, run adk login, sync auth.json into awnix, and wire gateway.aitherium.com + mcp.aitherium.com"
            Condition       = '$InstallAwsh -eq $true'
            Parameters      = @{
                DistroName   = '$DistroName'
                Provider     = '$AwshProvider'
                DefaultModel = '$AwshModel'
                LocalPort    = '$Port'
                SkipLogin    = '$SkipLogin'
                DryRun       = '$DryRun'
            }
            ContinueOnError = $false
        }
        @{
            Name            = "Live-Verify Localhost Forwarding, Eq.4 Routing & VRAM Unload"
            Script          = "32-onboarding/3277_Test-AwzealWsl"
            Description     = "Start awzeal-d with AWZEAL_LOOP_STEER=1 + ssd-lru, prove Windows 127.0.0.1 access + batch=1 + Eq.4 k=16, and verify SIGTERM VRAM unload"
            Condition       = '$SkipVerify -ne $true'
            Parameters      = @{
                DistroName  = '$DistroName'
                Model       = '$Model'
                Prefix      = '$Prefix'
                Port        = '$Port'
                MaxCtx      = '$MaxCtx'
                NSlots      = '$NSlots'
                PleMode     = '$PleMode'
                PleCacheMb  = '$PleCacheMb'
                KeepRunning = '$KeepRunning'
                DryRun      = '$DryRun'
            }
            ContinueOnError = $false
        }
    )

    Options = @{
        Parallel       = $false
        MaxConcurrency = 1
        StopOnError    = $true
    }

    OnSuccess = @{
        Message = @"

+=====================================================================+
|   AITHERZEAL ON AWZEAL-D (AWNIX WSL2) READY                         |
+=====================================================================+
|                                                                     |
|  Installed inside WSL2 distro 'awnix':                              |
|    Binary : /opt/awzeal/bin/awzeal-d                                |
|    CUDA   : /opt/awzeal/out-bonsai/libawzeal_qwen4_v2.so            |
|    PLE    : /opt/awzeal/out-bonsai/libawzeal_ple_cache.so           |
|    Model  : /var/lib/aither/models/aitherzeal-35b/                  |
|                                                                     |
|  Windows UNC grant paths (\\wsl.localhost\awnix\...):               |
|    \\wsl.localhost\awnix\opt\awzeal\bin\awzeal-d                    |
|    \\wsl.localhost\awnix\opt\awzeal\out-bonsai\libawzeal_qwen4_v2.so|
|    \\wsl.localhost\awnix\opt\awzeal\out-bonsai\libawzeal_ple_cache.so|
|                                                                     |
|  Deterministic start (from Windows):                                |
|    wsl.exe -d awnix -- env AWZEAL_LOOP_STEER=1 \                    |
|      LD_LIBRARY_PATH=/usr/local/cuda/lib64 \                        |
|      /opt/awzeal/bin/awzeal-d --host 127.0.0.1 --port 8126 \        |
|      --gguf /var/lib/aither/models/aitherzeal-35b/AitherZeal-35B-v2-128E-PTQ1_0-MoTE.gguf \
|      --lib /opt/awzeal/out-bonsai/libawzeal_qwen4_v2.so \           |
|      --kv-quant tq2 --max-ctx 32768 --n-slots 1 \                   |
|      --ple-mode ssd-lru --ple-cache-mb 512 --disable-nvml           |
|                                                                     |
|  Clean VRAM unload (never rely on killing wsl.exe alone):           |
|    wsl.exe -d awnix -- pkill -TERM -x awzeal-d                      |
|                                                                     |
|  Proper awsh v4 + Hosted Aitherium Platform:                        |
|    aither                   # launch 3-pane Aither TUI              |
|    aither setup connect     # switch Hosted Gateway <-> local :8126 |
|    adk whoami               # verify AitherIdentity login           |
|    Hosted Gateway : https://gateway.aitherium.com/v1                |
|    Hosted MCP     : https://mcp.aitherium.com/mcp                   |
|                                                                     |
|  Re-run any time to upgrade or repair; every step is idempotent.    |
+=====================================================================+
"@
    }

    OnFailure = @{
        Message = @"

+=====================================================================+
|   AWZEAL-WSL SETUP FAILED                                           |
+=====================================================================+
|  Common fixes:                                                      |
|    - WSL missing -> run `wsl --install --no-distribution` in admin  |
|      PowerShell, reboot, then re-run `Invoke-AitherPlaybook awzeal-wsl`
|    - nvidia-smi missing in WSL -> update Windows NVIDIA driver      |
|    - Localhost forwarding wedged after sleep -> run `wsl --shutdown`|
|      and re-run `Invoke-AitherScript 3277`                          |
+=====================================================================+
"@
    }
}
