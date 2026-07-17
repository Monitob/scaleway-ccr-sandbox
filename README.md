# Scaleway CCR Sandbox

Cross-platform scripts to launch Claude Code inside an OpenSandbox sandbox configured for z.ai through Scaleway's OpenAI-compatible API.

## Overview

This repository provides scripts to run Claude Code (CCR) in an isolated container environment with z.ai as the AI provider. The scripts handle:

- Validating OpenSandbox, Podman, the sandbox image, and configuration
- Starting opensandbox-server when port 8080 is offline
- Creating an isolated sandbox
- Copying Claude/CCR configuration and the current project
- Configuring OPENAI_BASE_URL and OPENAI_API_KEY
- Optionally installing Go in the sandbox
- Launching `ccr code`
- Optionally snapshotting /workspace to Scaleway Object Storage
- Cleaning up the sandbox and server

## Available Scripts

| Platform | Script |
|----------|--------|
| Windows (PowerShell 7+) | `scaleway-ccr-sandbox.ps1` |
| Linux (Bash) | `scaleway-ccr-sandbox.sh` |

## Prerequisites

### Common Requirements

- **Podman** - Container runtime
- **OpenSandbox CLI** (`osb`) and **opensandbox-server** in PATH
- **claude-code-sandbox:latest** image
- **jq** - JSON processor (Linux version only)

### Windows-Specific

- Windows 11
- PowerShell 7+
- Podman Desktop / Podman Machine

### Linux-Specific

- Linux (tested on Ubuntu, Fedora, and similar distributions)
- Bash 4.0+

### Optional

- **Python + boto3** - Required for snapshot upload/restore functionality
- **Go** - Can be installed automatically in the sandbox

## Installation

### Quick Install (Recommended)

Use the automated installer script for your platform:

**Windows (PowerShell):**
```powershell
# Clone the repository
git clone https://github.com/Monitob/scaleway-ccr-sandbox.git
cd scaleway-ccr-sandbox

# Run the installer
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

**Linux/macOS (Bash):**
```bash
# Clone the repository
git clone https://github.com/Monitob/scaleway-ccr-sandbox.git
cd scaleway-ccr-sandbox

# Run the installer
./install.sh
```

The installer will:
- Check prerequisites (Podman, Python, pipx)
- Install OpenSandbox CLI and Server
- Build the sandbox image
- Create configuration files
- Set up shell wrappers for easy access

### Manual Installation

### 1. Install Podman

**Windows:**
```powershell
# Install via winget
winget install Podman.Podman-Desktop

# Or download from https://podman.io/
```

**Linux:**
```bash
# Ubuntu/Debian
sudo apt-get install podman

# Fedora
sudo dnf install podman

# Arch Linux
sudo pacman -S podman
```

### 2. Install OpenSandbox

Follow the OpenSandbox installation instructions for your platform. Ensure both `osb` and `opensandbox-server` are in your PATH.

### 3. Configure OpenSandbox CLI

```bash
osb config init
osb config set connection.domain localhost:8080
osb config set connection.protocol http
osb config set connection.api_key API_KEY_CUSTOM
```

### 4. Build the Sandbox Image

```bash
podman build -t claude-code-sandbox -f Dockerfile.sandbox .
```

### 5. Create Network Policy

Create the network policy file at `~/.opensandbox/policies/claude-egress.json`:

```json
{
  "apiVersion": "opensandbox/v1",
  "kind": "NetworkPolicy",
  "metadata": {
    "name": "claude-egress"
  },
  "spec": {
    "egress": [
      {
        "to": ["api.scaleway.ai"],
        "ports": [443]
      },
      {
        "to": ["github.com"],
        "ports": [443, 22]
      }
    ]
  }
}
```

## Usage

### Basic Usage

**Windows:**
```powershell
.\scaleway-ccr-sandbox.ps1
```

**Linux:**
```bash
chmod +x scaleway-ccr-sandbox.sh
./scaleway-ccr-sandbox.sh
```

### With Arguments

Pass arguments directly to `ccr code`:

**Windows:**
```powershell
.\scaleway-ccr-sandbox.ps1 --dangerously-skip-permissions
```

**Linux:**
```bash
./scaleway-ccr-sandbox.sh --dangerously-skip-permissions
```

### Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `SCW_GEN_SECRET_KEY` | z.ai API secret key | Falls back to `ZAI_API_KEY` |
| `SCW_GEN_BASE_URL` | z.ai API base URL | Falls back to `ZAI_API_ENDPOINT` |
| `SCW_GO_ENABLED` | Set to "true" or "1" to install Go in sandbox | `false` |
| `SCW_GO_VERSION` | Go version to install | `latest` |
| `SCW_BUCKET` | Bucket name for snapshot uploads | - |
| `SCW_BUCKET_ID` | Alternative bucket name for snapshots | - |
| `SCW_REGION` | Scaleway region for snapshots | `fr-par` |
| `SCW_OS_WORKINGSPACE` | Workspace prefix for organized S3 paths | Project name |
| `SCW_PERSISTENT_WORKSPACE` | Set to "true" for persistent workspace | `false` |
| `SCW_PERSISTENT_WORKSPACE_PATH` | Custom path for persistent workspace | `~/.opensandbox/workspaces/$name` |
| `ZAI_SNAPSHOT` | Set to "true" to snapshot workspace on exit | `false` |
| `ZAI_RESTORE_SNAPSHOT` | Snapshot name or "latest" to restore on start | - |
| `ZAI_AUTO_SYNC` | Set to "true" to enable auto-sync | `false` |
| `ZAI_SESSION_LOG_PATH` | Path for session logging | - |
| `SCW_INIT_SCRIPT` | Path to custom init script | - |
| `SCW_GIT_BRANCH` | Git branch to checkout/create | - |
| `SCW_GIT_CREATE_BRANCH` | Set to "true" to create branch if not exists | `false` |
| `SCW_OS_ACCESS_KEY` | Scaleway Object Storage access key | Falls back to `SCW_ACCESS_KEY` / `AWS_ACCESS_KEY_ID` |
| `SCW_OS_SECRET_KEY` | Scaleway Object Storage secret key | Falls back to `SCW_SECRET_KEY` / `AWS_SECRET_ACCESS_KEY` |
| `GIT_USER_NAME` | Git user name for sandbox | From host git config |
| `GIT_USER_EMAIL` | Git user email for sandbox | From host git config |

### Examples

#### Basic Usage with API Key

```bash
# Windows
$env:SCW_GEN_SECRET_KEY = "your_api_key"
.\scaleway-ccr-sandbox.ps1

