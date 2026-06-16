#!/usr/bin/env bash
# Account registry, profile metadata, and active-state helpers. Source only; never print token values.

if [[ -n "${CQ_ACCOUNTS_LOADED:-}" ]]; then
  return 0
fi
CQ_ACCOUNTS_LOADED=1

_ACCOUNTS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=codex-quota-common.sh
source "${_ACCOUNTS_LIB_DIR}/codex-quota-common.sh"

_cq_json_string() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '%s' "${value}"
}

_cq_iso_timestamp() {
  date '+%Y-%m-%dT%H:%M:%S%z'
}

_cq_validate_account_name() {
  local name="$1"

  if [[ -z "${name}" ]]; then
    cq_error "account name is empty" "Provide a non-empty account name."
    return 1
  fi

  if [[ "${name}" == "." || "${name}" == ".." ]]; then
    cq_error "invalid account name: ${name}" "Use alphanumeric names with optional _ . - characters."
    return 1
  fi

  if [[ ! "${name}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    cq_error "invalid account name: ${name}" "Use alphanumeric names with optional _ . - characters."
    return 1
  fi

  return 0
}

_cq_validate_profile_mode() {
  local profile_mode="$1"

  case "${profile_mode}" in
    desktop_preserving | cli_isolated)
      return 0
      ;;
    *)
      cq_error "invalid profile mode: ${profile_mode}" "Use desktop_preserving or cli_isolated."
      return 1
      ;;
  esac
}

_cq_account_dir() {
  local name="$1"
  printf '%s/%s' "${CQ_ACCOUNTS_DIR}" "${name}"
}

_cq_account_auth_path() {
  local name="$1"
  printf '%s/auth.json' "$(_cq_account_dir "${name}")"
}

_cq_registry_ensure() {
  if ! cq_init_base_dirs; then
    return 1
  fi

  if [[ ! -f "${CQ_REGISTRY}" ]]; then
    if ! : >"${CQ_REGISTRY}"; then
      cq_error "cannot initialize account registry" "Ensure ${CQ_HOME} is writable and retry."
      return 1
    fi
    cq_ensure_file_mode "${CQ_REGISTRY}" 600
  fi

  cq_ensure_file_mode "${CQ_REGISTRY}" 600
}

_cq_registry_contains() {
  local name="$1"
  local line

  if [[ ! -f "${CQ_REGISTRY}" ]]; then
    return 1
  fi

  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" ]] && continue
    if [[ "${line}" == "${name}" ]]; then
      return 0
    fi
  done <"${CQ_REGISTRY}"

  return 1
}

_cq_registry_append() {
  local name="$1"

  if ! _cq_registry_ensure; then
    return 1
  fi

  if ! printf '%s\n' "${name}" >>"${CQ_REGISTRY}"; then
    cq_error "cannot append account to registry" "Ensure ${CQ_REGISTRY} is writable and retry."
    return 1
  fi

  cq_ensure_file_mode "${CQ_REGISTRY}" 600
}

_cq_registry_remove() {
  local name="$1"
  local tmp line found=0

  if [[ ! -f "${CQ_REGISTRY}" ]]; then
    return 0
  fi

  tmp="$(mktemp "${CQ_HOME}/.accounts.tmp.XXXXXX")" || {
    cq_error "cannot create temporary registry file" "Check disk space and permissions on ${CQ_HOME}."
    return 1
  }

  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" ]] && continue
    if [[ "${line}" == "${name}" ]]; then
      found=1
      continue
    fi
    printf '%s\n' "${line}" >>"${tmp}"
  done <"${CQ_REGISTRY}"

  if ! mv "${tmp}" "${CQ_REGISTRY}"; then
    rm -f "${tmp}"
    cq_error "cannot update account registry" "Ensure ${CQ_REGISTRY} is writable and retry."
    return 1
  fi

  cq_ensure_file_mode "${CQ_REGISTRY}" 600

  if [[ "${found}" -eq 0 ]]; then
    return 1
  fi

  return 0
}

cq_account_exists() {
  local name="$1"

  _cq_validate_account_name "${name}" || return 1
  _cq_registry_contains "${name}"
}

cq_profile_path() {
  local name="$1"

  _cq_validate_account_name "${name}" || return 1
  printf '%s/profile.json' "$(_cq_account_dir "${name}")"
}

