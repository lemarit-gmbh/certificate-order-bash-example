#!/usr/bin/env bash
set -euo pipefail
umask 077

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly API_BASE_URL="https://certificate-api.ote.lemarit.cloud"
readonly ORDER_URL="$API_BASE_URL/v1/order"
readonly CHECK_SECONDS=$((2 * 24 * 60 * 60))
readonly INITIAL_POLL_DELAY="${INITIAL_POLL_DELAY:-20}"

CONFIG_FILE="${1:-$SCRIPT_DIR/csr.conf}"
CONFIG_DIR="$(cd -- "$(dirname -- "$CONFIG_FILE")" && pwd)"

tmp_files=()

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

info() {
  echo "INFO: $*"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

make_tmp() {
  local f
  f="$(mktemp)"
  tmp_files+=("$f")
  printf '%s\n' "$f"
}

cleanup() {
  if ((${#tmp_files[@]} > 0)); then
    rm -f "${tmp_files[@]}"
  fi
}

trap cleanup EXIT

json_get() {
  local key="$1"
  local file="$2"
  jq -er --arg key "$key" '.[$key]' "$file"
}

api_request() {
  local method="$1"
  local url="$2"
  local accept="$3"
  local body_file="$4"
  shift 4

  curl -sS \
    -X "$method" "$url" \
    -H "apiKey: $API_KEY" \
    -H "Accept: $accept" \
    -o "$body_file" \
    -w '%{http_code}' \
    "$@"
}

load_config() {
  [[ -f "$CONFIG_FILE" ]] || fail "config file not found: $CONFIG_FILE"
  [[ -r "$CONFIG_FILE" ]] || fail "config file not readable: $CONFIG_FILE"

  # shellcheck disable=SC1090
  source "$CONFIG_FILE"

  local required_vars=(
    CERT_BASENAME
    COUNTRY
    STATE
    LOCALITY
    ORGANIZATION
    ORG_UNIT
    COMMON_NAME
    EMAIL
    API_KEY
  )

  local var
  for var in "${required_vars[@]}"; do
    [[ -n "${!var:-}" ]] || fail "missing required config value: $var"
  done
}

init_paths() {
  CERT_DIR="${CERT_DIR:-$CONFIG_DIR/$CERT_BASENAME}"
  mkdir -p "$CERT_DIR"

  KEY_FILE="$CERT_DIR/$CERT_BASENAME.key"
  CSR_FILE="$CERT_DIR/$CERT_BASENAME.csr"
  CERT_FILE="$CERT_DIR/$CERT_BASENAME.pem"
  PROCESS_ID_FILE_NEW="$CERT_DIR/$CERT_BASENAME.process_id.new"

  KEY_FILE_NEW="$KEY_FILE.new"
  CSR_FILE_NEW="$CSR_FILE.new"
  CERT_FILE_NEW="$CERT_FILE.new"

  KEY_FILE_OLD="$KEY_FILE.old"
  CSR_FILE_OLD="$CSR_FILE.old"
  CERT_FILE_OLD="$CERT_FILE.old"
}

build_openssl_config() {
  local cfg_file="$1"
  local san_dns_count=0

  [[ ${SAN_DNS+x} ]] && san_dns_count="${#SAN_DNS[@]}"

  cat > "$cfg_file" <<EOF
[ req ]
default_md = sha256
prompt = no
distinguished_name = dn
req_extensions = req_ext

[ dn ]
C = $COUNTRY
ST = $STATE
L = $LOCALITY
O = $ORGANIZATION
OU = $ORG_UNIT
CN = $COMMON_NAME
emailAddress = $EMAIL

[ req_ext ]
EOF

  if [[ "$san_dns_count" -gt 0 ]]; then
    {
      echo "subjectAltName = @alt_names"
      echo
      echo "[ alt_names ]"

      local dns_idx=1
      local dns

      if [[ "$san_dns_count" -gt 0 ]]; then
        for dns in "${SAN_DNS[@]}"; do
          echo "DNS.$dns_idx = $dns"
          dns_idx=$((dns_idx + 1))
        done
      fi
    } >> "$cfg_file"
  fi
}

read_process_id() {
  if [[ -f "$PROCESS_ID_FILE_NEW" ]]; then
    tr -d '[:space:]' < "$PROCESS_ID_FILE_NEW"
  fi
}

write_process_id() {
  local process_id="$1"
  printf '%s\n' "$process_id" > "$PROCESS_ID_FILE_NEW"
}

delete_process_id() {
  rm -f "$PROCESS_ID_FILE_NEW"
}

remove_new_files() {
  rm -f "$KEY_FILE_NEW" "$CSR_FILE_NEW" "$CERT_FILE_NEW"
}

rotate_one() {
  local current="$1"
  local new_file="$2"
  local old_file="$3"

  [[ -f "$new_file" ]] || fail "new file missing: $new_file"

  rm -f "$old_file"
  if [[ -f "$current" ]]; then
    mv "$current" "$old_file"
  fi
  mv "$new_file" "$current"
}

rotate_files() {
  info "rotating certificate files"

  rotate_one "$KEY_FILE" "$KEY_FILE_NEW" "$KEY_FILE_OLD"
  rotate_one "$CSR_FILE" "$CSR_FILE_NEW" "$CSR_FILE_OLD"
  rotate_one "$CERT_FILE" "$CERT_FILE_NEW" "$CERT_FILE_OLD"

  delete_process_id

  info "rotation complete"
  info "current key: $KEY_FILE"
  info "current csr: $CSR_FILE"
  info "current crt: $CERT_FILE"
}

cert_exists() {
  [[ -f "$CERT_FILE" ]]
}

cert_is_valid() {
  cert_exists && openssl x509 -in "$CERT_FILE" -noout -checkend "$CHECK_SECONDS" >/dev/null 2>&1
}

fetch_process_status() {
  local process_id="$1"
  local tmp_body http_code status reason description

  tmp_body="$(make_tmp)"

  http_code="$(api_request GET "$API_BASE_URL/v1/details/$process_id" "application/json" "$tmp_body")"

  if [[ "$http_code" == "404" ]]; then
    info "stored processId not found on server, deleting local renewal state"
    delete_process_id
    return 10
  fi

  if [[ "$http_code" != "200" ]]; then
    echo "API response body:" >&2
    cat "$tmp_body" >&2
    fail "status lookup failed with HTTP $http_code"
  fi

  status="$(json_get status "$tmp_body" 2>/dev/null || true)"
  reason="$(json_get statusReason "$tmp_body" 2>/dev/null || true)"
  description="$(json_get statusDescription "$tmp_body" 2>/dev/null || true)"

  info "process status: ${status:-unknown}${reason:+, reason=$reason}${description:+, description=$description}"

  case "$status" in
    FINISHED)
      return 0
      ;;
    PENDING)
      return 1
      ;;
    FAILED)
      delete_process_id
      info "process failed, deleted stored processId so next run can start over"
      return 2
      ;;
    *)
      fail "unexpected process status: ${status:-<empty>}"
      ;;
  esac
}

