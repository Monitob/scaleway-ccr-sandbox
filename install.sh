#!/usr/bin/env bash
# =============================================================================
# Scaleway CCR Sandbox Installer (Linux/macOS)
# =============================================================================
# 
# This script automates the installation of the Scaleway CCR Sandbox on
# Linux and macOS systems.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/Monitob/scaleway-ccr-sandbox/main/install.sh | bash
#   # or
#   ./install.sh
#
# Options:
#   --force              Force reinstallation
#   --skip-image-build   Skip building the Podman image
#   --skip-osb-install   Skip OpenSandbox installation
#
# =============================================================================

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
WHITE='\033[1;37m'
NC='\033[0m' # No Color

# ---------------------------------------------------------------------------
# Helper Functions
# ---------------------------------------------------------------------------

info() {
    echo -e "${CYAN}ℹ️  $1${NC}"
}

success() {
    echo -e "${GREEN}✅ $1${NC}"
}

warn() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

fail() {
    echo -e "${RED}❌ $1${NC}"
}

step() {
    echo -e "\n${WHITE}📍 $1${NC}"
}

die() {
    fail "$1"
    exit 1
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

FORCE=false
SKIP_IMAGE_BUILD=false
SKIP_OSB_INSTALL=false

HOME_DIR="${HOME}"
OPENDB_DIR="${HOME_DIR}/.opensandbox"
SANDBOX_IMAGE="claude-code-sandbox:latest"

# ---------------------------------------------------------------------------
# Parse Arguments
# ---------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case $1 in
        --force)
            FORCE=true
            shift
            ;;
        --skip-image-build)
            SKIP_IMAGE_BUILD=true
            shift
            ;;
        --skip-osb-install)
            SKIP_OSB_INSTALL=true
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --force              Force reinstallation"
            echo "  --skip-image-build   Skip building the Podman image"
            echo "  --skip-osb-install   Skip OpenSandbox installation"
            echo "  -h, --help           Show this help message"
            exit 0
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Helper Functions
# ---------------------------------------------------------------------------

command_exists() {
    command -v "$1" &> /dev/null
}

generate_api_key() {
    if command_exists openssl; then
        openssl rand -hex 16
    else
        head -c 16 /dev/urandom | xxd -p
    fi
}

# ---------------------------------------------------------------------------
# Installation Steps
# ---------------------------------------------------------------------------

