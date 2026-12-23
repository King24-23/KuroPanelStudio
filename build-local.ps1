<#
.SYNOPSIS
    Builds KuroPanel Studio and its Windows Setup exe from a fresh clone, in one command.

.DESCRIPTION
    Run this from the repository root on Windows:

        powershell -ExecutionPolicy Bypass -File .\build-local.ps1

    It checks the machine, creates .venv, installs the requirements, applies the
    two local patches if they are not applied yet, runs build_windows.ps1 and
    build_installer.ps1, and prints the path of the finished Setup exe.

    Safe to re-run: an existing .venv is reused, an already applied patch is
    skipped, and a finished installer is rebuilt in place.

.PARAMETER Version
    Version to stamp into the build. Default 0.2.33.

.PARAMETER ForceRecreateVenv
    Delete .venv and create it again from scratch.

.PARAMETER FullRequirements
    Install requirements.txt (adds Ultralytics/PyTorch, ~3 GB) instead of the
    release set. Only needed if you also want to train or export models; the
    packaged app runs on the bundled ONNX files.

.PARAMETER Yes
    Do not ask before installing Inno Setup with winget.

.EXAMPLE
    .\build-local.ps1

.EXAMPLE
    .\build-local.ps1 -Version 0.2.33 -Yes
#>
[CmdletBinding()]
param(
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string]$Version = "0.2.33",
    [switch]$ForceRecreateVenv,
    [switch]$FullRequirements,
    [switch]$Yes
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version 2.0

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$installerName = "KuroPanelStudio-Setup-$Version-Windows-x64.exe"
$outputDir = Join-Path $root "local-builds\KuroPanelStudio-v$Version"
$installerPath = Join-Path $outputDir $installerName

function Write-Step {
    param([string]$Text)
    Write-Host ""
    Write-Host "== $Text" -ForegroundColor Cyan
}

function Write-Plan {
    Write-Host "KuroPanel Studio local build, version $Version" -ForegroundColor Green
    Write-Host ""
    Write-Host "This will, in order:"
    Write-Host "  1. Check the clone, Python, git and Inno Setup        (seconds)"
    Write-Host "  2. Create .venv and install the requirements          (3-6 min the first time, seconds after that)"
    Write-Host "  3. Apply the two patches if they are not applied yet  (seconds)"
    Write-Host "  4. PyInstaller build                                  (5-10 min)"
    Write-Host "  5. Inno Setup, which produces the Setup exe           (1-2 min)"
    Write-Host ""
    Write-Host "Expect 10 to 20 minutes on the first run. Nothing is wrong if a step" -ForegroundColor Yellow
    Write-Host "sits quiet for several minutes: pip and PyInstaller print little while" -ForegroundColor Yellow
    Write-Host "they work. Every step prints a line when it starts and when it is done." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "The build writes into .venv, build, dist and local-builds; nothing else in the clone changes."
    Write-Host ""
}

Write-Plan

function Write-Ok {
    param([string]$Text)
    Write-Host "   $Text" -ForegroundColor DarkGray
}

# --------------------------------------------------------------------------
# 1. Preflight: are we in a complete clone?
# --------------------------------------------------------------------------
Write-Step "Checking the repository"

if (-not (Test-Path -LiteralPath (Join-Path $root "build_windows.ps1"))) {
    throw "build_windows.ps1 was not found next to this script. Run build-local.ps1 from the repository root."
}
foreach ($required in @("build_installer.ps1", "requirements-release.txt", "ManhuaSuiteEditor.spec", "installer\KuroPanelStudio.iss", "assets\build_version.json", "assets\windows_version_info.txt")) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $required))) {
        throw "The clone looks incomplete: '$required' is missing. Delete the folder and clone the repository again."
    }
}
Write-Ok "Repository root: $root"

# The models are Git LFS files. A clone made without git-lfs leaves 130-byte
# pointer files behind, and PyInstaller would happily package those.
$lama = Join-Path $root "Models\lama.onnx"
if (Test-Path -LiteralPath $lama) {
    $lamaSize = (Get-Item -LiteralPath $lama).Length
    if ($lamaSize -lt 1MB) {
        throw "Models\lama.onnx is $lamaSize bytes, so the Git LFS models were never downloaded. Run 'git lfs install' and 'git lfs pull' in '$root', then run this script again."
    }
}
else {
    throw "Models\lama.onnx is missing. Run 'git lfs install' and 'git lfs pull' in '$root', then run this script again."
}
Write-Ok "Git LFS models present"

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw "git is not installed or not on PATH. Install it from https://git-scm.com/download/win and run this script again."
}
git -C $root rev-parse --git-dir *> $null
if ($LASTEXITCODE -ne 0) {
    throw "'$root' is not a git working tree, so the patches cannot be applied. Clone the repository with git instead of downloading a ZIP."
}
Write-Ok "git $(git --version)"