download_certificate() {
  local process_id="$1"
  local tmp_cert http_code

  tmp_cert="$(make_tmp)"

  http_code="$(api_request GET "$API_BASE_URL/v1/certificate/$process_id" "application/x-pem-file" "$tmp_cert")"

  if [[ "$http_code" != "200" ]]; then
    echo "API response body:" >&2
    cat "$tmp_cert" >&2 || true
    fail "certificate download failed with HTTP $http_code"
  fi

  openssl x509 -in "$tmp_cert" -noout >/dev/null 2>&1 \
    || fail "downloaded certificate chain is not a valid PEM"

  mv "$tmp_cert" "$CERT_FILE_NEW"
  info "downloaded new certificate chain to: $CERT_FILE_NEW"

  rotate_files
}

generate_key_and_csr() {
  local tmp_openssl_cnf="$1"

  build_openssl_config "$tmp_openssl_cnf"

  info "generating new key and CSR"
  remove_new_files

  openssl req -new \
    -newkey ec \
    -pkeyopt ec_paramgen_curve:secp384r1 \
    -nodes \
    -keyout "$KEY_FILE_NEW" \
    -out "$CSR_FILE_NEW" \
    -config "$tmp_openssl_cnf" \
    -batch
}

order_new_certificate() {
  local tmp_openssl_cnf tmp_response_body http_code process_id

  tmp_openssl_cnf="$(make_tmp)"
  tmp_response_body="$(make_tmp)"

  generate_key_and_csr "$tmp_openssl_cnf"

  info "ordering new certificate"

  local curl_args=(
    -F "csr=@$CSR_FILE_NEW"
  )

  if [[ -n "${ORGANIZATION_NUMBER:-}" ]]; then
    curl_args+=(-F "organizationNumber=$ORGANIZATION_NUMBER")
  fi

  http_code="$(
    api_request POST "$ORDER_URL" "application/json" "$tmp_response_body" "${curl_args[@]}"
  )"

  if [[ "$http_code" != "200" ]]; then
    echo "API response body:" >&2
    cat "$tmp_response_body" >&2
    fail "certificate order failed with HTTP $http_code"
  fi

  process_id="$(json_get processId "$tmp_response_body" 2>/dev/null || true)"
  [[ -n "$process_id" ]] || fail "could not extract processId from order response"

  write_process_id "$process_id"
  info "stored processId: $process_id"

  info "waiting ${INITIAL_POLL_DELAY} seconds and checking process status"
  sleep "$INITIAL_POLL_DELAY"

  if fetch_process_status "$process_id"; then
    info "certificate is already ready, downloading now"
    download_certificate "$process_id"
    return 0
  fi

  local rc=$?
  case "$rc" in
    1)
      info "certificate process still pending"
      return 0
      ;;
    2|10)
      info "process is no longer usable; next run will order a new certificate"
      return 0
      ;;
    *)
      return "$rc"
      ;;
  esac
}

describe_cert_state() {
  if cert_exists; then
    info "certificate $CERT_FILE expires within 7 days"
  else
    info "certificate not found: $CERT_FILE"
  fi
}

handle_existing_process() {
  local process_id="$1"

  if cert_exists; then
    info "certificate expires within 7 days and stored processId exists: $process_id"
  else
    info "certificate not found, but stored processId exists: $process_id"
  fi

  if fetch_process_status "$process_id"; then
    download_certificate "$process_id"
    return 0
  fi

  local rc=$?
  case "$rc" in
    1)
      info "certificate process still pending"
      return 0
      ;;
    2|10)
      info "process is no longer usable; next run will order a new certificate"
      return 0
      ;;
    *)
      return "$rc"
      ;;
  esac
}

main() {
  require_cmd curl
  require_cmd jq
  require_cmd openssl

  load_config
  init_paths

  if cert_is_valid; then
    info "certificate $CERT_FILE is still valid for more than 7 days"
    info "nothing to do"
    return 0
  fi

  local process_id
  process_id="$(read_process_id || true)"

  if [[ -z "$process_id" ]]; then
    describe_cert_state
    order_new_certificate
    return 0
  fi

  handle_existing_process "$process_id"
}

main "$@"
