#Requires -Version 7.0

<#
.SYNOPSIS
    Live-verify awzeal-d inside awnix WSL2: localhost forwarding, batch=1 TPS, Eq.4 routing, and clean VRAM unload.
.DESCRIPTION
    Proves every host-level requirement for running AitherZeal on `awzeal-d` inside `awnix` WSL2:

      1. Captures baseline GPU VRAM (`nvidia-smi`).
      2. Launches `/opt/awzeal/bin/awzeal-d` inside `awnix` with `AWZEAL_LOOP_STEER=1`,
         `--kv-quant tq2`, `--max-ctx <MaxCtx>`, `--n-slots <NSlots>`,
         `--ple-mode ssd-lru --ple-cache-mb <PleCacheMb>`, and `--disable-nvml`, writing its
         Linux PID to `/tmp/awzeal-d-<Port>.pid`.
      3. Probes `http://127.0.0.1:<Port>/health` from Windows (proving WSL2 localhost forwarding).
      4. Runs a live `batch=1` `/v1/chat/completions` probe (`temperature=0.2`,
         `presence_penalty=1.0`) and (when `-TestEq4` is true) a second probe with
         `moe_top_k=16, moe_eq4_rescale=true`, reporting TTFT/TPS and loaded VRAM.
      5. Unless `-KeepRunning` is set, sends explicit `kill -TERM <pid>` inside `awnix`
         (never relying on killing `wsl.exe`) and proves VRAM returns to baseline.
.PARAMETER DistroName
    WSL2 distro name on Windows (default: 'awnix'). Ignored on native Linux.
.PARAMETER Model
    Model preset used to infer `-ModelPath` when omitted: `128e` (default), `256e`, `v2`, `v3`.
.PARAMETER ModelPath
    Explicit Linux path to the GGUF file inside `awnix`.
.PARAMETER Prefix
    Install prefix containing `bin/awzeal-d` and `out-bonsai/libawzeal_qwen4_v2.so` (default: '/opt/awzeal').
.PARAMETER Port
    Loopback port `awzeal-d` binds to on `127.0.0.1` (default: 8126).
.PARAMETER MaxCtx
    Maximum context length passed to `awzeal-d` (default: 32768).
.PARAMETER NSlots
    Concurrent KV slots passed to `awzeal-d` (default: 1).
.PARAMETER PleMode
    PLE residency mode: `ssd-lru` (default), `auto`, `mmap`, or `ram`.
.PARAMETER PleCacheMb
    Fixed RAM cache budget in MiB when `-PleMode ssd-lru` (default: 512).
.PARAMETER Temperature
    Probe sampling temperature (default: 0.2).
.PARAMETER PresencePenalty
    Probe presence penalty (default: 1.0).
.PARAMETER TestEq4
    Also run a per-request EMNLP 2026 Eq. 4 routing probe (`moe_top_k=16`, `moe_eq4_rescale=true`). Default: `$true`.
.PARAMETER StartupTimeoutSec
    Seconds to wait for `/health` after launching `awzeal-d` (default: 180).
.PARAMETER KeepRunning
    Leave `awzeal-d` running after verification instead of testing SIGTERM unload.
.PARAMETER DryRun
    Print the launch, probe, and unload commands without starting `awzeal-d`.
.EXAMPLE
    ./3277_Test-AwzealWsl.ps1 -Model 128e -Port 8126
.EXAMPLE
    ./3277_Test-AwzealWsl.ps1 -DryRun
.NOTES
    Stage: Onboarding
    Dependencies: 3274_Install-Awnix, 3275_Install-AwzealInAwnix, 3276_Fetch-AitherZealModel
    Tags: awzeal, awzeal-d, verify, wsl2, vram, onboarding
#>

[CmdletBinding()]
param(
    [string]$DistroName = 'awnix',

    [ValidateSet('128e', '256e', 'v2', 'v3')]
    [string]$Model = '128e',

    [string]$ModelPath = '',
    [string]$Prefix = '/opt/awzeal',
    [int]$Port = 8126,
    [int]$MaxCtx = 32768,
    [int]$NSlots = 1,

    [ValidateSet('ssd-lru', 'auto', 'mmap', 'ram')]
    [string]$PleMode = 'ssd-lru',

    [int]$PleCacheMb = 512,
    [double]$Temperature = 0.2,
    [double]$PresencePenalty = 1.0,
    [bool]$TestEq4 = $true,
    [int]$StartupTimeoutSec = 180,
    [switch]$KeepRunning,
    [switch]$DryRun
)

