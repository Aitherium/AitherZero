#Requires -Version 7.0

<#
.SYNOPSIS
    Install proper awsh v4 (awsh-tui + awdk + harness daemon) and connect to the hosted Aitherium platform.
.DESCRIPTION
    Sets up the real AitherOS terminal shell (`awsh` / `aither`, powered by `Aitherium/awsh-tui`
    and `awdk` via `uv` — NOT legacy npm `@aitherium/shell-cli`) and connects this machine to
    the hosted Aitherium platform (`https://gateway.aitherium.com/v1` and `https://mcp.aitherium.com/mcp`):

      1. Installs/upgrades `awsh` (`awsh-tui` + `awdk` + persistent harness daemon) on Windows
         via `https://a30.run/awsh` (daemon on `127.0.0.1:8363`) and/or inside the `awnix` WSL2
         distro via `https://a30.sh/awsh` (daemon on `:8362`).
      2. Authenticates against AitherIdentity via `adk login` (RFC 8628 browser device flow ->
         `~/.aither/auth.json` with `0600` permissions; supports `AITHER_API_KEY` for unattended runs).
      3. Syncs `%USERPROFILE%\.aither\auth.json` into the `awnix` WSL2 distro's `~/.aither/auth.json`
         (`chmod 600`, zero token echo) so `awsh` / `aither` / `adk` work seamlessly on both sides.
      4. Wires `awsh` (`~/.aither/tui/config.yaml`) to the hosted Aitherium Platform Gateway
         (`https://gateway.aitherium.com/v1` + `https://mcp.aitherium.com/mcp` + `aitheros` plugin)
         or to local `awzeal-d` (`http://127.0.0.1:<LocalPort>/v1`) when `-Provider local` is passed.
      5. Live-verifies `awsh --version`, `adk whoami`, `GET https://mcp.aitherium.com/health`, and
         authenticated `GET https://gateway.aitherium.com/v1/models` (when signed in).

    Idempotent: reuses an existing valid `adk login` session unless `-ForceLogin` is set.
.PARAMETER DistroName
    WSL2 distro name on Windows to also provision with `awsh` and synced auth (default: 'awnix').
.PARAMETER InstallInWsl
    Also run `https://a30.sh/awsh` inside `-DistroName` and sync `~/.aither/auth.json` into it (default: `$true`).
.PARAMETER Provider
    Default inference route for `awsh`: `'hosted'` (`https://gateway.aitherium.com/v1`, default)
    or `'local'` (`http://127.0.0.1:<LocalPort>/v1`). Switchable anytime via `aither setup connect` or `/model`.
.PARAMETER DefaultModel
    Default model ID written to `awsh` config (default: `'aitherzeal-35b'`).
.PARAMETER LocalPort
    Local `awzeal-d` port used when `-Provider local` (default: 8126).
.PARAMETER SkipLogin
    Skip interactive `adk login` (still installs `awsh` and verifies public hosted gateway health).
.PARAMETER ForceLogin
    Re-run `adk login` even if an authenticated session is already present.
.PARAMETER DryRun
    Print every step without installing, logging in, or writing files.
.EXAMPLE
    ./3278_Install-AwshAndConnectHosted.ps1
.EXAMPLE
    ./3278_Install-AwshAndConnectHosted.ps1 -DistroName awnix -Provider hosted -DryRun
.NOTES
    Stage: Onboarding
    Dependencies: 3274_Install-Awnix
    Tags: awsh, awsh-tui, hosted, platform, login, mcp, wsl2, onboarding
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$DistroName = 'awnix',
    [bool]$InstallInWsl = $true,

    [ValidateSet('hosted', 'local')]
    [string]$Provider = 'hosted',

    [string]$DefaultModel = 'aitherzeal-35b',
    [int]$LocalPort = 8126,
    [switch]$SkipLogin,
    [switch]$ForceLogin,
    [switch]$DryRun
)