check_prerequisites() {
    step "Checking prerequisites..."
    
    local missing=()
    
    if ! command_exists podman; then
        missing+=("Podman")
    fi
    
    if ! command_exists python3; then
        missing+=("Python 3.10+")
    fi
    
    if ! command_exists pipx; then
        missing+=("pipx")
    fi
    
    if [ ${#missing[@]} -gt 0 ]; then
        fail "Missing prerequisites: ${missing[*]}"
        echo ""
        echo "Install with your package manager:"
        echo ""
        echo "  # Ubuntu/Debian"
        echo "  sudo apt-get install podman python3-pipx"
        echo ""
        echo "  # Fedora"
        echo "  sudo dnf install podman python3-pipx"
        echo ""
        echo "  # macOS (with Homebrew)"
        echo "  brew install podman pipx"
        echo ""
        die "Missing prerequisites"
    fi
    
    # Check Podman is running
    if ! podman info &> /dev/null; then
        fail "Podman is not reachable"
        echo ""
        echo "Start Podman with:"
        echo "  systemctl start podman    # Linux with systemd"
        echo "  podman machine start      # macOS or Podman Desktop"
        echo ""
        die "Podman not reachable"
    fi
    
    local python_version
    python_version=$(python3 --version 2>&1)
    info "$python_version detected"
    success "Prerequisites OK"
}

install_opensandbox() {
    if [ "$SKIP_OSB_INSTALL" = true ]; then
        warn "Skipping OpenSandbox installation"
        return
    fi
    
    step "Installing OpenSandbox tools..."
    
    # Ensure pipx is in PATH
    export PATH="$PATH:$HOME/.local/bin"
    
    if command_exists opensandbox-server && command_exists osb && [ "$FORCE" = false ]; then
        success "OpenSandbox tools already installed"
        return
    fi
    
    if [ "$FORCE" = true ]; then
        # Stop any running server
        pkill -f opensandbox-server 2>/dev/null || true
        pipx reinstall opensandbox-server || pipx install opensandbox-server --force
        pipx reinstall opensandbox-cli || pipx install opensandbox-cli --force
    else
        pipx install opensandbox-server
        pipx install opensandbox-cli
    fi
    
    success "OpenSandbox Server and CLI installed"
}

configure_opensandbox_server() {
    step "Configuring OpenSandbox server..."
    
    mkdir -p "$OPENDB_DIR"
    
    local key_file="${OPENDB_DIR}/.server_api_key"
    local server_config="${HOME_DIR}/.sandbox.toml"
    
    local api_key
    if [ -f "$key_file" ] && [ "$FORCE" = false ]; then
        api_key=$(cat "$key_file" | tr -d '[:space:]')
        info "Using existing API key: ${api_key:0:8}..."
    else
        api_key="${API_KEY:-$(generate_api_key)}"
        echo -n "$api_key" > "$key_file"
        chmod 600 "$key_file"
        info "Generated API key: ${api_key:0:8}..."
    fi
    
    if [ ! -f "$server_config" ] || [ "$FORCE" = true ]; then
        opensandbox-server init-config "$server_config" --example docker --force
    fi
    
    # Update config with our API key
    if grep -q "^api_key" "$server_config"; then
        sed -i "s/^api_key.*/api_key = \"$api_key\"/" "$server_config"
    else
        sed -i '/^\[server\]/a api_key = "'"$api_key"'"' "$server_config"
    fi
    
    # Set network mode
    if ! grep -q "network_mode" "$server_config"; then
        sed -i '/^\[server\]/a network_mode = "bridge"' "$server_config"
    fi
    
    # Set allowed host paths
    local allowed_paths="[\"$HOME_DIR\"]"
    if ! grep -q "allowed_host_paths" "$server_config"; then
        sed -i '/^\[server\]/a allowed_host_paths = '"$allowed_paths"'' "$server_config"
    fi
    
    success "Server config: $server_config"
    echo "$api_key"
}

configure_opensandbox_cli() {
    local api_key="$1"
    step "Configuring OpenSandbox CLI..."
    
    local cli_config="${OPENDB_DIR}/config.toml"
    
    cat > "$cli_config" << EOF
# OpenSandbox CLI configuration
[connection]
api_key = "$api_key"
domain = "localhost:8080"
protocol = "http"
request_timeout = 60
use_server_proxy = false

[output]
color = true
EOF
    
    success "CLI config: $cli_config"
}

create_claude_code_image() {
    if [ "$SKIP_IMAGE_BUILD" = true ]; then
        warn "Skipping Podman image build"
        return
    fi
    
    step "Building Claude Code sandbox image..."
    
    local image_dir="${OPENDB_DIR}/images/claude-code"
    mkdir -p "$image_dir"
    
    local containerfile="${image_dir}/Containerfile"
    
    cat > "$containerfile" << 'EOF'
FROM node:20-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl ca-certificates python3 python3-pip python3-venv \
    build-essential ripgrep fd-find jq unzip tar \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code @musistudio/claude-code-router

RUN mkdir -p /workspace
WORKDIR /workspace
CMD ["sleep", "infinity"]
EOF
    
    if podman image inspect "$SANDBOX_IMAGE" &> /dev/null && [ "$FORCE" = false ]; then
        success "Image $SANDBOX_IMAGE already exists"
        return
    fi
    
    (cd "$image_dir" && podman build -t "$SANDBOX_IMAGE" .)
    
    success "Image $SANDBOX_IMAGE built"
}

pull_opensandbox_images() {
    step "Pulling OpenSandbox internal images..."
    
    podman pull opensandbox/egress:v1.1.3 || warn "Could not pull opensandbox/egress:v1.1.3"
    podman pull opensandbox/execd:v1.0.20 || warn "Could not pull opensandbox/execd:v1.0.20"
    
    success "Internal images ready"
}

configure_egress_policy() {
    step "Creating egress policy..."
    
    local policy_dir="${OPENDB_DIR}/policies"
    mkdir -p "$policy_dir"
    
    local policy_file="${policy_dir}/claude-egress.json"
    
    cat > "$policy_file" << 'EOF'
{
  "defaultAction": "deny",
  "egress": [
    {"action": "allow", "target": "codex.datax.iliad.fr"},
    {"action": "allow", "target": "iliad.codix.scw.eu"},
    {"action": "allow", "target": "api.scaleway.ai"},
    {"action": "allow", "target": "registry.npmjs.org"},
    {"action": "allow", "target": "*.npmjs.org"},
    {"action": "allow", "target": "pypi.org"},
    {"action": "allow", "target": "files.pythonhosted.org"},
    {"action": "allow", "target": "github.com"},
    {"action": "allow", "target": "*.githubusercontent.com"},
    {"action": "allow", "target": "codeload.github.com"},
    {"action": "allow", "target": "gitlab.com"},
    {"action": "allow", "target": "*.gitlab.com"}
  ]
}
EOF
    
    success "Egress policy: $policy_file"
}

create_global_rules() {
    step "Creating global CLAUDE.md rules..."
    
    local claude_dir="${HOME_DIR}/.claude"
    mkdir -p "$claude_dir"
    
    local rules_file="${claude_dir}/CLAUDE.md"
    
    cat > "$rules_file" << 'EOF'
## EXECUTION CONTEXT: ISOLATED PODMAN SANDBOX

You are running inside an isolated Linux container managed by OpenSandbox and Podman.

### Environment
- Working directory: `/workspace`.
- `/workspace` is a bind mount of the host project directory.
- Edits made inside `/workspace` are reflected on the host.
- Git works normally inside `/workspace`.

### Network
- Outbound network traffic is filtered by OpenSandbox egress policy.
- Model traffic must go through Claude Code Router (ccr).

### Safety boundary
- Do not assume access outside `/workspace`.
- Host credentials and files are not available unless explicitly mounted.
EOF
    
    success "Global rules: $rules_file"
}

install_shell_wrapper() {
    step "Installing shell wrapper..."
    
    local bin_dir="${OPENDB_DIR}/bin"
    mkdir -p "$bin_dir"
    
    # Get the directory where this installer script is located
    local installer_dir
    installer_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local source_wrapper="${installer_dir}/scaleway-ccr-sandbox.sh"
    local target_wrapper="${bin_dir}/scaleway-ccr-sandbox"
    
    if [ -f "$source_wrapper" ]; then
        cp -f "$source_wrapper" "$target_wrapper"
        chmod +x "$target_wrapper"
        success "Copied scaleway-ccr-sandbox to $bin_dir"
    else
        warn "scaleway-ccr-sandbox.sh not found at $source_wrapper"
    fi
    
    # Add to shell profile
    local profile_line="export PATH=\"\$PATH:${bin_dir}\""
    local shell_profile=""
    
    if [ -n "$ZSH_VERSION" ]; then
        shell_profile="${HOME_DIR}/.zshrc"
    elif [ -n "$BASH_VERSION" ]; then
        if [ -f "${HOME_DIR}/.bashrc" ]; then
            shell_profile="${HOME_DIR}/.bashrc"
        else
            shell_profile="${HOME_DIR}/.bash_profile"
        fi
    fi
    
    if [ -n "$shell_profile" ]; then
        if ! grep -q "scaleway-ccr-sandbox" "$shell_profile" 2>/dev/null; then
            echo "" >> "$shell_profile"
            echo "# Scaleway CCR Sandbox" >> "$shell_profile"
            echo "$profile_line" >> "$shell_profile"
            success "Shell profile updated: $shell_profile"
        else
            success "Shell profile already configured"
        fi
    fi
    
    echo ""
    info "Reload your shell with: source $shell_profile"
}

create_env_template() {
    step "Creating .env template..."
    
    local env_template="$(pwd)/.env.template"
    
    if [ ! -f "$env_template" ]; then
        cat > "$env_template" << 'EOF'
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
EOF
        success "Created .env.template"
    else
        info ".env.template already exists"
    fi
}

final_verification() {
    step "Final verification..."
    
    local errors=0
    
    local items=(
        "${HOME_DIR}/.sandbox.toml:Server config"
        "${OPENDB_DIR}/config.toml:CLI config"
        "${OPENDB_DIR}/policies/claude-egress.json:Egress policy"
        "${HOME_DIR}/.claude/CLAUDE.md:Global rules"
        "${OPENDB_DIR}/bin/scaleway-ccr-sandbox:Shell wrapper"
    )
    
    for item in "${items[@]}"; do
        local path="${item%%:*}"
        local name="${item##*:}"
        if [ -f "$path" ] || [ -x "$path" ]; then
            success "$name: OK"
        else
            fail "$name: missing"
            ((errors++))
        fi
    done
    
    if podman image inspect "$SANDBOX_IMAGE" &> /dev/null; then
        success "Podman image: OK"
    elif [ "$SKIP_IMAGE_BUILD" = false ]; then
        fail "Podman image missing"
        ((errors++))
    fi
    
    if [ $errors -gt 0 ]; then
        die "$errors verification error(s)"
    fi
}

# ---------------------------------------------------------------------------
# Main Installation Flow
# ---------------------------------------------------------------------------

echo ""
echo -e "${CYAN}================================================================${NC}"
echo -e "${CYAN} Scaleway CCR Sandbox Installer${NC}"
echo -e "${CYAN}================================================================${NC}"
echo ""

api_key=$(configure_opensandbox_server)
check_prerequisites
install_opensandbox
configure_opensandbox_cli "$api_key"
create_claude_code_image
pull_opensandbox_images
configure_egress_policy
create_global_rules
create_env_template
install_shell_wrapper
final_verification

echo ""
echo -e "${GREEN}================================================================${NC}"
echo -e "${GREEN} Installation Complete!${NC}"
echo -e "${GREEN}================================================================${NC}"
echo ""
echo -e "${CYAN}Next steps:${NC}"
echo ""
echo -e "${WHITE}1. Reload your shell profile:${NC}"
echo -e "   source ~/.bashrc   # or ~/.zshrc"
echo ""
echo -e "${WHITE}2. Navigate to your project directory:${NC}"
echo -e "   cd /path/to/your/project"
echo ""
echo -e "${WHITE}3. Create your .env file with your Scaleway credentials:${NC}"
echo -e "   cp .env.template .env  # then edit .env"
echo ""
echo -e "${WHITE}4. Run the sandbox:${NC}"
echo -e "   scaleway-ccr-sandbox"
echo ""
echo -e "${CYAN}For more options, see USAGE.md${NC}"
echo ""