#!/usr/bin/env bash
set -e
# Category: Utility
# Description: Uploads local Odoo snapshot archive to Google Drive.
# Usage: ./scripts/upload-snapshot.sh [SNAPSHOT_FILE] [--folder-id ID] [--sa-key PATH] [--token TOKEN]
# Dependencies: curl, openssl, sudo, git

# Detect Repository Owner to run non-root commands as that user
CURRENT_DIR=$(dirname "$(readlink -f "$0")")
CURRENT_DIR_USER=$(stat -c '%U' "$CURRENT_DIR")
PATH_TO_ODOO=$(sudo -u "$CURRENT_DIR_USER" git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || git -C "$CURRENT_DIR" rev-parse --show-toplevel 2>/dev/null || dirname "$CURRENT_DIR")
SERVICE_NAME=$(basename "$PATH_TO_ODOO")
REPOSITORY_OWNER=$(stat -c '%U' "$PATH_TO_ODOO" 2>/dev/null || echo "$USER")

# --- Logging Functions & Colors ---
readonly COLOR_RESET="\033[0m"
readonly COLOR_INFO="\033[0;34m"
readonly COLOR_SUCCESS="\033[0;32m"
readonly COLOR_WARN="\033[1;33m"
readonly COLOR_ERROR="\033[0;31m"

log() {
  local color="$1"
  local emoji="$2"
  local message="$3"
  echo -e "${color}[$(date +"%Y-%m-%d %H:%M:%S")] ${emoji} ${message}${COLOR_RESET}" >&2
}

log_info() { log "${COLOR_INFO}" "ℹ️" "$1"; }
log_success() { log "${COLOR_SUCCESS}" "✅" "$1"; }
log_warn() { log "${COLOR_WARN}" "⚠️" "$1"; }
log_error() { log "${COLOR_ERROR}" "❌" "$1"; }

# Snapshot storage helpers: sha256 sidecars, exact-name Drive retention (scripts/lib/snapshot_storage.sh)
if [ -f "$CURRENT_DIR/lib/snapshot_storage.sh" ]; then
  # shellcheck source=/dev/null
  source "$CURRENT_DIR/lib/snapshot_storage.sh"
elif [ -f "$PATH_TO_ODOO/scripts/lib/snapshot_storage.sh" ]; then
  # shellcheck source=/dev/null
  source "$PATH_TO_ODOO/scripts/lib/snapshot_storage.sh"
else
  log_error "scripts/lib/snapshot_storage.sh not found. Update docker-odoo (git pull)."
  exit 1
fi

