# ccr-zai-sandbox.ps1 - Usage Guide

## Overview

`ccr-zai-sandbox.ps1` launches Claude Code inside an isolated Podman sandbox configured to use z.ai through Scaleway's OpenAI-compatible API.

## Quick Start

### Option 1: Using PowerShell Profile (Recommended)

After installing the PowerShell profile (see [Installation](#installation)), simply run from any directory with a `.env` file:

```powershell
ccr-zai-sandbox
```

The profile automatically loads environment variables from `.env` or `.env` files in the current directory.

### Option 2: Manual Loading

```powershell
# 1. Load credentials from env file and run
Get-Content .\env | ForEach-Object { $n,$v=$_-split'=',2; Set-Item "env:$n" $v }; .\ccr-zai-sandbox.ps1
```

## Installation

### 1. Install the PowerShell Profile

Run this command to set up the `ccr-zai-sandbox` command globally:

```powershell
# Copy the profile to the default PowerShell location
Copy-Item "C:\Users\jbern\Documents\PowerShell\Microsoft.PowerShell_profile.ps1" `
    "C:\Users\jbern\Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1" -Force
```

Or manually add this to your PowerShell profile:

```powershell
# Add to $PROFILE
$CcrZaiSandboxPath = "d:\jbern\workingspace\src\gitlab.com\ccr-virtualenv-podman\ccr-zai-sandbox.ps1"

function Invoke-LoadEnvFile {
    param([string]$Path = ".env")
    $envFile = if (Test-Path $Path) { $Path } elseif (Test-Path ".env") { ".env" } else { return }
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)\s*$') {
            Set-Item "env:$($matches[1].Trim())" $matches[2].Trim().Trim('"').Trim("'") -Force
        }
    }
}

function Invoke-CcrZaiSandbox {
    param([string[]]$Arguments)
    Invoke-LoadEnvFile
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $CcrZaiSandboxPath @Arguments
}

Set-Alias -Name ccr-zai-sandbox -Value Invoke-CcrZaiSandbox -Scope Global -Force
```

### 2. Create Your `.env` File

In your project directory, create a `.env` file with your credentials:

```bash
# Object Storage credentials
SCW_OS_ACCESS_KEY=SCWXXXXXXXXXXXXXXX
SCW_OS_SECRET_KEY=your-object-storage-secret-key
SCW_BUCKET_ID=your-bucket-name

# Generative API credentials
SCW_GEN_SECRET_KEY=your-generative-api-key
SCW_GEN_BASE_URL=https://api.scaleway.ai/your-project-id/v1

# Optional: Workspace organization
SCW_OS_WORKINGSPACE=gm-data/
```

### 3. Run from Any Directory

```powershell
cd D:\jbern\workingspace\src\gitlab.com\cmdb
ccr-zai-sandbox
```

## Prerequisites

- Windows 11
- PowerShell 7+
- Podman Desktop / Podman Machine running
- OpenSandbox CLI and opensandbox-server installed
- `claude-code-sandbox:latest` image built

### First-Time Setup

```powershell
# Install pipx (if not already installed)
python -m pip install --user pipx
python -m pipx ensurepath

# Restart your terminal, then install OpenSandbox
python -m pipx install opensandbox-server
python -m pipx install opensandbox-cli

# Configure OpenSandbox CLI
osb config init
osb config set connection.domain localhost:8080
osb config set connection.protocol http
osb config set connection.api_key YOUR_API_KEY

