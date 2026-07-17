<#
.SYNOPSIS
  Installs Claude Code Router + OpenSandbox + Podman sandbox support on Windows.

.DESCRIPTION
  Windows-first adaptation of the Bash/macOS installer. It assumes Podman is
  running through a Podman Machine backed by WSL2 and configures a PowerShell
  launcher named `ccr-sandbox`.

.USAGE
  powershell -ExecutionPolicy Bypass -File .\install-claude-code-podman-sandbox-windows.ps1
#>

[CmdletBinding()]
param(
  [switch]$Force,
  [switch]$SkipImageBuild,
  [switch]$SkipOpenSandboxInstall
)

$ErrorActionPreference = 'Stop'

function Write-Info    { param([string]$Message) Write-Host "ℹ️  $Message" -ForegroundColor Cyan }
function Write-Success { param([string]$Message) Write-Host "✅ $Message" -ForegroundColor Green }
function Write-Warn    { param([string]$Message) Write-Host "⚠️  $Message" -ForegroundColor Yellow }
function Write-Fail    { param([string]$Message) Write-Host "❌ $Message" -ForegroundColor Red }

function Test-Command {
  param([Parameter(Mandatory)][string]$Name)
  return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}


function Add-PipxPathToProcess {
  $candidatePaths = @(
    (Join-Path $HOME '.local\bin'),
    (Join-Path $env:APPDATA 'Python\Scripts')
  )

  foreach ($candidate in $candidatePaths) {
    if ((Test-Path $candidate) -and (($env:PATH -split ';') -notcontains $candidate)) {
      $env:PATH = "$candidate;$env:PATH"
    }
  }
}

function New-RandomApiKey {
  return [guid]::NewGuid().ToString()
}

function ConvertTo-TomlString {
  param([Parameter(Mandatory)][string]$Value)
  $escaped = $Value -replace '\\','\\' -replace '"','\"'
  return '"' + $escaped + '"'
}

function Set-TomlKey {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Key,
    [Parameter(Mandatory)][string]$Value,
    [string]$InsertAfterPattern = '^\[server\]'
  )

  if (-not (Test-Path $Path)) {
    Set-Content -Path $Path -Value @('[server]') -Encoding UTF8
  }

  $lines = @(Get-Content -Path $Path -ErrorAction Stop)
  $keyPattern = '^\s*' + [regex]::Escape($Key) + '\s*='

  if ($lines | Where-Object { $_ -match $keyPattern }) {
    $lines = $lines | ForEach-Object {
      if ($_ -match $keyPattern) { "$Key = $Value" } else { $_ }
    }
  }
  else {
    $out = New-Object System.Collections.Generic.List[string]
    $inserted = $false
    foreach ($line in $lines) {
      $out.Add($line)
      if (-not $inserted -and $line -match $InsertAfterPattern) {
        $out.Add("$Key = $Value")
        $inserted = $true
      }
    }
    if (-not $inserted) {
      $out.Insert(0, "$Key = $Value")
    }
    $lines = $out.ToArray()
  }

  Set-Content -Path $Path -Value $lines -Encoding UTF8
}

function Stop-OpenSandboxServer {
  Write-Info "Stopping existing OpenSandbox server processes, if any..."
  $processes = Get-CimInstance Win32_Process |
    Where-Object { $_.CommandLine -match 'opensandbox-server' -or $_.Name -match '^opensandbox-server(\.exe)?$' }

  foreach ($p in $processes) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
  }
}

function Test-TcpPort {
  param([string]$HostName = '127.0.0.1', [int]$Port = 8080)
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $iar = $client.BeginConnect($HostName, $Port, $null, $null)
    $success = $iar.AsyncWaitHandle.WaitOne(500, $false)
    if (-not $success) { return $false }
    $client.EndConnect($iar)
    return $true
  }
  catch { return $false }
  finally { $client.Close() }
}

