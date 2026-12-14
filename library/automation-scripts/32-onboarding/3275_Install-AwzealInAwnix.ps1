#Requires -Version 7.0

<#
.SYNOPSIS
    Install CUDA 12.9 build deps, Rust, and build awzeal-d + CUDA/PLE libraries inside awnix (WSL2 or Linux).
.DESCRIPTION
    Provisions a self-contained native Plane 1 `awzeal-d` build inside the `awnix` WSL2 distro
    (or directly on a Linux host) without modifying the Windows NVIDIA driver:

      1. Verifies NVIDIA GPU passthrough (`nvidia-smi`) and auto-detects compute capability
         (e.g. `8.9` -> `89` for Ada/RTX 40-series, `12.0` -> `120` for Blackwell/RTX 50-series).
      2. Installs only the minimal CUDA compiler + cuBLAS dev packages (`cuda-nvcc`, `cuda-cudart-devel`,
         `libcublas-devel` — never a Linux GPU driver inside WSL2), C/C++ build tools, and Rust.
      3. Clones/updates `Aitherium/awzeal-core` and builds ONLY the exact artifacts required by
         AitherZeal-35B:
           - `build/libawzeal_qwen4_v2.so` (CUDA SM-targeted)
           - `build/libawzeal_ple_cache.so` (C SSD-LRU PLE cache; NOT built by `make cuda`)
           - `rust/awzeal-d` (`zeal-server` release binary `awzeal-d`)
      4. Installs them into `<Prefix>/bin/awzeal-d` and `<Prefix>/out-bonsai/*.so`, writes
         `<Prefix>/SHA256SUMS.txt` and `<Prefix>/BUILD_INFO.json`, and prints both the Linux
         paths and Windows `\\wsl.localhost\<DistroName>\...` UNC grant paths.

    Idempotent: skips rebuilding when the installed binary + libraries already match the
    checked-out commit and requested CUDA_ARCHS (pass `-ForceRebuild` to rebuild anyway).
.PARAMETER DistroName
    WSL2 distro name on Windows (default: 'awnix'). Ignored on native Linux.
.PARAMETER CudaArchs
    CUDA SM architecture list (`'auto'`, `'89'`, `'120'`, `'89 120'`). Default: `'auto'`
    (detected live from `nvidia-smi --query-gpu=compute_cap`).
.PARAMETER RepoUrl
    Git URL for `awzeal-core` (default: 'https://github.com/Aitherium/awzeal-core.git').
.PARAMETER GitRef
    Branch, tag, or commit SHA to build (default: 'main').
.PARAMETER Prefix
    Install prefix inside Linux/awnix (default: '/opt/awzeal').
.PARAMETER SrcDir
    Source checkout path inside Linux/awnix (default: '/var/lib/aither/src/awzeal-core').
.PARAMETER CudaVersion
    CUDA package stream for RHEL 9 / CentOS Stream 9 dnf packages (default: '12-9').
.PARAMETER ForceRebuild
    Force clean rebuild even if `<Prefix>/BUILD_INFO.json` matches the current commit and SM arch.
.PARAMETER DryRun
    Print what would run without mutating the distro.
.EXAMPLE
    ./3275_Install-AwzealInAwnix.ps1 -CudaArchs 89
.EXAMPLE
    ./3275_Install-AwzealInAwnix.ps1 -DistroName awnix -DryRun
.NOTES
    Stage: Onboarding
    Dependencies: 3274_Install-Awnix
    Tags: awzeal, awzeal-d, awnix, wsl2, cuda, onboarding
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$DistroName = 'awnix',
    [string]$CudaArchs = 'auto',
    [string]$RepoUrl = 'https://github.com/Aitherium/awzeal-core.git',
    [string]$GitRef = 'main',
    [string]$Prefix = '/opt/awzeal',
    [string]$SrcDir = '/var/lib/aither/src/awzeal-core',
    [string]$CudaVersion = '12-9',
    [switch]$ForceRebuild,
    [switch]$DryRun
)