# --------------------------------------------------------------------------
# 2. Python 3.11 or newer
# --------------------------------------------------------------------------
Write-Step "Checking Python"

$pythonProbes = @(
    @{ Exe = "py"; Args = @("-3.13") },
    @{ Exe = "py"; Args = @("-3.12") },
    @{ Exe = "py"; Args = @("-3.11") },
    @{ Exe = "py"; Args = @("-3") },
    @{ Exe = "python"; Args = @() },
    @{ Exe = "python3"; Args = @() }
)
$python = $null
foreach ($probe in $pythonProbes) {
    if (-not (Get-Command $probe.Exe -ErrorAction SilentlyContinue)) { continue }
    $probeArgs = $probe.Args + @("-c", 'import sys; print("%d.%d" % sys.version_info[:2])')
    $reported = $null
    try { $reported = & $probe.Exe @probeArgs 2>$null } catch { continue }
    if ($LASTEXITCODE -ne 0 -or -not $reported) { continue }
    $reported = "$reported".Trim()
    if ($reported -notmatch '^(\d+)\.(\d+)$') { continue }
    if ([int]$Matches[1] -eq 3 -and [int]$Matches[2] -ge 11) {
        $python = @{ Exe = $probe.Exe; Args = $probe.Args; Version = $reported }
        break
    }
}
if (-not $python) {
    throw "Python 3.11 or newer was not found. Install it from https://www.python.org/downloads/windows/ (tick 'Add python.exe to PATH'), then open a new terminal and run this script again."
}
Write-Ok "Python $($python.Version) ($($python.Exe) $($python.Args -join ' '))"

# --------------------------------------------------------------------------
# 3. Virtual environment and requirements
# --------------------------------------------------------------------------
Write-Step "Preparing .venv"

$venvDir = Join-Path $root ".venv"
$venvPython = Join-Path $venvDir "Scripts\python.exe"

if ($ForceRecreateVenv -and (Test-Path -LiteralPath $venvDir)) {
    Write-Ok "Removing the existing .venv"
    Remove-Item -LiteralPath $venvDir -Recurse -Force
}
if (-not (Test-Path -LiteralPath $venvPython)) {
    if (Test-Path -LiteralPath $venvDir) {
        throw "The .venv folder exists but has no Scripts\python.exe, so it is broken. Run this script again with -ForceRecreateVenv."
    }
    $venvArgs = $python.Args + @("-m", "venv", $venvDir)
    & $python.Exe @venvArgs
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $venvPython)) {
        throw "Could not create the virtual environment at '$venvDir'."
    }
    Write-Ok "Created .venv"
}
else {
    Write-Ok "Reusing the existing .venv"
}

$requirements = if ($FullRequirements) { "requirements.txt" } else { "requirements-release.txt" }
Write-Step "Installing $requirements (this takes a few minutes the first time)"

& $venvPython -m pip install --upgrade pip --quiet
if ($LASTEXITCODE -ne 0) { throw "Could not upgrade pip in .venv." }
& $venvPython -m pip install -r (Join-Path $root $requirements)
if ($LASTEXITCODE -ne 0) {
    throw "Installing $requirements failed. Scroll up for the package that pip could not install, fix it (a network or disk-space problem is the usual cause) and run this script again."
}
& $venvPython -m pip install pyinstaller
if ($LASTEXITCODE -ne 0) { throw "Could not install PyInstaller in .venv." }

& $venvPython -c "import PySide6, onnxruntime, psd_tools, pyphen"
if ($LASTEXITCODE -ne 0) { throw "The virtual environment is missing a package the build needs. Delete .venv, run this script again with -ForceRecreateVenv, and read the pip output." }
Write-Ok "Dependencies ready"

# --------------------------------------------------------------------------
# 4. Inno Setup 6
# --------------------------------------------------------------------------
Write-Step "Checking Inno Setup 6"

