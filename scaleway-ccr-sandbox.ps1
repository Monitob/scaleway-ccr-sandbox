#requires -Version 7.0
<#
.SYNOPSIS
    scaleway-ccr-sandbox - Launch Claude Code inside an OpenSandbox sandbox configured for z.ai
    through Scaleway's OpenAI-compatible API.

.DESCRIPTION
    Native Windows PowerShell adaptation of the original Bash wrapper.
    
    Part of the scaleway-ccr-sandbox project.

    It:
      1. Validates OpenSandbox, Podman, the sandbox image, and configuration.
      2. Starts opensandbox-server when port 8080 is offline.
      3. Creates an isolated sandbox.
      4. Copies Claude/CCR configuration and the current project.
      5. Configures OPENAI_BASE_URL and OPENAI_API_KEY.
      6. Optionally installs Go in the sandbox.
      7. Launches `ccr code`.
      8. Optionally snapshots /workspace to Scaleway Object Storage.
      9. Cleans up the sandbox and server.

.PARAMETER CcrArguments
    Arguments forwarded to `ccr code`.

.ENVIRONMENT
    SCW_GO_ENABLED - Set to "true" or "1" to install Go in the sandbox.
    SCW_GO_VERSION - Go version to install (default: "latest").
                     Examples: "1.22.0", "1.21.5", "latest"
    SCW_GEN_SECRET_KEY - z.ai API secret key (falls back to ZAI_API_KEY).
    SCW_GEN_BASE_URL - z.ai API base URL (falls back to ZAI_API_ENDPOINT).
    SCW_BUCKET - Bucket name for snapshot uploads.
    SCW_BUCKET_ID - Alternative bucket name for snapshot uploads.
    SCW_REGION - Scaleway region for snapshots (default: "fr-par").
    SCW_OS_WORKINGSPACE - Workspace prefix for organized S3 paths.
    SCW_PERSISTENT_WORKSPACE - Set to "true" for persistent workspace.
    SCW_PERSISTENT_WORKSPACE_PATH - Custom path for persistent workspace.
    ZAI_SNAPSHOT - Set to "true" to snapshot workspace on exit.
    ZAI_RESTORE_SNAPSHOT - Snapshot name or "latest" to restore on start.
    ZAI_AUTO_SYNC - Set to "true" to enable auto-sync.
    ZAI_SESSION_LOG_PATH - Path for session logging.
    SCW_INIT_SCRIPT - Path to custom init script.
    SCW_GIT_BRANCH - Git branch to checkout/create.
    SCW_GIT_CREATE_BRANCH - Set to "true" to create branch if not exists.

.EXAMPLE
    .\scaleway-ccr-sandbox.ps1

.EXAMPLE
    .\scaleway-ccr-sandbox.ps1 --dangerously-skip-permissions

.EXAMPLE
    $env:ZAI_SNAPSHOT = "true"
    $env:SCW_BUCKET = "my-backup-bucket"
    .\scaleway-ccr-sandbox.ps1

.PREREQUISITES
    - Windows 11
    - PowerShell 7+
    - Podman Desktop / Podman Machine
    - OpenSandbox CLI and opensandbox-server in PATH
    - claude-code-sandbox:latest image
    - Optional: Python + boto3 for snapshot upload
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$CcrArguments
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

$ServerPort = 8080
$ServerHostName = "127.0.0.1"
$SandboxImage = "claude-code-sandbox:latest"

$HostProject = (Get-Location).Path
$env:OPENSANDBOX_HOST_PROJECT = $HostProject

$LaunchedByMe = $false
$SandboxId = $null
$ContainerName = $null
$OpenSandboxProcess = $null

$HomeDirectory = $HOME
$SandboxLog = Join-Path $HomeDirectory ".sandbox.log"
$SandboxErrorLog = Join-Path $HomeDirectory ".sandbox-error.log"
$SandboxCreateError = Join-Path $HomeDirectory ".sandbox-create.err"
$OpenSandboxPolicy = Join-Path $HomeDirectory ".opensandbox\policies\claude-egress.json"

# New: Workspace naming and organization
$WorkspaceName = if ([string]::IsNullOrWhiteSpace($env:SCW_OS_WORKINGSPACE)) {
    Split-Path -Leaf $HostProject
} else {
    $env:SCW_OS_WORKINGSPACE.TrimEnd('/') + '/' + (Split-Path -Leaf $HostProject)
}

# New: Persistent workspace support
$PersistentWorkspacePath = if (-not [string]::IsNullOrWhiteSpace($env:SCW_PERSISTENT_WORKSPACE_PATH)) {
    $env:SCW_PERSISTENT_WORKSPACE_PATH
} else {
    Join-Path $HomeDirectory ".opensandbox\workspaces\$WorkspaceName"
}
$UsePersistentWorkspace = $env:SCW_PERSISTENT_WORKSPACE -eq "true" -or $env:SCW_PERSISTENT_WORKSPACE -eq "1"

# New: Restore snapshot support
$RestoreSnapshot = $env:ZAI_RESTORE_SNAPSHOT
$RestoreSnapshotPath = $env:ZAI_RESTORE_SNAPSHOT_PATH

# New: Auto-sync support
$AutoSync = $env:ZAI_AUTO_SYNC -eq "true" -or $env:ZAI_AUTO_SYNC -eq "1"

# New: Session logging
$SessionLogPath = $env:ZAI_SESSION_LOG_PATH
$EnableSessionLog = -not [string]::IsNullOrWhiteSpace($SessionLogPath)

# New: Custom init script
$CustomInitScript = $env:SCW_INIT_SCRIPT

# New: Git branch configuration
$GitBranch = $env:SCW_GIT_BRANCH
$GitCreateBranch = $env:SCW_GIT_CREATE_BRANCH -eq "true" -or $env:SCW_GIT_CREATE_BRANCH -eq "1"

# New: Go installation configuration
$GoEnabled = $env:SCW_GO_ENABLED -eq "true" -or $env:SCW_GO_ENABLED -eq "1"
$GoVersion = if ([string]::IsNullOrWhiteSpace($env:SCW_GO_VERSION)) {
    "latest"
} else {
    $env:SCW_GO_VERSION
}

