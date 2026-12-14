#Requires -Version 7.0

<#
.SYNOPSIS
    Install, dry-run or remove awnix as a WSL distro through the published Windows Goodbye installer.

.DESCRIPTION
    Windows Goodbye (https://goodbyewindows.sh, source https://github.com/Aitherium/windowsgoodbye)
    imports awnix as its own WSL distro: it downloads the prebuilt filesystem from the latest
    release, checks every part against SHA256SUMS, runs `wsl --import` into a folder you own,
    and needs no reboot and no admin. Without AitherZero it is one line in PowerShell:

        irm goodbyewindows.sh | iex        # or the short form: irm a30.run/goodbye | iex

    AitherZero itself bootstraps the same way: irm a30.run/zero | iex

    AitherZero does not carry a copy of that installer. This cmdlet:
      1. fetches the published WindowsGoodbye.ps1 from https://goodbyewindows.sh/WindowsGoodbye.ps1
         (or, with -Ref, from raw GitHub at that branch, tag or commit sha for a pinned run), or
         takes -ScriptPath for an offline copy;
      2. refuses to run it unless it parses with zero errors
         ([System.Management.Automation.Language.Parser]::ParseFile) and declares the expected
         parameters (DistroName, DryRun), so an HTML error page or a truncated download never runs;
      3. runs it in a child powershell process with your switches passed through.

    It is a DRY RUN unless you pass -Execute: without -Execute the installer always receives
    -DryRun, checks everything, prints its plan and changes nothing. A live -Uninstall deletes the
    distro's disk and asks for confirmation unless -Force.

.PARAMETER DistroName
    WSL distro name. Default awnix.

.PARAMETER InstallDir
    Where the distro's virtual disk lives. Default: the installer's own (%LOCALAPPDATA%\awnix\wsl).

.PARAMETER Repo
    GitHub repo whose latest release carries the awnix filesystem. Default: the installer's own.

.PARAMETER WslVersion
    1 or 2. Default: the installer's own (2).

.PARAMETER Uninstall
    Unregister the distro (wsl --unregister, deletes its disk).

.PARAMETER NoLaunch
    Do not open a shell in the distro afterwards.

.PARAMETER Execute
    Consent to change the host. Without it the installer runs with -DryRun.

.PARAMETER Ref
    Fetch the installer from raw GitHub (Aitherium/windowsgoodbye) at this branch, tag or commit
    sha instead of goodbyewindows.sh. A sha pins the exact installer.

.PARAMETER SourceUrl
    Fetch the installer from this URL instead. Default https://goodbyewindows.sh/WindowsGoodbye.ps1.

.PARAMETER ScriptPath
    Use this local copy of WindowsGoodbye.ps1 instead of downloading one.

.PARAMETER Force
    Skip the confirmation for a live -Uninstall.

.PARAMETER PlanOnly
    Fetch and verify, print the child command line, run nothing.

.EXAMPLE
    Invoke-AitherWindowsGoodbye                       # dry run: the plan, nothing changes
    Invoke-AitherWindowsGoodbye -Execute              # install awnix
    Invoke-AitherWindowsGoodbye -DistroName awnix-test -NoLaunch -Execute
    Invoke-AitherWindowsGoodbye -Uninstall -DistroName awnix-test -Execute

.NOTES
    Part of the AitherZero System module; automation script 0858_Install-WindowsGoodbye.ps1.
    Exit status in $LASTEXITCODE: the installer's own (0 ok / dry-run plan, 1 failed),
    1 refused (download or verification failed), 2 could not judge (no powershell to run it).
#>

function Get-AitherWindowsGoodbyeArgs {
    <# PURE: switches -> WindowsGoodbye.ps1 arguments. -DryRun is added unless -Live. #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'an argv array, named like Get-AitherFleetVerbArgs')]
    [CmdletBinding()]
    param(
        [string]$DistroName = 'awnix',
        [string]$InstallDir,
        [string]$Repo,
        [ValidateSet('', '1', '2')][string]$WslVersion = '',
        [switch]$Uninstall,
        [switch]$NoLaunch,
        [switch]$Live
    )
    if ([string]::IsNullOrWhiteSpace($DistroName)) { throw 'DistroName must not be empty' }
    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add('-DistroName'); $out.Add($DistroName)
    if ($InstallDir) { $out.Add('-InstallDir'); $out.Add($InstallDir) }
    if ($Repo) { $out.Add('-Repo'); $out.Add($Repo) }
    if ($WslVersion) { $out.Add('-WslVersion'); $out.Add($WslVersion) }
    if ($Uninstall) { $out.Add('-Uninstall') }
    if ($NoLaunch) { $out.Add('-NoLaunch') }
    if (-not $Live) { $out.Add('-DryRun') }
    return , $out.ToArray()
}

function Get-AitherWindowsGoodbyeSourceUrl {
    <#
    PURE: where to fetch WindowsGoodbye.ps1 from. -SourceUrl wins; -Ref selects raw GitHub at that
    branch, tag or sha; otherwise the canonical https://goodbyewindows.sh/WindowsGoodbye.ps1.
    #>
    [CmdletBinding()]
    param([string]$SourceUrl, [string]$Ref)
    if ($SourceUrl) { return $SourceUrl }
    if ($Ref) {
        if ($Ref -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Ref -match '\.\.|//|/$|\.lock$') {
            throw "Ref '$Ref' is not a branch, tag or commit sha"
        }
        return "https://raw.githubusercontent.com/Aitherium/windowsgoodbye/$Ref/WindowsGoodbye.ps1"
    }
    return 'https://goodbyewindows.sh/WindowsGoodbye.ps1'
}

function Test-AitherWindowsGoodbyeScript {
    <#
    Verify a downloaded WindowsGoodbye.ps1 before it runs: it must parse with zero errors and
    declare the DistroName and DryRun parameters. Returns [pscustomobject]@{ Ok; Reason }.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = "no file at $Path" }
    }
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        (Resolve-Path -LiteralPath $Path).Path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $first = $errors[0]
        return [pscustomobject]@{
            Ok     = $false
            Reason = "parse failed: $($errors.Count) error(s); first at line $($first.Extent.StartLineNumber): $($first.Message)"
        }
    }
    $names = @()
    if ($ast.ParamBlock) { $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) }
    foreach ($need in 'DistroName', 'DryRun') {
        if ($need -notin $names) {
            return [pscustomobject]@{ Ok = $false; Reason = "not the Windows Goodbye installer: no -$need parameter" }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'parsed with 0 errors; DistroName and DryRun declared' }
}

