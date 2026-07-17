#!/usr/bin/env bash
#
# scaleway-ccr-sandbox.sh - Launch Claude Code inside an OpenSandbox sandbox configured for z.ai
# through Scaleway's OpenAI-compatible API.
#
# Part of the scaleway-ccr-sandbox project.
# This is the Linux-compatible version of the script.
#
# Prerequisites:
#   - Linux (tested on Ubuntu, Fedora, and similar distributions)
#   - Podman
#   - OpenSandbox CLI (osb) and opensandbox-server in PATH
#   - claude-code-sandbox:latest image
#   - Optional: Python + boto3 for snapshot upload
#
# Environment Variables:
#   SCW_GO_ENABLED              - Set to "true" or "1" to install Go in the sandbox
#   SCW_GO_VERSION              - Go version to install (default: "latest")
#   SCW_GEN_SECRET_KEY          - z.ai API secret key (falls back to ZAI_API_KEY)
#   SCW_GEN_BASE_URL            - z.ai API base URL (falls back to ZAI_API_ENDPOINT)
#   SCW_BUCKET                  - Bucket name for snapshot uploads
#   SCW_BUCKET_ID               - Alternative bucket name for snapshot uploads
#   SCW_REGION                  - Scaleway region for snapshots (default: "fr-par")
#   SCW_OS_WORKINGSPACE         - Workspace prefix for organized S3 paths
#   SCW_PERSISTENT_WORKSPACE    - Set to "true" for persistent workspace
#   SCW_PERSISTENT_WORKSPACE_PATH - Custom path for persistent workspace
#   ZAI_SNAPSHOT                - Set to "true" to snapshot workspace on exit
#   ZAI_RESTORE_SNAPSHOT        - Snapshot name or "latest" to restore on start
#   ZAI_AUTO_SYNC               - Set to "true" to enable auto-sync
#   ZAI_SESSION_LOG_PATH        - Path for session logging
#   SCW_INIT_SCRIPT             - Path to custom init script
#   SCW_GIT_BRANCH              - Git branch to checkout/create
#   SCW_GIT_CREATE_BRANCH       - Set to "true" to create branch if not exists
#

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

readonly SERVER_PORT=8080
readonly SERVER_HOST="127.0.0.1"
readonly SANDBOX_IMAGE="claude-code-sandbox:latest"

readonly HOST_PROJECT="$(pwd)"
export OPENSANDBOX_HOST_PROJECT="$HOST_PROJECT"

LAUNCHED_BY_ME=false
SANDBOX_ID=""
CONTAINER_NAME=""
OPEN_SANDBOX_PID=""

readonly HOME_DIR="$HOME"
readonly SANDBOX_LOG="$HOME_DIR/.sandbox.log"
readonly SANDBOX_ERROR_LOG="$HOME_DIR/.sandbox-error.log"
readonly SANDBOX_CREATE_ERROR="$HOME_DIR/.sandbox-create.err"
readonly OPEN_SANDBOX_POLICY="$HOME_DIR/.opensandbox/policies/claude-egress.json"

# Workspace naming and organization
if [[ -z "${SCW_OS_WORKINGSPACE:-}" ]]; then
    WORKSPACE_NAME="$(basename "$HOST_PROJECT")"
else
    WORKSPACE_NAME="${SCW_OS_WORKINGSPACE%/}/$(basename "$HOST_PROJECT")"
fi

# Persistent workspace support
if [[ -n "${SCW_PERSISTENT_WORKSPACE_PATH:-}" ]]; then
    PERSISTENT_WORKSPACE_PATH="$SCW_PERSISTENT_WORKSPACE_PATH"
else
    PERSISTENT_WORKSPACE_PATH="$HOME_DIR/.opensandbox/workspaces/$WORKSPACE_NAME"
fi
USE_PERSISTENT_WORKSPACE="${SCW_PERSISTENT_WORKSPACE:-false}"
if [[ "$USE_PERSISTENT_WORKSPACE" == "true" || "$USE_PERSISTENT_WORKSPACE" == "1" ]]; then
    USE_PERSISTENT_WORKSPACE=true
else
    USE_PERSISTENT_WORKSPACE=false
fi

# Restore snapshot support
RESTORE_SNAPSHOT="${ZAI_RESTORE_SNAPSHOT:-}"
RESTORE_SNAPSHOT_PATH="${ZAI_RESTORE_SNAPSHOT_PATH:-}"

# Auto-sync support
AUTO_SYNC="${ZAI_AUTO_SYNC:-}"
if [[ "$AUTO_SYNC" == "true" || "$AUTO_SYNC" == "1" ]]; then
    AUTO_SYNC=true
else
    AUTO_SYNC=false
fi

# Session logging
SESSION_LOG_PATH="${ZAI_SESSION_LOG_PATH:-}"
ENABLE_SESSION_LOG=false
if [[ -n "$SESSION_LOG_PATH" ]]; then
    ENABLE_SESSION_LOG=true
fi

# Custom init script
CUSTOM_INIT_SCRIPT="${SCW_INIT_SCRIPT:-}"

# Git branch configuration
GIT_BRANCH="${SCW_GIT_BRANCH:-}"
GIT_CREATE_BRANCH="${SCW_GIT_CREATE_BRANCH:-}"
if [[ "$GIT_CREATE_BRANCH" == "true" || "$GIT_CREATE_BRANCH" == "1" ]]; then
    GIT_CREATE_BRANCH=true