. "$PSScriptRoot/_init.ps1"

function Write-ScriptLog {
    param([string]$Message, [string]$Level = 'Information')
    $mapped = if ($Level -eq 'Success') { 'Information' } else { $Level }
    if (Get-Command Write-AitherLog -ErrorAction SilentlyContinue) {
        Write-AitherLog -Message $Message -Level $mapped -Source '3278_Install-AwshAndConnectHosted'
    } else {
        Write-Host "[$Level] $Message"
    }
}

$WindowsInstallerUrl = 'https://a30.run/awsh'
$LinuxInstallerUrl   = 'https://a30.sh/awsh'
$HostedGatewayUrl    = 'https://gateway.aitherium.com/v1'
$HostedMcpHealthUrl  = 'https://mcp.aitherium.com/health'
$TargetBaseUrl       = if ($Provider -eq 'local') { "http://127.0.0.1:$LocalPort/v1" } else { $HostedGatewayUrl }

function Resolve-UserBin {
    param([string]$Name)
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $localBin = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.local\bin'
    foreach ($ext in @('.exe', '.cmd', '')) {
        $cand = Join-Path $localBin ($Name + $ext)
        if (Test-Path $cand) {
            if ($env:PATH -notlike "*$localBin*") {
                $env:PATH = "$localBin$([IO.Path]::PathSeparator)$env:PATH"
            }
            return $cand
        }
    }
    return $null
}

function Test-WslDistroPresent {
    param([string]$Name)
    if (-not $IsWindows) { return $false }
    $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if (-not $wsl) { return $false }
    $raw = (& $wsl.Source -l -q 2>$null | Out-String) -replace "`0", ''
    $list = @($raw -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    return ($list -contains $Name)
}

function Get-AuthTokenFromFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $doc = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
        if ($doc.ContainsKey('profiles') -and $doc['profiles'] -is [hashtable]) {
            $active = $doc['active_profile']
            if ($active -and $doc['profiles'].ContainsKey($active)) {
                $prof = $doc['profiles'][$active]
                if ($prof['access_token']) { return [string]$prof['access_token'] }
                if ($prof['token']) { return [string]$prof['token'] }
            }
            foreach ($k in $doc['profiles'].Keys) {
                $prof = $doc['profiles'][$k]
                if ($prof['access_token']) { return [string]$prof['access_token'] }
                if ($prof['token']) { return [string]$prof['token'] }
            }
        }
        if ($doc['access_token']) { return [string]$doc['access_token'] }
        if ($doc['token']) { return [string]$doc['token'] }
    } catch {}
    return ''
}