$ZaiKey = if ([string]::IsNullOrWhiteSpace($env:SCW_GEN_SECRET_KEY)) {
    $env:ZAI_API_KEY
}
else {
    $env:SCW_GEN_SECRET_KEY
}

$ZaiEndpoint = if ([string]::IsNullOrWhiteSpace($env:SCW_GEN_BASE_URL)) {
    if ([string]::IsNullOrWhiteSpace($env:ZAI_API_ENDPOINT)) {
        "https://api.scaleway.ai/9b60f1cc-ed1d-4c26-b06c-9539c4108f87/v1"
    }
    else {
        $env:ZAI_API_ENDPOINT
    }
}
else {
    $env:SCW_GEN_BASE_URL
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Write-Step {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host $Message
}

function Test-CommandExists {
    param([Parameter(Mandatory)][string]$Name)

    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Assert-CommandExists {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$InstallHint
    )

    if (-not (Test-CommandExists -Name $Name)) {
        throw "Command '$Name' was not found. $InstallHint"
    }
}

function Test-TcpPort {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMilliseconds = 500
    )

    $client = [System.Net.Sockets.TcpClient]::new()

    try {
        $task = $client.ConnectAsync($ComputerName, $Port)

        if (-not $task.Wait($TimeoutMilliseconds)) {
            return $false
        }

        return $client.Connected
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter()][string[]]$Arguments = @(),
        [switch]$IgnoreExitCode
    )

    & $Command @Arguments
    $exitCode = $LASTEXITCODE

    if (-not $IgnoreExitCode -and $exitCode -ne 0) {
        throw "'$Command $($Arguments -join ' ')' failed with exit code $exitCode."
    }
}

function Get-ContainerState {
    param([Parameter(Mandatory)][string]$Id)

    try {
        $jsonText = (& osb sandbox get $Id -o json 2>$null) -join [Environment]::NewLine

        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($jsonText)) {
            return $null
        }

        $sandbox = $jsonText | ConvertFrom-Json
        return $sandbox.status.state
    }
    catch {
        return $null
    }
}

function Copy-DirectoryToContainer {
    param(
        [Parameter(Mandatory)][string]$SourceDirectory,
        [Parameter(Mandatory)][string]$Destination
    )

    if (-not (Test-Path -LiteralPath $SourceDirectory)) {
        return
    }

    # "\." copies the directory contents, including hidden files, rather than
    # creating an extra parent directory inside the destination.
    $source = Join-Path $SourceDirectory "."
    Invoke-NativeCommand -Command "podman" -Arguments @("cp", $source, $Destination)
}

function Get-PythonInvocation {
    if (Test-CommandExists -Name "python") {
        return @{
            Command = "python"
            PrefixArguments = @()
        }
    }

    if (Test-CommandExists -Name "py") {
        return @{
            Command = "py"
            PrefixArguments = @("-3")
        }
    }

    return $null
}