else
    GIT_CREATE_BRANCH=false
fi

# Go installation configuration
GO_ENABLED="${SCW_GO_ENABLED:-}"
if [[ "$GO_ENABLED" == "true" || "$GO_ENABLED" == "1" ]]; then
    GO_ENABLED=true
else
    GO_ENABLED=false
fi
GO_VERSION="${SCW_GO_VERSION:-latest}"

# API key and endpoint
if [[ -n "${SCW_GEN_SECRET_KEY:-}" ]]; then
    ZAI_KEY="$SCW_GEN_SECRET_KEY"
else
    ZAI_KEY="${ZAI_API_KEY:-}"
fi

if [[ -n "${SCW_GEN_BASE_URL:-}" ]]; then
    ZAI_ENDPOINT="$SCW_GEN_BASE_URL"
elif [[ -n "${ZAI_API_ENDPOINT:-}" ]]; then
    ZAI_ENDPOINT="$ZAI_API_ENDPOINT"
else
    ZAI_ENDPOINT="https://api.scaleway.ai/9b60f1cc-ed1d-4c26-b06c-9539c4108f87/v1"
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

write_step() {
    echo "$1"
}

log_error() {
    echo "ERROR: $1" >&2
}

# Check if a command exists
command_exists() {
    command -v "$1" &>/dev/null
}

# Assert a command exists
assert_command() {
    local name="$1"
    local hint="$2"
    if ! command_exists "$name"; then
        log_error "Command '$name' was not found. $hint"
        exit 1
    fi
}

# Check if TCP port is listening
check_tcp_port() {
    local host="$1"
    local port="$2"
    local timeout="${3:-1}"
    
    # Use /dev/tcp for port checking (bash built-in)
    (echo >/dev/tcp/"$host"/"$port") 2>/dev/null
    return $?
}

# Get container state from osb
get_container_state() {
    local id="$1"
    local state
    
    state=$(osb sandbox get "$id" -o json 2>/dev/null) || return 1
    echo "$state" | jq -r '.status.state // empty' 2>/dev/null || echo ""
}

# Copy directory to container
copy_directory_to_container() {
    local source_dir="$1"
    local destination="$2"
    
    if [[ ! -d "$source_dir" ]]; then
        return 0
    fi
    
    # Use "." to copy contents including hidden files
    podman cp "$source_dir/." "$destination"
}

# Get Python command
get_python_command() {
    if command_exists python3; then
        echo "python3"
    elif command_exists python; then
        echo "python"
    else
        echo ""
    fi
}