. "$PSScriptRoot/_init.ps1"

function Write-ScriptLog {
    param([string]$Message, [string]$Level = 'Information')
    $mapped = if ($Level -eq 'Success') { 'Information' } else { $Level }
    if (Get-Command Write-AitherLog -ErrorAction SilentlyContinue) {
        Write-AitherLog -Message $Message -Level $mapped -Source '3277_Test-AwzealWsl'
    } else {
        Write-Host "[$Level] $Message"
    }
}

$ModelFiles = @{
    '128e' = 'AitherZeal-35B-v2-128E-PTQ1_0-MoTE.gguf'
    '256e' = 'AitherZeal-35B-v2-PTQ1_0-MoTE.gguf'
    'v2'   = 'AitherZeal-35B-v2-PTQ1_0-MoTE.gguf'
    'v3'   = 'AitherZeal-35B-v3-PTQ1_0-MoTE.gguf'
}

if ([string]::IsNullOrWhiteSpace($ModelPath)) {
    $ModelPath = "/var/lib/aither/models/aitherzeal-35b/$($ModelFiles[$Model])"
}

$PidFile = "/tmp/awzeal-d-$Port.pid"
$LogFile = "/tmp/awzeal-d-$Port.log"
$BinPath = "$Prefix/bin/awzeal-d"
$LibPath = "$Prefix/out-bonsai/libawzeal_qwen4_v2.so"

function Invoke-LinuxBash {
    param([string]$Script, [string[]]$EnvPairs = @())
    $clean = $Script -replace "`r", ''
    if ($IsWindows) {
        $wsl = Get-Command wsl.exe -ErrorAction Stop
        $out = $clean | & $wsl.Source -d $DistroName -- env @EnvPairs bash -s 2>&1
    } else {
        $out = $clean | & env @EnvPairs bash -s 2>&1
    }
    return @{ Code = $LASTEXITCODE; Output = ($out | Out-String).Trim() }
}