function Find-InnoCompiler {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\Inno Setup 6\ISCC.exe"),
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe"
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

$iscc = Find-InnoCompiler
if (-not $iscc) {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) {
        throw "Inno Setup 6 is required to build the installer and winget is not available. Install it from https://jrsoftware.org/isdl.php (Inno Setup 6, default options), then run this script again."
    }
    $agreed = [bool]$Yes
    if (-not $agreed) {
        Write-Host "   Inno Setup 6 is not installed. It is needed to turn the build into a Setup exe." -ForegroundColor Yellow
        $answer = ""
        try { $answer = Read-Host "   Install Inno Setup 6 now with winget? [y/N]" } catch { $answer = "" }
        $agreed = $answer -match '^(y|yes|s|si|sí)$'
    }
    if (-not $agreed) {
        throw "Inno Setup 6 is required. Install it from https://jrsoftware.org/isdl.php or run this script again with -Yes to let winget install it."
    }
    & winget install --id JRSoftware.InnoSetup --exact --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) {
        throw "winget could not install Inno Setup 6 (exit code $LASTEXITCODE). Install it from https://jrsoftware.org/isdl.php and run this script again."
    }
    $iscc = Find-InnoCompiler
    if (-not $iscc) {
        throw "Inno Setup 6 was installed but ISCC.exe is not in the usual folder yet. Open a new PowerShell window and run this script again; if it still fails, reinstall Inno Setup 6 from https://jrsoftware.org/isdl.php with the default options."
    }
}
Write-Ok "ISCC: $iscc"

# --------------------------------------------------------------------------
# 5. Patches
# --------------------------------------------------------------------------
Write-Step "Applying the local patches"

$patchNames = @(
    "kuropanel-restructure.patch",
    "kuropanel-cleaning-final.patch"
)

function Resolve-PatchPath {
    param([string]$Name)
    $candidates = @(
        (Join-Path $root "patches\$Name"),
        (Join-Path $root $Name),
        (Join-Path $root ".github\patches\$Name")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

foreach ($name in $patchNames) {
    $patchPath = Resolve-PatchPath -Name $name
    if (-not $patchPath) {
        throw "Patch '$name' was not found. Put it in the 'patches' folder at the repository root (or at the root itself) and run this script again. Looked in: patches\$name, $name, .github\patches\$name."
    }

    git -C $root apply --reverse --check $patchPath *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "$name is already applied"
        continue
    }

    $probe = git -C $root apply --check $patchPath 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host $probe
        throw "$name does not apply to this working tree. The tree may be modified, or the patch was made against a different commit. Restore it with 'git stash' or 'git checkout -- .' inside $root, then run this script again."
    }

    git -C $root apply $patchPath
    if ($LASTEXITCODE -ne 0) { throw "git apply failed for $name." }
    Write-Ok "$name applied"
}

# --------------------------------------------------------------------------
# 6. Build
# --------------------------------------------------------------------------
Write-Step "Building the application (PyInstaller, this is the slow part)"

$buildApp = Join-Path $root "build_windows.ps1"
try {
    & $buildApp -Version $Version -LocalOnly
}
catch {
    throw "The application build failed: $($_.Exception.Message)"
}
if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    throw "build_windows.ps1 finished with exit code $LASTEXITCODE."
}
$appExe = Join-Path $root "dist\KuroPanelStudio\KuroPanelStudio.exe"
if (-not (Test-Path -LiteralPath $appExe)) {
    throw "build_windows.ps1 reported success but '$appExe' is missing. Delete the 'build' and 'dist' folders and run this script again."
}
Write-Ok "Built $appExe"

Write-Step "Building the Setup exe (Inno Setup)"

$buildInstaller = Join-Path $root "build_installer.ps1"
try {
    & $buildInstaller -Version $Version -LocalOnly
}
catch {
    throw "The installer build failed: $($_.Exception.Message)"
}
if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    throw "build_installer.ps1 finished with exit code $LASTEXITCODE."
}
if (-not (Test-Path -LiteralPath $installerPath)) {
    throw "The installer build reported success but '$installerPath' is missing."
}

# --------------------------------------------------------------------------
# 7. Result
# --------------------------------------------------------------------------
$hash = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash
$sizeMb = [math]::Round((Get-Item -LiteralPath $installerPath).Length / 1MB, 1)

Write-Host ""
Write-Host "Done. KuroPanel Studio $Version is ready." -ForegroundColor Green
Write-Host ""
Write-Host "Installer: $installerPath"
Write-Host "Size:      $sizeMb MB"
Write-Host "SHA256:    $hash"
Write-Host ""
Write-Host "Double-click that file to install. The other files in the same folder are the checksum, the notes and the build info."
