#requires -Version 7.0
<#
.SYNOPSIS
  Installs the Scaleway CCR Sandbox on Windows.

.DESCRIPTION
  Windows PowerShell installer for the Scaleway CCR Sandbox project.
  It automates the setup of:
  - Podman verification
  - OpenSandbox CLI and Server installation
  - Sandbox image build
  - Configuration files creation
  - PowerShell profile setup for easy access

.USAGE
  powershell -ExecutionPolicy Bypass -File .\install.ps1

.PARAMETER Force
  Force reinstallation and overwrite existing configurations.

.PARAMETER SkipImageBuild
  Skip building the Podman sandbox image.

.PARAMETER SkipOpenSandboxInstall
  Skip OpenSandbox installation (use if already installed).
#>

[CmdletBinding()]
param(
  [switch]$Force,
  [switch]$SkipImageBuild,
  [switch]$SkipOpenSandboxInstall,
  [string]$ApiKey
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Helper Functions
# ---------------------------------------------------------------------------

function Write-Info    { param([string]$Message) Write-Host "ℹ️  $Message" -ForegroundColor Cyan }
function Write-Success { param([string]$Message) Write-Host "✅ $Message" -ForegroundColor Green }
function Write-Warn    { param([string]$Message) Write-Host "⚠️  $Message" -ForegroundColor Yellow }
function Write-Fail    { param([string]$Message) Write-Host "❌ $Message" -ForegroundColor Red }
function Write-Step    { param([string]$Message) Write-Host "`n📍 $Message" -ForegroundColor White }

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
  Write-Info "Stopping existing OpenSandbox server processes..."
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

# ---------------------------------------------------------------------------
# Installation Steps
# ---------------------------------------------------------------------------

function Check-Prerequisites {
  Write-Step "Checking prerequisites..."
  $missing = @()

  if (-not (Test-Command podman)) { $missing += 'Podman' }
  if (-not (Test-Command python)) { $missing += 'Python 3.10+' }

  if ($missing.Count -gt 0) {
    Write-Fail "Missing prerequisites: $($missing -join ', ')"
    Write-Host ""
    Write-Host "Install with winget:"
    Write-Host "  winget install RedHat.Podman"
    Write-Host "  winget install Python.Python.3.12"
    Write-Host ""
    Write-Host "Then start Podman machine:"
    Write-Host "  podman machine init"
    Write-Host "  podman machine start"
    throw "Missing prerequisites"
  }

  $podmanInfo = & podman info 2>$null
  if ($LASTEXITCODE -ne 0) {
    Write-Fail "Podman is not reachable. Start the Podman machine:"
    Write-Host "  podman machine start"
    throw "Podman not reachable"
  }

  $pythonVersion = (& python --version 2>&1) -join ' '
  Write-Info "$pythonVersion detected"
  Write-Success "Prerequisites OK"
}

function Install-OpenSandbox {
  if ($SkipOpenSandboxInstall) {
    Write-Warn "Skipping OpenSandbox installation"
    return
  }

  Write-Step "Installing pipx and OpenSandbox tools..."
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
  Write-Step "Configuring OpenSandbox server..."

  $openSandboxDir = Join-Path $HOME '.opensandbox'
  New-Item -ItemType Directory -Force -Path $openSandboxDir | Out-Null

  $keyFile = Join-Path $openSandboxDir '.server_api_key'
  $serverConfig = Join-Path $HOME '.sandbox.toml'

  if ((Test-Path $keyFile) -and -not $Force) {
    $apiKey = (Get-Content $keyFile -Raw).Trim()
    Write-Info "Using existing API key: $($apiKey.Substring(0, [Math]::Min(8, $apiKey.Length)))...**"
  }
  else {
    $apiKey = if ($ApiKey) { $ApiKey } else { New-RandomApiKey }
    Set-Content -Path $keyFile -Value $apiKey -Encoding UTF8
    Write-Info "Generated API key: $($apiKey.Substring(0, 8))...**"
  }

  if ((-not (Test-Path $serverConfig)) -or $Force) {
    & opensandbox-server init-config $serverConfig --example docker --force
  }

  Set-TomlKey -Path $serverConfig -Key 'api_key' -Value (ConvertTo-TomlString $apiKey)
  Set-TomlKey -Path $serverConfig -Key 'network_mode' -Value '"bridge"'

  $allowedHome = '[' + (ConvertTo-TomlString $HOME) + ']'
  Set-TomlKey -Path $serverConfig -Key 'allowed_host_paths' -Value $allowedHome

  Write-Success "Server config: $serverConfig"
  return $apiKey
}

function Configure-OpenSandboxCli {
  param([Parameter(Mandatory)][string]$ApiKey)
  Write-Step "Configuring OpenSandbox CLI..."

  $configDir = Join-Path $HOME '.opensandbox'
  New-Item -ItemType Directory -Force -Path $configDir | Out-Null
  $cliConfig = Join-Path $configDir 'config.toml'

@"
# OpenSandbox CLI configuration
[connection]
api_key = "$ApiKey"
domain = "localhost:8080"
protocol = "http"
request_timeout = 60
use_server_proxy = false

[output]
color = true
"@ | Set-Content -Path $cliConfig -Encoding UTF8

  Write-Success "CLI config: $cliConfig"
}

function Create-ClaudeCodeImage {
  if ($SkipImageBuild) {
    Write-Warn "Skipping Podman image build"
    return
  }

  Write-Step "Building Claude Code sandbox image..."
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
  Write-Step "Pulling OpenSandbox internal images..."
  & podman pull opensandbox/egress:v1.1.3
  if ($LASTEXITCODE -ne 0) { Write-Warn "Could not pull opensandbox/egress:v1.1.3" }
  & podman pull opensandbox/execd:v1.0.20
  if ($LASTEXITCODE -ne 0) { Write-Warn "Could not pull opensandbox/execd:v1.0.20" }
  Write-Success "Internal images ready"
}

function Configure-EgressPolicy {
  Write-Step "Creating egress policy..."
  $policyDir = Join-Path $HOME '.opensandbox\policies'
  New-Item -ItemType Directory -Force -Path $policyDir | Out-Null
  $policyFile = Join-Path $policyDir 'claude-egress.json'

  $policy = @{
    defaultAction = 'deny'
    egress = @(
      @{ action = 'allow'; target = 'codex.datax.iliad.fr' },
      @{ action = 'allow'; target = 'iliad.codix.scw.eu' },
      @{ action = 'allow'; target = 'api.scaleway.ai' },
      @{ action = 'allow'; target = 'registry.npmjs.org' },
      @{ action = 'allow'; target = '*.npmjs.org' },
      @{ action = 'allow'; target = 'pypi.org' },
      @{ action = 'allow'; target = 'files.pythonhosted.org' },
      @{ action = 'allow'; target = 'github.com' },
      @{ action = 'allow'; target = '*.githubusercontent.com' },
      @{ action = 'allow'; target = 'codeload.github.com' },
      @{ action = 'allow'; target = 'gitlab.com' },
      @{ action = 'allow'; target = '*.gitlab.com' }
    )
  }

  $policy | ConvertTo-Json -Depth 5 | Set-Content -Path $policyFile -Encoding UTF8
  Write-Success "Egress policy: $policyFile"
}

function Create-GlobalRules {
  Write-Step "Creating global CLAUDE.md rules..."
  $claudeDir = Join-Path $HOME '.claude'
  New-Item -ItemType Directory -Force -Path $claudeDir | Out-Null
  $rulesFile = Join-Path $claudeDir 'CLAUDE.md'

  $rulesContent = @'
## EXECUTION CONTEXT: ISOLATED WINDOWS PODMAN SANDBOX

You are running inside an isolated Linux container managed by OpenSandbox and Podman on Windows.

### Environment
- Working directory: `/workspace`.
- `/workspace` is a bind mount of the Windows project directory.
- Edits made inside `/workspace` are reflected on the Windows host.
- Git works normally inside `/workspace`.

### Network
- Outbound network traffic is filtered by OpenSandbox egress policy.
- Model traffic must go through Claude Code Router (ccr).

### Safety boundary
- Do not assume access outside `/workspace`.
- Host credentials and files are not available unless explicitly mounted.
'@

  Set-Content -Path $rulesFile -Value $rulesContent -Encoding UTF8
  Write-Success "Global rules: $rulesFile"
}

function Install-PowerShellWrapper {
  Write-Step "Installing PowerShell wrapper..."
  $binDir = Join-Path $HOME '.opensandbox\bin'
  New-Item -ItemType Directory -Force -Path $binDir | Out-Null

  # Get the directory where this installer script is located
  $installerDir = Split-Path -Parent $MyInvocation.MyCommand.Path
  $sourceWrapper = Join-Path $installerDir 'scaleway-ccr-sandbox.ps1'
  $targetWrapper = Join-Path $binDir 'scaleway-ccr-sandbox.ps1'

  if (Test-Path $sourceWrapper) {
    Copy-Item -Force $sourceWrapper $targetWrapper
    Write-Success "Copied scaleway-ccr-sandbox.ps1 to $binDir"
  }
  else {
    Write-Warn "scaleway-ccr-sandbox.ps1 not found at $sourceWrapper"
  }

  # Add to PowerShell profile
  $profilePath = $PROFILE.CurrentUserCurrentHost
  $profileDir = Split-Path -Parent $profilePath
  New-Item -ItemType Directory -Force -Path $profileDir | Out-Null

  $profileLine = "function scaleway-ccr-sandbox { & `"$targetWrapper`" @args }"
  $aliasLine = "Set-Alias -Name ccr-sandbox -Value scaleway-ccr-sandbox -Scope Global -Force"
  
  $profileContent = "`n# Scaleway CCR Sandbox`n$profileLine`n$aliasLine`n"
  
  if (-not (Test-Path $profilePath)) {
    Set-Content -Path $profilePath -Value $profileContent -Encoding UTF8
  }
  elseif (-not ((Get-Content $profilePath -Raw) -match 'scaleway-ccr-sandbox')) {
    Add-Content -Path $profilePath -Value $profileContent
  }

  Write-Success "PowerShell profile updated: $profilePath"
  Write-Host ""
  Write-Info "Reload your profile with: . `$PROFILE"
}

function Create-EnvTemplate {
  Write-Step "Creating .env template..."
  $envTemplate = Join-Path $PSScriptRoot '.env.template'
  
  if (-not (Test-Path $envTemplate)) {
    $templateContent = @'
# Scaleway Generative API credentials (required)
SCW_GEN_SECRET_KEY=your-generative-api-key
SCW_GEN_BASE_URL=https://api.scaleway.ai/your-project-id/v1

# Scaleway Object Storage credentials (for snapshots)
SCW_OS_ACCESS_KEY=SCWXXXXXXXXXXXXXXX
SCW_OS_SECRET_KEY=your-object-storage-secret-key
SCW_BUCKET_ID=your-bucket-name

# Optional: Workspace organization
SCW_OS_WORKINGSPACE=my-project/

# Optional: Enable snapshot on exit
# ZAI_SNAPSHOT=true

# Optional: Restore snapshot on start
# ZAI_RESTORE_SNAPSHOT=latest
'@
    Set-Content -Path $envTemplate -Value $templateContent -Encoding UTF8
    Write-Success "Created .env.template"
  }
}

function Final-Verification {
  Write-Step "Final verification..."
  $errors = 0

  $items = @(
    @{ Name = 'Server config'; Path = (Join-Path $HOME '.sandbox.toml') },
    @{ Name = 'CLI config'; Path = (Join-Path $HOME '.opensandbox\config.toml') },
    @{ Name = 'Egress policy'; Path = (Join-Path $HOME '.opensandbox\policies\claude-egress.json') },
    @{ Name = 'Global rules'; Path = (Join-Path $HOME '.claude\CLAUDE.md') },
    @{ Name = 'PowerShell wrapper'; Path = (Join-Path $HOME '.opensandbox\bin\scaleway-ccr-sandbox.ps1') }
  )

  foreach ($item in $items) {
    if (Test-Path $item.Path) { Write-Success "$($item.Name): OK" }
    else { Write-Fail "$($item.Name): missing"; $errors++ }
  }

  & podman image inspect claude-code-sandbox:latest *> $null
  if ($LASTEXITCODE -eq 0) { Write-Success "Podman image: OK" }
  elseif (-not $SkipImageBuild) { Write-Fail "Podman image missing"; $errors++ }

  if ($errors -gt 0) { throw "$errors verification error(s)" }
}

# ---------------------------------------------------------------------------
# Main Installation Flow
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host " Scaleway CCR Sandbox Installer" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""

try {
  Check-Prerequisites
  Install-OpenSandbox
  $apiKey = Configure-OpenSandboxServer
  Configure-OpenSandboxCli -ApiKey $apiKey
  Create-ClaudeCodeImage
  Pull-OpenSandboxImages
  Configure-EgressPolicy
  Create-GlobalRules
  Create-EnvTemplate
  Install-PowerShellWrapper
  Final-Verification

  Write-Host ""
  Write-Host "================================================================" -ForegroundColor Green
  Write-Host " Installation Complete!" -ForegroundColor Green
  Write-Host "================================================================" -ForegroundColor Green
  Write-Host ""
  Write-Host "Next steps:" -ForegroundColor Cyan
  Write-Host ""
  Write-Host "1. Reload your PowerShell profile:" -ForegroundColor White
  Write-Host "   . `$PROFILE" -ForegroundColor Gray
  Write-Host ""
  Write-Host "2. Navigate to your project directory:" -ForegroundColor White
  Write-Host "   cd C:\path\to\your\project" -ForegroundColor Gray
  Write-Host ""
  Write-Host "3. Create your .env file with your Scaleway credentials:" -ForegroundColor White
  Write-Host "   Copy .env.template to .env and fill in your credentials" -ForegroundColor Gray
  Write-Host ""
  Write-Host "4. Run the sandbox:" -ForegroundColor White
  Write-Host "   scaleway-ccr-sandbox" -ForegroundColor Gray
  Write-Host "   # or" -ForegroundColor Gray
  Write-Host "   ccr-sandbox" -ForegroundColor Gray
  Write-Host ""
  Write-Host "For more options, see USAGE.md" -ForegroundColor Cyan
  Write-Host ""
}
catch {
  Write-Fail "Installation failed: $_"
  exit 1
}