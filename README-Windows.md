# Scaleway CCR Sandbox - Windows Installation Guide

This is the Windows/PowerShell version of the Podman + OpenSandbox Claude Code sandbox setup for Scaleway's z.ai API.

## Quick Start

**Use the new automated installer** (recommended):

```powershell
# Clone the repository
git clone git@github.com:Monitob/scaleway-ccr-sandbox.git
cd scaleway-ccr-sandbox

# Run the installer
powershell -ExecutionPolicy Bypass -File .\install.ps1

# Reload your profile
. $PROFILE
```

## Why this Windows version is different

The original scripts were Bash/zsh oriented. On Windows, the launcher must avoid Unix-only tools such as `pgrep`, `pkill`, `sed`, `jq`, process substitution, and zsh `always` blocks.

This version uses:

- PowerShell 5.1+ compatible syntax
- ASCII-only files to avoid Windows PowerShell encoding parser errors
- `try/catch/finally` cleanup
- native PowerShell JSON parsing instead of `jq`
- a Windows project bind mount into `/workspace`

## Prerequisites

Install Podman and Python first:

```powershell
winget install RedHat.Podman
winget install Python.Python.3.12
```

Start Podman Machine:

```powershell
podman machine init
podman machine start
podman info
```

## Manual Installation

If you prefer manual installation, use the legacy installer:

```powershell
powershell -ExecutionPolicy Bypass -File .\install-claude-code-podman-sandbox-windows.ps1
. $PROFILE
```

## Run Claude Code in a sandbox

```powershell
cd D:\jbern\workingspace\src\gitlab.com\your-project
ccr-sandbox
```

The project is mounted into the Linux container at `/workspace`, so file edits should be reflected on Windows.

## Options

```powershell
ccr-sandbox -ForceRestart
ccr-sandbox -SkipDnsFix
ccr-sandbox -- --dangerously-skip-permissions
```

## Important files

| Windows path | Purpose |
|---|---|
| `$HOME\.sandbox.toml` | OpenSandbox server config |
| `$HOME\.opensandbox\config.toml` | OpenSandbox CLI config |
| `$HOME\.opensandbox\policies\claude-egress.json` | Egress allowlist |
| `$HOME\.opensandbox\bin\ccr-sandbox.ps1` | Installed launcher |
| `$HOME\.claude\CLAUDE.md` | Global Claude sandbox rules |
| `$HOME\.claude-code-router\config.json` | Claude Code Router provider config |
| `$HOME\.sandbox.log` | OpenSandbox server stdout log |
| `$HOME\.sandbox.err.log` | OpenSandbox server stderr log |

## Fixing the parser error you saw

If Windows PowerShell shows errors such as:

```text
Token unexpected in expression or statement
Missing string terminator
```

replace the old generated `.ps1` files with this fixed version. The earlier file contained Unicode symbols and fragile quoting that Windows PowerShell 5.1 could misread when the file had no UTF-8 BOM.

## Troubleshooting

### Podman not reachable

```powershell
podman machine start
podman info
```

### ccr-sandbox command not found

Reload your PowerShell profile:

```powershell
. $PROFILE
```

Or call the installed launcher directly:

```powershell
powershell -ExecutionPolicy Bypass -File "$HOME\.opensandbox\bin\ccr-sandbox.ps1"
```

### OpenSandbox server does not start

Check logs:

```powershell
Get-Content $HOME\.sandbox.log -Tail 50
Get-Content $HOME\.sandbox.err.log -Tail 50
```

### Bind mount path denied

The installer adds these to `allowed_host_paths` in `$HOME\.sandbox.toml`:

- `$HOME`
- the directory where the installer was run
- the current drive root, for example `D:\`

If you run projects from another drive later, add that drive root to `allowed_host_paths`, then run:

```powershell
ccr-sandbox -ForceRestart
```

### CCR API fails

Check that the egress policy contains the same host as your CCR config:

```powershell
Get-Content $HOME\.opensandbox\policies\claude-egress.json
Get-Content $HOME\.claude-code-router\config.json
```