function Check-Prerequisites {
  Write-Info "Checking Windows prerequisites..."
  $missing = @()

  if (-not (Test-Command podman)) { $missing += 'Podman CLI' }
  if (-not (Test-Command python)) { $missing += 'Python 3.10+' }

  if ($missing.Count -gt 0) {
    Write-Fail "Missing prerequisites: $($missing -join ', ')"
    Write-Host ""
    Write-Host "Install suggestions:"
    Write-Host "  winget install RedHat.Podman"
    Write-Host "  winget install Python.Python.3.12"
    Write-Host "  winget install Microsoft.PowerShell"
    Write-Host ""
    Write-Host "Then initialize/start Podman Machine:"
    Write-Host "  podman machine init"
    Write-Host "  podman machine start"
    throw "Missing prerequisites"
  }

  $podmanInfo = & podman info 2>$null
  if ($LASTEXITCODE -ne 0) {
    Write-Fail "Podman is installed but not reachable. Start the Podman machine:"
    Write-Host "  podman machine init"
    Write-Host "  podman machine start"
    throw "Podman not reachable"
  }

  $pythonVersion = (& python --version 2>&1) -join ' '
  Write-Info $pythonVersion
  Write-Success "Prerequisites look good"
}

function Install-OpenSandbox {
  if ($SkipOpenSandboxInstall) {
    Write-Warn "Skipping OpenSandbox installation"
    return
  }

  Write-Info "Installing pipx and OpenSandbox tools..."
  & python -m pip install --user --upgrade pip pipx
  & python -m pipx ensurepath
  Add-PipxPathToProcess

  $osbServerExists = Test-Command opensandbox-server
  $osbCliExists = Test-Command osb

  if ($osbServerExists -and $osbCliExists -and -not $Force) {
    Write-Success "OpenSandbox tools already installed"
    return
  }

  if ($Force) {
    Stop-OpenSandboxServer
    & python -m pipx reinstall opensandbox-server 2>$null
    if ($LASTEXITCODE -ne 0) { & python -m pipx install opensandbox-server --force }
    & python -m pipx reinstall opensandbox-cli 2>$null
    if ($LASTEXITCODE -ne 0) { & python -m pipx install opensandbox-cli --force }
  }
  else {
    & python -m pipx install opensandbox-server
    & python -m pipx install opensandbox-cli
  }

  Write-Success "OpenSandbox Server and CLI installed"
}

function Configure-OpenSandboxServer {
  Write-Info "Configuring OpenSandbox server..."

  $openSandboxDir = Join-Path $HOME '.opensandbox'
  New-Item -ItemType Directory -Force -Path $openSandboxDir | Out-Null

  $keyFile = Join-Path $openSandboxDir '.server_api_key'
  $serverConfig = Join-Path $HOME '.sandbox.toml'

  if ((Test-Path $keyFile) -and -not $Force) {
    $apiKey = (Get-Content $keyFile -Raw).Trim()
    Write-Info "Using existing API key: $($apiKey.Substring(0, [Math]::Min(8, $apiKey.Length)))...**"
  }
  else {
    $apiKey = New-RandomApiKey
    Set-Content -Path $keyFile -Value $apiKey -Encoding UTF8
    Write-Info "Generated new API key: $($apiKey.Substring(0, 8))...**"
  }

  if ((-not (Test-Path $serverConfig)) -or $Force) {
    & opensandbox-server init-config $serverConfig --example docker --force
  }

  Set-TomlKey -Path $serverConfig -Key 'api_key' -Value (ConvertTo-TomlString $apiKey)
  Set-TomlKey -Path $serverConfig -Key 'network_mode' -Value '"bridge"'

  # Windows path example: C:\Users\you. OpenSandbox uses this allowlist before mounting host paths.
  $allowedHome = '[' + (ConvertTo-TomlString $HOME) + ']'
  Set-TomlKey -Path $serverConfig -Key 'allowed_host_paths' -Value $allowedHome

  Write-Success "Server config written to $serverConfig"
  return $apiKey
}

function Configure-OpenSandboxCli {
  param([Parameter(Mandatory)][string]$ApiKey)
  Write-Info "Configuring OpenSandbox CLI..."

  $configDir = Join-Path $HOME '.opensandbox'
  New-Item -ItemType Directory -Force -Path $configDir | Out-Null
  $cliConfig = Join-Path $configDir 'config.toml'

  @"
# OpenSandbox CLI configuration
# Priority: CLI flags > environment variables > this file > SDK defaults

[connection]
api_key = "$ApiKey"
domain = "localhost:8080"
protocol = "http"
request_timeout = 60
use_server_proxy = false

[output]
color = true

[defaults]
# image = "python:3.11"
# timeout = "10m"
"@ | Set-Content -Path $cliConfig -Encoding UTF8

  & osb config show *> $null
  if ($LASTEXITCODE -ne 0) { throw "OpenSandbox CLI verification failed" }
  Write-Success "CLI config written to $cliConfig"
}