try {
    if ($DryRun) {
        if ($IsWindows) {
            Write-ScriptLog "[DRY RUN] Windows : irm $WindowsInstallerUrl | iex (installs uv + awdk + awsh-tui + :8363 harness daemon)"
            if ($InstallInWsl) {
                Write-ScriptLog "[DRY RUN] WSL2    : wsl.exe -d $DistroName -- sh -c 'curl -fsSL $LinuxInstallerUrl | sh' (installs awsh-tui + awdk inside '$DistroName')"
            }
        } else {
            Write-ScriptLog "[DRY RUN] Linux   : curl -fsSL $LinuxInstallerUrl | sh (installs uv + awdk + awsh-tui + :8362 harness daemon)"
        }
        if (-not $SkipLogin) {
            Write-ScriptLog "[DRY RUN] Auth    : adk login (RFC 8628 browser device flow -> ~/.aither/auth.json; or AITHER_API_KEY)"
        }
        if ($IsWindows -and $InstallInWsl) {
            Write-ScriptLog "[DRY RUN] Sync    : copy %USERPROFILE%\.aither\auth.json -> WSL2 '$DistroName' ~/.aither/auth.json (chmod 600)"
        }
        Write-ScriptLog "[DRY RUN] Wire    : configure awsh (~/.aither/tui/config.yaml) -> $TargetBaseUrl (model=$DefaultModel, MCP=https://mcp.aitherium.com/mcp)"
        Write-ScriptLog "[DRY RUN] Verify  : awsh --version, adk whoami, GET $HostedMcpHealthUrl, GET $HostedGatewayUrl/models"
        return
    }

    $targetDesc = if ($IsWindows) { "Windows host + WSL2 '$DistroName'" } else { 'local Linux/macOS host' }
    if (-not $PSCmdlet.ShouldProcess($targetDesc, "install awsh v4 and connect to hosted Aitherium platform ($TargetBaseUrl)")) {
        return
    }

    # 1. Install proper awsh v4 (awsh-tui + awdk + harness daemon) on the host OS
    if ($IsWindows) {
        Write-ScriptLog "Installing proper awsh (awsh-tui + awdk + :8363 harness daemon) from $WindowsInstallerUrl..."
        $psScript = Invoke-RestMethod -Uri $WindowsInstallerUrl -Headers @{ 'User-Agent' = 'WindowsPowerShell/7.4 AitherZero' } -TimeoutSec 30
        if ($psScript -isnot [string] -or $psScript -notmatch 'awsh') {
            throw "Unexpected payload returned from $WindowsInstallerUrl"
        }
        & ([scriptblock]::Create($psScript))
    } else {
        Write-ScriptLog "Installing proper awsh (awsh-tui + awdk + :8362 harness daemon) from $LinuxInstallerUrl..."
        & sh -c "curl -fsSL '$LinuxInstallerUrl' | sh"
        if ($LASTEXITCODE -ne 0) {
            throw "awsh Linux installer exited with code $LASTEXITCODE"
        }
    }

    $awshBin = Resolve-UserBin 'awsh'
    $adkBin  = Resolve-UserBin 'adk'
    if (-not $awshBin) {
        throw "awsh binary not found on PATH after installation (expected under ~/.local/bin)."
    }
    if (-not $adkBin) {
        throw "adk binary not found on PATH after installation (expected under ~/.local/bin)."
    }

    $awshVer = (& $awshBin --version 2>&1 | Out-String).Trim()
    Write-ScriptLog "Host awsh ready: $($awshVer -split "`r?`n" | Select-Object -First 1)" -Level Success

    # 2. Authenticate with AitherIdentity -> ~/.aither/auth.json
    $authPath = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.aither\auth.json'
    if (-not $IsWindows) {
        $authPath = Join-Path $HOME '.aither/auth.json'
    }

    $signedIn = $false
    if (-not $ForceLogin) {
        $whoOut = (& $adkBin whoami 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0 -and $whoOut -notmatch 'Not logged in') {
            $signedIn = $true
            Write-ScriptLog "Existing Aitherium session valid: $(($whoOut -split "`r?`n" | Select-Object -First 1).Trim())" -Level Success
        }
    }

    if (-not $signedIn -and -not $SkipLogin) {
        if ($env:AITHER_API_KEY) {
            Write-ScriptLog "Signing in to Aitherium via AITHER_API_KEY..."
            & $adkBin login --api-key $env:AITHER_API_KEY | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "adk login --api-key failed with code $LASTEXITCODE" }
            $signedIn = $true
        } elseif ($env:CI -eq 'true' -or $env:AITHERZERO_NONINTERACTIVE -eq '1') {
            Write-Warning "Non-interactive session: skipping browser 'adk login'. Run 'adk login' interactively to complete hosted platform auth."
        } else {
            Write-ScriptLog "Launching RFC 8628 browser device-flow sign-in (adk login)..."
            & $adkBin login
            if ($LASTEXITCODE -ne 0) {
                throw "adk login failed with exit code $LASTEXITCODE"
            }
            $signedIn = $true
        }
    }

    # 3. Wire host awsh config (~/.aither/tui/config.yaml) using awsh-tui's own aither_connect helper
    $uvPy = if ($IsWindows) {
        Join-Path ([Environment]::GetFolderPath('UserProfile')) '.local\share\uv\tools\awsh-tui\Scripts\python.exe'
    } else {
        Join-Path $HOME '.local/share/uv/tools/awsh-tui/bin/python'
    }

    $wirePy = @'