. "$PSScriptRoot/_init.ps1"

function Write-ScriptLog {
    param([string]$Message, [string]$Level = 'Information')
    $mapped = if ($Level -eq 'Success') { 'Information' } else { $Level }
    if (Get-Command Write-AitherLog -ErrorAction SilentlyContinue) {
        Write-AitherLog -Message $Message -Level $mapped -Source '3275_Install-AwzealInAwnix'
    } else {
        Write-Host "[$Level] $Message"
    }
}

$bashScript = @'
set -euo pipefail

CUDA_ARCHS_REQ="${AWZEAL_CUDA_ARCHS:-auto}"
REPO_URL="${AWZEAL_REPO_URL:-https://github.com/Aitherium/awzeal-core.git}"
GIT_REF="${AWZEAL_GIT_REF:-main}"
PREFIX="${AWZEAL_PREFIX:-/opt/awzeal}"
SRC_DIR="${AWZEAL_SRC_DIR:-/var/lib/aither/src/awzeal-core}"
CUDA_VER="${AWZEAL_CUDA_VER:-12-9}"
FORCE_REBUILD="${AWZEAL_FORCE_REBUILD:-0}"

export PATH="/usr/local/cuda/bin:$HOME/.cargo/bin:$PATH"

SUDO=""
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
fi

echo "[awzeal-install] Checking GPU visibility..."
if ! command -v nvidia-smi >/dev/null 2>&1; then
  if [ -x /usr/lib/wsl/lib/nvidia-smi ]; then
    export PATH="/usr/lib/wsl/lib:$PATH"
  fi
fi

if ! command -v nvidia-smi >/dev/null 2>&1; then
  echo "ERROR: nvidia-smi not found inside Linux/WSL2. Ensure the Windows NVIDIA driver is installed and WSL2 GPU passthrough is active." >&2
  exit 1
fi

GPU_INFO="$(nvidia-smi --query-gpu=name,compute_cap,memory.total --format=csv,noheader | head -n 1)"
echo "[awzeal-install] Detected GPU: ${GPU_INFO}"

if [ "${CUDA_ARCHS_REQ}" = "auto" ] || [ -z "${CUDA_ARCHS_REQ}" ]; then
  CUDA_ARCHS="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader | tr -d ' .' | sort -u | tr '\n' ' ' | xargs)"
else
  CUDA_ARCHS="$(echo "${CUDA_ARCHS_REQ}" | tr ',;' '  ' | xargs)"
fi

if [ -z "${CUDA_ARCHS}" ]; then
  echo "ERROR: Could not determine CUDA_ARCHS from nvidia-smi. Pass -CudaArchs explicitly (e.g. 89 or 120)." >&2
  exit 1
fi
echo "[awzeal-install] Target CUDA_ARCHS=${CUDA_ARCHS}"

echo "[awzeal-install] Ensuring C/C++ toolchain and minimal CUDA ${CUDA_VER} compiler/cuBLAS packages..."
if command -v dnf >/dev/null 2>&1; then
  NEED_BASE=()
  for cmd_pkg in "gcc:gcc" "g++:gcc-c++" "make:make" "git:git" "curl:curl" "pkg-config:pkgconf-pkg-config"; do
    c="${cmd_pkg%%:*}"
    p="${cmd_pkg#*:}"
    if ! command -v "$c" >/dev/null 2>&1; then
      NEED_BASE+=("$p")
    fi
  done
  if [ "${#NEED_BASE[@]}" -gt 0 ]; then
    $SUDO dnf install -y "${NEED_BASE[@]}" ca-certificates
  fi

  if ! command -v nvcc >/dev/null 2>&1 && [ ! -x /usr/local/cuda/bin/nvcc ]; then
    CUDA_REPO="/etc/yum.repos.d/cuda-rhel9.repo"
    if [ ! -f "$CUDA_REPO" ]; then
      echo "[awzeal-install] Adding NVIDIA CUDA RHEL 9 / CentOS Stream 9 repo (toolkit only, never driver)..."
      $SUDO curl -fsSL "https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64/cuda-rhel9.repo" -o "$CUDA_REPO"
    fi
    $SUDO dnf install -y \
      "cuda-nvcc-${CUDA_VER}" \
      "cuda-cudart-devel-${CUDA_VER}" \
      "libcublas-devel-${CUDA_VER}"
  fi