function Create-ClaudeCodeImage {
  if ($SkipImageBuild) {
    Write-Warn "Skipping Podman image build"
    return
  }

  Write-Info "Creating Claude Code sandbox image..."
  $imageDir = Join-Path $HOME '.opensandbox\images\claude-code'
  New-Item -ItemType Directory -Force -Path $imageDir | Out-Null
  $containerFile = Join-Path $imageDir 'Containerfile'

  @'
FROM node:20-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl ca-certificates python3 python3-pip python3-venv \
    build-essential ripgrep fd-find jq unzip tar \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code @musistudio/claude-code-router

RUN mkdir -p /workspace
WORKDIR /workspace
CMD ["sleep", "infinity"]
'@ | Set-Content -Path $containerFile -Encoding UTF8

  $imageExists = $false
  & podman image inspect claude-code-sandbox:latest *> $null
  if ($LASTEXITCODE -eq 0) { $imageExists = $true }

  if ($imageExists -and -not $Force) {
    Write-Success "Image claude-code-sandbox:latest already exists"
    return
  }

  Push-Location $imageDir
  try {
    & podman build -t claude-code-sandbox:latest .
    if ($LASTEXITCODE -ne 0) { throw "Podman image build failed" }
  }
  finally { Pop-Location }

  Write-Success "Image claude-code-sandbox:latest built"
}

function Pull-OpenSandboxImages {
  Write-Info "Pulling OpenSandbox internal images..."
  & podman pull opensandbox/egress:v1.1.3
  if ($LASTEXITCODE -ne 0) { Write-Warn "Could not pull opensandbox/egress:v1.1.3; OpenSandbox may pull it later" }
  & podman pull opensandbox/execd:v1.0.20
  if ($LASTEXITCODE -ne 0) { Write-Warn "Could not pull opensandbox/execd:v1.0.20; OpenSandbox may pull it later" }
  Write-Success "Internal image preparation complete"
}

function Configure-EgressPolicy {
  Write-Info "Creating egress policy..."
  $policyDir = Join-Path $HOME '.opensandbox\policies'
  New-Item -ItemType Directory -Force -Path $policyDir | Out-Null
  $policyFile = Join-Path $policyDir 'claude-egress.json'

  $domains = @(
    'codex.datax.iliad.fr',
    'iliad.codix.scw.eu',
    'api.scaleway.ai',
    'registry.npmjs.org',
    '*.npmjs.org',
    'pypi.org',
    'files.pythonhosted.org',
    'github.com',
    '*.githubusercontent.com',
    'codeload.github.com'
  )

  $policy = [ordered]@{
    defaultAction = 'deny'
    egress = @($domains | ForEach-Object { [ordered]@{ action = 'allow'; target = $_ } })
  }

  $policy | ConvertTo-Json -Depth 5 | Set-Content -Path $policyFile -Encoding UTF8
  Write-Success "Egress policy written to $policyFile"
}

function Create-GlobalRules {
  Write-Info "Creating global CLAUDE.md rules..."
  $claudeDir = Join-Path $HOME '.claude'
  New-Item -ItemType Directory -Force -Path $claudeDir | Out-Null
  $rulesFile = Join-Path $claudeDir 'CLAUDE.md'

  @'
## EXECUTION CONTEXT: ISOLATED WINDOWS PODMAN SANDBOX

You are running inside an isolated Linux container managed by OpenSandbox and Podman on Windows.

### Environment
- Working directory: `/workspace`.
- `/workspace` is a bind mount of the Windows project directory when `ccr-sandbox` runs in normal mode.
- Edits made inside `/workspace` are reflected on the Windows host.
- Git works normally inside `/workspace`.

### Network
- Outbound network traffic is filtered by OpenSandbox egress policy.
- Model traffic must go through Claude Code Router (`ccr`).
- If a network command fails, ask the user to allowlist the required domain.

### Safety boundary
- Do not assume access outside `/workspace`.
- Host credentials and files are not available unless explicitly copied or mounted.
'@ | Set-Content -Path $rulesFile -Encoding UTF8

  Write-Success "Global rules written to $rulesFile"
}