import os, sys
from aither_cli.aither_connect import apply_aither_connection, auto_connect_from_aither_auth, read_aither_auth_json
from aither_cli.config import load_config

provider = os.environ.get("AZ_AWSH_PROVIDER", "hosted")
base_url = os.environ.get("AZ_AWSH_BASE_URL", "https://gateway.aitherium.com/v1")
model_id = os.environ.get("AZ_AWSH_MODEL", "aitherzeal-35b")

if provider == "hosted":
    if not auto_connect_from_aither_auth(quiet=True):
        cfg = load_config() or {}
        auth = read_aither_auth_json()
        tok = auth.get("token") or "aither-local"
        apply_aither_connection(cfg, base_url=base_url, model_id=model_id, api_key=tok)
else:
    cfg = load_config() or {}
    apply_aither_connection(cfg, base_url=base_url, model_id=model_id, api_key="aither-local")

print(f"AWSH_WIRED:{base_url}:{model_id}")
'@

    if (Test-Path -LiteralPath $uvPy) {
        $prevProv = $env:AZ_AWSH_PROVIDER
        $prevUrl  = $env:AZ_AWSH_BASE_URL
        $prevMod  = $env:AZ_AWSH_MODEL
        try {
            $env:AZ_AWSH_PROVIDER = $Provider
            $env:AZ_AWSH_BASE_URL = $TargetBaseUrl
            $env:AZ_AWSH_MODEL    = $DefaultModel
            $wireOut = ($wirePy -replace "`r", '') | & $uvPy - 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                throw "Failed to configure host awsh-tui: $wireOut"
            }
            Write-ScriptLog "Host awsh configured -> $TargetBaseUrl (model=$DefaultModel, MCP=https://mcp.aitherium.com/mcp)" -Level Success
        } finally {
            $env:AZ_AWSH_PROVIDER = $prevProv
            $env:AZ_AWSH_BASE_URL = $prevUrl
            $env:AZ_AWSH_MODEL    = $prevMod
        }
    }

    # 4. Install awsh inside awnix WSL2 + sync ~/.aither/auth.json (0600) + wire WSL2 awsh config
    if ($IsWindows -and $InstallInWsl -and (Test-WslDistroPresent -Name $DistroName)) {
        $wsl = Get-Command wsl.exe -ErrorAction Stop
        Write-ScriptLog "Installing proper awsh (awsh-tui + awdk) inside WSL2 distro '$DistroName' via $LinuxInstallerUrl..."
        $wslInstallBash = @'
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
curl -fsSL "${AZ_LINUX_INSTALLER}" | sh
"$HOME/.local/bin/awsh" --version | head -n 1
'@ -replace "`r", ''
        $wslInstallBash | & $wsl.Source -d $DistroName -- env "AZ_LINUX_INSTALLER=$LinuxInstallerUrl" bash -s
        if ($LASTEXITCODE -ne 0) {
            throw "awsh installation inside WSL2 distro '$DistroName' failed with exit code $LASTEXITCODE"
        }

        if (Test-Path -LiteralPath $authPath) {
            Write-ScriptLog "Syncing AitherIdentity auth.json into WSL2 distro '$DistroName' (~/.aither/auth.json, mode 0600)..."
            $authBytes = [IO.File]::ReadAllBytes($authPath)
            $authB64   = [Convert]::ToBase64String($authBytes)
            $syncBash = @'
set -euo pipefail
mkdir -p "$HOME/.aither"
chmod 700 "$HOME/.aither"
base64 -d > "$HOME/.aither/auth.json"
chmod 600 "$HOME/.aither/auth.json"
echo "AUTH_SYNCED"
'@ -replace "`r", ''
            # Pass base64 via stdin into a subshell that decodes it (never appears in process argv or logs)
            $syncRes = $authB64 | & $wsl.Source -d $DistroName -- bash -c $syncBash 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0 -or $syncRes -notmatch 'AUTH_SYNCED') {
                throw "Failed to sync auth.json into '$DistroName': $syncRes"
            }
        }

        $wslWireBash = @'
