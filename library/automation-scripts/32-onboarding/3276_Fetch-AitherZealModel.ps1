#Requires -Version 7.0

<#
.SYNOPSIS
    Download, SHA-256 verify, and reassemble AitherZeal-35B GGUF weights onto native awnix ext4 disk.
.DESCRIPTION
    Fetches split GGUF parts in parallel from the public `Aitherium/aitherkvcache` GitHub
    releases directly onto the WSL2 distro's native ext4 filesystem (never `/mnt/c` 9p, which
    cripples SSD-LRU PLE table reads), verifies every part and the reassembled GGUF against
    pinned SHA-256 checksums and exact byte counts, and cleans up split parts after reassembly.

    Supported `-Model` presets:
      - `128e` (default, 16 GB cards): `AitherZeal-35B-v2-128E-PTQ1_0-MoTE.gguf`
        (19,985,674,272 B, ~5.5 GiB GPU weights, 11 parts on `aitherzeal-35b-v2-128e-ptq1-mote`)
      - `256e` / `v2` (24 GB+ cards): `AitherZeal-35B-v2-PTQ1_0-MoTE.gguf`
        (23,550,832,512 B, ~8.8 GiB GPU weights, 13 parts on `aitherzeal-35b-v2-ptq1-mote`)
      - `v3` (24 GB+ cards): `AitherZeal-35B-v3-PTQ1_0-MoTE.gguf`
        (23,550,832,512 B, ~8.8 GiB GPU weights, 13 parts on `aitherzeal-35b-v3-ptq1-mote`)

    Idempotent: if the target GGUF already exists with the exact expected byte size and
    SHA-256 digest, skips download cleanly.
.PARAMETER Model
    AitherZeal model preset to fetch: `128e` (default), `256e`, `v2`, or `v3`.
.PARAMETER DistroName
    WSL2 distro name on Windows (default: 'awnix'). Ignored on native Linux.
.PARAMETER ModelDir
    Destination directory on native Linux ext4 disk (default: '/var/lib/aither/models/aitherzeal-35b').
.PARAMETER ParallelJobs
    Concurrent part downloads via `xargs -P` (default: 4, clamped 1..8).
.PARAMETER KeepParts
    Keep `.part*` chunk files after verified reassembly (default: remove parts to save disk).
.PARAMETER DryRun
    Print exact release URLs, part count, byte size, and SHA-256 without downloading.
.EXAMPLE
    ./3276_Fetch-AitherZealModel.ps1 -Model 128e
.EXAMPLE
    ./3276_Fetch-AitherZealModel.ps1 -Model 128e -DryRun
.NOTES
    Stage: Onboarding
    Dependencies: 3274_Install-Awnix
    Tags: aitherzeal, gguf, weights, awnix, wsl2, onboarding
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('128e', '256e', 'v2', 'v3')]
    [string]$Model = '128e',

    [string]$DistroName = 'awnix',
    [string]$ModelDir = '/var/lib/aither/models/aitherzeal-35b',

    [ValidateRange(1, 8)]
    [int]$ParallelJobs = 4,

    [switch]$KeepParts,
    [switch]$DryRun
)

. "$PSScriptRoot/_init.ps1"

function Write-ScriptLog {
    param([string]$Message, [string]$Level = 'Information')
    $mapped = if ($Level -eq 'Success') { 'Information' } else { $Level }
    if (Get-Command Write-AitherLog -ErrorAction SilentlyContinue) {
        Write-AitherLog -Message $Message -Level $mapped -Source '3276_Fetch-AitherZealModel'
    } else {
        Write-Host "[$Level] $Message"
    }
}

$Catalog = @{
    '128e' = @{
        Tag        = 'aitherzeal-35b-v2-128e-ptq1-mote'
        File       = 'AitherZeal-35B-v2-128E-PTQ1_0-MoTE.gguf'
        Bytes      = 19985674272
        Sha256     = '15c9ff240fca1ebaa101db0e1dd1c2770a4a30c1660be2b53095eda1d1391dcd'
        PartCount  = 11
    }
    '256e' = @{
        Tag        = 'aitherzeal-35b-v2-ptq1-mote'
        File       = 'AitherZeal-35B-v2-PTQ1_0-MoTE.gguf'
        Bytes      = 23550832512
        Sha256     = '100ba4d5f1bcc919d419416a03ae137d26d902785e11f52207d28cbfbf97c637'
        PartCount  = 13
    }
    'v2' = @{
        Tag        = 'aitherzeal-35b-v2-ptq1-mote'
        File       = 'AitherZeal-35B-v2-PTQ1_0-MoTE.gguf'
        Bytes      = 23550832512
        Sha256     = '100ba4d5f1bcc919d419416a03ae137d26d902785e11f52207d28cbfbf97c637'
        PartCount  = 13
    }
    'v3' = @{
        Tag        = 'aitherzeal-35b-v3-ptq1-mote'
        File       = 'AitherZeal-35B-v3-PTQ1_0-MoTE.gguf'
        Bytes      = 23550832512
        Sha256     = '11022ceccf08c8683fe437a8c4809d7d927c7fcb1db2dcb1f62c364d2a6c5a9f'
        PartCount  = 13
    }
}