# --- Load Default Configuration from .env ---
ENV_FILE="$PATH_TO_ODOO/.env"
GDRIVE_ACCESS_TOKEN=$(grep "^GDRIVE_ACCESS_TOKEN=" "$ENV_FILE" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//' || true)
GDRIVE_SERVICE_ACCOUNT_KEY=$(grep "^GDRIVE_SERVICE_ACCOUNT_KEY=" "$ENV_FILE" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//' || true)
GDRIVE_FOLDER_ID=$(grep "^GDRIVE_FOLDER_ID=" "$ENV_FILE" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//' || true)
GDRIVE_CHUNK_SIZE=$(grep "^GDRIVE_CHUNK_SIZE=" "$ENV_FILE" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//' || true)
MAX_BACKUPS=$(grep "^MAX_SNAPSHOT_BACKUPS=" "$ENV_FILE" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//' || true)
[ -z "$MAX_BACKUPS" ] && MAX_BACKUPS=$(grep "^MAX_BACKUPS=" "$ENV_FILE" 2>/dev/null | cut -d '=' -f2- | sed 's/[[:space:]]*#.*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/^["'\'']//;s/["'\'']$//' || true)

SNAPSHOT_FILE_PATH=""
REMOTE_FILENAME=""

show_help() {
  cat << EOF
Usage: $(basename "$0") [SNAPSHOT_FILE] [OPTIONS]

Uploads an Odoo snapshot archive to Google Drive using credentials configured in .env or via CLI.

Options:
  -f, --file <PATH>            Path to snapshot .tar.zst file to upload
  --folder-id <ID>             Override Google Drive Folder ID
  --sa-key <PATH>              Override Google Drive Service Account JSON key file
  --token <TOKEN>              Override Google Drive OAuth2 Access Token
  --chunk-size <BYTES>         Resumable upload chunk size (must be multiple of 256 KiB, default: 5242880 / 5 MiB)
  --name <FILENAME>            Custom remote filename on Google Drive
  --max-backups <N>            Apply retention lifecycle (keep latest N snapshots)
  -h, --help                   Show this help message

Arguments:
  SNAPSHOT_FILE                Optional path to snapshot file (default: auto-detect latest snapshot)

Examples:
  ./scripts/upload-snapshot.sh
  ./scripts/upload-snapshot.sh ~/snapshot-$SERVICE_NAME-20260826.tar.zst
  ./scripts/upload-snapshot.sh --folder-id "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OIvE2up0Y"
EOF
}

# --- Parse CLI Arguments ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--file)
      SNAPSHOT_FILE_PATH="$2"
      shift 2
      ;;
    --file=*)
      SNAPSHOT_FILE_PATH="${1#*=}"
      shift
      ;;
    --folder-id)
      GDRIVE_FOLDER_ID="$2"
      shift 2
      ;;
    --folder-id=*)
      GDRIVE_FOLDER_ID="${1#*=}"
      shift
      ;;
    --sa-key)
      GDRIVE_SERVICE_ACCOUNT_KEY="$2"
      shift 2
      ;;
    --sa-key=*)
      GDRIVE_SERVICE_ACCOUNT_KEY="${1#*=}"
      shift
      ;;
    --token)
      GDRIVE_ACCESS_TOKEN="$2"
      shift 2
      ;;
    --token=*)
      GDRIVE_ACCESS_TOKEN="${1#*=}"
      shift
      ;;
    --chunk-size)
      GDRIVE_CHUNK_SIZE="$2"
      shift 2
      ;;
    --chunk-size=*)
      GDRIVE_CHUNK_SIZE="${1#*=}"
      shift
      ;;
    --name)
      REMOTE_FILENAME="$2"
      shift 2
      ;;
    --name=*)
      REMOTE_FILENAME="${1#*=}"
      shift
      ;;
    --max-backups)
      MAX_BACKUPS="$2"
      shift 2
      ;;
    --max-backups=*)
      MAX_BACKUPS="${1#*=}"
      shift
      ;;
    -h|--help)
      show_help
      exit 0
      ;;
    -*)
      log_error "Unknown option: $1"
      show_help
      exit 1
      ;;
    *)
      if [ -z "$SNAPSHOT_FILE_PATH" ]; then
        SNAPSHOT_FILE_PATH="$1"
      else
        log_error "Unexpected argument: $1"
        show_help
        exit 1
      fi
      shift
      ;;
  esac
done

