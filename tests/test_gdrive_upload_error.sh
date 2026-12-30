#!/usr/bin/env bash
set -o pipefail
# Category: Test
# Description: The snapshot tool records why a Google Drive upload failed (curl exit code or HTTP error) for
#              status.json's last_gdrive_error (scripts/example/snapshot.sh.example), and every uploader resumes
#              at the exact byte after Drive kept only part of a chunk.
# Usage: ./tests/test_gdrive_upload_error.sh
# Dependencies: bash, openssl, python3, dd
#
# Safe on a real machine: curl and sleep are replaced, nothing is sent; files stay in one mktemp folder.

readonly C_RESET="\033[0m" C_PASS="\033[0;32m" C_FAIL="\033[0;31m"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SNAP="$REPO/scripts/example/snapshot.sh.example"
passed=0 failed=0
check_eq() {
  if [ "$2" = "$3" ]; then echo -e "${C_PASS}  [PASS] $1${C_RESET}"; passed=$((passed + 1))
  else echo -e "${C_FAIL}  [FAIL] $1: expected '$2', got '$3'${C_RESET}"; failed=$((failed + 1)); fi
}
for c in openssl python3 dd; do command -v "$c" >/dev/null 2>&1 || { echo "Missing dependency: $c" >&2; exit 3; }; done

T=$(mktemp -d "${TMPDIR:-/tmp}/test_gdrive_upload_error.XXXXXX") || exit 3
trap 'rm -rf "$T"' EXIT
echo data > "$T/snap.tar.zst"
KEY=$(openssl genrsa 2048 2>/dev/null | awk '{printf "%s\\n",$0}')
SA="{\"client_email\": \"a@example.com\", \"private_key\": \"$KEY\"}"

for f in snap_upload_error get_gdrive_access_token_from_sa resolve_gdrive_access_token upload_to_gdrive; do
  sed -n "/^function $f() {/,/^}/p" "$SNAP"
done > "$T/funcs.sh"

upload() {  # upload CURL_BODY [TOKEN] [SA]: runs the upload with a fake curl; prints "rc|reason"
  rm -f "$T"/res*
  ( log_info() { :; }; log_success() { :; }; log_warn() { :; }; log_error() { :; }; sleep() { :; }
    is_gdrive_token_valid() { [ "$1" = tok ]; }
    source "$T/funcs.sh"
    eval "curl() { $1
}"
    SNAP_UPLOAD_RESULT="$T/res"
    upload_to_gdrive "$T/snap.tar.zst" "${2-tok}" "${3-}" "" "" "" svc ) >/dev/null 2>&1
  echo "$?|$(cat "$T/res.err" 2>/dev/null)"
}

check_eq "session request: DNS failure" \
  "1|upload session request: curl exit 6: Could not resolve host: www.googleapis.com" \
  "$(upload 'echo "curl: (6) Could not resolve host: www.googleapis.com" >&2; return 6')"