# Build the sandbox image
cd $HOME\.opensandbox\images\claude-code
podman build -t claude-code-sandbox:latest .
```

## Environment Variables

### Required (Generative API)

| Variable | Description |
|----------|-------------|
| `SCW_GEN_SECRET_KEY` | Scaleway Generative API secret key |
| `SCW_GEN_BASE_URL` | Scaleway Generative API base URL |

### Required (Object Storage for Snapshots)

| Variable | Description |
|----------|-------------|
| `SCW_OS_ACCESS_KEY` | Scaleway Object Storage access key |
| `SCW_OS_SECRET_KEY` | Scaleway Object Storage secret key |
| `SCW_BUCKET_ID` | Bucket ID for snapshots |
| `SCW_BUCKET_URL` | Bucket URL for snapshots |

### Workspace Organization

| Variable | Description | Example |
|----------|-------------|---------|
| `SCW_OS_WORKINGSPACE` | Workspace directory prefix for S3 organization | `gm-data/` |

When set, snapshots are organized in S3 as: `gm-data/project-name/snapshot-20250710-173000.tar.gz`

### Persistent Workspace

| Variable | Description | Default |
|----------|-------------|---------|
| `SCW_PERSISTENT_WORKSPACE` | Enable persistent workspace across sessions | `false` |
| `SCW_PERSISTENT_WORKSPACE_PATH` | Custom path for persistent workspace | `$HOME\.opensandbox\workspaces\$WorkspaceName` |

### Snapshot Restore

| Variable | Description | Values |
|----------|-------------|--------|
| `ZAI_RESTORE_SNAPSHOT` | Restore a snapshot on startup | `latest` or specific filename |
| `ZAI_SNAPSHOT` | Enable snapshot on exit | `true` |

### Auto-Sync

| Variable | Description |
|----------|-------------|
| `ZAI_AUTO_SYNC` | Enable auto-sync of workspace to S3 |

### Session Logging

| Variable | Description |
|----------|-------------|
| `ZAI_SESSION_LOG_PATH` | Path to save session logs |

### Custom Init Script

| Variable | Description |
|----------|-------------|
| `SCW_INIT_SCRIPT` | Path to custom initialization script |

### Optional

| Variable | Description | Default |
|----------|-------------|---------|
| `SCW_DEFAULT_ORGANIZATION_ID` | Scaleway organization ID | - |
| `SCW_DEFAULT_PROJECT_ID` | Scaleway project ID | - |
| `SCW_REGION` | Scaleway region for snapshots | `fr-par` |

### Legacy/Fallback Variables

The script also supports these legacy variable names as fallbacks:
- `ZAI_API_KEY` → fallback for `SCW_GEN_SECRET_KEY`
- `ZAI_API_ENDPOINT` → fallback for `SCW_GEN_BASE_URL`
- `SCW_BUCKET` → fallback for `SCW_BUCKET_ID`
- `SCW_ACCESS_KEY` → fallback for `SCW_OS_ACCESS_KEY`
- `SCW_SECRET_KEY` → fallback for `SCW_OS_SECRET_KEY`
- `AWS_ACCESS_KEY_ID` → fallback for object storage access key
- `AWS_SECRET_ACCESS_KEY` → fallback for object storage secret key

## Setup

### 1. Configure Your Credentials

Edit the `env` file with your Scaleway credentials:

```bash
# Object Storage credentials (for snapshots)
SCW_OS_ACCESS_KEY=SCWXXXXXXXXXXXXXXX
SCW_OS_SECRET_KEY=your-object-storage-secret-key
SCW_BUCKET_ID=your-bucket-name
SCW_BUCKET_URL=https://your-bucket-name.s3.fr-par.scw.cloud

# Generative API credentials (required for Claude Code)
SCW_GEN_SECRET_KEY=your-generative-api-key
SCW_GEN_BASE_URL=https://api.scaleway.ai/your-project-id/v1

# Workspace organization (optional but recommended)
SCW_OS_WORKINGSPACE=gm-data/

# Optional: Organization and Project IDs
SCW_DEFAULT_ORGANIZATION_ID=your-org-id
SCW_DEFAULT_PROJECT_ID=your-project-id
```

### 2. Load Environment Variables

```powershell
# Load all environment variables from the env file
Get-Content .\env | ForEach-Object {
    $name, $value = $_ -split '=', 2
    Set-Item -Path "env:$name" -Value $value
}
```

### 3. Optional Settings

```powershell
# Enable snapshots on exit
$env:ZAI_SNAPSHOT = "true"

# Enable persistent workspace
$env:SCW_PERSISTENT_WORKSPACE = "true"