function Save-ZaiWorkspaceSnapshot {
    param(
        [Parameter(Mandatory)][string]$CurrentContainerName,
        [Parameter(Mandatory)][string]$CurrentHostProject
    )

    $bucket = if ([string]::IsNullOrWhiteSpace($env:SCW_BUCKET_ID)) {
        $env:SCW_BUCKET
    }
    else {
        $env:SCW_BUCKET_ID
    }

    $region = if ([string]::IsNullOrWhiteSpace($env:SCW_REGION)) {
        "fr-par"
    }
    else {
        $env:SCW_REGION
    }

    if ([string]::IsNullOrWhiteSpace($bucket)) {
        Write-Warning "SCW_BUCKET_ID is not set. Snapshot upload skipped."
        return
    }

    $accessKey = if (-not [string]::IsNullOrWhiteSpace($env:SCW_OS_ACCESS_KEY)) {
        $env:SCW_OS_ACCESS_KEY
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:SCW_ACCESS_KEY)) {
        $env:SCW_ACCESS_KEY
    }
    else {
        $env:AWS_ACCESS_KEY_ID
    }

    $secretKey = if (-not [string]::IsNullOrWhiteSpace($env:SCW_OS_SECRET_KEY)) {
        $env:SCW_OS_SECRET_KEY
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:SCW_SECRET_KEY)) {
        $env:SCW_SECRET_KEY
    }
    else {
        $env:AWS_SECRET_ACCESS_KEY
    }

    if ([string]::IsNullOrWhiteSpace($accessKey) -or
        [string]::IsNullOrWhiteSpace($secretKey)) {
        Write-Warning "SCW_OS_ACCESS_KEY / SCW_OS_SECRET_KEY are not set. Snapshot upload skipped."
        return
    }

    $python = Get-PythonInvocation

    if ($null -eq $python) {
        Write-Warning "Python was not found. Snapshot upload requires Python and boto3."
        return
    }

    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $projectName = Split-Path -Leaf $CurrentHostProject

    if ([string]::IsNullOrWhiteSpace($projectName)) {
        $projectName = "workspace"
    }

    # New: Use SCW_OS_WORKINGSPACE for organized S3 path structure
    $workspacePrefix = if ([string]::IsNullOrWhiteSpace($env:SCW_OS_WORKINGSPACE)) {
        $projectName
    } else {
        $env:SCW_OS_WORKINGSPACE.TrimEnd('/')
    }

    $archiveName = "snapshot-$projectName-$timestamp.tar.gz"
    # New: Organize snapshots under workspace prefix in S3
    $s3ObjectKey = "$workspacePrefix/$archiveName"

    $containerArchivePath = "/tmp/$archiveName"
    $temporaryDirectory = Join-Path ([System.IO.Path]::GetTempPath()) (
        "ccr-zai-snapshot-" + [guid]::NewGuid().ToString("N")
    )
    $localArchivePath = Join-Path $temporaryDirectory $archiveName
    $uploadScriptPath = Join-Path $temporaryDirectory "upload_snapshot.py"

    New-Item -ItemType Directory -Path $temporaryDirectory -Force | Out-Null

    try {
        Write-Step "📦 Checking sandbox workspace..."

        & podman exec $CurrentContainerName bash -lc `
            'test -d /workspace && test -n "$(find /workspace -mindepth 1 -maxdepth 1 -print -quit)"'

        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Workspace is empty. Snapshot skipped."
            return
        }

        Write-Step "📦 Creating workspace archive inside the container..."

        Invoke-NativeCommand -Command "podman" -Arguments @(
            "exec",
            $CurrentContainerName,
            "tar",
            "-czf",
            $containerArchivePath,
            "-C",
            "/",
            "workspace"
        )

        Write-Step "📥 Copying archive to Windows..."

        Invoke-NativeCommand -Command "podman" -Arguments @(
            "cp",
            "${CurrentContainerName}:$containerArchivePath",
            $localArchivePath
        )

        if (-not (Test-Path -LiteralPath $localArchivePath)) {
            throw "Snapshot archive was not copied from the container."
        }

        $archiveSizeBytes = (Get-Item -LiteralPath $localArchivePath).Length
        $archiveSizeMb = [math]::Round($archiveSizeBytes / 1MB, 2)

        Write-Step "📦 Workspace archived ($archiveSizeMb MB)."
        Write-Step "📤 Uploading s3://$bucket/$s3ObjectKey ..."

        @'
import os
import sys

try:
    import boto3
except ImportError:
    print("ERROR: boto3 is not installed. Run: python -m pip install boto3", file=sys.stderr)
    sys.exit(2)

endpoint_url = os.environ["SNAPSHOT_ENDPOINT_URL"]
archive_path = os.environ["SNAPSHOT_ARCHIVE_PATH"]
bucket = os.environ["SNAPSHOT_BUCKET"]
object_name = os.environ["SNAPSHOT_OBJECT_NAME"]

client = boto3.client(
    "s3",
    endpoint_url=endpoint_url,
    aws_access_key_id=os.environ["SCW_ACCESS_KEY"],
    aws_secret_access_key=os.environ["SCW_SECRET_KEY"],
)

client.upload_file(archive_path, bucket, object_name)
print(f"Snapshot saved: s3://{bucket}/{object_name}")
'@ | Set-Content -LiteralPath $uploadScriptPath -Encoding utf8

        $oldAccessKey = $env:SCW_ACCESS_KEY
        $oldSecretKey = $env:SCW_SECRET_KEY
        $oldEndpoint = $env:SNAPSHOT_ENDPOINT_URL
        $oldArchivePath = $env:SNAPSHOT_ARCHIVE_PATH
        $oldBucket = $env:SNAPSHOT_BUCKET
        $oldObjectName = $env:SNAPSHOT_OBJECT_NAME

        try {
            $env:SCW_ACCESS_KEY = $accessKey
            $env:SCW_SECRET_KEY = $secretKey
            $env:SNAPSHOT_ENDPOINT_URL = "https://s3.$region.scw.cloud"
            $env:SNAPSHOT_ARCHIVE_PATH = $localArchivePath
            $env:SNAPSHOT_BUCKET = $bucket
            $env:SNAPSHOT_OBJECT_NAME = $s3ObjectKey

            $pythonArguments = @($python.PrefixArguments) + @($uploadScriptPath)
            Invoke-NativeCommand -Command $python.Command -Arguments $pythonArguments

            Write-Step "✅ Snapshot saved: s3://$bucket/$s3ObjectKey"
        }
        finally {
            $env:SCW_ACCESS_KEY = $oldAccessKey
            $env:SCW_SECRET_KEY = $oldSecretKey
            $env:SNAPSHOT_ENDPOINT_URL = $oldEndpoint
            $env:SNAPSHOT_ARCHIVE_PATH = $oldArchivePath
            $env:SNAPSHOT_BUCKET = $oldBucket
            $env:SNAPSHOT_OBJECT_NAME = $oldObjectName
        }
    }
    finally {
        & podman exec $CurrentContainerName rm -f $containerArchivePath 2>$null
        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Restore-ZaiWorkspaceSnapshot {
    param(
        [Parameter(Mandatory)][string]$CurrentContainerName,
        [Parameter(Mandatory)][string]$CurrentHostProject
    )

    $bucket = if ([string]::IsNullOrWhiteSpace($env:SCW_BUCKET_ID)) {
        $env:SCW_BUCKET
    }
    else {
        $env:SCW_BUCKET_ID
    }

    $region = if ([string]::IsNullOrWhiteSpace($env:SCW_REGION)) {
        "fr-par"
    }
    else {
        $env:SCW_REGION
    }

    if ([string]::IsNullOrWhiteSpace($bucket)) {
        Write-Warning "SCW_BUCKET_ID is not set. Snapshot restore skipped."
        return
    }

    $accessKey = if (-not [string]::IsNullOrWhiteSpace($env:SCW_OS_ACCESS_KEY)) {
        $env:SCW_OS_ACCESS_KEY
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:SCW_ACCESS_KEY)) {
        $env:SCW_ACCESS_KEY
    }
    else {
        $env:AWS_ACCESS_KEY_ID
    }

    $secretKey = if (-not [string]::IsNullOrWhiteSpace($env:SCW_OS_SECRET_KEY)) {
        $env:SCW_OS_SECRET_KEY
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:SCW_SECRET_KEY)) {
        $env:SCW_SECRET_KEY
    }
    else {
        $env:AWS_SECRET_ACCESS_KEY
    }

    if ([string]::IsNullOrWhiteSpace($accessKey) -or
        [string]::IsNullOrWhiteSpace($secretKey)) {
        Write-Warning "SCW_OS_ACCESS_KEY / SCW_OS_SECRET_KEY are not set. Snapshot restore skipped."
        return
    }

    $python = Get-PythonInvocation

    if ($null -eq $python) {
        Write-Warning "Python was not found. Snapshot restore requires Python and boto3."
        return
    }

    $projectName = Split-Path -Leaf $CurrentHostProject
    if ([string]::IsNullOrWhiteSpace($projectName)) {
        $projectName = "workspace"
    }

    # Determine which snapshot to restore
    $snapshotToRestore = $RestoreSnapshot
    if ($snapshotToRestore -eq "latest") {
        Write-Step "🔍 Finding latest snapshot..."
        # List objects and find the latest one
        $workspacePrefix = if ([string]::IsNullOrWhiteSpace($env:SCW_OS_WORKINGSPACE)) {
            $projectName
        } else {
            $env:SCW_OS_WORKINGSPACE.TrimEnd('/')
        }

        $pythonListScript = @"
import os
import boto3
import sys

client = boto3.client(
    "s3",
    endpoint_url=os.environ["SNAPSHOT_ENDPOINT_URL"],
    aws_access_key_id=os.environ["SCW_ACCESS_KEY"],
    aws_secret_access_key=os.environ["SCW_SECRET_KEY"],
)

prefix = os.environ.get("SNAPSHOT_PREFIX", "")
bucket = os.environ["SNAPSHOT_BUCKET"]

response = client.list_objects_v2(Bucket=bucket, Prefix=prefix)
objects = [obj for obj in response.get('Contents', []) if obj['Key'].endswith('.tar.gz')]
if objects:
    latest = max(objects, key=lambda x: x['LastModified'])
    print(latest['Key'])
else:
    print("NO_SNAPSHOT")
"@

        $oldAccessKey = $env:SCW_ACCESS_KEY
        $oldSecretKey = $env:SCW_SECRET_KEY
        $oldEndpoint = $env:SNAPSHOT_ENDPOINT_URL
        $oldPrefix = $env:SNAPSHOT_PREFIX

        try {
            $env:SCW_ACCESS_KEY = $accessKey
            $env:SCW_SECRET_KEY = $secretKey
            $env:SNAPSHOT_ENDPOINT_URL = "https://s3.$region.scw.cloud"
            $env:SNAPSHOT_PREFIX = $workspacePrefix
            $env:SNAPSHOT_BUCKET = $bucket

            $snapshotToRestore = (& $python.Command @($python.PrefixArguments) -c $pythonListScript) -join ""
        }
        finally {
            $env:SCW_ACCESS_KEY = $oldAccessKey
            $env:SCW_SECRET_KEY = $oldSecretKey
            $env:SNAPSHOT_ENDPOINT_URL = $oldEndpoint
            $env:SNAPSHOT_PREFIX = $oldPrefix
        }

        if ($snapshotToRestore -eq "NO_SNAPSHOT") {
            Write-Warning "No snapshot found to restore."
            return
        }

        Write-Step "✅ Found latest snapshot: $snapshotToRestore"
    }

    $temporaryDirectory = Join-Path ([System.IO.Path]::GetTempPath()) (
        "ccr-zai-restore-" + [guid]::NewGuid().ToString("N")
    )
    $localArchivePath = Join-Path $temporaryDirectory (Split-Path -Leaf $snapshotToRestore)

    New-Item -ItemType Directory -Path $temporaryDirectory -Force | Out-Null

    try {
        Write-Step "📥 Downloading s3://$bucket/$snapshotToRestore ..."

        $pythonDownloadScript = @'
import os
import sys

try:
    import boto3
except ImportError:
    print("ERROR: boto3 is not installed. Run: python -m pip install boto3", file=sys.stderr)
    sys.exit(2)

endpoint_url = os.environ["SNAPSHOT_ENDPOINT_URL"]
archive_path = os.environ["SNAPSHOT_ARCHIVE_PATH"]
bucket = os.environ["SNAPSHOT_BUCKET"]
object_name = os.environ["SNAPSHOT_OBJECT_NAME"]

client = boto3.client(
    "s3",
    endpoint_url=endpoint_url,
    aws_access_key_id=os.environ["SCW_ACCESS_KEY"],
    aws_secret_access_key=os.environ["SCW_SECRET_KEY"],
)

client.download_file(bucket, object_name, archive_path)
print(f"Downloaded: {archive_path}")
'@

        $downloadScriptPath = Join-Path $temporaryDirectory "download_snapshot.py"
        Set-Content -LiteralPath $downloadScriptPath -Value $pythonDownloadScript -Encoding utf8

        $oldAccessKey = $env:SCW_ACCESS_KEY
        $oldSecretKey = $env:SCW_SECRET_KEY
        $oldEndpoint = $env:SNAPSHOT_ENDPOINT_URL
        $oldArchivePath = $env:SNAPSHOT_ARCHIVE_PATH
        $oldBucket = $env:SNAPSHOT_BUCKET
        $oldObjectName = $env:SNAPSHOT_OBJECT_NAME

        try {
            $env:SCW_ACCESS_KEY = $accessKey
            $env:SCW_SECRET_KEY = $secretKey
            $env:SNAPSHOT_ENDPOINT_URL = "https://s3.$region.scw.cloud"
            $env:SNAPSHOT_ARCHIVE_PATH = $localArchivePath
            $env:SNAPSHOT_BUCKET = $bucket
            $env:SNAPSHOT_OBJECT_NAME = $snapshotToRestore

            Invoke-NativeCommand -Command $python.Command -Arguments @($python.PrefixArguments, $downloadScriptPath)
        }
        finally {
            $env:SCW_ACCESS_KEY = $oldAccessKey
            $env:SCW_SECRET_KEY = $oldSecretKey
            $env:SNAPSHOT_ENDPOINT_URL = $oldEndpoint
            $env:SNAPSHOT_ARCHIVE_PATH = $oldArchivePath
            $env:SNAPSHOT_BUCKET = $oldBucket
            $env:SNAPSHOT_OBJECT_NAME = $oldObjectName
        }

        if (-not (Test-Path -LiteralPath $localArchivePath)) {
            throw "Snapshot archive was not downloaded."
        }

        $archiveSizeBytes = (Get-Item -LiteralPath $localArchivePath).Length
        $archiveSizeMb = [math]::Round($archiveSizeBytes / 1MB, 2)
        Write-Step "📦 Downloaded snapshot ($archiveSizeMb MB)."

        Write-Step "📤 Copying archive to container..."

        $containerArchivePath = "/tmp/restore.tar.gz"
        Invoke-NativeCommand -Command "podman" -Arguments @(
            "cp",
            $localArchivePath,
            "${CurrentContainerName}:$containerArchivePath"
        )

        Write-Step "📦 Extracting snapshot to /workspace..."

        & podman exec $CurrentContainerName bash -lc `
            'rm -rf /workspace/* /workspace/.* 2>/dev/null; tar -xzf /tmp/restore.tar.gz -C /workspace --strip-components=1'

        & podman exec $CurrentContainerName rm -f $containerArchivePath 2>$null

        Write-Step "✅ Snapshot restored."
    }
    finally {
        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Install-GoInContainer {
    param(
        [Parameter(Mandatory)][string]$ContainerName,
        [Parameter(Mandatory)][string]$Version
    )

    Write-Step "🔧 Installing Go $Version..."

    # Determine the Go version to download
    $goVersion = $Version
    $arch = "amd64"
    
    # Check container architecture
    $containerArch = (& podman exec $ContainerName uname -m 2>$null).Trim()
    if ($containerArch -eq "aarch64" -or $containerArch -eq "arm64") {
        $arch = "arm64"
    }

    # If version is "latest", fetch the latest stable version from go.dev
    if ($goVersion -eq "latest") {
        try {
            $response = Invoke-RestMethod -Uri "https://go.dev/VERSION?m=text" -UseBasicParsing
            $goVersion = $response | Select-String "go version go" | ForEach-Object { $_.Line -replace 'go version (go[0-9.]+).*', '$1' }
            if (-not $goVersion) {
                # Fallback: try to get from JSON API
                $dlResponse = Invoke-RestMethod -Uri "https://go.dev/dl/?mode=json" -UseBasicParsing
                $goVersion = $dlResponse[0].version -replace 'go', ''
            }
            Write-Host "   Latest Go version: $goVersion"
        }
        catch {
            Write-Warning "Could not fetch latest Go version. Using default stable version."
            $goVersion = "1.22.0"
        }
    }

    # Remove 'go' prefix if present for URL construction
    $versionNumber = $goVersion -replace '^go', ''
    $os = "linux"
    $filename = "go${versionNumber}.${os}-${arch}.tar.gz"
    $downloadUrl = "https://go.dev/dl/$filename"

    Write-Host "   Downloading: $downloadUrl"

    # Download and install Go
    $installScript = @"
set -e
echo "Removing any existing Go installation..."
rm -rf /usr/local/go

echo "Downloading Go $goVersion..."
curl -fsSL -o /tmp/$filename "$downloadUrl"

echo "Extracting Go to /usr/local..."
tar -C /usr/local -xzf /tmp/$filename

echo "Cleaning up..."
rm -f /tmp/$filename

echo "Setting up PATH..."
export PATH=/usr/local/go/bin:`$PATH
echo 'export PATH=/usr/local/go/bin:`$PATH' >> /root/.bashrc

echo "Verifying installation..."
/usr/local/go/bin/go version
"@

    $scriptPath = "/tmp/install_go.sh"
    Invoke-NativeCommand -Command "podman" -Arguments @(
        "exec",
        $ContainerName,
        "bash",
        "-lc",
        $installScript
    )

    Write-Step "✅ Go $goVersion installed successfully!"
}

function Stop-ZaiSandboxResources {
    param(
        [string]$CurrentSandboxId,
        [string]$CurrentContainerName,
        [bool]$ServerWasLaunched,
        [System.Diagnostics.Process]$ServerProcess
    )

    Write-Host ""
    Write-Step "🛑 Stopping z.ai sandbox..."

    if (-not [string]::IsNullOrWhiteSpace($CurrentContainerName)) {
        & podman stop --time 5 $CurrentContainerName 2>$null | Out-Null
    }

    if (-not [string]::IsNullOrWhiteSpace($CurrentSandboxId)) {
        & osb sandbox kill $CurrentSandboxId 2>$null | Out-Null
    }

    Write-Step "✅ Sandbox removed."

    if ($ServerWasLaunched) {
        Write-Step "🛑 Stopping OpenSandbox server..."

        if ($null -ne $ServerProcess -and -not $ServerProcess.HasExited) {
            Stop-Process -Id $ServerProcess.Id -Force -ErrorAction SilentlyContinue
        }
        else {
            Get-Process -Name "opensandbox-server" -ErrorAction SilentlyContinue |
                Stop-Process -Force -ErrorAction SilentlyContinue
        }

        Write-Step "👋 OpenSandbox server stopped cleanly."
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

try {
    # Commands required by this script.
    Assert-CommandExists -Name "podman" `
        -InstallHint "Install Podman Desktop and ensure podman.exe is in PATH."

    Assert-CommandExists -Name "osb" `
        -InstallHint "Install and configure the OpenSandbox CLI."

    Assert-CommandExists -Name "opensandbox-server" `
        -InstallHint "Install OpenSandbox Server and ensure it is in PATH."

    # Pre-check: OpenSandbox CLI configuration.
    & osb config show *> $null

    if ($LASTEXITCODE -ne 0) {
        throw @"
OpenSandbox CLI is not configured. Run once:

  osb config init
  osb config set connection.domain localhost:8080
  osb config set connection.protocol http
  osb config set connection.api_key API_KEY_CUSTOM
"@
    }

    # Pre-check: Podman.
    & podman info *> $null

    if ($LASTEXITCODE -ne 0) {
        throw @"
Podman is not reachable.

Start the Podman machine with:

  podman machine start
"@
    }

    # Pre-check: image.
    & podman image inspect $SandboxImage *> $null

    if ($LASTEXITCODE -ne 0) {
        throw @"
Image '$SandboxImage' was not found.

Build it first:

  podman build -t claude-code-sandbox -f Dockerfile.sandbox .
"@
    }

    # Pre-check: network policy file.
    if (-not (Test-Path -LiteralPath $OpenSandboxPolicy)) {
        throw "OpenSandbox network policy was not found: $OpenSandboxPolicy"
    }

    # Pre-check: z.ai API key.
    if ([string]::IsNullOrWhiteSpace($ZaiKey)) {
        Write-Warning @"
SCW_GEN_SECRET_KEY (or ZAI_API_KEY) is not set. Claude Code may prompt for credentials or fail.

Set it for the current PowerShell session with:

  `$env:SCW_GEN_SECRET_KEY = "your_key"
"@
    }

    # Project rules warning.
    $projectClaudeFile = Join-Path $HostProject "CLAUDE.md"
    $projectClaudeSettings = Join-Path $HostProject ".claude\settings.json"

    if (-not (Test-Path -LiteralPath $projectClaudeFile) -and
        -not (Test-Path -LiteralPath $projectClaudeSettings)) {
        Write-Warning "No CLAUDE.md or .claude/settings.json detected. Global rules will be injected when available."
    }

    # Start OpenSandbox server when offline.
    if (-not (Test-TcpPort -ComputerName $ServerHostName -Port $ServerPort)) {
        Write-Step "🚀 Starting OpenSandbox server..."

        $OpenSandboxProcess = Start-Process `
            -FilePath "opensandbox-server" `
            -RedirectStandardOutput $SandboxLog `
            -RedirectStandardError $SandboxErrorLog `
            -WindowStyle Hidden `
            -PassThru

        $LaunchedByMe = $true
        $serverReady = $false

        for ($counter = 0; $counter -lt 25; $counter++) {
            Start-Sleep -Milliseconds 200

            if (Test-TcpPort -ComputerName $ServerHostName -Port $ServerPort) {
                $serverReady = $true
                break
            }

            if ($OpenSandboxProcess.HasExited) {
                break
            }
        }

        if (-not $serverReady) {
            $logTail = if (Test-Path -LiteralPath $SandboxErrorLog) {
                (Get-Content -LiteralPath $SandboxErrorLog -Tail 20) -join [Environment]::NewLine
            }
            elseif (Test-Path -LiteralPath $SandboxLog) {
                (Get-Content -LiteralPath $SandboxLog -Tail 20) -join [Environment]::NewLine
            }
            else {
                "No OpenSandbox log was created."
            }

            throw "OpenSandbox server failed to start.`n$logTail"
        }

        Write-Step "✅ OpenSandbox server ready!"
    }

    # Inject global CLAUDE.md rules.
    $globalRules = Join-Path $HomeDirectory ".claude\CLAUDE.md"

    if (Test-Path -LiteralPath $globalRules) {
        $needsInjection = $true

        if (Test-Path -LiteralPath $projectClaudeFile) {
            $containsMarker = Select-String `
                -LiteralPath $projectClaudeFile `
                -Pattern "ISOLATED SANDBOX" `
                -Quiet `
                -ErrorAction SilentlyContinue

            if ($containsMarker) {
                $needsInjection = $false
            }
        }

        if ($needsInjection) {
            Add-Content -LiteralPath $projectClaudeFile -Value "`r`n"
            Get-Content -LiteralPath $globalRules -Raw |
                Add-Content -LiteralPath $projectClaudeFile

            Write-Step "📄 Global sandbox rules injected into CLAUDE.md"
        }
    }

    # Create sandbox.
    Write-Step "🔧 Creating isolated z.ai sandbox..."

    Remove-Item -LiteralPath $SandboxCreateError -Force -ErrorAction SilentlyContinue

    $sandboxJsonText = (
        & osb sandbox create `
            --image $SandboxImage `
            --network-policy-file $OpenSandboxPolicy `
            --timeout none `
            -o json 2> $SandboxCreateError
    ) -join [Environment]::NewLine

    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($sandboxJsonText)) {
        $createError = if (Test-Path -LiteralPath $SandboxCreateError) {
            Get-Content -LiteralPath $SandboxCreateError -Raw
        }
        else {
            "No error output was produced."
        }

        $serverLogTail = if (Test-Path -LiteralPath $SandboxLog) {
            (Get-Content -LiteralPath $SandboxLog -Tail 20) -join [Environment]::NewLine
        }
        else {
            "No server log is available."
        }

        throw @"
Failed to create sandbox.

OpenSandbox error:
$createError

Server log tail:
$serverLogTail
"@
    }

    try {
        $sandboxResult = $sandboxJsonText | ConvertFrom-Json
        $SandboxId = [string]$sandboxResult.id
    }
    catch {
        throw "OpenSandbox returned invalid JSON: $sandboxJsonText"
    }

    if ([string]::IsNullOrWhiteSpace($SandboxId) -or $SandboxId -eq "null") {
        throw "OpenSandbox did not return a valid sandbox ID."
    }

    Write-Step "✅ Sandbox created: $SandboxId"

    # Wait for Running.
    Write-Step "⏳ Waiting for container to start..."

    $state = $null

    for ($waitCounter = 0; $waitCounter -lt 30; $waitCounter++) {
        $state = Get-ContainerState -Id $SandboxId

        if ($state -eq "Running") {
            break
        }

        Start-Sleep -Seconds 1
    }

    if ($state -ne "Running") {
        throw "Sandbox did not reach Running state. Current state: $state"
    }

    Write-Step "✅ Container is Running!"

    # Resolve Podman container.
    $ContainerName = "sandbox-$SandboxId"

    & podman inspect --format "{{.State.Status}}" $ContainerName *> $null

    if ($LASTEXITCODE -ne 0) {
        # Fallback in case the runtime uses a slightly different generated name.
        $matchingContainer = (
            & podman ps -a `
                --filter "name=$SandboxId" `
                --format "{{.Names}}" 2>$null |
                Select-Object -First 1
        )

        if ([string]::IsNullOrWhiteSpace($matchingContainer)) {
            throw "Could not find the Podman container for sandbox ID $SandboxId."
        }

        $ContainerName = $matchingContainer.Trim()
    }

    Write-Step "✅ Podman container found: $ContainerName"

    # Copy Claude and CCR configs.
    $claudeConfig = Join-Path $HomeDirectory ".claude"
    $ccrConfig = Join-Path $HomeDirectory ".claude-code-router"

    if (Test-Path -LiteralPath $claudeConfig) {
        & podman exec $ContainerName mkdir -p /root/.claude 2>$null
        Copy-DirectoryToContainer `
            -SourceDirectory $claudeConfig `
            -Destination "${ContainerName}:/root/.claude"
    }

    if (Test-Path -LiteralPath $ccrConfig) {
        & podman exec $ContainerName mkdir -p /root/.claude-code-router 2>$null
        Copy-DirectoryToContainer `
            -SourceDirectory $ccrConfig `
            -Destination "${ContainerName}:/root/.claude-code-router"
    }

    # Copy SSH configuration for Git access
    $sshConfig = Join-Path $HomeDirectory ".ssh"
    if (Test-Path -LiteralPath $sshConfig) {
        & podman exec $ContainerName mkdir -p /root/.ssh 2>$null
        Copy-DirectoryToContainer `
            -SourceDirectory $sshConfig `
            -Destination "${ContainerName}:/root/.ssh"
        & podman exec $ContainerName bash -lc "chmod 700 /root/.ssh && chmod 600 /root/.ssh/* 2>/dev/null || true"
        Write-Step "✅ SSH configuration copied."
    }

    # Set up SSH agent socket forwarding for 1Password / Windows OpenSSH
    # Check if Windows OpenSSH agent is running
    $sshAgentService = Get-Service -Name "ssh-agent" -ErrorAction SilentlyContinue
    if ($null -ne $sshAgentService -and $sshAgentService.Status -eq "Running") {
        Write-Step "✅ Windows OpenSSH agent is running."
    }
    else {
        Write-Warning "Windows OpenSSH agent (ssh-agent) is not running. Git SSH operations may fail."
        Write-Step "   To start it: Start-Service ssh-agent"
    }

    # New: Handle persistent workspace
    if ($UsePersistentWorkspace) {
        Write-Step "🔧 Setting up persistent workspace..."

        if (-not (Test-Path -LiteralPath $PersistentWorkspacePath)) {
            New-Item -ItemType Directory -Path $PersistentWorkspacePath -Force | Out-Null
            Write-Step "   Created persistent workspace directory: $PersistentWorkspacePath"
        }

        # Sync from persistent workspace to container
        Write-Step "   Syncing from persistent workspace..."
        Invoke-NativeCommand -Command "podman" -Arguments @(
            "exec",
            $ContainerName,
            "mkdir",
            "-p",
            "/workspace"
        )
        Copy-DirectoryToContainer `
            -SourceDirectory $PersistentWorkspacePath `
            -Destination "${ContainerName}:/workspace"
    }
    else {
        # Copy project.
        Write-Step "📦 Copying project files to sandbox..."

        Invoke-NativeCommand -Command "podman" -Arguments @(
            "exec",
            $ContainerName,
            "mkdir",
            "-p",
            "/workspace"
        )

        Copy-DirectoryToContainer `
            -SourceDirectory $HostProject `
            -Destination "${ContainerName}:/workspace"

        Invoke-NativeCommand -Command "podman" -Arguments @(
            "exec",
            $ContainerName,
            "chown",
            "-R",
            "root:root",
            "/workspace"
        )
    }

    Write-Step "✅ Project files copied."

    # New: Restore snapshot if requested
    if (-not [string]::IsNullOrWhiteSpace($RestoreSnapshot)) {
        Write-Step "🔄 Restore snapshot requested..."
        try {
            Restore-ZaiWorkspaceSnapshot `
                -CurrentContainerName $ContainerName `
                -CurrentHostProject $HostProject
        }
        catch {
            Write-Warning "Snapshot restore failed: $($_.Exception.Message)"
        }
    }

    # New: Run custom init script if provided
    if (-not [string]::IsNullOrWhiteSpace($CustomInitScript) -and (Test-Path -LiteralPath $CustomInitScript)) {
        Write-Step "🔧 Running custom init script: $CustomInitScript"

        $containerInitPath = "/tmp/init_script.sh"
        Invoke-NativeCommand -Command "podman" -Arguments @(
            "cp",
            $CustomInitScript,
            "${ContainerName}:$containerInitPath"
        )

        & podman exec $ContainerName bash -lc "chmod +x $containerInitPath && $containerInitPath"

        Write-Step "✅ Custom init script executed."
    }

    # Persist provider environment inside the container.
    Write-Step "🔧 Configuring z.ai provider inside sandbox..."

    $temporaryEnvironmentFile = Join-Path (
        [System.IO.Path]::GetTempPath()
    ) ("zai-env-" + [guid]::NewGuid().ToString("N") + ".sh")

    try {
        # Single quotes in shell assignments must be escaped as: '\''.
        $escapedKey = $ZaiKey -replace "'", "'\''"
        $escapedEndpoint = $ZaiEndpoint -replace "'", "'\''"

        $envContent = @"
export ZAI_API_KEY='$escapedKey'
export OPENAI_API_KEY='$escapedKey'
export OPENAI_BASE_URL='$escapedEndpoint'
"@

        # New: Add workspace naming environment variable
        if (-not [string]::IsNullOrWhiteSpace($env:SCW_OS_WORKINGSPACE)) {
            $envContent += "`nexport SCW_OS_WORKINGSPACE='$($env:SCW_OS_WORKINGSPACE -replace "'", "'\''")'"
        }

        $envContent | Set-Content -LiteralPath $temporaryEnvironmentFile -Encoding utf8NoBOM

        Invoke-NativeCommand -Command "podman" -Arguments @(
            "cp",
            $temporaryEnvironmentFile,
            "${ContainerName}:/root/.zai_env.sh"
        )

        & podman exec $ContainerName bash -lc `
            'chmod 600 /root/.zai_env.sh && grep -q "/root/.zai_env.sh" /root/.bashrc || echo "source /root/.zai_env.sh" >> /root/.bashrc'

        if ($LASTEXITCODE -ne 0) {
            throw "Failed to configure z.ai environment inside the sandbox."
        }
    }
    finally {
        Remove-Item -LiteralPath $temporaryEnvironmentFile `
            -Force `
            -ErrorAction SilentlyContinue
    }

    Write-Step "✅ z.ai provider configured."

    # New: Configure Git user identity
    Write-Step "🔧 Configuring Git user identity..."

    $gitName = $null
    $gitEmail = $null

    # Try to get from host Git config
    try {
        $gitName = (& git config --global user.name 2>$null)
        $gitEmail = (& git config --global user.email 2>$null)
    }
    catch {
        # Git not available or not configured
    }

    # Fallback to environment variables
    if ([string]::IsNullOrWhiteSpace($gitName)) {
        $gitName = $env:GIT_USER_NAME
    }
    if ([string]::IsNullOrWhiteSpace($gitEmail)) {
        $gitEmail = $env:GIT_USER_EMAIL
    }

    # Set Git config in container if we have values
    if (-not [string]::IsNullOrWhiteSpace($gitName) -and -not [string]::IsNullOrWhiteSpace($gitEmail)) {
        $escapedName = $gitName -replace "'", "'\''"
        $escapedEmail = $gitEmail -replace "'", "'\''"

        & podman exec $ContainerName bash -lc "git config --global user.name '$escapedName'"
        & podman exec $ContainerName bash -lc "git config --global user.email '$escapedEmail'"

        Write-Step "✅ Git user configured: $gitName <$gitEmail>"
    }
    else {
        Write-Warning "Git user identity not configured. Set GIT_USER_NAME and GIT_USER_EMAIL environment variables or run git config --global inside the sandbox."
    }

    # New: Set up session logging if enabled
    if ($EnableSessionLog) {
        Write-Step "📝 Session logging enabled: $SessionLogPath"

        # Create log directory if needed
        $logDir = Split-Path -Parent $SessionLogPath
        if (-not (Test-Path -LiteralPath $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }

        # Create a script to capture session output
        $sessionLogScript = @'
# Session logging wrapper for ccr code
LOG_FILE="$1"
shift
exec > >(tee -a "$LOG_FILE") 2>&1
"$@"
'@
        $sessionLogScriptPath = Join-Path ([System.IO.Path]::GetTempPath()) "session_log.sh"
        Set-Content -LiteralPath $sessionLogScriptPath -Value $sessionLogScript -Encoding utf8NoBOM

        Invoke-NativeCommand -Command "podman" -Arguments @(
            "cp",
            $sessionLogScriptPath,
            "${ContainerName}:/tmp/session_log.sh"
        )

        & podman exec $ContainerName bash -lc "chmod +x /tmp/session_log.sh"

        Remove-Item -LiteralPath $sessionLogScriptPath -Force -ErrorAction SilentlyContinue
    }

    # DNS fix.
    Write-Step "🔧 Fixing DNS inside sandbox..."

    & podman exec $ContainerName bash -lc `
        'printf "nameserver 8.8.8.8\nnameserver 1.1.1.1\n" > /etc/resolv.conf'

    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not overwrite /etc/resolv.conf. Continuing with the container's current DNS configuration."
    }
    else {
        Write-Step "✅ DNS fixed."
    }

    # New: Git branch configuration
    if (-not [string]::IsNullOrWhiteSpace($GitBranch)) {
        Write-Step "🌿 Configuring Git branch: $GitBranch"

        $branchAction = if ($GitCreateBranch) {
            # Create new branch or switch if exists
            "git checkout -B '$GitBranch' 2>/dev/null || git checkout -b '$GitBranch'"
        } else {
            # Switch to existing branch, default to main if not specified
            "git checkout '$GitBranch' 2>/dev/null || git checkout main"
        }

        & podman exec $ContainerName bash -lc "cd /workspace && $branchAction"

        if ($LASTEXITCODE -eq 0) {
            Write-Step "✅ Git branch configured: $GitBranch"
        } else {
            Write-Warning "Could not switch to branch '$GitBranch'. Continuing with current branch."
        }
    }

    # Pre-flight.
    Write-Step "🔍 Pre-flight check..."

    $healthy = $false

    for ($healthRetries = 0; $healthRetries -lt 10; $healthRetries++) {
        & podman exec $ContainerName bash -lc `
            'command -v ccr >/dev/null 2>&1'

        if ($LASTEXITCODE -eq 0) {
            $healthy = $true
            break
        }

        Start-Sleep -Seconds 1
    }

    if (-not $healthy) {
        throw "ccr was not reachable inside the sandbox after 10 retries."
    }

    Write-Step "✅ Pre-flight check passed."

    # Install Go if enabled
    if ($GoEnabled) {
        Write-Step "🔧 Go installation requested (version: $GoVersion)..."
        try {
            Install-GoInContainer -ContainerName $ContainerName -Version $GoVersion
        }
        catch {
            Write-Warning "Go installation failed: $($_.Exception.Message)"
        }
    }

    # Launch Claude Code.
    Write-Host ""
    Write-Step "🤖 Launching Claude Code with z.ai provider inside the sandbox..."
    Write-Host ""
    Write-Host ("   API key: " + $(if ([string]::IsNullOrWhiteSpace($ZaiKey)) {
        "(not set)"
    }
    else {
        "(set)"
    }))
    Write-Host "   Endpoint: $ZaiEndpoint"
    Write-Host ""

    # Set SSH_AUTH_SOCK for 1Password SSH agent integration
    $sshAuthSock = "//./pipe/openssh-ssh-agent"

    $podmanArguments = @(
        "exec",
        "-it",
        "-e", "OPENSANDBOX_HOST_PROJECT=$HostProject",
        "-e", "ZAI_API_KEY=$ZaiKey",
        "-e", "OPENAI_API_KEY=$ZaiKey",
        "-e", "OPENAI_BASE_URL=$ZaiEndpoint",
        "-e", "SSH_AUTH_SOCK=$sshAuthSock",
        "-w", "/workspace",
        $ContainerName,
        "bash",
        "-lc",
        'source /root/.zai_env.sh 2>/dev/null || true; exec ccr code "$@"',
        "_"
    )

    if ($null -ne $CcrArguments -and $CcrArguments.Count -gt 0) {
        $podmanArguments += $CcrArguments
    }

    & podman @podmanArguments
    $claudeExitCode = $LASTEXITCODE

    if ($claudeExitCode -ne 0) {
        Write-Warning "Claude Code exited with code $claudeExitCode."
    }
}
catch {
    Write-Host ""
    Write-Error $_
    exit 1
}
finally {
    # Check if snapshot should be taken
    $shouldSnapshot = $env:ZAI_SNAPSHOT -eq "true" -or $env:ZAI_SNAPSHOT -eq "1"
    $bucketSet = -not [string]::IsNullOrWhiteSpace($env:SCW_BUCKET_ID) -or -not [string]::IsNullOrWhiteSpace($env:SCW_BUCKET)
    
    if ($shouldSnapshot -and $bucketSet -and -not [string]::IsNullOrWhiteSpace($ContainerName)) {
        Write-Host ""
        Write-Step "📦 ZAI_SNAPSHOT=true and bucket is set."

        try {
            Save-ZaiWorkspaceSnapshot `
                -CurrentContainerName $ContainerName `
                -CurrentHostProject $HostProject
        }
        catch {
            Write-Warning "Snapshot failed: $($_.Exception.Message)"
        }
    }

    Stop-ZaiSandboxResources `
        -CurrentSandboxId $SandboxId `
        -CurrentContainerName $ContainerName `
        -ServerWasLaunched $LaunchedByMe `
        -ServerProcess $OpenSandboxProcess
}