function Invoke-AitherWindowsGoodbye {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [string]$DistroName = 'awnix',
        [string]$InstallDir,
        [string]$Repo,
        [ValidateSet('', '1', '2')][string]$WslVersion = '',
        [switch]$Uninstall,
        [switch]$NoLaunch,
        [switch]$Execute,
        [string]$Ref,
        [string]$SourceUrl,
        [string]$ScriptPath,
        [switch]$Force,
        [switch]$PlanOnly
    )

    $live = $Execute -and -not $WhatIfPreference
    if ($live -and $Uninstall -and -not $Force) {
        $what = "WSL distro '$DistroName'"
        if (-not $PSCmdlet.ShouldContinue("wsl --unregister deletes the disk of $what. Continue?", 'Windows Goodbye uninstall')) {
            Write-Information "[aitherzero] uninstall of $what declined; nothing changed." -InformationAction Continue
            $global:LASTEXITCODE = 1
            return
        }
    }
    $argv = Get-AitherWindowsGoodbyeArgs -DistroName $DistroName -InstallDir $InstallDir -Repo $Repo `
        -WslVersion $WslVersion -Uninstall:$Uninstall -NoLaunch:$NoLaunch -Live:$live

    # 1. Source: a local copy, or a fresh download into a directory of our own.
    $tmpDir = $null
    if ($ScriptPath) {
        $installer = $ScriptPath
    } else {
        $url = Get-AitherWindowsGoodbyeSourceUrl -SourceUrl $SourceUrl -Ref $Ref
        $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("aitherzero-windowsgoodbye-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmpDir | Out-Null
        $installer = Join-Path $tmpDir 'WindowsGoodbye.ps1'
        try {
            Invoke-WebRequest -Uri $url -OutFile $installer -UseBasicParsing -Headers @{ 'User-Agent' = 'aitherzero' }
        } catch {
            Write-Error "download of $url failed: $($_.Exception.Message)" -ErrorAction Continue
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            $global:LASTEXITCODE = 1
            return
        }
        Write-Information "[aitherzero] fetched $url" -InformationAction Continue
    }

    try {
        # 2. Verify before anything runs.
        $check = Test-AitherWindowsGoodbyeScript -Path $installer
        if (-not $check.Ok) {
            Write-Error "refusing to run ${installer}: $($check.Reason)" -ErrorAction Continue
            $global:LASTEXITCODE = 1
            return
        }
        Write-Information "[aitherzero] verified: $($check.Reason)" -InformationAction Continue

        # 3. Run it in its own powershell process (the installer targets Windows PowerShell 5.1+).
        $shell = Get-Command powershell.exe -ErrorAction SilentlyContinue
        if (-not $shell) { $shell = Get-Command pwsh -ErrorAction SilentlyContinue }
        if (-not $shell) {
            Write-Error 'no powershell.exe or pwsh on PATH to run the installer' -ErrorAction Continue
            $global:LASTEXITCODE = 2
            return
        }
        $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer) + $argv
        if ($PlanOnly) {
            Write-Output ("$($shell.Source) " + ($childArgs -join ' '))
            $global:LASTEXITCODE = 0
            return
        }
        $mode = if ($live) { 'LIVE' } else { 'dry run' }
        if (-not $PSCmdlet.ShouldProcess("WSL distro '$DistroName'", "Windows Goodbye ($mode)")) {
            # -WhatIf prints the what-if line above and runs nothing; a declined -Confirm is a refusal.
            $global:LASTEXITCODE = if ($WhatIfPreference) { 0 } else { 1 }
            return
        }
        & $shell.Source @childArgs
        $global:LASTEXITCODE = $LASTEXITCODE
    } finally {
        if ($tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