# Save workspace snapshot
save_zai_workspace_snapshot() {
    local container_name="$1"
    local host_project="$2"
    
    local bucket
    if [[ -n "${SCW_BUCKET_ID:-}" ]]; then
        bucket="$SCW_BUCKET_ID"
    else
        bucket="${SCW_BUCKET:-}"
    fi
    
    local region="${SCW_REGION:-fr-par}"
    
    if [[ -z "$bucket" ]]; then
        echo "WARNING: SCW_BUCKET_ID is not set. Snapshot upload skipped." >&2
        return 0
    fi
    
    local access_key
    if [[ -n "${SCW_OS_ACCESS_KEY:-}" ]]; then
        access_key="$SCW_OS_ACCESS_KEY"
    elif [[ -n "${SCW_ACCESS_KEY:-}" ]]; then
        access_key="$SCW_ACCESS_KEY"
    else
        access_key="${AWS_ACCESS_KEY_ID:-}"
    fi
    
    local secret_key
    if [[ -n "${SCW_OS_SECRET_KEY:-}" ]]; then
        secret_key="$SCW_OS_SECRET_KEY"
    elif [[ -n "${SCW_SECRET_KEY:-}" ]]; then
        secret_key="$SCW_SECRET_KEY"
    else
        secret_key="${AWS_SECRET_ACCESS_KEY:-}"
    fi
    
    if [[ -z "$access_key" || -z "$secret_key" ]]; then
        echo "WARNING: SCW_OS_ACCESS_KEY / SCW_OS_SECRET_KEY are not set. Snapshot upload skipped." >&2
        return 0
    fi
    
    local python_cmd
    python_cmd=$(get_python_command)
    
    if [[ -z "$python_cmd" ]]; then
        echo "WARNING: Python was not found. Snapshot upload requires Python and boto3." >&2
        return 0
    fi
    
    local timestamp
    timestamp=$(date +"%Y%m%d-%H%M%S")
    local project_name
    project_name=$(basename "$host_project")
    
    if [[ -z "$project_name" ]]; then
        project_name="workspace"
    fi
    
    local workspace_prefix
    if [[ -z "${SCW_OS_WORKINGSPACE:-}" ]]; then
        workspace_prefix="$project_name"
    else
        workspace_prefix="${SCW_OS_WORKINGSPACE%/}"
    fi
    
    local archive_name="snapshot-$project_name-$timestamp.tar.gz"
    local s3_object_key="$workspace_prefix/$archive_name"
    
    local container_archive_path="/tmp/$archive_name"
    local temp_dir
    temp_dir=$(mktemp -d "ccr-zai-snapshot-XXXXXX")
    local local_archive_path="$temp_dir/$archive_name"
    local upload_script_path="$temp_dir/upload_snapshot.py"
    
    trap "rm -rf '$temp_dir'" RETURN
    
    write_step "📦 Checking sandbox workspace..."
    
    if ! podman exec "$container_name" bash -lc \
        'test -d /workspace && test -n "$(find /workspace -mindepth 1 -maxdepth 1 -print -quit)"'; then
        echo "WARNING: Workspace is empty. Snapshot upload skipped." >&2
        return 0
    fi
    
    write_step "📦 Creating workspace archive inside the container..."
    
    podman exec "$container_name" tar -czf "$container_archive_path" -C / workspace
    
    write_step "📥 Copying archive to host..."
    
    podman cp "$container_name:$container_archive_path" "$local_archive_path"
    
    if [[ ! -f "$local_archive_path" ]]; then
        log_error "Snapshot archive was not copied from the container."
        return 1
    fi
    
    local archive_size_bytes
    archive_size_bytes=$(stat -c%s "$local_archive_path" 2>/dev/null || stat -f%z "$local_archive_path" 2>/dev/null || echo "0")
    local archive_size_mb
    archive_size_mb=$(echo "scale=2; $archive_size_bytes / 1048576" | bc)
    
    write_step "📦 Workspace archived ($archive_size_mb MB)."
    write_step "📤 Uploading s3://$bucket/$s3_object_key ..."
    
    cat > "$upload_script_path" << 'PYTHON_SCRIPT'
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
PYTHON_SCRIPT

    local old_access_key="$SCW_ACCESS_KEY"
    local old_secret_key="$SCW_SECRET_KEY"
    local old_endpoint_url="${SNAPSHOT_ENDPOINT_URL:-}"
    local old_archive_path="${SNAPSHOT_ARCHIVE_PATH:-}"
    local old_bucket="${SNAPSHOT_BUCKET:-}"
    local old_object_name="${SNAPSHOT_OBJECT_NAME:-}"
    
    export SCW_ACCESS_KEY="$access_key"
    export SCW_SECRET_KEY="$secret_key"
    export SNAPSHOT_ENDPOINT_URL="https://s3.$region.scw.cloud"
    export SNAPSHOT_ARCHIVE_PATH="$local_archive_path"
    export SNAPSHOT_BUCKET="$bucket"
    export SNAPSHOT_OBJECT_NAME="$s3_object_key"
    
    if ! "$python_cmd" "$upload_script_path"; then
        log_error "Snapshot upload failed."
        return 1
    fi
    
    write_step "✅ Snapshot saved: s3://$bucket/$s3_object_key"
    
    # Restore environment
    export SCW_ACCESS_KEY="$old_access_key"
    export SCW_SECRET_KEY="$old_secret_key"
    if [[ -n "$old_endpoint_url" ]]; then
        export SNAPSHOT_ENDPOINT_URL="$old_endpoint_url"
    else
        unset SNAPSHOT_ENDPOINT_URL
    fi
    if [[ -n "$old_archive_path" ]]; then
        export SNAPSHOT_ARCHIVE_PATH="$old_archive_path"
    else
        unset SNAPSHOT_ARCHIVE_PATH
    fi
    if [[ -n "$old_bucket" ]]; then
        export SNAPSHOT_BUCKET="$old_bucket"
    else
        unset SNAPSHOT_BUCKET
    fi
    if [[ -n "$old_object_name" ]]; then
        export SNAPSHOT_OBJECT_NAME="$old_object_name"
    else
        unset SNAPSHOT_OBJECT_NAME
    fi
}