elif command -v apt-get >/dev/null 2>&1; then
  if ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
    $SUDO apt-get update -y
    $SUDO apt-get install -y build-essential git curl ca-certificates pkg-config
  fi
  if ! command -v nvcc >/dev/null 2>&1 && [ ! -x /usr/local/cuda/bin/nvcc ]; then
    echo "ERROR: nvcc not found on apt-based Linux. Install cuda-nvcc-${CUDA_VER} and libcublas-dev-${CUDA_VER} (no driver inside WSL2), then re-run." >&2
    exit 1
  fi
fi

NVCC_BIN="$(command -v nvcc || ls /usr/local/cuda*/bin/nvcc 2>/dev/null | sort -V | tail -n 1 || true)"
if [ -z "${NVCC_BIN}" ] || [ ! -x "${NVCC_BIN}" ]; then
  echo "ERROR: nvcc not found after CUDA toolkit installation." >&2
  exit 1
fi
CUDA_HOME="$(cd "$(dirname "${NVCC_BIN}")/.." && pwd)"
export PATH="${CUDA_HOME}/bin:${PATH}"
export LD_LIBRARY_PATH="${CUDA_HOME}/lib64:${LD_LIBRARY_PATH:-}"
echo "[awzeal-install] Using nvcc: ${NVCC_BIN} ($(${NVCC_BIN} --version | tail -n 1))"

if ! command -v cargo >/dev/null 2>&1; then
  echo "[awzeal-install] Installing Rust toolchain via rustup (minimal profile)..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
  export PATH="$HOME/.cargo/bin:$PATH"
fi
echo "[awzeal-install] Using cargo: $(cargo --version) / $(rustc --version)"

echo "[awzeal-install] Syncing awzeal-core (${GIT_REF}) in ${SRC_DIR}..."
$SUDO mkdir -p "$(dirname "${SRC_DIR}")" "${PREFIX}/bin" "${PREFIX}/out-bonsai"
if [ ! -w "$(dirname "${SRC_DIR}")" ]; then
  $SUDO chown "$(id -u):$(id -g)" "$(dirname "${SRC_DIR}")"
fi

if [ -d "${SRC_DIR}/.git" ]; then
  git -C "${SRC_DIR}" fetch --tags --prune origin
else
  rm -rf "${SRC_DIR}"
  git clone "${REPO_URL}" "${SRC_DIR}"
fi

git -C "${SRC_DIR}" checkout "${GIT_REF}"
if git -C "${SRC_DIR}" show-ref --verify --quiet "refs/remotes/origin/${GIT_REF}"; then
  git -C "${SRC_DIR}" reset --hard "origin/${GIT_REF}"
fi
COMMIT_SHA="$(git -C "${SRC_DIR}" rev-parse --short=12 HEAD)"
echo "[awzeal-install] Checked out awzeal-core@${COMMIT_SHA}"

NEED_BUILD=1
if [ "${FORCE_REBUILD}" != "1" ] \
   && [ -x "${PREFIX}/bin/awzeal-d" ] \
   && [ -f "${PREFIX}/out-bonsai/libawzeal_qwen4_v2.so" ] \
   && [ -f "${PREFIX}/out-bonsai/libawzeal_ple_cache.so" ] \
   && [ -f "${PREFIX}/BUILD_INFO.json" ]; then
  if grep -q "\"git_commit\": \"${COMMIT_SHA}\"" "${PREFIX}/BUILD_INFO.json" \
     && grep -q "\"cuda_archs\": \"${CUDA_ARCHS}\"" "${PREFIX}/BUILD_INFO.json"; then
    NEED_BUILD=0
    echo "[awzeal-install] Installed artifacts already match ${COMMIT_SHA} (CUDA_ARCHS=${CUDA_ARCHS}) — skipping rebuild."
  fi