# Restore latest snapshot on startup
$env:ZAI_RESTORE_SNAPSHOT = "latest"

# Enable session logging
$env:ZAI_SESSION_LOG_PATH = "C:\logs\claude-session.log"

# Run custom init script
$env:SCW_INIT_SCRIPT = "C:\scripts\init.sh"
```

## Usage Examples

### Using the PowerShell Profile (Recommended)

```powershell
# From any directory with a .env file
cd D:\jbern\workingspace\src\gitlab.com\cmdb
ccr-zai-sandbox
```

### Basic Usage (Manual)

```powershell
# Load environment and run
Get-Content .\env | ForEach-Object {
    $name, $value = $_ -split '=', 2
    Set-Item -Path "env:$name" -Value $value
}
.\ccr-zai-sandbox.ps1
```

### With Persistent Workspace

```powershell
# Using profile (add to .env file)
# In your .env file, add: SCW_PERSISTENT_WORKSPACE=true
ccr-zai-sandbox

# Or manually
$env:SCW_PERSISTENT_WORKSPACE = "true"
ccr-zai-sandbox
```

### With Snapshot Restore

```powershell
# Using profile
$env:ZAI_RESTORE_SNAPSHOT = "latest"
$env:ZAI_SNAPSHOT = "true"
ccr-zai-sandbox
```

### With Arguments to Claude Code

```powershell
ccr-zai-sandbox --dangerously-skip-permissions
```

### With Snapshot Enabled

```powershell
$env:ZAI_SNAPSHOT = "true"
ccr-zai-sandbox
```

### One-Liner (Manual)

```powershell
Get-Content .\env | ForEach-Object { $n,$v=$_-split'=',2; Set-Item "env:$n" $v }; .\ccr-zai-sandbox.ps1
```

## What Happens

1. **Validates** OpenSandbox, Podman, sandbox image, and configuration
2. **Starts** opensandbox-server if port 8080 is offline
3. **Creates** an isolated sandbox with network policies
4. **Copies** Claude/CCR configuration and current project to sandbox
5. **Configures** `OPENAI_BASE_URL` and `OPENAI_API_KEY` using `SCW_GEN_SECRET_KEY` and `SCW_GEN_BASE_URL`
6. **Restores** snapshot if `ZAI_RESTORE_SNAPSHOT` is set
7. **Runs** custom init script if `SCW_INIT_SCRIPT` is provided
8. **Launches** `ccr code` inside the sandbox
9. **Optionally snapshots** `/workspace` to Scaleway Object Storage on exit
10. **Cleans up** the sandbox and server

## Snapshot Feature

### Save Snapshot

When `ZAI_SNAPSHOT=true` and `SCW_BUCKET_ID` is set, the script will:

1. Create a tar.gz archive of the `/workspace` directory inside the container
2. Copy the archive to the host
3. Upload it to Scaleway Object Storage using boto3

**S3 Object Key Format:**
```
{SCW_OS_WORKINGSPACE}/{project-name}/snapshot-{timestamp}.tar.gz
```

Example: `gm-data/ccr-virtualenv-podman/snapshot-20250710-173000.tar.gz`

**Requirements for snapshots:**
- Python 3 with `boto3` installed (`pip install boto3`)

### Restore Snapshot

Set `ZAI_RESTORE_SNAPSHOT` to:

- `"latest"` - restores the most recent snapshot
- `"snapshot-name.tar.gz"` - restores a specific snapshot

The script will:

1. List objects in S3 (for "latest") or use the specified filename
2. Download the snapshot archive
3. Extract it to `/workspace` in the container

## Persistent Workspace

When `SCW_PERSISTENT_WORKSPACE=true`:

1. A persistent directory is created at `$HOME\.opensandbox\workspaces\{WorkspaceName}`
2. This directory is synced to the container on each run
3. Changes persist across sandbox sessions

**Benefits:**
- Work survives sandbox cleanup
- Faster startup (no full project copy)
- Consistent state across sessions

## Session Logging

When `ZAI_SESSION_LOG_PATH` is set:

1. A logging wrapper script is created in the container
2. All stdout/stderr from the Claude Code session is captured
3. Logs are saved to the specified path

## Git Support

The sandbox supports Git operations (clone, fetch, pull, push) using SSH authentication.

### Prerequisites

1. **Git must be installed in the container image**. Add this to your `Dockerfile.sandbox`:

   ```dockerfile
   RUN apt-get update && apt-get install -y git openssh-client
   ```

2. **Network access** - The egress policy allows connections to:
   - `github.com`, `*.githubusercontent.com`, `codeload.github.com`
   - `gitlab.com`, `*.gitlab.com`, `gitlab-static.net`

3. **SSH keys** - Your SSH configuration is automatically copied from `~/.ssh` on the host.

### Using Git with 1Password (Windows)

On Windows, the sandbox integrates with 1Password's SSH agent:

1. **Ensure 1Password desktop app is running** with your SSH keys loaded
2. **SSH_AUTH_SOCK is automatically configured** to use the Windows OpenSSH agent

Inside the sandbox, you can use Git with SSH:

```bash
# Clone a repository
git clone git@gitlab.com:your-group/your-repo.git