$Spec = $Catalog[$Model]
$ReleaseBase = "https://github.com/Aitherium/aitherkvcache/releases/download/$($Spec.Tag)"

$bashScript = @'
set -euo pipefail

MODEL_DIR="${AZ_MODEL_DIR}"
FILE="${AZ_MODEL_FILE}"
EXPECTED_BYTES="${AZ_EXPECTED_BYTES}"
EXPECTED_SHA="${AZ_EXPECTED_SHA}"
PART_COUNT="${AZ_PART_COUNT}"
RELEASE_BASE="${AZ_RELEASE_BASE}"
JOBS="${AZ_JOBS:-4}"
KEEP_PARTS="${AZ_KEEP_PARTS:-0}"

SUDO=""
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
fi

case "${MODEL_DIR}" in
  /mnt/[a-z]/*|/var/mnt/[a-z]/*)
    echo "WARNING: ${MODEL_DIR} appears to be on a Windows 9p DrvFS mount. Put models on native Linux ext4 (e.g. /var/lib/aither/models) for fast SSD-LRU PLE reads." >&2
    ;;
esac

$SUDO mkdir -p "${MODEL_DIR}"
if [ ! -w "${MODEL_DIR}" ]; then
  $SUDO chown "$(id -u):$(id -g)" "${MODEL_DIR}"
fi
cd "${MODEL_DIR}"

if [ -f "${FILE}" ]; then
  ACTUAL_BYTES="$(stat -c '%s' "${FILE}")"
  if [ "${ACTUAL_BYTES}" = "${EXPECTED_BYTES}" ]; then
    echo "[aitherzeal-fetch] Found ${FILE} (${ACTUAL_BYTES} B) — verifying SHA-256..."
    ACTUAL_SHA="$(sha256sum "${FILE}" | awk '{print $1}')"
    if [ "${ACTUAL_SHA}" = "${EXPECTED_SHA}" ]; then
      echo "[aitherzeal-fetch] Already present and SHA-256 verified: ${MODEL_DIR}/${FILE}"
      exit 0
    fi
    echo "[aitherzeal-fetch] Existing ${FILE} checksum mismatch (${ACTUAL_SHA}); re-fetching." >&2
    rm -f "${FILE}"
  else
    echo "[aitherzeal-fetch] Partial/wrong size ${FILE} (${ACTUAL_BYTES} != ${EXPECTED_BYTES}); removing." >&2
    rm -f "${FILE}"
  fi
fi

# Require >= 2x model size free while parts + reassembled file coexist (unless parts already exist)
AVAIL_BYTES="$(df -PB1 "${MODEL_DIR}" | awk 'NR==2 {print $4}')"
MIN_NEED="$(( EXPECTED_BYTES + 2147483648 ))"
if [ "${AVAIL_BYTES}" -lt "${MIN_NEED}" ]; then
  echo "ERROR: Insufficient free space on ${MODEL_DIR} (avail=${AVAIL_BYTES} B, need at least ${MIN_NEED} B for reassembly)." >&2
  exit 1
fi

echo "[aitherzeal-fetch] Downloading SHA256SUMS.txt from ${RELEASE_BASE}..."
curl -fsSL --retry 4 --retry-delay 2 "${RELEASE_BASE}/SHA256SUMS.txt" -o "SHA256SUMS.${FILE}.txt"

LAST_IDX="$(( PART_COUNT - 1 ))"
PARTS=()
for i in $(seq -w 0 "${LAST_IDX}"); do
  PARTS+=("${FILE}.part${i}")
done

echo "[aitherzeal-fetch] Fetching ${PART_COUNT} parts with ${JOBS} parallel streams..."
printf '%s\n' "${PARTS[@]}" | xargs -P "${JOBS}" -I{} bash -c '
  set -euo pipefail
  part="$1"
  base="$2"
  echo "  -> ${part}"
  curl -fsSL -C - --retry 5 --retry-delay 3 --retry-all-errors "${base}/${part}" -o "${part}"
' _ {} "${RELEASE_BASE}"

echo "[aitherzeal-fetch] Verifying part checksums..."
grep -F "${FILE}.part" "SHA256SUMS.${FILE}.txt" | sha256sum -c -

echo "[aitherzeal-fetch] Reassembling ${FILE}..."
rm -f "${FILE}.tmp"
cat "${PARTS[@]}" > "${FILE}.tmp"

ACTUAL_BYTES="$(stat -c '%s' "${FILE}.tmp")"
if [ "${ACTUAL_BYTES}" != "${EXPECTED_BYTES}" ]; then
  echo "ERROR: Reassembled byte size mismatch: got ${ACTUAL_BYTES}, expected ${EXPECTED_BYTES}" >&2
  rm -f "${FILE}.tmp"
  exit 1
fi

echo "[aitherzeal-fetch] Verifying full-file SHA-256 (${EXPECTED_SHA})..."
ACTUAL_SHA="$(sha256sum "${FILE}.tmp" | awk '{print $1}')"
if [ "${ACTUAL_SHA}" != "${EXPECTED_SHA}" ]; then
  echo "ERROR: Full-file SHA-256 mismatch: got ${ACTUAL_SHA}, expected ${EXPECTED_SHA}" >&2
  rm -f "${FILE}.tmp"
  exit 1
fi

mv -f "${FILE}.tmp" "${FILE}"

if [ "${KEEP_PARTS}" != "1" ]; then
  rm -f "${PARTS[@]}"
fi

echo "[aitherzeal-fetch] Verified ready: ${MODEL_DIR}/${FILE} (${ACTUAL_BYTES} B, sha256=${ACTUAL_SHA})"
'@

try {
    $cleanScript = $bashScript -replace "`r", ''

    if ($DryRun) {
        $target = if ($IsWindows) { "WSL2 distro '$DistroName'" } else { 'local Linux host' }
        Write-ScriptLog "[DRY RUN] Target    : $target"
        Write-ScriptLog "[DRY RUN] Preset    : $Model ($($Spec.File))"
        Write-ScriptLog "[DRY RUN] Release   : $ReleaseBase ($($Spec.PartCount) parts, $($Spec.Bytes) B)"
        Write-ScriptLog "[DRY RUN] SHA-256   : $($Spec.Sha256)"
        Write-ScriptLog "[DRY RUN] Dest path : $ModelDir/$($Spec.File)"
        return
    }

    $targetDesc = if ($IsWindows) { "WSL2 distro '$DistroName':$ModelDir/$($Spec.File)" } else { "$ModelDir/$($Spec.File)" }
    if ($PSCmdlet.ShouldProcess($targetDesc, "download and SHA-256 verify AitherZeal $Model GGUF")) {
        $envPairs = @(
            "AZ_MODEL_DIR=$ModelDir"
            "AZ_MODEL_FILE=$($Spec.File)"
            "AZ_EXPECTED_BYTES=$($Spec.Bytes)"
            "AZ_EXPECTED_SHA=$($Spec.Sha256)"
            "AZ_PART_COUNT=$($Spec.PartCount)"
            "AZ_RELEASE_BASE=$ReleaseBase"
            "AZ_JOBS=$ParallelJobs"
            "AZ_KEEP_PARTS=$(if ($KeepParts) { '1' } else { '0' })"
        )

        if ($IsWindows) {
            $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
            if (-not $wsl) {
                throw "wsl.exe not found. Run 3274_Install-Awnix.ps1 first."
            }
            Write-ScriptLog "Fetching AitherZeal $Model into WSL2 distro '$DistroName' ($ModelDir)..."
            $cleanScript | & $wsl.Source -d $DistroName -- env @envPairs bash -s
            if ($LASTEXITCODE -ne 0) {
                throw "Model fetch inside WSL2 distro '$DistroName' failed with exit code $LASTEXITCODE"
            }
            $uncModel = "\\wsl.localhost\$DistroName" + ("$ModelDir/$($Spec.File)" -replace '/', '\')
            Write-ScriptLog "Model verified: $ModelDir/$($Spec.File)" -Level Success
            Write-ScriptLog "  Windows UNC : $uncModel"
        } else {
            Write-ScriptLog "Fetching AitherZeal $Model into $ModelDir..."
            $cleanScript | & env @envPairs bash -s
            if ($LASTEXITCODE -ne 0) {
                throw "Model fetch failed with exit code $LASTEXITCODE"
            }
            Write-ScriptLog "Model verified: $ModelDir/$($Spec.File)" -Level Success
        }
    }
}
catch {
    Write-ScriptLog "AitherZeal model fetch failed: $_" -Level Error
    throw
}