# Resolve relative path for service account key if needed
if [ -n "$GDRIVE_SERVICE_ACCOUNT_KEY" ] && [[ "$GDRIVE_SERVICE_ACCOUNT_KEY" != /* ]] && [ ! -f "$GDRIVE_SERVICE_ACCOUNT_KEY" ]; then
  if [ -f "$PATH_TO_ODOO/$GDRIVE_SERVICE_ACCOUNT_KEY" ]; then
    GDRIVE_SERVICE_ACCOUNT_KEY="$PATH_TO_ODOO/$GDRIVE_SERVICE_ACCOUNT_KEY"
  fi
fi

# Auto-detect snapshot file if not provided
OWNER_HOME=$(eval echo "~$REPOSITORY_OWNER")
if [ -z "$SNAPSHOT_FILE_PATH" ]; then
  candidates=(
    "$OWNER_HOME/snapshot-$SERVICE_NAME.tar.zst"
    "/tmp/snapshot-$SERVICE_NAME.tar.zst"
  )
  for c in "${candidates[@]}"; do
    if [ -f "$c" ]; then
      SNAPSHOT_FILE_PATH="$c"
      break
    fi
  done

  if [ -z "$SNAPSHOT_FILE_PATH" ]; then
    LATEST_FOUND=$(find "$OWNER_HOME/.odoo-snapshots/$SERVICE_NAME/archives" "$OWNER_HOME" "$PATH_TO_ODOO" /tmp -maxdepth 2 -name "snapshot-${SERVICE_NAME}*.tar.zst" -printf '%T@ %p\n' 2>/dev/null | sort -k1 -nr | head -n1 | cut -d' ' -f2- || true)
    if [ -n "$LATEST_FOUND" ] && [ -f "$LATEST_FOUND" ]; then
      SNAPSHOT_FILE_PATH="$LATEST_FOUND"
    fi
  fi
fi

if [ -z "$SNAPSHOT_FILE_PATH" ] || [ ! -f "$SNAPSHOT_FILE_PATH" ]; then
  log_error "Snapshot file '${SNAPSHOT_FILE_PATH:-<none>}' not found."
  log_info "Please specify a valid snapshot file with -f <PATH> or create one using ./scripts/snapshot-$SERVICE_NAME.sh"
  exit 1
fi

# --- Authentication ---
function get_gdrive_access_token_from_sa() {
  local sa_input="$1"
  local sa_json_content=""

  if [ -f "$sa_input" ]; then
    sa_json_content=$(cat "$sa_input")
  elif [[ "$sa_input" =~ ^\{.*\}$ ]]; then
    sa_json_content="$sa_input"
  else
    log_error "Service Account JSON key file or content '$sa_input' not found."
    return 1
  fi

  local client_email token_uri key_pem
  client_email=$(echo "$sa_json_content" | grep -o '"client_email": *"[^"]*"' | cut -d'"' -f4)
  token_uri=$(echo "$sa_json_content" | grep -o '"token_uri": *"[^"]*"' | cut -d'"' -f4)
  [ -z "$token_uri" ] && token_uri="https://oauth2.googleapis.com/token"

  key_pem=$(echo "$sa_json_content" | grep -o '"private_key": *"[^"]*"' | sed 's/^"private_key": *"//;s/"$//')

  if [ -z "$client_email" ] || [ -z "$key_pem" ]; then
    log_error "Could not parse client_email or private_key from Service Account JSON."
    return 1
  fi

  local b64url_cmd='openssl base64 -e -A | tr "+/" "-_" | tr -d "="'
  local now exp header_b64 claims claims_b64 unsigned_jwt sig_b64 jwt
  now=$(date +%s)
  exp=$((now + 3600))

  header_b64=$(echo -n '{"alg":"RS256","typ":"JWT"}' | eval "$b64url_cmd")
  claims="{\"iss\":\"$client_email\",\"scope\":\"https://www.googleapis.com/auth/drive\",\"aud\":\"$token_uri\",\"exp\":$exp,\"iat\":$now}"
  claims_b64=$(echo -n "$claims" | eval "$b64url_cmd")

  unsigned_jwt="${header_b64}.${claims_b64}"
  sig_b64=$(printf "%s" "$unsigned_jwt" | openssl dgst -sha256 -sign <(printf '%b' "$key_pem") -binary 2>/dev/null | eval "$b64url_cmd")

  if [ -z "$sig_b64" ]; then
    log_error "Failed to sign Service Account JWT with openssl."
    return 1
  fi

  jwt="${unsigned_jwt}.${sig_b64}"

  local token_response
  token_response=$(curl -s -X POST \
    -d "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer" \
    --data-urlencode "assertion@"<(printf '%s' "$jwt") \
    "$token_uri")

  echo "$token_response" | grep -o '"access_token": *"[^"]*"' | cut -d'"' -f4
}

function is_gdrive_token_valid() {
  local token="$1"
  [ -z "$token" ] && return 1

  local resp http_code exp
  resp=$(curl -s --connect-timeout 5 --max-time 10 -w "\n%{http_code}" --data-urlencode "access_token@"<(printf '%s' "${token}") "https://oauth2.googleapis.com/tokeninfo" 2>/dev/null || true)
  http_code=$(echo "$resp" | tail -n1)

  if [ "$http_code" = "200" ]; then
    exp=$(echo "$resp" | sed '$d' | grep -o '"expires_in": *"[^"]*"' | cut -d'"' -f4)
    [ -z "$exp" ] && exp=$(echo "$resp" | sed '$d' | grep -o '"expires_in": *[0-9]*' | awk '{print $2}')
    if [ -n "$exp" ] && [ "$exp" -gt 60 ] 2>/dev/null; then
      return 0
    fi
  fi
  return 1
}

function resolve_access_token() {
  local current_token="$1"
  if is_gdrive_token_valid "$current_token"; then
    echo "$current_token"
    return 0
  fi

  if [ -n "$GDRIVE_SERVICE_ACCOUNT_KEY" ]; then
    get_gdrive_access_token_from_sa "$GDRIVE_SERVICE_ACCOUNT_KEY"
  elif [ -n "$GDRIVE_ACCESS_TOKEN" ]; then
    if [ -f "$GDRIVE_ACCESS_TOKEN" ]; then
      if [[ "$GDRIVE_ACCESS_TOKEN" == *.json ]] || grep -q '"type": *"service_account"' "$GDRIVE_ACCESS_TOKEN" 2>/dev/null; then
        get_gdrive_access_token_from_sa "$GDRIVE_ACCESS_TOKEN"
      else
        local file_tok
        file_tok=$(tr -d '\r\n' < "$GDRIVE_ACCESS_TOKEN")
        if is_gdrive_token_valid "$file_tok"; then
          echo "$file_tok"
        elif [ -n "$GDRIVE_SERVICE_ACCOUNT_KEY" ]; then
          get_gdrive_access_token_from_sa "$GDRIVE_SERVICE_ACCOUNT_KEY"
        else
          echo "$file_tok"
        fi
      fi
    elif [[ "$GDRIVE_ACCESS_TOKEN" =~ ^\{.*\}$ ]]; then
      get_gdrive_access_token_from_sa "$GDRIVE_ACCESS_TOKEN"
    else
      echo "$GDRIVE_ACCESS_TOKEN"
    fi
  fi
}

ACCESS_TOKEN=$(resolve_access_token)
if [ -z "$ACCESS_TOKEN" ]; then
  log_error "Google Drive access token could not be obtained. Please set GDRIVE_SERVICE_ACCOUNT_KEY or GDRIVE_ACCESS_TOKEN in .env or pass via CLI."
  exit 1
fi

function cleanup_gdrive_old_snapshots() {
  # Keeps the newest <max_keep> snapshots of <service>; each goes with its .sha256 file.
  local token="$1"
  local folder="$2"
  local service="$3"
  local max_keep="$4"

  if [ -z "$max_keep" ] || ! [[ "$max_keep" =~ ^[0-9]+$ ]] || [ "$max_keep" -le 0 ]; then
    return 0
  fi

  local fresh_token
  fresh_token=$(resolve_access_token "$token")
  [ -n "$fresh_token" ] && token="$fresh_token"

  gds_retention "$token" "$folder" "$service" "$max_keep"
}

function upload_snapshot() {
  local file_path="$1"
  local token="$2"
  local folder="$3"
  local chunk_size_cfg="$4"
  local max_keep="$5"
  local custom_name="$6"

  local chunk_size=5242880 # 5 MiB default
  if [ -n "$chunk_size_cfg" ]; then
    if [[ "$chunk_size_cfg" =~ ^[0-9]+$ ]] && [ "$chunk_size_cfg" -gt 0 ] && [ "$((chunk_size_cfg % 262144))" -eq 0 ]; then
      chunk_size="$chunk_size_cfg"
    else
      log_warn "Invalid chunk size '$chunk_size_cfg'. It must be a multiple of 262144 bytes. Using default 5242880 (5 MiB)."
    fi
  fi

  local upload_name
  if [ -n "$custom_name" ]; then
    upload_name="$custom_name"
  else
    local base_file
    base_file=$(basename "$file_path")
    if [[ "$base_file" =~ ^snapshot-.*-[0-9]{8}-[0-9]{6}\.tar\.zst$ ]]; then
      upload_name="$base_file"
    else
      upload_name="snapshot-${SERVICE_NAME}-$(date +"%Y%m%d-%H%M%S").tar.zst"
    fi
  fi

  # Never upload a snapshot that no longer matches its checksum file
  if ! snap_check_or_create_sidecar "$file_path"; then
    log_error "Upload aborted: $file_path does not match $file_path.sha256."
    exit 1
  fi

  local file_size
  file_size=$(wc -c < "$file_path" | tr -d ' ')
  local mime_type="application/octet-stream"

  log_info "Preparing upload for '$upload_name' ($file_size bytes)..."
  [ -n "$folder" ] && log_info "Target Google Drive Folder ID: $folder"

  # Build JSON metadata
  local metadata="{\"name\": \"$upload_name\""
  if [ -n "$folder" ]; then
    metadata="$metadata, \"parents\": [\"$folder\"]"
  fi
  metadata="$metadata}"

  log_info "Initiating resumable upload session..."
  local fresh_token
  fresh_token=$(resolve_access_token "$token")
  [ -n "$fresh_token" ] && token="$fresh_token"

  local init_response
  init_response=$(curl -s -i -X POST \
    -H @<(printf 'Authorization: Bearer %s\n' "$token") \
    -H "X-Upload-Content-Type: $mime_type" \
    -H "X-Upload-Content-Length: $file_size" \
    -H "Content-Type: application/json; charset=UTF-8" \
    -d "$metadata" \
    "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&supportsAllDrives=true")

  local session_uri
  session_uri=$(echo "$init_response" | grep -i "^location:" | tr -d '\r' | awk '{print $2}')

  if [ -z "$session_uri" ]; then
    log_error "Failed to initiate Google Drive upload session."
    log_error "Response: $init_response"
    exit 1
  fi

  local start_byte=0
  local max_retries=8 retry_delay  # waits 5, 10, 20, 40, then 60s: about 5 minutes without progress
  local retry_count=0
  local uploaded_file_id=""

  while [ "$start_byte" -lt "$file_size" ]; do
    local end_byte=$((start_byte + chunk_size - 1))
    if [ "$end_byte" -ge "$file_size" ]; then
      end_byte=$((file_size - 1))
    fi

    local current_chunk_len=$((end_byte - start_byte + 1))
    local pct=$(( (end_byte + 1) * 100 / file_size ))

    log_info "Uploading bytes ${start_byte}-${end_byte}/${file_size} (${pct}%)..."

    local http_response http_status response_body
    # Read by byte offset: Drive can keep only part of a chunk, so a resume may start inside one
    http_response=$( (dd if="$file_path" bs=1M iflag=skip_bytes,count_bytes,fullblock skip="$start_byte" count="$current_chunk_len" status=none | \
      curl -s --connect-timeout 10 --speed-limit 1 --speed-time 300 -w "\n%{http_code}" -X PUT \
        -H "Content-Length: $current_chunk_len" \
        -H "Content-Range: bytes ${start_byte}-${end_byte}/${file_size}" \
        --data-binary @- \
        "$session_uri") 2>/dev/null || true )

    http_status=$(echo "$http_response" | tail -n1)
    response_body=$(echo "$http_response" | sed '$d')

    if [ "$http_status" -eq 308 ]; then
      # Chunk uploaded successfully, advance to next chunk
      start_byte=$((end_byte + 1))
      retry_count=0
    elif [ "$http_status" -eq 200 ] || [ "$http_status" -eq 201 ]; then
      uploaded_file_id=$(echo "$response_body" | grep -o '"id": *"[^"]*"' | cut -d'"' -f4)
      break
    else
      retry_count=$((retry_count + 1))
      log_warn "Chunk upload failed (HTTP $http_status) at byte $start_byte."
      if [ "$retry_count" -gt "$max_retries" ]; then
        log_error "Max retries reached. Upload aborted."
        exit 1
      fi
      retry_delay=$((5 * 2 ** (retry_count - 1)))
      [ "$retry_delay" -gt 60 ] && retry_delay=60
      log_info "Retry $retry_count of $max_retries in ${retry_delay}s..."
      sleep "$retry_delay"

      # Query session for current uploaded byte offset
      local status_check
      status_check=$(curl -s -i --connect-timeout 10 --max-time 60 -X PUT \
        -H "Content-Range: bytes */$file_size" \
        "$session_uri" || true)

      local range_header
      range_header=$(echo "$status_check" | grep -i "^range:" | tr -d '\r')
      if [ -n "$range_header" ]; then
        local last_byte
        last_byte=$(echo "$range_header" | awk -F'-' '{print $2}')
        if [ -n "$last_byte" ] && [[ "$last_byte" =~ ^[0-9]+$ ]]; then
          start_byte=$((last_byte + 1))
        fi
      elif echo "$status_check" | grep -q '^HTTP/[0-9.]* 308'; then
        start_byte=0  # no Range header: Drive has nothing yet
      fi
    fi
  done

  echo ""
  log_success "Snapshot '$upload_name' uploaded successfully to Google Drive!"
  if [ -n "$uploaded_file_id" ]; then
    log_info "File ID: $uploaded_file_id"
    log_info "Google Drive Link: https://drive.google.com/file/d/$uploaded_file_id/view"
  fi

  # Upload the .sha256 sidecar and cross-check Drive's own sha256 of the upload
  if [ -n "$uploaded_file_id" ]; then
    local fresh_token publish_rc=0
    fresh_token=$(resolve_access_token "$token")
    [ -n "$fresh_token" ] && token="$fresh_token"
    gds_publish_sidecar "$token" "$folder" "$uploaded_file_id" "$upload_name" "$file_path.sha256" || publish_rc=$?
    if [ "$publish_rc" -eq 1 ]; then
      log_error "Removing the broken copy $upload_name from Google Drive so it is never restored by mistake."
      gds_delete_file "$token" "$uploaded_file_id" "$folder" >/dev/null || log_warn "Could not remove the broken copy $upload_name. Delete it by hand."
      local owner_home gdrive_ts
      owner_home=$(eval echo "~$REPOSITORY_OWNER")
      gdrive_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      SNAP_STATUS_OWNER="$REPOSITORY_OWNER" snap_update_status "$owner_home/.odoo-snapshots/$SERVICE_NAME/status.json" "$SERVICE_NAME" \
        "last_gdrive_attempt_at=$gdrive_ts" "last_gdrive_status=failed" \
        "last_gdrive_error=Google Drive checksum verification failed" || true
      exit 1
    fi
  else
    log_warn "Google Drive did not return the file ID; skipping the checksum check and .sha256 upload."
  fi

  local owner_home gdrive_ts
  owner_home=$(eval echo "~$REPOSITORY_OWNER")
  gdrive_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  SNAP_STATUS_OWNER="$REPOSITORY_OWNER" snap_update_status "$owner_home/.odoo-snapshots/$SERVICE_NAME/status.json" "$SERVICE_NAME" \
    "last_gdrive_upload_at=$gdrive_ts" "last_gdrive_attempt_at=$gdrive_ts" "last_gdrive_status=success" \
    "last_gdrive_file_name=$upload_name" "last_gdrive_file_id=$uploaded_file_id" "last_gdrive_error=" || true

  if [ -n "$max_keep" ]; then
    cleanup_gdrive_old_snapshots "$token" "$folder" "$SERVICE_NAME" "$max_keep"
  fi
}

upload_snapshot "$SNAPSHOT_FILE_PATH" "$ACCESS_TOKEN" "$GDRIVE_FOLDER_ID" "$GDRIVE_CHUNK_SIZE" "$MAX_BACKUPS" "$REMOTE_FILENAME"

