# Post-job cleanup script for Windows GHES self-hosted runners.
# Removes everything a job can leave behind (workspace, temp files, caches, credentials,
# Docker state) so it is not visible to the next job, while preserving the _tool cache.
#
# Usage: set ACTIONS_RUNNER_HOOK_JOB_COMPLETED in the runner's .env file.
# See: https://docs.github.com/en/enterprise-server@3.22/actions/how-tos/manage-runners/self-hosted-runners/run-scripts
#
# The runner invokes this as: pwsh -command ". '<file>'" (falling back to Windows PowerShell 5.1).
# Keep this file ASCII-only: 5.1 reads BOM-less files as Windows-1252 and fails to parse non-ASCII.
# Failures are counted and logged as warnings. Always exit successfully so cleanup
# failures do not change the workflow result.

$Prefix = "[cleanup-post-job]"
$PreserveDir = "_tool"
$DockerTimeout = 300
$script:Errors = 0

trap {
    Write-Host "::warning::$Prefix Unexpected cleanup error: $_. Data from this job may remain on the runner."
    exit 0
}

function Write-Log([string]$Message) { Write-Host "$Prefix $Message" }
function Write-Warn([string]$Message) { Write-Host "::warning::$Prefix $Message" }
function Write-Fail([string]$Message) { Write-Warn $Message; $script:Errors++ }

# Never follows junctions/symlinks: Windows PowerShell 5.1's Remove-Item -Recurse does, and would
# delete the link target's contents. `rd /s` removes links without traversing them and handles
# read-only files and long paths (via \\?\).
function Remove-PathSafe([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    Write-Log "Removing: $Path"
    if ($item.PSIsContainer) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            cmd /c rd "\\?\$($item.FullName)" 2>$null
        }
        else {
            cmd /c rd /s /q "\\?\$($item.FullName)" 2>$null
        }
    }
    else {
        Remove-Item -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue
    }
    if (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue) {
        Write-Fail "Could not remove: $Path"
    }
}

Write-Log "Starting post-job cleanup as $([Environment]::UserName)..."

# RUNNER_TEMP is <work dir>\_temp, so this follows the runner's configured work directory.
$WorkDir = if ($env:RUNNER_TEMP) { Split-Path -Parent $env:RUNNER_TEMP } else { "" }
$RunnerHome = $env:USERPROFILE

if (-not $WorkDir -or -not [IO.Path]::IsPathRooted($WorkDir) -or $WorkDir -eq [IO.Path]::GetPathRoot($WorkDir) -or
    $WorkDir.TrimEnd('\') -eq "$RunnerHome".TrimEnd('\') -or -not (Test-Path -LiteralPath $WorkDir -PathType Container)) {
    Write-Fail "Refusing to clean work directory '$WorkDir' (RUNNER_TEMP='$env:RUNNER_TEMP'); is this running as a runner hook?"
}
else {
    Write-Log "Cleaning contents of: $WorkDir (preserving $PreserveDir)"
    foreach ($item in Get-ChildItem -LiteralPath $WorkDir -Force) {
        if ($item.Name -eq $PreserveDir) {
            Write-Log "Preserving: $($item.FullName)"
            continue
        }
        Remove-PathSafe $item.FullName
    }
}

# TEMP is per-user, so everything in it can hold job data. Locked files (usually a process the
# job left running) count as failures: the data is still on the runner.
$TempDir = $env:TEMP
if ($TempDir -and (Test-Path -LiteralPath $TempDir)) {
    Write-Log "Cleaning TEMP directory: $TempDir"
    $tempItems = Get-ChildItem -LiteralPath $TempDir -Force -ErrorAction SilentlyContinue -ErrorVariable listErrors
    if ($listErrors) { Write-Fail "Could not fully list TEMP directory: $TempDir" }
    foreach ($item in $tempItems) {
        Remove-PathSafe $item.FullName
    }
}

# Package caches, credential/config files that commonly hold tokens, and global tool installs
# (binaries planted in npm globals land on later jobs' PATH).
$HomeItems = @(
    ".npm", ".nuget", ".cache", ".m2", ".gradle", ".cargo", ".rustup", ".dotnet", ".yarn", ".conda",
    "AppData\Local\NuGet", "AppData\Local\pip", "AppData\Local\npm-cache", "AppData\Local\Yarn",
    ".docker", ".gitconfig", ".git-credentials", ".config\git", ".config\gh", ".config\gcloud", ".config\helm",
    ".npmrc", ".yarnrc", ".yarnrc.yml", ".pypirc", ".netrc", "_netrc", ".aws", ".azure", ".kube", ".gnupg",
    ".terraform.d", ".vault-token",
    "AppData\Roaming\NuGet", "AppData\Roaming\npm", "AppData\Roaming\pip", "AppData\Roaming\GitHub CLI",
    "AppData\Roaming\gcloud", "AppData\Roaming\gnupg", "AppData\Roaming\terraform.rc"
)
if ($RunnerHome -and (Test-Path -LiteralPath $RunnerHome)) {
    Write-Log "Cleaning caches and credentials in $RunnerHome..."
    foreach ($name in $HomeItems) {
        Remove-PathSafe (Join-Path $RunnerHome $name)
    }
    # SSH keys, known_hosts and config left by jobs; keep authorized_keys so admins keep access.
    $SshDir = Join-Path $RunnerHome ".ssh"
    foreach ($item in Get-ChildItem -LiteralPath $SshDir -Force -ErrorAction SilentlyContinue) {
        if ($item.Name -ne "authorized_keys") { Remove-PathSafe $item.FullName }
    }
}
else {
    Write-Fail "USERPROFILE '$RunnerHome' not found; caches and credentials were not cleaned."
}

# Docker: remove every container (running ones are never pruned) and every volume
# (`system prune --volumes` skips named volumes on Docker 23+), then prune the rest.
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Log "Docker not found, skipping."
}
else {
    Write-Log "Cleaning Docker (timeout: ${DockerTimeout}s)..."
    $job = Start-Job -ScriptBlock {
        docker info *> $null
        if ($LASTEXITCODE) { return "unreachable" }
        function Invoke-Docker {
            $out = docker @args 2>&1
            if ($LASTEXITCODE) { throw "docker $args failed (exit $LASTEXITCODE): $out" }
            $out
        }
        $containers = @(Invoke-Docker ps -aq)
        if ($containers) { Invoke-Docker rm -f @containers | Out-Host }
        Invoke-Docker system prune -a --volumes --force | Out-Host
        $volumes = @(Invoke-Docker volume ls -q)
        if ($volumes) { Invoke-Docker volume rm -f @volumes | Out-Host }
        "ok"
    }
    if (-not ($job | Wait-Job -Timeout $DockerTimeout)) {
        Stop-Job -Job $job
        Write-Fail "Docker cleanup timed out after ${DockerTimeout}s."
    }
    else {
        $result = Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable dockerErrors
        if ($result -eq "unreachable") {
            Write-Warn "Docker daemon not reachable by $([Environment]::UserName), skipping Docker cleanup."
        }
        elseif ($job.State -ne "Completed" -or $result -ne "ok") {
            Write-Fail "Docker cleanup failed: $dockerErrors"
        }
    }
    Remove-Job -Job $job -Force
}

if ($script:Errors -gt 0) {
    Write-Warn "Cleanup incomplete: $($script:Errors) problem(s). Data from this job may remain on the runner."
}
else {
    Write-Log "Cleanup complete."
}
exit 0