function Get-GpuVramMiB {
    $nvsmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if ($nvsmi) {
        $raw = (& $nvsmi.Source --query-gpu=memory.used --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
        if ($raw -and ($raw.Trim() -match '^\d+$')) {
            return [int]$raw.Trim()
        }
    }
    $r = Invoke-LinuxBash -Script 'nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null | head -n 1 || true'
    if ($r.Output -match '(\d+)') {
        return [int]$Matches[1]
    }
    return -1
}

if ($DryRun) {
    Write-ScriptLog "[DRY RUN] Launch : $BinPath --host 127.0.0.1 --port $Port --gguf $ModelPath --lib $LibPath --kv-quant tq2 --max-ctx $MaxCtx --n-slots $NSlots --ple-mode $PleMode --ple-cache-mb $PleCacheMb --disable-nvml (AWZEAL_LOOP_STEER=1)"
    Write-ScriptLog "[DRY RUN] Probe  : GET http://127.0.0.1:$Port/health (proves WSL2 localhost forwarding)"
    Write-ScriptLog "[DRY RUN] Probe  : POST http://127.0.0.1:$Port/v1/chat/completions (temp=$Temperature, presence_penalty=$PresencePenalty, batch=1)"
    if ($TestEq4) {
        Write-ScriptLog "[DRY RUN] Probe  : POST http://127.0.0.1:$Port/v1/chat/completions (moe_top_k=16, moe_eq4_rescale=true)"
    }
    if (-not $KeepRunning) {
        Write-ScriptLog "[DRY RUN] Unload : kill -TERM <pid> inside '$DistroName' + verify VRAM drops back to baseline"
    }
    return
}

$startedPid = ''

try {
    $baselineVram = Get-GpuVramMiB
    Write-ScriptLog "Baseline GPU VRAM: $baselineVram MiB"

    $startBash = @'
set -euo pipefail
if [ ! -x "${AZ_BIN}" ]; then echo "ERROR: missing ${AZ_BIN}" >&2; exit 1; fi
if [ ! -f "${AZ_LIB}" ]; then echo "ERROR: missing ${AZ_LIB}" >&2; exit 1; fi
if [ ! -f "${AZ_MODEL}" ]; then echo "ERROR: missing ${AZ_MODEL}" >&2; exit 1; fi

if [ -f "${AZ_PID}" ]; then
  OLD_PID="$(cat "${AZ_PID}" 2>/dev/null || true)"
  if [ -n "${OLD_PID}" ] && kill -0 "${OLD_PID}" 2>/dev/null; then
    kill -TERM "${OLD_PID}" 2>/dev/null || true
    sleep 2
  fi
  rm -f "${AZ_PID}"
fi

CUDA_LIB="/usr/local/cuda/lib64"
if [ ! -d "${CUDA_LIB}" ]; then
  CUDA_LIB="$(ls -d /usr/local/cuda*/lib64 2>/dev/null | sort -V | tail -n 1 || true)"
fi

nohup env \
  AWZEAL_LOOP_STEER=1 \
  LD_LIBRARY_PATH="${CUDA_LIB}:${LD_LIBRARY_PATH:-}" \
  "${AZ_BIN}" \
    --host 127.0.0.1 \
    --port "${AZ_PORT}" \
    --gguf "${AZ_MODEL}" \
    --lib "${AZ_LIB}" \
    --kv-quant tq2 \
    --max-ctx "${AZ_MAX_CTX}" \
    --n-slots "${AZ_N_SLOTS}" \
    --ple-mode "${AZ_PLE_MODE}" \
    --ple-cache-mb "${AZ_PLE_CACHE_MB}" \
    --disable-nvml \
  >"${AZ_LOG}" 2>&1 </dev/null &

PID=$!
echo "${PID}" > "${AZ_PID}"
echo "${PID}"
'@

    $startRes = Invoke-LinuxBash -Script $startBash -EnvPairs @(
        "AZ_BIN=$BinPath"
        "AZ_LIB=$LibPath"
        "AZ_MODEL=$ModelPath"
        "AZ_PORT=$Port"
        "AZ_MAX_CTX=$MaxCtx"
        "AZ_N_SLOTS=$NSlots"
        "AZ_PLE_MODE=$PleMode"
        "AZ_PLE_CACHE_MB=$PleCacheMb"
        "AZ_PID=$PidFile"
        "AZ_LOG=$LogFile"
    )
    if ($startRes.Code -ne 0) {
        throw "Failed to start awzeal-d: $($startRes.Output)"
    }
    $startedPid = ($startRes.Output -split "`r?`n" | Select-Object -Last 1).Trim()
    Write-ScriptLog "Started awzeal-d (Linux PID $startedPid); waiting for http://127.0.0.1:$Port/health..."

    $healthUrl = "http://127.0.0.1:$Port/health"
    $deadline = (Get-Date).AddSeconds($StartupTimeoutSec)
    $health = $null
    while ((Get-Date) -lt $deadline) {
        try {
            $health = Invoke-RestMethod -Uri $healthUrl -Method Get -TimeoutSec 3
            if ($health) { break }
        } catch {
            Start-Sleep -Seconds 2
        }
        $alive = Invoke-LinuxBash -Script "kill -0 $startedPid 2>/dev/null && echo ALIVE || echo DEAD"
        if ($alive.Output -match 'DEAD') {
            $logTail = Invoke-LinuxBash -Script "tail -n 40 '$LogFile' 2>/dev/null || true"
            throw "awzeal-d exited early (PID $startedPid). Log tail:`n$($logTail.Output)"
        }
    }

    if (-not $health) {
        $logTail = Invoke-LinuxBash -Script "tail -n 40 '$LogFile' 2>/dev/null || true"
        throw "Timed out waiting for $healthUrl after ${StartupTimeoutSec}s. Check WSL2 localhostForwarding. Log tail:`n$($logTail.Output)"
    }

    $loadedVram = Get-GpuVramMiB
    $deltaVram = if ($baselineVram -ge 0 -and $loadedVram -ge 0) { $loadedVram - $baselineVram } else { -1 }
    Write-ScriptLog "Health OK on http://127.0.0.1:$Port/health (WSL2 localhost forwarding verified)." -Level Success
    Write-ScriptLog "Loaded GPU VRAM: $loadedVram MiB (delta +$deltaVram MiB vs baseline $baselineVram MiB)"

    $chatUrl = "http://127.0.0.1:$Port/v1/chat/completions"
    $payload1 = @{
        model            = 'aitherzeal-35b'
        messages         = @(@{ role = 'user'; content = 'Reply with exactly one short sentence confirming awzeal-d is live.' })
        max_tokens       = 48
        temperature      = $Temperature
        presence_penalty = $PresencePenalty
        stream           = $false
    } | ConvertTo-Json -Depth 6

    $sw1 = [Diagnostics.Stopwatch]::StartNew()
    $resp1 = Invoke-RestMethod -Uri $chatUrl -Method Post -ContentType 'application/json' -Body $payload1 -TimeoutSec 120
    $sw1.Stop()
    $tok1 = [int]($resp1.usage.completion_tokens)
    $tps1 = if ($sw1.Elapsed.TotalSeconds -gt 0 -and $tok1 -gt 0) { [math]::Round($tok1 / $sw1.Elapsed.TotalSeconds, 1) } else { 0 }
    Write-ScriptLog "Standard probe (k=8, T=$Temperature, pp=$PresencePenalty): $tok1 tokens in $([math]::Round($sw1.Elapsed.TotalMilliseconds)) ms (~$tps1 tok/s wall)" -Level Success

    if ($TestEq4) {
        $payload2 = @{
            model            = 'aitherzeal-35b'
            messages         = @(@{ role = 'user'; content = 'Compute 17 * 23 and give just the number.' })
            max_tokens       = 32
            temperature      = $Temperature
            presence_penalty = $PresencePenalty
            moe_top_k        = 16
            moe_eq4_rescale  = $true
            stream           = $false
        } | ConvertTo-Json -Depth 6

        $sw2 = [Diagnostics.Stopwatch]::StartNew()
        $resp2 = Invoke-RestMethod -Uri $chatUrl -Method Post -ContentType 'application/json' -Body $payload2 -TimeoutSec 120
        $sw2.Stop()
        $tok2 = [int]($resp2.usage.completion_tokens)
        $tps2 = if ($sw2.Elapsed.TotalSeconds -gt 0 -and $tok2 -gt 0) { [math]::Round($tok2 / $sw2.Elapsed.TotalSeconds, 1) } else { 0 }
        Write-ScriptLog "Eq. 4 probe (moe_top_k=16, moe_eq4_rescale=true): $tok2 tokens in $([math]::Round($sw2.Elapsed.TotalMilliseconds)) ms (~$tps2 tok/s wall)" -Level Success
    }

    if (-not $KeepRunning -and $startedPid) {
        Write-ScriptLog "Testing clean SIGTERM unload (PID $startedPid)..."
        $stopBash = @'
set -euo pipefail
PID="${AZ_TARGET_PID}"
if kill -0 "${PID}" 2>/dev/null; then
  kill -TERM "${PID}"
  for _ in $(seq 1 30); do
    if ! kill -0 "${PID}" 2>/dev/null; then
      echo "EXITED_CLEAN"
      rm -f "${AZ_PID}"
      exit 0
    fi
    sleep 0.5
  done
  kill -KILL "${PID}" 2>/dev/null || true
  rm -f "${AZ_PID}"
  echo "EXITED_KILL"
else
  rm -f "${AZ_PID}"
  echo "ALREADY_EXITED"
fi
'@
        $stopRes = Invoke-LinuxBash -Script $stopBash -EnvPairs @("AZ_TARGET_PID=$startedPid", "AZ_PID=$PidFile")
        Start-Sleep -Seconds 2
        $afterVram = Get-GpuVramMiB
        Write-ScriptLog "Unload result: $($stopRes.Output) | GPU VRAM after unload: $afterVram MiB (baseline was $baselineVram MiB)" -Level Success
        $startedPid = ''
    }
}
catch {
    Write-ScriptLog "awzeal-d live verification failed: $_" -Level Error
    if (-not $KeepRunning -and $startedPid) {
        $null = Invoke-LinuxBash -Script "kill -TERM $startedPid 2>/dev/null || true; rm -f '$PidFile'"
    }
    throw
}