fi

if [ "${NEED_BUILD}" -eq 1 ]; then
  cd "${SRC_DIR}"
  echo "[awzeal-install] Building libawzeal_qwen4_v2.so (CUDA_ARCHS=${CUDA_ARCHS}) and libawzeal_ple_cache.so..."
  rm -f build/libawzeal_qwen4_v2.so build/libawzeal_ple_cache.so
  make build/libawzeal_qwen4_v2.so build/libawzeal_ple_cache.so CUDA_ARCHS="${CUDA_ARCHS}" NVCC="${NVCC_BIN}"

  echo "[awzeal-install] Building Rust Plane 1 daemon awzeal-d (release)..."
  cargo build --release --manifest-path rust/awzeal-d/Cargo.toml -p zeal-server

  echo "[awzeal-install] Installing binaries into ${PREFIX}..."
  $SUDO install -d -m 0755 "${PREFIX}/bin" "${PREFIX}/out-bonsai"
  $SUDO install -m 0755 rust/awzeal-d/target/release/awzeal-d "${PREFIX}/bin/awzeal-d"
  $SUDO install -m 0755 build/libawzeal_qwen4_v2.so "${PREFIX}/out-bonsai/libawzeal_qwen4_v2.so"
  $SUDO install -m 0755 build/libawzeal_ple_cache.so "${PREFIX}/out-bonsai/libawzeal_ple_cache.so"
fi

BIN_SHA="$(sha256sum "${PREFIX}/bin/awzeal-d" | awk '{print $1}')"
LIB_SHA="$(sha256sum "${PREFIX}/out-bonsai/libawzeal_qwen4_v2.so" | awk '{print $1}')"
PLE_SHA="$(sha256sum "${PREFIX}/out-bonsai/libawzeal_ple_cache.so" | awk '{print $1}')"

$SUDO sh -c "cat > '${PREFIX}/SHA256SUMS.txt'" <<EOF
${BIN_SHA}  ${PREFIX}/bin/awzeal-d
${LIB_SHA}  ${PREFIX}/out-bonsai/libawzeal_qwen4_v2.so
${PLE_SHA}  ${PREFIX}/out-bonsai/libawzeal_ple_cache.so
EOF

$SUDO sh -c "cat > '${PREFIX}/BUILD_INFO.json'" <<EOF
{
  "git_commit": "${COMMIT_SHA}",
  "git_ref": "${GIT_REF}",
  "cuda_archs": "${CUDA_ARCHS}",
  "cuda_home": "${CUDA_HOME}",
  "bin_path": "${PREFIX}/bin/awzeal-d",
  "lib_path": "${PREFIX}/out-bonsai/libawzeal_qwen4_v2.so",
  "ple_lib_path": "${PREFIX}/out-bonsai/libawzeal_ple_cache.so",
  "sha256": {
    "awzeal-d": "${BIN_SHA}",
    "libawzeal_qwen4_v2.so": "${LIB_SHA}",
    "libawzeal_ple_cache.so": "${PLE_SHA}"
  }
}
EOF

"${PREFIX}/bin/awzeal-d" --version
echo "[awzeal-install] Verified installed artifacts:"
cat "${PREFIX}/SHA256SUMS.txt"
'@