# Linux
export SCW_GEN_SECRET_KEY="your_api_key"
./scaleway-ccr-sandbox.sh
```

#### With Go Installation

```bash
# Windows
$env:SCW_GO_ENABLED = "true"
$env:SCW_GO_VERSION = "1.22.0"
.\scaleway-ccr-sandbox.ps1

# Linux
export SCW_GO_ENABLED=true
export SCW_GO_VERSION=1.22.0
./scaleway-ccr-sandbox.sh
```

#### With Snapshot on Exit

```bash
# Windows
$env:ZAI_SNAPSHOT = "true"
$env:SCW_BUCKET = "my-backup-bucket"
.\scaleway-ccr-sandbox.ps1

# Linux
export ZAI_SNAPSHOT=true
export SCW_BUCKET=my-backup-bucket
./scaleway-ccr-sandbox.sh
```

#### Restore Latest Snapshot

```bash
# Windows
$env:ZAI_RESTORE_SNAPSHOT = "latest"
.\scaleway-ccr-sandbox.ps1

# Linux
export ZAI_RESTORE_SNAPSHOT=latest
./scaleway-ccr-sandbox.sh
```

#### Persistent Workspace

```bash
# Windows
$env:SCW_PERSISTENT_WORKSPACE = "true"
$env:SCW_PERSISTENT_WORKSPACE_PATH = "C:\Users\YourName\my-workspace"
.\scaleway-ccr-sandbox.ps1

# Linux
export SCW_PERSISTENT_WORKSPACE=true
export SCW_PERSISTENT_WORKSPACE_PATH=/home/username/my-workspace
./scaleway-ccr-sandbox.sh
```

#### Custom Init Script

```bash
# Windows
$env:SCW_INIT_SCRIPT = "C:\path\to\init.sh"
.\scaleway-ccr-sandbox.ps1

# Linux
export SCW_INIT_SCRIPT=/path/to/init.sh
./scaleway-ccr-sandbox.sh
```

#### Git Branch Configuration

```bash
# Windows
$env:SCW_GIT_BRANCH = "feature-branch"
$env:SCW_GIT_CREATE_BRANCH = "true"
.\scaleway-ccr-sandbox.ps1

# Linux
export SCW_GIT_BRANCH=feature-branch
export SCW_GIT_CREATE_BRANCH=true
./scaleway-ccr-sandbox.sh
```

## Features

### Snapshot and Restore

The scripts support snapshotting your workspace to Scaleway Object Storage and restoring it later:

- **Automatic snapshots** on exit with `ZAI_SNAPSHOT=true`
- **Restore on start** with `ZAI_RESTORE_SNAPSHOT=latest` or a specific snapshot name
- **Organized storage** using `SCW_OS_WORKINGSPACE` for path structure

### Persistent Workspace

Enable persistent workspace to maintain state between sessions:

```bash
export SCW_PERSISTENT_WORKSPACE=true
```

### Go Installation

Automatically install Go in the sandbox:

```bash
export SCW_GO_ENABLED=true
export SCW_GO_VERSION=1.22.0  # or "latest"
```

### Session Logging

Log the entire CCR session:

```bash
export ZAI_SESSION_LOG_PATH=/path/to/session.log
```

### Custom Init Script

Run a custom script after the sandbox is created:

```bash
export SCW_INIT_SCRIPT=/path/to/init.sh
```

## Troubleshooting

### OpenSandbox Server Won't Start

Check the logs at `~/.sandbox.log` and `~/.sandbox-error.log`.

### Podman Not Reachable

```bash
# Windows
podman machine start

# Linux
systemctl start podman
```

### Sandbox Creation Fails

Ensure the network policy file exists at `~/.opensandbox/policies/claude-egress.json`.

### Python/boto3 Required for Snapshots

If snapshot functionality is needed, install Python and boto3:

```bash
pip install boto3
```

### DNS Issues

The scripts automatically configure DNS to use Google (8.8.8.8) and Cloudflare (1.1.1.1) nameservers inside the sandbox.

## License

This project is provided as-is for use with OpenSandbox and Claude Code.

## Contributing

Contributions are welcome! Please ensure your changes work on both Windows and Linux platforms.