# Restore workspace snapshot
restore_zai_workspace_snapshot() {
    local container_name="$1"
    local host_project="$2"
    
    local bucket
    if [[ -n "${SCW_BUCKET_ID:-}" ]]; then
        bucket="$SCW_BUCKET_ID"
    else
        bucket="${SCW_BUCKET:-}"
    fi
    
    local region="${SCW_REGION:-fr-par}"
    
    if [[ -z "$bucket" ]]; then
        echo "WARNING: SCW_BUCKET_ID is not set. Snapshot restore skipped." >&2
        return 0
    fi
    
    local access_key
    if [[ -n "${SCW_OS_ACCESS_KEY:-}" ]]; then
        access_key="$SCW_OS_ACCESS_KEY"
    elif [[ -n "${SCW_ACCESS_KEY:-}" ]]; then
        access_key="$SCW_ACCESS_KEY"
    else
        access_key="${AWS_ACCESS_KEY_ID:-}"
    fi
    
    local secret_key
    if [[ -n "${SCW_OS_SECRET_KEY:-}" ]]; then
        secret_key="$SCW_OS_SECRET_KEY"
    elif [[ -n "${SCW_SECRET_KEY:-}" ]]; then
        secret_key="$SCW_SECRET_KEY"
    else
        secret_key="${AWS_SECRET_ACCESS_KEY:-}"
    fi
    
    if [[ -z "$access_key" || -z "$secret_key" ]]; then
        echo "WARNING: SCW_OS_ACCESS_KEY / SCW_OS_SECRET_KEY are not set. Snapshot restore skipped." >&2
        return 0
    fi
    
    local python_cmd
    python_cmd=$(get_python_command)
    
    if [[ -z "$python_cmd" ]]; then
        echo "WARNING: Python was not found. Snapshot restore requires Python and boto3." >&2
        return 0
    fi
    
    local project_name
    project_name=$(basename "$host_project")
    if [[ -z "$project_name" ]]; then
        project_name="workspace"
    fi
    
    local snapshot_to_restore="$RESTORE_SNAPSHOT"
    
    if [[ "$snapshot_to_restore" == "latest" ]]; then
        write_step "🔍 Finding latest snapshot..."
        
        local workspace_prefix
        if [[ -z "${SCW_OS_WORKINGSPACE:-}" ]]; then
            workspace_prefix="$project_name"
        else
            workspace_prefix="${SCW_OS_WORKINGSPACE%/}"
        fi
        
        local list_result
        list_result=$(SCW_ACCESS_KEY="$access_key" SCW_SECRET_KEY="$secret_key" \
            SNAPSHOT_ENDPOINT_URL="https://s3.$region.scw.cloud" \
            SNAPSHOT_PREFIX="$workspace_prefix" SNAPSHOT_BUCKET="$bucket" \
            "$python_cmd" -c '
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
objects = [obj for obj in response.get("Contents", []) if obj["Key"].endswith(".tar.gz")]
if objects:
    latest = max(objects, key=lambda x: x["LastModified"])
    print(latest["Key"])
else:
    print("NO_SNAPSHOT")
' 2>/dev/null) || list_result="NO_SNAPSHOT"
        
        if [[ "$list_result" == "NO_SNAPSHOT" ]]; then
            echo "WARNING: No snapshot found to restore." >&2
            return 0
        fi
        
        snapshot_to_restore="$list_result"
        write_step "✅ Found latest snapshot: $snapshot_to_restore"
    fi
    
    local temp_dir
    temp_dir=$(mktemp -d "ccr-zai-restore-XXXXXX")
    local local_archive_path="$temp_dir/$(basename "$snapshot_to_restore")"
    
    trap "rm -rf '$temp_dir'" RETURN
    
    write_step "📥 Downloading s3://$bucket/$snapshot_to_restore ..."
    
    local download_script_path="$temp_dir/download_snapshot.py"
    
    cat > "$download_script_path" << 'PYTHON_SCRIPT'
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
PYTHON_SCRIPT

    local old_access_key="$SCW_ACCESS_KEY"
    local old_secret_key="$SCW_SECRET_KEY"
    local old_endpoint_url="${SNAPSHOT_ENDPOINT_URL:-}"
    local old_archive_path="${SNAPSHOT_ARCHIVE_PATH:-}"
    local old_bucket="${SNAPSHOT_BUCKET:-}"
    local old_object_name="${SNAPSHOT_OBJECT_NAME:-}"
    
    export SCW_ACCESS_KEY="$access_key"
    export SCW_SECRET_KEY="$secret_key"
    export SNAPSHOT_ENDPOINT_URL="https://s3.$region.scw.cloud"
    export SNAPSHOT_ARCHIVE_PATH="$local_archive_path"
    export SNAPSHOT_BUCKET="$bucket"
    export SNAPSHOT_OBJECT_NAME="$snapshot_to_restore"
    
    if ! "$python_cmd" "$download_script_path"; then
        log_error "Snapshot download failed."
        return 1
    fi
    
    if [[ ! -f "$local_archive_path" ]]; then
        log_error "Snapshot archive was not downloaded."
        return 1
    fi
    
    local archive_size_bytes
    archive_size_bytes=$(stat -c%s "$local_archive_path" 2>/dev/null || stat -f%z "$local_archive_path" 2>/dev/null || echo "0")
    local archive_size_mb
    archive_size_mb=$(echo "scale=2; $archive_size_bytes / 1048576" | bc)
    write_step "📦 Downloaded snapshot ($archive_size_mb MB)."
    
    write_step "📤 Copying archive to container..."
    
    local container_archive_path="/tmp/restore.tar.gz"
    podman cp "$local_archive_path" "$container_name:$container_archive_path"
    
    write_step "📦 Extracting snapshot to /workspace..."
    
    podman exec "$container_name" bash -lc \
        'rm -rf /workspace/* /workspace/.* 2>/dev/null; tar -xzf /tmp/restore.tar.gz -C /workspace --strip-components=1'
    
    podman exec "$container_name" rm -f "$container_archive_path" 2>/dev/null || true
    
    write_step "✅ Snapshot restored."
    
    # Restore environment
    export SCW_ACCESS_KEY="$old_access_key"
    export SCW_SECRET_KEY="$old_secret_key"
    if [[ -n "$old_endpoint_url" ]]; then
        export SNAPSHOT_ENDPOINT_URL="$old_endpoint_url"
    else
        unset SNAPSHOT_ENDPOINT_URL
    fi
    if [[ -n "$old_archive_path" ]]; then
        export SNAPSHOT_ARCHIVE_PATH="$old_archive_path"
    else
        unset SNAPSHOT_ARCHIVE_PATH
    fi
    if [[ -n "$old_bucket" ]]; then
        export SNAPSHOT_BUCKET="$old_bucket"
    else
        unset SNAPSHOT_BUCKET
    fi
    if [[ -n "$old_object_name" ]]; then
        export SNAPSHOT_OBJECT_NAME="$old_object_name"
    else
        unset SNAPSHOT_OBJECT_NAME
    fi
}

# Install Go in container
install_go_in_container() {
    local container_name="$1"
    local version="$2"
    
    write_step "🔧 Installing Go $version..."
    
    local go_version="$version"
    local arch="amd64"
    
    # Check container architecture
    local container_arch
    container_arch=$(podman exec "$container_name" uname -m 2>/dev/null | tr -d '[:space:]')
    if [[ "$container_arch" == "aarch64" || "$container_arch" == "arm64" ]]; then
        arch="arm64"
    fi
    
    # If version is "latest", fetch the latest stable version
    if [[ "$go_version" == "latest" ]]; then
        if command_exists curl; then
            local response
            response=$(curl -s "https://go.dev/VERSION?m=text" 2>/dev/null) || response=""
            if [[ -n "$response" ]]; then
                go_version=$(echo "$response" | grep "go version go" | sed -E 's/go version (go[0-9.]+).*/\1/' | head -1)
            fi
            if [[ -z "$go_version" || "$go_version" == "latest" ]]; then
                local dl_response
                dl_response=$(curl -s "https://go.dev/dl/?mode=json" 2>/dev/null) || dl_response=""
                if [[ -n "$dl_response" ]]; then
                    go_version=$(echo "$dl_response" | jq -r '.[0].version' 2>/dev/null | sed 's/go//')
                fi
            fi
            if [[ -n "$go_version" && "$go_version" != "latest" ]]; then
                echo "   Latest Go version: $go_version"
            else
                go_version="1.22.0"
            fi
        else
            go_version="1.22.0"
        fi
    fi
    
    # Remove 'go' prefix if present
    local version_number
    version_number=$(echo "$go_version" | sed 's/^go//')
    local os="linux"
    local filename="go${version_number}.${os}-${arch}.tar.gz"
    local download_url="https://go.dev/dl/$filename"
    
    echo "   Downloading: $download_url"
    
    podman exec "$container_name" bash -lc "
set -e
echo 'Removing any existing Go installation...'
rm -rf /usr/local/go

echo 'Downloading Go $go_version...'
curl -fsSL -o /tmp/$filename '$download_url'

echo 'Extracting Go to /usr/local...'
tar -C /usr/local -xzf /tmp/$filename

echo 'Cleaning up...'
rm -f /tmp/$filename

echo 'Setting up PATH...'
export PATH=/usr/local/go/bin:\$PATH
echo 'export PATH=/usr/local/go/bin:\$PATH' >> /root/.bashrc

echo 'Verifying installation...'
/usr/local/go/bin/go version
"
    
    write_step "✅ Go $go_version installed successfully!"
}

# Stop sandbox resources
stop_zai_sandbox_resources() {
    local sandbox_id="$1"
    local container_name="$2"
    local server_was_launched="$3"
    local server_pid="$4"
    
    echo ""
    write_step "🛑 Stopping z.ai sandbox..."
    
    if [[ -n "$container_name" ]]; then
        podman stop --time 5 "$container_name" 2>/dev/null || true
    fi
    
    if [[ -n "$sandbox_id" ]]; then
        osb sandbox kill "$sandbox_id" 2>/dev/null || true
    fi
    
    write_step "✅ Sandbox removed."
    
    if [[ "$server_was_launched" == "true" ]]; then
        write_step "🛑 Stopping OpenSandbox server..."
        
        if [[ -n "$server_pid" ]] && kill -0 "$server_pid" 2>/dev/null; then
            kill -TERM "$server_pid" 2>/dev/null || true
            wait "$server_pid" 2>/dev/null || true
        else
            pkill -f "opensandbox-server" 2>/dev/null || true
        fi
        
        write_step "👋 OpenSandbox server stopped cleanly."
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    # Collect remaining arguments for ccr
    local ccr_arguments=()
    while [[ $# -gt 0 ]]; do
        ccr_arguments+=("$1")
        shift
    done
    
    # Commands required by this script
    assert_command "podman" "Install Podman and ensure it is in PATH."
    assert_command "osb" "Install and configure the OpenSandbox CLI."
    assert_command "opensandbox-server" "Install OpenSandbox Server and ensure it is in PATH."
    assert_command "jq" "Install jq for JSON processing."
    
    # Pre-check: OpenSandbox CLI configuration
    if ! osb config show >/dev/null 2>&1; then
        log_error "OpenSandbox CLI is not configured. Run once:"
        echo ""
        echo "  osb config init"
        echo "  osb config set connection.domain localhost:8080"
        echo "  osb config set connection.protocol http"
        echo "  osb config set connection.api_key API_KEY_CUSTOM"
        echo ""
        exit 1
    fi
    
    # Pre-check: Podman
    if ! podman info >/dev/null 2>&1; then
        log_error "Podman is not reachable."
        echo ""
        echo "Start the Podman machine with:"
        echo ""
        echo "  podman machine start"
        echo ""
        exit 1
    fi
    
    # Pre-check: image
    if ! podman image inspect "$SANDBOX_IMAGE" >/dev/null 2>&1; then
        log_error "Image '$SANDBOX_IMAGE' was not found."
        echo ""
        echo "Build it first:"
        echo ""
        echo "  podman build -t claude-code-sandbox -f Dockerfile.sandbox ."
        echo ""
        exit 1
    fi
    
    # Pre-check: network policy file
    if [[ ! -f "$OPEN_SANDBOX_POLICY" ]]; then
        log_error "OpenSandbox network policy was not found: $OPEN_SANDBOX_POLICY"
        exit 1
    fi
    
    # Pre-check: z.ai API key
    if [[ -z "$ZAI_KEY" ]]; then
        echo "WARNING: SCW_GEN_SECRET_KEY (or ZAI_API_KEY) is not set. Claude Code may prompt for credentials or fail." >&2
        echo ""
        echo "Set it for the current session with:"
        echo ""
        echo "  export SCW_GEN_SECRET_KEY=\"your_key\""
        echo ""
    fi
    
    # Project rules warning
    local project_claude_file="$HOST_PROJECT/CLAUDE.md"
    local project_claude_settings="$HOST_PROJECT/.claude/settings.json"
    
    if [[ ! -f "$project_claude_file" && ! -f "$project_claude_settings" ]]; then
        echo "WARNING: No CLAUDE.md or .claude/settings.json detected. Global rules will be injected when available." >&2
    fi
    
    # Start OpenSandbox server when offline
    if ! check_tcp_port "$SERVER_HOST" "$SERVER_PORT"; then
        write_step "🚀 Starting OpenSandbox server..."
        
        opensandbox-server > "$SANDBOX_LOG" 2> "$SANDBOX_ERROR_LOG" &
        OPEN_SANDBOX_PID=$!
        LAUNCHED_BY_ME=true
        
        local server_ready=false
        
        for ((i=0; i<25; i++)); do
            sleep 0.2
            
            if check_tcp_port "$SERVER_HOST" "$SERVER_PORT"; then
                server_ready=true
                break
            fi
            
            if ! kill -0 "$OPEN_SANDBOX_PID" 2>/dev/null; then
                break
            fi
        done
        
        if [[ "$server_ready" != "true" ]]; then
            local log_tail
            if [[ -f "$SANDBOX_ERROR_LOG" ]]; then
                log_tail=$(tail -20 "$SANDBOX_ERROR_LOG")
            elif [[ -f "$SANDBOX_LOG" ]]; then
                log_tail=$(tail -20 "$SANDBOX_LOG")
            else
                log_tail="No OpenSandbox log was created."
            fi
            
            log_error "OpenSandbox server failed to start."
            echo "$log_tail"
            exit 1
        fi
        
        write_step "✅ OpenSandbox server ready!"
    fi
    
    # Inject global CLAUDE.md rules
    local global_rules="$HOME_DIR/.claude/CLAUDE.md"
    
    if [[ -f "$global_rules" ]]; then
        local needs_injection=true
        
        if [[ -f "$project_claude_file" ]]; then
            if grep -q "ISOLATED SANDBOX" "$project_claude_file" 2>/dev/null; then
                needs_injection=false
            fi
        fi
        
        if [[ "$needs_injection" == "true" ]]; then
            echo "" >> "$project_claude_file"
            cat "$global_rules" >> "$project_claude_file"
            write_step "📄 Global sandbox rules injected into CLAUDE.md"
        fi
    fi
    
    # Create sandbox
    write_step "🔧 Creating isolated z.ai sandbox..."
    
    rm -f "$SANDBOX_CREATE_ERROR" 2>/dev/null || true
    
    local sandbox_json_text
    sandbox_json_text=$(osb sandbox create \
        --image "$SANDBOX_IMAGE" \
        --network-policy-file "$OPEN_SANDBOX_POLICY" \
        --timeout none \
        -o json 2> "$SANDBOX_CREATE_ERROR") || true
    
    if [[ -z "$sandbox_json_text" ]]; then
        local create_error
        if [[ -f "$SANDBOX_CREATE_ERROR" ]]; then
            create_error=$(cat "$SANDBOX_CREATE_ERROR")
        else
            create_error="No error output was produced."
        fi
        
        local server_log_tail
        if [[ -f "$SANDBOX_LOG" ]]; then
            server_log_tail=$(tail -20 "$SANDBOX_LOG")
        else
            server_log_tail="No server log is available."
        fi
        
        log_error "Failed to create sandbox."
        echo ""
        echo "OpenSandbox error:"
        echo "$create_error"
        echo ""
        echo "Server log tail:"
        echo "$server_log_tail"
        exit 1
    fi
    
    local sandbox_result
    if ! sandbox_result=$(echo "$sandbox_json_text" | jq -r '.id // empty' 2>/dev/null); then
        log_error "OpenSandbox returned invalid JSON: $sandbox_json_text"
        exit 1
    fi
    
    if [[ -z "$sandbox_result" ]]; then
        log_error "OpenSandbox did not return a valid sandbox ID."
        exit 1
    fi
    
    SANDBOX_ID="$sandbox_result"
    
    write_step "✅ Sandbox created: $SANDBOX_ID"
    
    # Wait for Running state
    write_step "⏳ Waiting for container to start..."
    
    local state=""
    for ((i=0; i<30; i++)); do
        state=$(get_container_state "$SANDBOX_ID")
        if [[ "$state" == "Running" ]]; then
            break
        fi
        sleep 1
    done
    
    if [[ "$state" != "Running" ]]; then
        log_error "Sandbox did not reach Running state. Current state: $state"
        exit 1
    fi
    
    write_step "✅ Container is Running!"
    
    # Resolve Podman container name
    CONTAINER_NAME="sandbox-$SANDBOX_ID"
    
    if ! podman inspect --format "{{.State.Status}}" "$CONTAINER_NAME" >/dev/null 2>&1; then
        # Fallback
        local matching_container
        matching_container=$(podman ps -a --filter "name=$SANDBOX_ID" --format "{{.Names}}" 2>/dev/null | head -1)
        
        if [[ -z "$matching_container" ]]; then
            log_error "Could not find the Podman container for sandbox ID $SANDBOX_ID."
            exit 1
        fi
        
        CONTAINER_NAME="$matching_container"
    fi
    
    write_step "✅ Podman container found: $CONTAINER_NAME"
    
    # Copy Claude and CCR configs
    local claude_config="$HOME_DIR/.claude"
    local ccr_config="$HOME_DIR/.claude-code-router"
    
    if [[ -d "$claude_config" ]]; then
        podman exec "$CONTAINER_NAME" mkdir -p /root/.claude 2>/dev/null || true
        copy_directory_to_container "$claude_config" "$CONTAINER_NAME:/root/.claude"
    fi
    
    if [[ -d "$ccr_config" ]]; then
        podman exec "$CONTAINER_NAME" mkdir -p /root/.claude-code-router 2>/dev/null || true
        copy_directory_to_container "$ccr_config" "$CONTAINER_NAME:/root/.claude-code-router"
    fi
    
    # Copy SSH configuration
    local ssh_config="$HOME_DIR/.ssh"
    if [[ -d "$ssh_config" ]]; then
        podman exec "$CONTAINER_NAME" mkdir -p /root/.ssh 2>/dev/null || true
        copy_directory_to_container "$ssh_config" "$CONTAINER_NAME:/root/.ssh"
        podman exec "$CONTAINER_NAME" bash -lc "chmod 700 /root/.ssh && chmod 600 /root/.ssh/* 2>/dev/null || true"
        write_step "✅ SSH configuration copied."
    fi
    
    # Handle persistent workspace
    if [[ "$USE_PERSISTENT_WORKSPACE" == "true" ]]; then
        write_step "🔧 Setting up persistent workspace..."
        
        if [[ ! -d "$PERSISTENT_WORKSPACE_PATH" ]]; then
            mkdir -p "$PERSISTENT_WORKSPACE_PATH"
            write_step "   Created persistent workspace directory: $PERSISTENT_WORKSPACE_PATH"
        fi
        
        write_step "   Syncing from persistent workspace..."
        podman exec "$CONTAINER_NAME" mkdir -p /workspace 2>/dev/null || true
        copy_directory_to_container "$PERSISTENT_WORKSPACE_PATH" "$CONTAINER_NAME:/workspace"
    else
        # Copy project
        write_step "📦 Copying project files to sandbox..."
        
        podman exec "$CONTAINER_NAME" mkdir -p /workspace 2>/dev/null || true
        copy_directory_to_container "$HOST_PROJECT" "$CONTAINER_NAME:/workspace"
        podman exec "$CONTAINER_NAME" chown -R root:root /workspace 2>/dev/null || true
    fi
    
    write_step "✅ Project files copied."
    
    # Restore snapshot if requested
    if [[ -n "$RESTORE_SNAPSHOT" ]]; then
        write_step "🔄 Restore snapshot requested..."
        restore_zai_workspace_snapshot "$CONTAINER_NAME" "$HOST_PROJECT" || true
    fi
    
    # Run custom init script if provided
    if [[ -n "$CUSTOM_INIT_SCRIPT" && -f "$CUSTOM_INIT_SCRIPT" ]]; then
        write_step "🔧 Running custom init script: $CUSTOM_INIT_SCRIPT"
        
        local container_init_path="/tmp/init_script.sh"
        podman cp "$CUSTOM_INIT_SCRIPT" "$CONTAINER_NAME:$container_init_path"
        podman exec "$CONTAINER_NAME" bash -lc "chmod +x $container_init_path && $container_init_path"
        
        write_step "✅ Custom init script executed."
    fi
    
    # Configure z.ai environment
    write_step "🔧 Configuring z.ai provider inside sandbox..."
    
    local temp_env_file
    temp_env_file=$(mktemp "zai-env-XXXXXX.sh")
    
    cat > "$temp_env_file" << ENV_CONTENT
export ZAI_API_KEY='$ZAI_KEY'
export OPENAI_API_KEY='$ZAI_KEY'
export OPENAI_BASE_URL='$ZAI_ENDPOINT'
ENV_CONTENT
    
    if [[ -n "${SCW_OS_WORKINGSPACE:-}" ]]; then
        echo "export SCW_OS_WORKINGSPACE='${SCW_OS_WORKINGSPACE}'" >> "$temp_env_file"
    fi
    
    podman cp "$temp_env_file" "$CONTAINER_NAME:/root/.zai_env.sh"
    podman exec "$CONTAINER_NAME" bash -lc \
        'chmod 600 /root/.zai_env.sh && grep -q "/root/.zai_env.sh" /root/.bashrc || echo "source /root/.zai_env.sh" >> /root/.bashrc'
    
    rm -f "$temp_env_file"
    
    write_step "✅ z.ai provider configured."
    
    # Configure Git user identity
    write_step "🔧 Configuring Git user identity..."
    
    local git_name=""
    local git_email=""
    
    if command_exists git; then
        git_name=$(git config --global user.name 2>/dev/null) || true
        git_email=$(git config --global user.email 2>/dev/null) || true
    fi
    
    if [[ -z "$git_name" ]]; then
        git_name="${GIT_USER_NAME:-}"
    fi
    if [[ -z "$git_email" ]]; then
        git_email="${GIT_USER_EMAIL:-}"
    fi
    
    if [[ -n "$git_name" && -n "$git_email" ]]; then
        podman exec "$CONTAINER_NAME" bash -lc "git config --global user.name '$git_name'"
        podman exec "$CONTAINER_NAME" bash -lc "git config --global user.email '$git_email'"
        write_step "✅ Git user configured: $git_name <$git_email>"
    else
        echo "WARNING: Git user identity not configured. Set GIT_USER_NAME and GIT_USER_EMAIL environment variables or run git config --global inside the sandbox." >&2
    fi
    
    # DNS fix
    write_step "🔧 Fixing DNS inside sandbox..."
    
    if podman exec "$CONTAINER_NAME" bash -lc \
        'printf "nameserver 8.8.8.8\nnameserver 1.1.1.1\n" > /etc/resolv.conf' 2>/dev/null; then
        write_step "✅ DNS fixed."
    else
        echo "WARNING: Could not overwrite /etc/resolv.conf. Continuing with the container's current DNS configuration." >&2
    fi
    
    # Git branch configuration
    if [[ -n "$GIT_BRANCH" ]]; then
        write_step "🌿 Configuring Git branch: $GIT_BRANCH"
        
        local branch_action
        if [[ "$GIT_CREATE_BRANCH" == "true" ]]; then
            branch_action="git checkout -B '$GIT_BRANCH' 2>/dev/null || git checkout -b '$GIT_BRANCH'"
        else
            branch_action="git checkout '$GIT_BRANCH' 2>/dev/null || git checkout main"
        fi
        
        if podman exec "$CONTAINER_NAME" bash -lc "cd /workspace && $branch_action" 2>/dev/null; then
            write_step "✅ Git branch configured: $GIT_BRANCH"
        else
            echo "WARNING: Could not switch to branch '$GIT_BRANCH'. Continuing with current branch." >&2
        fi
    fi
    
    # Pre-flight check
    write_step "🔍 Pre-flight check..."
    
    local healthy=false
    for ((i=0; i<10; i++)); do
        if podman exec "$CONTAINER_NAME" bash -lc 'command -v ccr >/dev/null 2>&1' 2>/dev/null; then
            healthy=true
            break
        fi
        sleep 1
    done
    
    if [[ "$healthy" != "true" ]]; then
        log_error "ccr was not reachable inside the sandbox after 10 retries."
        exit 1
    fi
    
    write_step "✅ Pre-flight check passed."
    
    # Install Go if enabled
    if [[ "$GO_ENABLED" == "true" ]]; then
        write_step "🔧 Go installation requested (version: $GO_VERSION)..."
        install_go_in_container "$CONTAINER_NAME" "$GO_VERSION" || true
    fi
    
    # Launch Claude Code
    echo ""
    write_step "🤖 Launching Claude Code with z.ai provider inside the sandbox..."
    echo ""
    if [[ -n "$ZAI_KEY" ]]; then
        echo "   API key: (set)"
    else
        echo "   API key: (not set)"
    fi
    echo "   Endpoint: $ZAI_ENDPOINT"
    echo ""
    
    # Set SSH_AUTH_SOCK for SSH agent integration
    local ssh_auth_sock="${SSH_AUTH_SOCK:-}"
    
    local podman_args=(
        "exec"
        "-it"
        "-e" "OPENSANDBOX_HOST_PROJECT=$HOST_PROJECT"
        "-e" "ZAI_API_KEY=$ZAI_KEY"
        "-e" "OPENAI_API_KEY=$ZAI_KEY"
        "-e" "OPENAI_BASE_URL=$ZAI_ENDPOINT"
        "-w" "/workspace"
        "$CONTAINER_NAME"
        "bash"
        "-lc"
    )
    
    local shell_command='source /root/.zai_env.sh 2>/dev/null || true; exec ccr code "$@"'
    
    if [[ ${#ccr_arguments[@]} -gt 0 ]]; then
        podman "${podman_args[@]}" "$shell_command" "_" "${ccr_arguments[@]}"
    else
        podman "${podman_args[@]}" "$shell_command" "_"
    fi
    local claude_exit_code=$?
    
    if [[ $claude_exit_code -ne 0 ]]; then
        echo "WARNING: Claude Code exited with code $claude_exit_code." >&2
    fi
}

# Cleanup handler
cleanup() {
    local exit_code=$?
    
    # Check if snapshot should be taken
    local should_snapshot=false
    if [[ "${ZAI_SNAPSHOT:-}" == "true" || "${ZAI_SNAPSHOT:-}" == "1" ]]; then
        should_snapshot=true
    fi
    
    local bucket_set=false
    if [[ -n "${SCW_BUCKET_ID:-}" || -n "${SCW_BUCKET:-}" ]]; then
        bucket_set=true
    fi
    
    if [[ "$should_snapshot" == "true" && "$bucket_set" == "true" && -n "$CONTAINER_NAME" ]]; then
        echo ""
        write_step "📦 ZAI_SNAPSHOT=true and bucket is set."
        
        save_zai_workspace_snapshot "$CONTAINER_NAME" "$HOST_PROJECT" || true
    fi
    
    stop_zai_sandbox_resources "$SANDBOX_ID" "$CONTAINER_NAME" "$LAUNCHED_BY_ME" "$OPEN_SANDBOX_PID"
    
    exit $exit_code
}

trap cleanup EXIT

# Run main
main "$@"