cq_profile_write() {
  local name="$1"
  local profile_mode="${2:-desktop_preserving}"
  local created_at="${3:-$(_cq_iso_timestamp)}"
  local account_dir codex_home_json active_cred_json content profile_path

  _cq_validate_account_name "${name}" || return 1
  _cq_validate_profile_mode "${profile_mode}" || return 1

  account_dir="$(_cq_account_dir "${name}")"
  profile_path="${account_dir}/profile.json"
  codex_home_json="$(_cq_json_string "${account_dir}")"
  active_cred_json="$(_cq_json_string "${CQ_CODEX_AUTH}")"

  content="$(cat <<EOF
{
  "name": "${name}",
  "codexHome": "${codex_home_json}",
  "createdAt": "${created_at}",
  "displayName": "${name}",
  "profileMode": "${profile_mode}",
  "activeCredentialPath": "${active_cred_json}"
}
EOF
)"

  if ! cq_write_json_atomic "${profile_path}" "${content}"; then
    cq_error "cannot write profile metadata for ${name}" "Ensure ${account_dir} is writable and retry."
    return 1
  fi

  return 0
}

_cq_email_from_auth_path() {
  local auth_path="$1"

  jq -r '
    (.email? // .tokens.email?)
    // (
      (.id_token? // .idToken? // .tokens.id_token? // .tokens.idToken?)
      | select(. != null and (. | type == "string") and length > 0)
      | split(".")[1]
      | @base64d
      | fromjson
      | .email?
    )
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null
}

# cq_profile_read_email <account>
# Read stored email from profile.json; prints "-" when unavailable.
cq_profile_read_email() {
  local name="$1"
  local profile_path email=""

  profile_path="$(cq_profile_path "${name}")" || return 1

  if [[ ! -f "${profile_path}" ]]; then
    printf '-'
    return 0
  fi

  if cq_require_command jq; then
    email="$(jq -r '.email // empty' "${profile_path}" 2>/dev/null)"
  fi

  if [[ -n "${email}" ]]; then
    printf '%s' "${email}"
  else
    printf '-'
  fi
}

# cq_profile_sync_email_from_auth <account>
# Copy email from profile auth.json id_token into profile.json when available.
cq_profile_sync_email_from_auth() {
  local name="$1"
  local auth_path profile_path email updated

  auth_path="$(_cq_account_auth_path "${name}")"
  profile_path="$(cq_profile_path "${name}")" || return 1

  [[ -f "${auth_path}" && -f "${profile_path}" ]] || return 0

  if ! cq_require_command jq; then
    return 0
  fi

  email="$(_cq_email_from_auth_path "${auth_path}")"
  [[ -n "${email}" ]] || return 0

  updated="$(jq -c --arg email "${email}" '.email = $email' "${profile_path}" 2>/dev/null)" || return 1

  if ! cq_write_json_atomic "${profile_path}" "${updated}"; then
    return 1
  fi

  return 0
}

cq_account_add() {
  local name="$1"
  local profile_mode="${2:-desktop_preserving}"
  local account_dir

  _cq_validate_account_name "${name}" || return 1
  _cq_validate_profile_mode "${profile_mode}" || return 1

  if cq_account_exists "${name}"; then
    cq_error "account already exists: ${name}" "Choose a different account name or remove the existing account first."
    return 1
  fi

  if ! cq_init_base_dirs; then
    return 1
  fi

  account_dir="$(_cq_account_dir "${name}")"
  if [[ -e "${account_dir}" ]]; then
    cq_error "account path already exists: ${account_dir}" "Remove the conflicting path or choose a different account name."
    return 1
  fi

  if ! mkdir -p "${account_dir}"; then
    cq_error "cannot create account directory: ${account_dir}" "Check permissions on ${CQ_ACCOUNTS_DIR} and retry."
    return 1
  fi

  if ! chmod 700 "${account_dir}" 2>/dev/null; then
    cq_warn "could not set directory permissions to 700 on ${account_dir}"
  fi

  if ! _cq_registry_append "${name}"; then
    rm -rf "${account_dir}"
    return 1
  fi

  if ! cq_profile_write "${name}" "${profile_mode}"; then
    _cq_registry_remove "${name}" >/dev/null 2>&1 || true
    rm -rf "${account_dir}"
    return 1
  fi

  return 0
}

cq_account_remove() {
  local name="$1"
  local account_dir

  _cq_validate_account_name "${name}" || return 1

  if ! cq_account_exists "${name}"; then
    cq_error "account not found: ${name}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  account_dir="$(_cq_account_dir "${name}")"

  if ! _cq_registry_remove "${name}"; then
    cq_error "cannot remove account from registry: ${name}" "Ensure ${CQ_REGISTRY} is writable and retry."
    return 1
  fi

  if [[ -d "${account_dir}" ]]; then
    if ! rm -rf "${account_dir}"; then
      cq_error "cannot delete account directory: ${account_dir}" "Check permissions and retry."
      return 1
    fi
  fi

  return 0
}

cq_account_list() {
  local line

  if [[ ! -f "${CQ_REGISTRY}" ]]; then
    return 0
  fi

  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" ]] && continue
    printf '%s\n' "${line}"
  done <"${CQ_REGISTRY}"
}

cq_active_read() {
  local line key value

  CQ_ACTIVE_ACCOUNT=""
  CQ_ACTIVE_PROFILE_MODE=""
  CQ_ACTIVE_CREDENTIAL_PATH=""
  CQ_ACTIVE_PROFILE_AUTH_PATH=""
  CQ_ACTIVE_AUTH_SHA256=""
  CQ_ACTIVE_PROFILE_AUTH_SHA256=""
  CQ_ACTIVE_UPDATED_AT=""
  CQ_ACTIVE_SOURCE=""

  if [[ ! -f "${CQ_ACTIVE_JSON}" ]]; then
    return 1
  fi

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line}" || "${line}" == "{" || "${line}" == "}" ]] && continue
    line="${line%,}"

    if [[ "${line}" =~ \"([^\"]+)\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]; then
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
      case "${key}" in
        account) CQ_ACTIVE_ACCOUNT="${value}" ;;
        profileMode) CQ_ACTIVE_PROFILE_MODE="${value}" ;;
        activeCredentialPath) CQ_ACTIVE_CREDENTIAL_PATH="${value}" ;;
        profileAuthPath) CQ_ACTIVE_PROFILE_AUTH_PATH="${value}" ;;
        activeAuthSha256) CQ_ACTIVE_AUTH_SHA256="${value}" ;;
        profileAuthSha256) CQ_ACTIVE_PROFILE_AUTH_SHA256="${value}" ;;
        updatedAt) CQ_ACTIVE_UPDATED_AT="${value}" ;;
        source) CQ_ACTIVE_SOURCE="${value}" ;;
      esac
    fi
  done <"${CQ_ACTIVE_JSON}"

  if [[ -z "${CQ_ACTIVE_ACCOUNT}" ]]; then
    return 1
  fi

  return 0
}