check_eq "session request: HTTP error keeps the status and Google's message" \
  "1|upload session request: HTTP 403: The user's Drive storage quota has been exceeded." \
  "$(upload 'printf "HTTP/2 403 \r\n\r\n{\n \"error\": {\n  \"message\": \"The user'"'"'s Drive storage quota has been exceeded.\"\n }\n}\n"')"
check_eq "token request: timeout" "1|token request: curl exit 28: Connection timed out" \
  "$(upload 'echo "curl: (28) Connection timed out" >&2; return 28' "" "$SA")"
check_eq "token request: refused key" "1|token request: Invalid JWT Signature." \
  "$(upload 'echo "{\"error\":\"invalid_grant\",\"error_description\":\"Invalid JWT Signature.\"}"' "" "$SA")"
check_eq "no usable key" "1|no access token (check the token or Service Account key)" "$(upload 'return 0' "" "$T/missing.json")"

# The session opens, then every chunk fails
OPEN='case "$*" in *uploadType=resumable*) printf "HTTP/2 200 \r\nlocation: https://x/s\r\n\r\n"; return 0;; esac; cat >/dev/null;'
check_eq "chunk upload: connection lost" "1|chunk upload at byte 0: curl exit 56: Recv failure: Connection reset by peer" \
  "$(upload "$OPEN"' printf "\n000"; echo "curl: (56) Recv failure: Connection reset by peer" >&2; return 56' </dev/null)"
check_eq "chunk upload: HTTP error" "1|chunk upload at byte 0: HTTP 500: Backend Error" \
  "$(upload "$OPEN"' printf "{\"message\": \"Backend Error\"}\n500"' </dev/null)"
check_eq "a successful upload records no error" "0|" \
  "$(upload "$OPEN"' printf "{\"id\": \"F1\"}\n200"' </dev/null)"

# Drive keeps only half of the second chunk, then the connection drops: the upload must resume inside that chunk
head -c 1300000 /dev/urandom > "$T/big.tar.zst"
resume() {  # resume SCRIPT FUNCTION ARGS...: prints "rc|same or different bytes on the fake Drive"
  local script="$1" fn="$2"; shift 2
  : > "$T/drive"; rm -f "$T/dropped" "$T"/res*
  sed -n "/^\(function \)\?$fn() {/,/^}/p" "$REPO/$script" > "$T/resume.sh"
  ( log_info() { :; }; log_success() { :; }; log_warn() { :; }; log_error() { :; }; sleep() { :; }
    snap_upload_error() { :; }; snap_check_or_create_sidecar() { :; }; snap_update_status() { :; }
    gds_publish_sidecar() { :; }; resolve_access_token() { echo tok; }; resolve_gdrive_access_token() { echo tok; }
    SERVICE_NAME=svc REPOSITORY_OWNER=nobody
    curl() {
      local have range start end
      have=$(wc -c < "$T/drive")
      case "$*" in
        *uploadType=resumable*) printf 'HTTP/2 200 \r\nlocation: https://x/s\r\n\r\n'; return 0 ;;
        *"bytes */"*) printf 'HTTP/2 308 \r\nrange: bytes=0-%s\r\n\r\n' "$((have - 1))"; return 0 ;;
      esac
      range=$(grep -oE 'bytes [0-9]+-[0-9]+' <<< "$*"); start=${range#bytes }; end=${start#*-}; start=${start%-*}
      cat > "$T/part"
      # Like HTTP/2: a body that does not match its Content-Length is a PROTOCOL_ERROR
      if [ "$start" -ne "$have" ] || [ "$(wc -c < "$T/part")" -ne "$((end - start + 1))" ]; then printf '\n000'; return 92; fi
      if [ "$start" -gt 0 ] && [ ! -e "$T/dropped" ]; then
        touch "$T/dropped"; head -c 262144 "$T/part" >> "$T/drive"; printf '\n000'; return 92
      fi
      cat "$T/part" >> "$T/drive"
      if [ "$end" -eq 1299999 ]; then printf '{"id": "F1"}\n200'; else printf '\n308'; fi
    }
    source "$T/resume.sh"
    "$fn" "$@" ) >/dev/null 2>&1 </dev/null
  echo "$?|$(cmp -s "$T/big.tar.zst" "$T/drive" && echo same || echo different)"
}
check_eq "snapshot tool resumes inside a chunk" "0|same" \
  "$(resume scripts/example/snapshot.sh.example upload_to_gdrive "$T/big.tar.zst" tok "" "" 524288 "" svc)"
check_eq "upload-temp-snapshots.sh resumes inside a chunk" "0|same" \
  "$(resume scripts/upload-temp-snapshots.sh upload_to_gdrive_file "$T/big.tar.zst" n tok "" "" 524288 "" svc)"
check_eq "upload-snapshot.sh resumes inside a chunk" "0|same" \
  "$(resume scripts/upload-snapshot.sh upload_snapshot "$T/big.tar.zst" tok "" 524288 "" n)"

echo
echo "Results: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
