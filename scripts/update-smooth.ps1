[CmdletBinding(SupportsShouldProcess)]
param(
    # Directory that contains the Smooth executable to replace.
    [string]$InstallPath,

    # Keep the build separate from the running/installed executable. This avoids
    # Windows file-lock errors while cargo is linking the new executable.
    [string]$BuildTargetDir,

    [string]$ProcessName = 'smooth',

    # Additional arguments passed to the newly started Smooth process.
    [string[]]$StartArguments = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Resolve defaults after param parsing. This works in both Windows PowerShell 5.1
# and PowerShell 7, where automatic variables are not reliable in defaults.
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Definition
if ([string]::IsNullOrWhiteSpace($scriptRoot)) {
    throw 'Could not determine the script directory.'
}
if ([string]::IsNullOrWhiteSpace($InstallPath)) {
    $InstallPath = Join-Path $scriptRoot '..\target\release\smooth.exe'
}
if ([string]::IsNullOrWhiteSpace($BuildTargetDir)) {
    $BuildTargetDir = Join-Path $scriptRoot '..\target\smooth-update-build'
}

$repoRoot = (Resolve-Path (Join-Path $scriptRoot '..')).Path
$installFile = [IO.Path]::GetFullPath($InstallPath)
$buildTarget = [IO.Path]::GetFullPath($BuildTargetDir)
$builtFile = Join-Path $buildTarget 'release\smooth.exe'
$backupDir = Join-Path (Split-Path $installFile -Parent) 'backups'
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupFile = Join-Path $backupDir "smooth-$timestamp.exe"

function Invoke-CargoBuild {
    Write-Host "Building Smooth..."
    Push-Location $repoRoot
    try {
        & cargo build --release --locked -p smooth-shell --target-dir $buildTarget
        if ($LASTEXITCODE -ne 0) {
            throw "cargo build failed with exit code $LASTEXITCODE."
        }
    }
    finally {
        Pop-Location
    }

    if (-not (Test-Path -LiteralPath $builtFile -PathType Leaf)) {
        throw "Build reported success, but the new executable was not found: $builtFile"
    }

    Write-Host "Build succeeded: $builtFile"
}

function Stop-Smooth {
    $processes = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    if ($processes.Count -eq 0) {
        Write-Host "No running $ProcessName process found."
        return
    }

    Write-Host "Stopping $($processes.Count) running $ProcessName process(es)..."
    $processes | Stop-Process -Force

    $deadline = (Get-Date).AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 250
        $remaining = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    } while ($remaining.Count -gt 0 -and (Get-Date) -lt $deadline)

    if ($remaining.Count -gt 0) {
        throw "Could not stop all $ProcessName processes. The old executable was not replaced."
    }
}

function Restore-Backup {
    if (Test-Path -LiteralPath $backupFile -PathType Leaf) {
        Copy-Item -LiteralPath $backupFile -Destination $installFile -Force
        Write-Host "Restored backup: $backupFile"
    }
}

try {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'Cargo.toml') -PathType Leaf)) {
        throw "Cargo.toml was not found at $repoRoot."
    }

    Invoke-CargoBuild

    # Validate that the produced binary can start and report its version before
    # touching the currently installed copy.
    & $builtFile --version
    if ($LASTEXITCODE -ne 0) {
        throw "The new executable failed its --version check (exit code $LASTEXITCODE)."
    }
    Write-Host "New executable passed the version check."

    Stop-Smooth

    if (Test-Path -LiteralPath $installFile -PathType Leaf) {
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        Copy-Item -LiteralPath $installFile -Destination $backupFile -Force
        Write-Host "Backed up old executable: $backupFile"
    }
    else {
        Write-Host "No old executable found at $installFile; deployment will create it."
    }

    Copy-Item -LiteralPath $builtFile -Destination $installFile -Force
    Write-Host "Installed new executable: $installFile"

    Write-Host "Starting Smooth..."
    $started = Start-Process -FilePath $installFile -ArgumentList $StartArguments -WorkingDirectory (Split-Path $installFile -Parent) -PassThru
    Start-Sleep -Seconds 2
    if ($started.HasExited) {
        throw "The new Smooth process exited immediately with code $($started.ExitCode)."
    }
    Write-Host 'Smooth was updated and restarted successfully.'
}
catch {
    Write-Error $_
    if (Test-Path -LiteralPath $backupFile -PathType Leaf) {
        try {
            Stop-Smooth
            Restore-Backup
            Start-Process -FilePath $installFile -ArgumentList $StartArguments -WorkingDirectory (Split-Path $installFile -Parent)
            Write-Warning 'The update failed; the previous executable was restored and restarted.'
        }
        catch {
            Write-Error "Automatic rollback failed: $_"
        }
    }
    exit 1
}