cq_active_write() {
  local account="$1"
  local source="$2"
  local profile_mode="${3:-desktop_preserving}"
  local profile_auth_path active_auth_sha profile_auth_sha updated_at
  local account_json source_json profile_mode_json
  local active_cred_json profile_auth_json active_sha_json profile_sha_json updated_json content

  _cq_validate_account_name "${account}" || return 1

  if [[ -z "${source}" ]]; then
    cq_error "active metadata source is empty" "Provide a non-empty source label such as import-active or activate."
    return 1
  fi

  _cq_validate_profile_mode "${profile_mode}" || return 1

  if ! cq_init_base_dirs; then
    return 1
  fi

  profile_auth_path="$(_cq_account_auth_path "${account}")"
  active_auth_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  profile_auth_sha="$(cq_sha256_file "${profile_auth_path}" || true)"
  updated_at="$(_cq_iso_timestamp)"

  account_json="$(_cq_json_string "${account}")"
  source_json="$(_cq_json_string "${source}")"
  profile_mode_json="$(_cq_json_string "${profile_mode}")"
  active_cred_json="$(_cq_json_string "${CQ_CODEX_AUTH}")"
  profile_auth_json="$(_cq_json_string "${profile_auth_path}")"
  active_sha_json="$(_cq_json_string "${active_auth_sha}")"
  profile_sha_json="$(_cq_json_string "${profile_auth_sha}")"
  updated_json="$(_cq_json_string "${updated_at}")"

  content="$(cat <<EOF
{
  "account": "${account_json}",
  "profileMode": "${profile_mode_json}",
  "activeCredentialPath": "${active_cred_json}",
  "profileAuthPath": "${profile_auth_json}",
  "activeAuthSha256": "${active_sha_json}",
  "profileAuthSha256": "${profile_sha_json}",
  "updatedAt": "${updated_json}",
  "source": "${source_json}"
}
EOF
)"

  if ! cq_write_json_atomic "${CQ_ACTIVE_JSON}" "${content}"; then
    cq_error "cannot write active profile metadata" "Ensure ${CQ_HOME} is writable and retry."
    return 1
  fi

  return 0
}

cq_active_match_account() {
  local account="$1"
  local profile_auth_path current_active_sha current_profile_sha

  _cq_validate_account_name "${account}" || return 1

  if ! cq_active_read; then
    return 1
  fi

  if [[ "${CQ_ACTIVE_ACCOUNT}" != "${account}" ]]; then
    return 1
  fi

  current_active_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  if [[ -z "${current_active_sha}" || "${current_active_sha}" != "${CQ_ACTIVE_AUTH_SHA256}" ]]; then
    return 1
  fi

  profile_auth_path="$(_cq_account_auth_path "${account}")"
  current_profile_sha="$(cq_sha256_file "${profile_auth_path}" || true)"
  if [[ -z "${current_profile_sha}" || "${current_profile_sha}" != "${CQ_ACTIVE_PROFILE_AUTH_SHA256}" ]]; then
    return 1
  fi

  if [[ "${current_active_sha}" != "${current_profile_sha}" ]]; then
    return 1
  fi

  return 0
}