try {
    $cleanScript = $bashScript -replace "`r", ''

    if ($DryRun) {
        $target = if ($IsWindows) { "WSL2 distro '$DistroName'" } else { 'local Linux host' }
        Write-ScriptLog "[DRY RUN] Target: $target"
        Write-ScriptLog "[DRY RUN] Would verify nvidia-smi and resolve CUDA_ARCHS='$CudaArchs'"
        Write-ScriptLog "[DRY RUN] Would install minimal CUDA $CudaVersion toolkit (nvcc/cudart/cublas, no driver) + gcc + rustup if absent"
        Write-ScriptLog "[DRY RUN] Would clone/checkout $RepoUrl ($GitRef) into $SrcDir"
        Write-ScriptLog "[DRY RUN] Would build: make build/libawzeal_qwen4_v2.so build/libawzeal_ple_cache.so CUDA_ARCHS=<resolved>"
        Write-ScriptLog "[DRY RUN] Would build: cargo build --release --manifest-path rust/awzeal-d/Cargo.toml -p zeal-server"
        Write-ScriptLog "[DRY RUN] Would install into $Prefix/bin/awzeal-d and $Prefix/out-bonsai/*.so"
        return
    }

    $targetDesc = if ($IsWindows) { "WSL2 distro '$DistroName'" } else { 'local Linux host' }
    if ($PSCmdlet.ShouldProcess($targetDesc, "install CUDA toolkit deps and build awzeal-d ($GitRef, CUDA_ARCHS=$CudaArchs)")) {
        $envPairs = @(
            "AWZEAL_CUDA_ARCHS=$CudaArchs"
            "AWZEAL_REPO_URL=$RepoUrl"
            "AWZEAL_GIT_REF=$GitRef"
            "AWZEAL_PREFIX=$Prefix"
            "AWZEAL_SRC_DIR=$SrcDir"
            "AWZEAL_CUDA_VER=$CudaVersion"
            "AWZEAL_FORCE_REBUILD=$(if ($ForceRebuild) { '1' } else { '0' })"
        )

        if ($IsWindows) {
            $wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
            if (-not $wsl) {
                throw "wsl.exe not found. Run 3274_Install-Awnix.ps1 first."
            }
            $rawList = (& $wsl.Source -l -q 2>$null | Out-String) -replace "`0", ''
            $distros = @($rawList -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($distros -notcontains $DistroName) {
                throw "WSL2 distro '$DistroName' not found. Run 3274_Install-Awnix.ps1 (or irm goodbyewindows.sh | iex) first."
            }

            Write-ScriptLog "Running awzeal-d build inside WSL2 distro '$DistroName'..."
            $cleanScript | & $wsl.Source -d $DistroName -- env @envPairs bash -s
            if ($LASTEXITCODE -ne 0) {
                throw "awzeal-d build inside WSL2 distro '$DistroName' failed with exit code $LASTEXITCODE"
            }

            $uncPrefix = "\\wsl.localhost\$DistroName" + ($Prefix -replace '/', '\')
            Write-ScriptLog "awzeal-d ready inside '$DistroName'." -Level Success
            Write-ScriptLog "  Linux binary : $Prefix/bin/awzeal-d"
            Write-ScriptLog "  Linux CUDA   : $Prefix/out-bonsai/libawzeal_qwen4_v2.so"
            Write-ScriptLog "  Linux PLE    : $Prefix/out-bonsai/libawzeal_ple_cache.so"
            Write-ScriptLog "  Windows UNC  : $uncPrefix\bin\awzeal-d"
            Write-ScriptLog "  Windows UNC  : $uncPrefix\out-bonsai\libawzeal_qwen4_v2.so"
            Write-ScriptLog "  Windows UNC  : $uncPrefix\out-bonsai\libawzeal_ple_cache.so"
        } else {
            Write-ScriptLog "Running awzeal-d build on local Linux host..."
            $cleanScript | & env @envPairs bash -s
            if ($LASTEXITCODE -ne 0) {
                throw "awzeal-d build failed with exit code $LASTEXITCODE"
            }
            Write-ScriptLog "awzeal-d ready at $Prefix/bin/awzeal-d" -Level Success
        }
    }
}
catch {
    Write-ScriptLog "awzeal-d installation failed: $_" -Level Error
    throw
}