# Push changes
git push origin main

# Pull updates
git pull
```

### Git Branch Configuration

The sandbox can automatically switch to or create a Git branch on startup.

| Variable | Description | Example |
|----------|-------------|---------|
| `SCW_GIT_BRANCH` | Branch name to switch to | `feature/my-feature` |
| `SCW_GIT_CREATE_BRANCH` | Create the branch if it doesn't exist | `true` |

**Behavior:**
- If `SCW_GIT_BRANCH` is set and `SCW_GIT_CREATE_BRANCH` is `true`: Creates a new branch or switches to existing one
- If `SCW_GIT_BRANCH` is set and `SCW_GIT_CREATE_BRANCH` is not set: Switches to existing branch, or falls back to `main`
- If `SCW_GIT_BRANCH` is not set: No branch operation is performed

**Examples:**

```powershell
# Switch to existing branch (or main if branch doesn't exist)
$env:SCW_GIT_BRANCH = "develop"
.\ccr-zai-sandbox.ps1

# Create a new branch (or switch if it exists)
$env:SCW_GIT_BRANCH = "feature/new-feature"
$env:SCW_GIT_CREATE_BRANCH = "true"
.\ccr-zai-sandbox.ps1
```

### Using Git with SSH Keys

If you have SSH keys in `~/.ssh`:

```bash
# The sandbox copies your ~/.ssh directory automatically
# Keys are available at /root/.ssh inside the container

# Test SSH connection to GitLab
ssh -T git@gitlab.com

# Test SSH connection to GitHub
ssh -T git@github.com
```

### Troubleshooting Git

```bash
# Check if git is installed
git --version

# Check SSH agent
ssh-add -l