set -euo pipefail
UV_PY="$HOME/.local/share/uv/tools/awsh-tui/bin/python"
if [ -x "$UV_PY" ]; then
  "$UV_PY" - <<'PY'
import os
from aither_cli.aither_connect import apply_aither_connection, auto_connect_from_aither_auth, read_aither_auth_json
from aither_cli.config import load_config

provider = os.environ.get("AZ_AWSH_PROVIDER", "hosted")
base_url = os.environ.get("AZ_AWSH_BASE_URL", "https://gateway.aitherium.com/v1")
model_id = os.environ.get("AZ_AWSH_MODEL", "aitherzeal-35b")

if provider == "hosted":
    if not auto_connect_from_aither_auth(quiet=True):
        cfg = load_config() or {}
        auth = read_aither_auth_json()
        tok = auth.get("token") or "aither-local"
        apply_aither_connection(cfg, base_url=base_url, model_id=model_id, api_key=tok)
else:
    cfg = load_config() or {}
    apply_aither_connection(cfg, base_url=base_url, model_id=model_id, api_key="aither-local")
print(f"WSL_AWSH_WIRED:{base_url}:{model_id}")
PY
fi
'@ -replace "`r", ''
        $wslWireBash | & $wsl.Source -d $DistroName -- env "AZ_AWSH_PROVIDER=$Provider" "AZ_AWSH_BASE_URL=$TargetBaseUrl" "AZ_AWSH_MODEL=$DefaultModel" bash -s
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to wire awsh config inside '$DistroName'"
        }
        Write-ScriptLog "WSL2 '$DistroName' awsh ready & wired to $TargetBaseUrl." -Level Success
    }

    # 5. Live-verify hosted Aitherium platform reachability (MCP health + authenticated /v1/models)
    Write-ScriptLog "Probing hosted Aitherium MCP gateway ($HostedMcpHealthUrl)..."
    try {
        $mcpHealth = Invoke-RestMethod -Uri $HostedMcpHealthUrl -Method Get -TimeoutSec 10
        Write-ScriptLog "Hosted MCP gateway LIVE ($HostedMcpHealthUrl)." -Level Success
    } catch {
        Write-Warning "Hosted MCP health check ($HostedMcpHealthUrl) returned an error: $($_.Exception.Message)"
    }

    $tok = Get-AuthTokenFromFile -Path $authPath
    if ($tok) {
        Write-ScriptLog "Probing authenticated hosted Platform Gateway ($HostedGatewayUrl/models)..."
        try {
            $gwResp = Invoke-RestMethod -Uri "$HostedGatewayUrl/models" -Headers @{ Authorization = "Bearer $tok" } -Method Get -TimeoutSec 15
            $modelCount = if ($gwResp.data) { @($gwResp.data).Count } else { 0 }
            Write-ScriptLog "Hosted Aitherium Platform Gateway LIVE: $modelCount accessible model(s) on $HostedGatewayUrl" -Level Success
        } catch {
            Write-Warning "Hosted Platform Gateway /v1/models check failed: $($_.Exception.Message). Run 'adk login' or 'aither setup connect' to refresh credentials."
        }
    } else {
        Write-ScriptLog "No ~/.aither/auth.json token yet — run 'adk login' (or 'aither setup connect') to complete hosted platform sign-in." -Level Warning
    }
}
catch {
    Write-ScriptLog "awsh / hosted platform setup failed: $_" -Level Error
    throw
}