function Install-PowerShellWrapper {
  Write-Info "Installing PowerShell wrapper..."
  $binDir = Join-Path $HOME '.opensandbox\bin'
  New-Item -ItemType Directory -Force -Path $binDir | Out-Null

  $sourceWrapper = Join-Path $PSScriptRoot 'ccr-sandbox-windows.ps1'
  $targetWrapper = Join-Path $binDir 'ccr-sandbox.ps1'

  if (Test-Path $sourceWrapper) {
    Copy-Item -Force $sourceWrapper $targetWrapper
  }
  else {
    Write-Warn "ccr-sandbox-windows.ps1 not found next to installer; wrapper will not be copied automatically"
    return
  }

  $profilePath = $PROFILE.CurrentUserCurrentHost
  $profileDir = Split-Path -Parent $profilePath
  New-Item -ItemType Directory -Force -Path $profileDir | Out-Null

  $profileLine = "function ccr-sandbox { & `"$targetWrapper`" @args }"
  if ((-not (Test-Path $profilePath)) -or -not ((Get-Content $profilePath -Raw) -match [regex]::Escape($targetWrapper))) {
    Add-Content -Path $profilePath -Value "`n# Claude Code Router OpenSandbox wrapper`n$profileLine`n"
    Write-Success "Added ccr-sandbox function to $profilePath"
  }
  else {
    Write-Success "PowerShell profile already references the wrapper"
  }

  Write-Host ""
  Write-Info "Reload your PowerShell profile:"
  Write-Host "  . `$PROFILE"
}

function Check-CcrConfig {
  Write-Info "Checking Claude Code Router config..."
  $ccrDir = Join-Path $HOME '.claude-code-router'
  New-Item -ItemType Directory -Force -Path $ccrDir | Out-Null
  $configFile = Join-Path $ccrDir 'config.json'

  if (Test-Path $configFile) {
    $content = Get-Content $configFile -Raw
    if ($content -match 'REPLACE_WITH|your-api-key') {
      Write-Warn "CCR config exists but appears to contain a placeholder API key: $configFile"
    }
    else {
      Write-Success "CCR config found: $configFile"
    }
    return
  }

  @'
{
  "LOG": true,
  "HOST": "127.0.0.1",
  "PORT": 3456,
  "Providers": [
    {
      "name": "codex",
      "api_base_url": "https://codex.datax.iliad.fr/v1/chat/completions",
      "api_key": "REPLACE_WITH_YOUR_API_KEY",
      "models": ["Qwen/Qwen3.6-35B"]
    }
  ]
}
'@ | Set-Content -Path $configFile -Encoding UTF8

  Write-Warn "Created example CCR config. Replace the API key before using: $configFile"
}

function Final-Verification {
  Write-Info "Final verification..."
  $errors = 0

  $items = @(
    @{ Name = 'Server config'; Path = (Join-Path $HOME '.sandbox.toml') },
    @{ Name = 'CLI config'; Path = (Join-Path $HOME '.opensandbox\config.toml') },
    @{ Name = 'Egress policy'; Path = (Join-Path $HOME '.opensandbox\policies\claude-egress.json') },
    @{ Name = 'Global rules'; Path = (Join-Path $HOME '.claude\CLAUDE.md') },
    @{ Name = 'PowerShell wrapper'; Path = (Join-Path $HOME '.opensandbox\bin\ccr-sandbox.ps1') }
  )

  foreach ($item in $items) {
    if (Test-Path $item.Path) { Write-Success "$($item.Name): OK" }
    else { Write-Fail "$($item.Name): missing at $($item.Path)"; $errors++ }
  }

  & podman image inspect claude-code-sandbox:latest *> $null
  if ($LASTEXITCODE -eq 0) { Write-Success "Podman image: OK" }
  elseif (-not $SkipImageBuild) { Write-Fail "Podman image missing"; $errors++ }

  if ($errors -gt 0) { throw "$errors verification error(s)" }
}

Write-Host ""
Write-Host "================================================================"
Write-Host " Claude Code Sandbox with OpenSandbox + Podman on Windows"
Write-Host "================================================================"
Write-Host ""

Check-Prerequisites
Install-OpenSandbox
$apiKey = Configure-OpenSandboxServer
Configure-OpenSandboxCli -ApiKey $apiKey
Create-ClaudeCodeImage
Pull-OpenSandboxImages
Configure-EgressPolicy
Create-GlobalRules
Check-CcrConfig
Install-PowerShellWrapper
Final-Verification

Write-Host ""
Write-Success "Installation complete"
Write-Host ""
Write-Host "Usage:"
Write-Host "  . `$PROFILE"
Write-Host "  cd C:\path\to\your\project"
Write-Host "  ccr-sandbox"
Write-Host ""
Write-Host "Options:"
Write-Host "  ccr-sandbox -ForceRestart"
Write-Host "  ccr-sandbox -SkipDnsFix"
Write-Host ""