# If SSH keys are not found, check permissions
chmod 700 ~/.ssh
chmod 600 ~/.ssh/*
```

## Custom Init Script

When `SCW_INIT_SCRIPT` points to a valid file:

1. The script is copied to the container
2. Made executable
3. Run before Claude Code starts

**Use cases:**
- Install additional tools
- Set up environment variables
- Clone repositories
- Configure services

## Environment Variable Priority

### Generative API Key
1. `SCW_GEN_SECRET_KEY` (highest priority)
2. `ZAI_API_KEY` (fallback)

### Generative API URL
1. `SCW_GEN_BASE_URL` (highest priority)
2. `ZAI_API_ENDPOINT` (fallback)
3. Default Scaleway URL (lowest priority)

### Object Storage Access Key
1. `SCW_OS_ACCESS_KEY` (highest priority)
2. `SCW_ACCESS_KEY` (fallback)
3. `AWS_ACCESS_KEY_ID` (fallback)

### Object Storage Secret Key
1. `SCW_OS_SECRET_KEY` (highest priority)
2. `SCW_SECRET_KEY` (fallback)
3. `AWS_SECRET_ACCESS_KEY` (fallback)

### Bucket ID
1. `SCW_BUCKET_ID` (highest priority)
2. `SCW_BUCKET` (fallback)

## Troubleshooting

### OpenSandbox Not Configured

```
OpenSandbox CLI is not configured. Run once:

  osb config init
  osb config set connection.domain localhost:8080
  osb config set connection.protocol http
  osb config set connection.api_key API_KEY_CUSTOM
```

### Podman Not Reachable

```
Start the Podman machine with:

  podman machine start
```

### Image Not Found

```
Build the image first:

  cd $HOME\.opensandbox\images\claude-code
  podman build -t claude-code-sandbox:latest .
```

### Snapshot Upload Fails

Ensure you have Python and boto3:

```powershell
pip install boto3
```

### API Key Not Set Warning

If you see the warning about `SCW_GEN_SECRET_KEY` not being set, ensure your `env` file contains the correct variable name:

```
SCW_GEN_SECRET_KEY=your-generative-api-key
```

**Common issues:**
- Typo in variable name (e.g., `SCW_GEN_SECRET_KET` instead of `SCW_GEN_SECRET_KEY`)
- Variable not exported/loaded before running the script
- Using fallback variable `ZAI_API_KEY` but script expects `SCW_GEN_SECRET_KEY`

### Persistent Workspace Issues

If persistent workspace is not working:

1. Check that `SCW_PERSISTENT_WORKSPACE=true` is set
2. Verify the persistent directory exists: `$HOME\.opensandbox\workspaces\`
3. Ensure you have write permissions to the directory

### Snapshot Restore Fails

1. Verify `SCW_OS_ACCESS_KEY` and `SCW_OS_SECRET_KEY` are correct
2. Check that the snapshot exists in S3
3. Ensure Python and boto3 are installed
4. Verify network connectivity to S3 endpoint

## Checking Snapshots with AWS CLI

### Install AWS CLI

```powershell
pip install awscli
```

### Configure AWS CLI for Scaleway

```powershell
# Configure credentials
aws configure --profile scaleway
```

When prompted, enter:
- **AWS Access Key ID**: Your `SCW_OS_ACCESS_KEY` value
- **AWS Secret Access Key**: Your `SCW_OS_SECRET_KEY` value
- **Default region name**: `fr-par`
- **Default output format**: `json`

### List Snapshots

```powershell
# List all objects in the bucket
aws s3 ls s3://my-bucket-demo/ --profile scaleway --endpoint-url https://s3.fr-par.scw.cloud

# List objects with workspace prefix (e.g., gm-data/)
aws s3 ls s3://my-bucket-demo/gm-data/ --profile scaleway --endpoint-url https://s3.fr-par.scw.cloud --recursive

# List with human-readable sizes
aws s3 ls s3://my-bucket-demo/gm-data/ --profile scaleway --endpoint-url https://s3.fr-par.scw.cloud --recursive --human-readable
```

### One-Liner Without Profile

```powershell
# Set environment variables and list snapshots
$env:AWS_ACCESS_KEY_ID="SCWDM9FR5Q60PTTT78W4"
$env:AWS_SECRET_ACCESS_KEY="your-secret-key"
aws s3 ls s3://my-bucket-demo/gm-data/ --endpoint-url https://s3.fr-par.scw.cloud --recursive
```

### Download a Snapshot

```powershell
# Download a specific snapshot
aws s3 cp s3://my-bucket-demo/gm-data/snapshot-20250710-173000.tar.gz ./snapshot.tar.gz `
    --profile scaleway --endpoint-url https://s3.fr-par.scw.cloud
```

### Delete a Snapshot

```powershell
# Delete a specific snapshot
aws s3 rm s3://my-bucket-demo/gm-data/snapshot-20250710-173000.tar.gz `
    --profile scaleway --endpoint-url https://s3.fr-par.scw.cloud
```

## Files

| File | Description |
|------|-------------|
| `ccr-zai-sandbox.ps1` | Main sandbox script |
| `env` | Scaleway credentials (SCW_* variables) |
| `AGENTS.md` | Sandbox execution context |
| `CLAUDE.md` | Project-specific Claude rules |
| `USAGE.md` | This documentation file |