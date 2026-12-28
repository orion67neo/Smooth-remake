[CmdletBinding()]
param(
    # GitHub repository in owner/name form.
    [string]$Repository = 'fursonek/smooth',

    # Branch or commit to build. Defaults to the current branch's latest remote run.
    [string]$Branch = 'main',

    # Where Smooth should be installed. Defaults to the current script folder's parent.
    [string]$InstallPath,

    [string]$ProcessName = 'smooth',
    [string[]]$StartArguments = @(),

    # Polling interval for GitHub Actions.
    [int]$PollSeconds = 10,

    # GitHub API calls do not require a token for a public repository.
    [string]$GitHubToken
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Definition
if ([string]::IsNullOrWhiteSpace($scriptRoot)) { throw 'Could not determine the script directory.' }
if ([string]::IsNullOrWhiteSpace($InstallPath)) {
    $InstallPath = Join-Path $scriptRoot '..\target\release\smooth.exe'
}
$installFile = [IO.Path]::GetFullPath($InstallPath)
$installDir = Split-Path $installFile -Parent
$backupDir = Join-Path $installDir 'backups'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("smooth-update-" + [guid]::NewGuid().ToString('N'))
$artifactZip = Join-Path $tempRoot 'smooth-x64.zip'
$downloadedFile = Join-Path $tempRoot 'smooth.exe'
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupFile = Join-Path $backupDir "smooth-$timestamp.exe"
$headers = @{ Accept = 'application/vnd.github+json'; 'User-Agent' = 'smooth-update-script' }
if (-not [string]::IsNullOrWhiteSpace($GitHubToken)) { $headers.Authorization = "Bearer $GitHubToken" }

function Invoke-GitHubJson([string]$Uri) {
    Invoke-RestMethod -Uri $Uri -Headers $headers -Method Get
}

function Stop-Smooth {
    $processes = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    if ($processes.Count -eq 0) { return }
    $processes | Stop-Process -Force
    $deadline = (Get-Date).AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 250
        $remaining = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    } while ($remaining.Count -gt 0 -and (Get-Date) -lt $deadline)
    if ($remaining.Count -gt 0) { throw "Could not stop all $ProcessName processes." }
}

function Restore-Backup {
    if (Test-Path -LiteralPath $backupFile -PathType Leaf) {
        Copy-Item -LiteralPath $backupFile -Destination $installFile -Force
        Start-Process -FilePath $installFile -ArgumentList $StartArguments -WorkingDirectory $installDir
        Write-Warning "Previous Smooth executable restored: $backupFile"
    }
}

function Get-LatestSuccessfulRun {
    $runsUri = "https://api.github.com/repos/$Repository/actions/workflows/$($workflow.id)/runs?branch=$Branch&event=push&per_page=1"
    $run = @((Invoke-GitHubJson $runsUri).workflow_runs) | Select-Object -First 1
    if ($null -eq $run) { throw "No remote build was found for branch '$Branch'. Push the changes first." }

    $deadline = (Get-Date).AddMinutes(30)
    while ($run.status -ne 'completed' -and (Get-Date) -lt $deadline) {
        Write-Host "Remote build #$($run.run_number) is $($run.status); waiting $PollSeconds seconds..."
        Start-Sleep -Seconds $PollSeconds
        $run = @((Invoke-GitHubJson $runsUri).workflow_runs) | Select-Object -First 1
    }

    if ($run.status -ne 'completed') { throw 'Timed out waiting for the remote build.' }
    if ($run.conclusion -ne 'success') {
        throw "Remote build #$($run.run_number) finished with '$($run.conclusion)'. Existing Smooth was left unchanged."
    }
    return $run
}

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

    Write-Host "Finding the latest GitHub Actions build for $Repository/$Branch..."
    $workflow = Invoke-GitHubJson "https://api.github.com/repos/$Repository/actions/workflows/smooth-build.yml"
    $run = Get-LatestSuccessfulRun

    Write-Host "Using successful run #$($run.run_number) ($($run.head_sha.Substring(0, 7)))."
    $artifacts = Invoke-GitHubJson "https://api.github.com/repos/$Repository/actions/runs/$($run.id)/artifacts"
    $artifact = @($artifacts.artifacts | Where-Object { $_.name -eq 'smooth-x64' -and -not $_.expired }) | Select-Object -First 1
    if ($null -eq $artifact) { throw 'The successful run has no usable smooth-x64 artifact.' }

    Write-Host 'Downloading the remote executable...'
    Invoke-WebRequest -Uri $artifact.archive_download_url -Headers $headers -OutFile $artifactZip -UseBasicParsing
    Expand-Archive -LiteralPath $artifactZip -DestinationPath $tempRoot -Force
    if (-not (Test-Path -LiteralPath $downloadedFile -PathType Leaf)) { throw "Artifact did not contain smooth.exe." }

    & $downloadedFile --version | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'The downloaded executable failed its version check.' }

    Stop-Smooth
    if (Test-Path -LiteralPath $installFile -PathType Leaf) {
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        Copy-Item -LiteralPath $installFile -Destination $backupFile -Force
        Write-Host "Backed up old executable: $backupFile"
    }

    Copy-Item -LiteralPath $downloadedFile -Destination $installFile -Force
    $started = Start-Process -FilePath $installFile -ArgumentList $StartArguments -WorkingDirectory $installDir -PassThru
    Start-Sleep -Seconds 2
    if ($started.HasExited) { throw "New Smooth exited immediately with code $($started.ExitCode)." }
    Write-Host 'Smooth updated and restarted successfully.'
}
catch {
    Write-Error $_
    if (Test-Path -LiteralPath $backupFile -PathType Leaf) {
        try { Stop-Smooth; Restore-Backup } catch { Write-Error "Automatic rollback failed: $_" }
    }
    exit 1
}
finally {
    if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
