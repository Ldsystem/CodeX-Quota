#!/usr/bin/env bash
# Auth import, activation, login/logout, inspection, and wrapped execution. Source only; never print token values.

if [[ -n "${CQ_AUTH_LOADED:-}" ]]; then
  return 0
fi
CQ_AUTH_LOADED=1

_AUTH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=codex-quota-accounts.sh
source "${_AUTH_LIB_DIR}/codex-quota-accounts.sh"

_cq_profile_read_mode() {
  local name="$1"
  local profile_path line key value mode=""

  profile_path="$(cq_profile_path "${name}")" || return 1

  if [[ ! -f "${profile_path}" ]]; then
    cq_error "profile metadata not found for ${name}" "Run 'codex-quota add ${name}' to create the account."
    return 1
  fi

  if cq_require_command jq; then
    mode="$(jq -r '.profileMode // empty' "${profile_path}" 2>/dev/null)"
    if [[ -n "${mode}" ]]; then
      printf '%s' "${mode}"
      return 0
    fi
  fi

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line}" || "${line}" == "{" || "${line}" == "}" ]] && continue
    line="${line%,}"

    if [[ "${line}" =~ \"([^\"]+)\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]; then
      key="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
      if [[ "${key}" == "profileMode" ]]; then
        mode="${value}"
      fi
    fi
  done <"${profile_path}"

  if [[ -z "${mode}" ]]; then
    cq_error "profile mode missing for ${name}" "Repair or recreate profile metadata for ${name}."
    return 1
  fi

  printf '%s' "${mode}"
}

_cq_auth_inspect_file() {
  local auth_path="$1"

  CQ_AUTH_HAS_AUTH_JSON=0
  CQ_AUTH_HAS_ACCESS_TOKEN=0
  CQ_AUTH_HAS_REFRESH_TOKEN=0
  CQ_AUTH_AUTHENTICATED=0
  CQ_AUTH_WARNING=""

  if [[ ! -f "${auth_path}" ]]; then
    return 0
  fi

  CQ_AUTH_HAS_AUTH_JSON=1

  if ! cq_require_command jq; then
    CQ_AUTH_WARNING="jq-unavailable"
    return 0
  fi

  if ! jq -e . "${auth_path}" >/dev/null 2>&1; then
    CQ_AUTH_WARNING="corrupt-auth"
    return 0
  fi

  if jq -e '
    (
      (.access_token? // .accessToken? // .tokens.access_token? // .tokens.accessToken?)
      | select(. != null and (. | type == "string") and length > 0)
    )
    // (
      .OPENAI_API_KEY?
      | select(. != null and (. | type == "string") and length > 0)
    )
  ' "${auth_path}" >/dev/null 2>&1; then
    CQ_AUTH_HAS_ACCESS_TOKEN=1
  fi

  if jq -e '(.refresh_token? // .refreshToken? // .tokens.refresh_token? // .tokens.refreshToken?) | select(. != null and (. | type == "string") and length > 0)' "${auth_path}" >/dev/null 2>&1; then
    CQ_AUTH_HAS_REFRESH_TOKEN=1
  fi

  if [[ "${CQ_AUTH_HAS_ACCESS_TOKEN}" -eq 1 ]]; then
    CQ_AUTH_AUTHENTICATED=1
  fi

  return 0
}

cq_auth_inspect() {
  local account="$1"
  local auth_path

  if ! cq_account_exists "${account}"; then
    cq_error "account not found: ${account}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  auth_path="$(_cq_account_auth_path "${account}")"
  _cq_auth_inspect_file "${auth_path}"
}

CQ_OAUTH_TOKEN_URL="${CQ_OAUTH_TOKEN_URL:-https://auth.openai.com/oauth/token}"
CQ_OAUTH_CLIENT_ID="${CQ_OAUTH_CLIENT_ID:-app_EMoamEEZ73f0CkXaXp7hrann}"

_cq_auth_read_refresh_token() {
  local auth_path="$1"

  jq -r '
    (.tokens.refresh_token? // .tokens.refreshToken? // .refresh_token? // .refreshToken?)
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null
}

_cq_auth_read_access_token() {
  local auth_path="$1"

  jq -r '
    (.access_token? // .accessToken? // .tokens.access_token? // .tokens.accessToken?)
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null
}

_cq_auth_read_account_id() {
  local auth_path="$1"

  jq -r '
    (.tokens.account_id? // .account_id? // .accountId?)
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null
}

_cq_auth_jwt_expired() {
  local jwt="$1"
  local part encoded pad_len payload exp now

  part="${jwt#*.}"
  part="${part%%.*}"
  [[ -n "${part}" ]] || return 1

  encoded="$(printf '%s' "${part}" | tr '_-' '/+')"
  pad_len=$((4 - ${#encoded} % 4))
  if [[ "${pad_len}" -lt 4 ]]; then
    encoded="${encoded}$(printf '=%.0s' $(seq 1 "${pad_len}"))"
  fi

  payload="$(base64 -D 2>/dev/null <<<"${encoded}" || base64 -d 2>/dev/null <<<"${encoded}")" || return 1
  exp="$(printf '%s' "${payload}" | jq -r '.exp // empty' 2>/dev/null)"
  [[ -n "${exp}" && "${exp}" =~ ^[0-9]+$ ]] || return 1

  now="$(date '+%s')"
  (( now >= exp ))
}

_cq_auth_access_token_expired() {
  local auth_path="$1"
  local access_token

  access_token="$(_cq_auth_read_access_token "${auth_path}")"
  [[ -n "${access_token}" ]] || return 1
  _cq_auth_jwt_expired "${access_token}"
}

_cq_auth_may_refresh_file() {
  local auth_path="$1"
  local live_sha profile_sha

  if [[ "${auth_path}" == "${CQ_CODEX_AUTH}" ]]; then
    return 0
  fi

  if [[ ! -f "${CQ_CODEX_AUTH}" ]]; then
    return 1
  fi

  live_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  profile_sha="$(cq_sha256_file "${auth_path}" || true)"
  if [[ -n "${live_sha}" && -n "${profile_sha}" && "${live_sha}" == "${profile_sha}" ]]; then
    return 0
  fi

  return 1
}

_cq_auth_refresh_if_needed() {
  local auth_path="$1"

  if [[ ! -f "${auth_path}" ]]; then
    return 1
  fi

  if _cq_auth_access_token_expired "${auth_path}"; then
    if ! _cq_auth_may_refresh_file "${auth_path}"; then
      return 1
    fi
    cq_auth_refresh_file "${auth_path}"
    return $?
  fi

  return 0
}

_cq_auth_sync_live_if_shared() {
  local auth_path="$1"
  local previous_sha="$2"
  local live_sha=""

  [[ -f "${CQ_CODEX_AUTH}" && -n "${previous_sha}" ]] || return 0

  live_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  if [[ -n "${live_sha}" && "${live_sha}" == "${previous_sha}" ]]; then
    cq_copy_file_atomic "${auth_path}" "${CQ_CODEX_AUTH}" >/dev/null 2>&1 || true
  fi
}

# cq_auth_refresh_file <auth.json path>
# Refresh OAuth tokens in-place using Codex CLI client credentials. Never prints token values.
cq_auth_refresh_file() {
  local auth_path="$1"
  local refresh_token previous_sha payload http_code tmp_body updated_json last_refresh

  if [[ ! -f "${auth_path}" ]]; then
    return 1
  fi

  if ! cq_require_command jq || ! cq_require_command curl; then
    return 1
  fi

  refresh_token="$(_cq_auth_read_refresh_token "${auth_path}")"
  if [[ -z "${refresh_token}" ]]; then
    return 1
  fi

  previous_sha="$(cq_sha256_file "${auth_path}" || true)"
  tmp_body="$(mktemp "${CQ_HOME}/.oauth-refresh.XXXXXX")" || return 1

  payload="$(jq -nc \
    --arg client_id "${CQ_OAUTH_CLIENT_ID}" \
    --arg refresh_token "${refresh_token}" \
    '{client_id: $client_id, grant_type: "refresh_token", refresh_token: $refresh_token, scope: "openid profile email"}')"

  local -a curl_args=( -sS --connect-timeout 5 --max-time 15 -X POST "${CQ_OAUTH_TOKEN_URL}" \
    -H "Content-Type: application/json" \
    -d "${payload}" )
  if [[ -n "${CQ_HTTP_PROXY:-}" && "${CQ_HTTP_PROXY}" != "0" && "${CQ_HTTP_PROXY}" != "off" && "${CQ_HTTP_PROXY}" != "false" ]]; then
    curl_args+=( --proxy "${CQ_HTTP_PROXY}" )
  fi

  http_code="$(curl "${curl_args[@]}" -o "${tmp_body}" -w '%{http_code}' 2>/dev/null)" || http_code="000"

  if [[ "${http_code}" != "200" ]]; then
    rm -f "${tmp_body}"
    return 1
  fi

  if ! jq -e '.access_token' "${tmp_body}" >/dev/null 2>&1; then
    rm -f "${tmp_body}"
    return 1
  fi

  last_refresh="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date '+%Y-%m-%dT%H:%M:%SZ')"
  updated_json="$(jq -c \
    --slurpfile resp "${tmp_body}" \
    --arg last_refresh "${last_refresh}" \
    '
      .tokens.access_token = $resp[0].access_token
      | .tokens.refresh_token = ($resp[0].refresh_token // .tokens.refresh_token)
      | .tokens.id_token = ($resp[0].id_token // .tokens.id_token)
      | .last_refresh = $last_refresh
    ' "${auth_path}" 2>/dev/null)" || updated_json=""

  rm -f "${tmp_body}"

  if [[ -z "${updated_json}" ]]; then
    return 1
  fi

  if ! cq_write_json_atomic "${auth_path}" "${updated_json}"; then
    return 1
  fi

  _cq_auth_sync_live_if_shared "${auth_path}" "${previous_sha}"
  return 0
}

cq_auth_import_active() {
  local account="$1"
  shift
  local create=0 profile_mode auth_path

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --create)
        create=1
        ;;
      *)
        cq_error "unknown option for import-active: $1" "Use --create to create the account during import."
        return 1
        ;;
    esac
    shift
  done

  if ! cq_account_exists "${account}"; then
    if [[ "${create}" -eq 0 ]]; then
      cq_error "account not found: ${account}" "Run 'codex-quota add ${account}' or retry with --create."
      return 1
    fi
    if ! cq_account_add "${account}"; then
      return 1
    fi
  fi

  if [[ ! -f "${CQ_CODEX_AUTH}" ]]; then
    cq_error "active credential file not found: ${CQ_CODEX_AUTH}" "Log in through Codex Desktop or CLI, then retry import-active."
    return 1
  fi

  profile_mode="$(_cq_profile_read_mode "${account}")" || return 1
  auth_path="$(_cq_account_auth_path "${account}")"

  if ! cq_copy_file_atomic "${CQ_CODEX_AUTH}" "${auth_path}"; then
    return 1
  fi

  cq_profile_sync_email_from_auth "${account}" >/dev/null 2>&1 || true

  if ! cq_active_write "${account}" "import-active" "${profile_mode}"; then
    return 1
  fi

  printf 'Imported active credentials for account: %s\n' "${account}"
  printf 'Stored profile auth: %s\n' "${auth_path}"
  printf 'Active profile metadata updated.\n'
  return 0
}

cq_auth_sync_active_profile_before_activate() {
  local target_account="$1"
  local current_active_sha current_profile_sha profile_auth_path
  local live_account_id profile_account_id

  if ! cq_active_read; then
    return 0
  fi

  if [[ "${CQ_ACTIVE_ACCOUNT}" == "${target_account}" ]]; then
    return 0
  fi

  profile_auth_path="${CQ_ACTIVE_PROFILE_AUTH_PATH}"
  if [[ -z "${profile_auth_path}" ]]; then
    profile_auth_path="$(_cq_account_auth_path "${CQ_ACTIVE_ACCOUNT}")"
  fi

  if [[ ! -f "${CQ_CODEX_AUTH}" ]]; then
    if [[ -n "${CQ_ACTIVE_AUTH_SHA256}" ]]; then
      cq_warn "active credential drift detected: ${CQ_CODEX_AUTH} is missing but active.json records a prior checksum"
      cq_error "cannot safely sync active profile before activation" "Restore ${CQ_CODEX_AUTH} or reconcile active.json before switching accounts."
      return 1
    fi
    return 0
  fi

  current_active_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  if [[ -z "${current_active_sha}" ]]; then
    cq_error "cannot read checksum for active credential" "Verify ${CQ_CODEX_AUTH} is readable and retry."
    return 1
  fi

  current_profile_sha="$(cq_sha256_file "${profile_auth_path}" || true)"

  live_account_id="$(_cq_auth_read_account_id "${CQ_CODEX_AUTH}")"
  profile_account_id="$(_cq_auth_read_account_id "${profile_auth_path}")"
  if [[ -n "${live_account_id}" && -n "${profile_account_id}" && "${live_account_id}" != "${profile_account_id}" ]]; then
    cq_warn "live credential belongs to a different account than active profile ${CQ_ACTIVE_ACCOUNT}; skipping pre-activation sync"
    return 0
  fi

  if [[ -n "${CQ_ACTIVE_PROFILE_AUTH_SHA256}" && -n "${current_profile_sha}" && "${current_profile_sha}" != "${CQ_ACTIVE_PROFILE_AUTH_SHA256}" ]]; then
    if [[ -n "${CQ_ACTIVE_AUTH_SHA256}" && "${current_active_sha}" == "${CQ_ACTIVE_AUTH_SHA256}" ]]; then
      cq_warn "stored profile credential updated for account ${CQ_ACTIVE_ACCOUNT}; refreshing active metadata before switching accounts"
      if ! cq_active_write "${CQ_ACTIVE_ACCOUNT}" "${CQ_ACTIVE_SOURCE:-login}" "${CQ_ACTIVE_PROFILE_MODE:-desktop_preserving}"; then
        return 1
      fi
      return 0
    fi
    cq_warn "stored profile credential drift detected for account ${CQ_ACTIVE_ACCOUNT}"
    cq_error "cannot safely sync active profile before activation" "Run 'codex-quota activate ${CQ_ACTIVE_ACCOUNT}' to reconcile, or re-import the profile credentials."
    return 1
  fi

  if [[ -n "${CQ_ACTIVE_PROFILE_AUTH_SHA256}" && -z "${current_profile_sha}" ]]; then
    cq_warn "stored profile credential missing for account ${CQ_ACTIVE_ACCOUNT}"
    cq_error "cannot safely sync active profile before activation" "Restore stored profile auth or re-import before switching accounts."
    return 1
  fi

  if [[ -n "${CQ_ACTIVE_AUTH_SHA256}" && "${current_active_sha}" != "${CQ_ACTIVE_AUTH_SHA256}" ]]; then
    if [[ -z "${CQ_ACTIVE_PROFILE_AUTH_SHA256}" ]]; then
      cq_warn "active credential drift detected but active metadata has no stored profile checksum"
      cq_error "cannot safely sync active profile before activation" "Import or reconcile the current Desktop credential before switching accounts."
      return 1
    fi

    cq_warn "active credential refresh drift detected for account ${CQ_ACTIVE_ACCOUNT}; syncing stored profile before activation"
    if ! cq_copy_file_atomic "${CQ_CODEX_AUTH}" "${profile_auth_path}"; then
      cq_error "cannot sync refreshed active credential back to profile ${CQ_ACTIVE_ACCOUNT}" "Verify ${profile_auth_path} is writable and retry."
      return 1
    fi
    return 0
  fi

  if [[ "${current_active_sha}" != "${current_profile_sha}" ]]; then
    if ! cq_copy_file_atomic "${CQ_CODEX_AUTH}" "${profile_auth_path}"; then
      cq_error "cannot sync refreshed active credential back to profile ${CQ_ACTIVE_ACCOUNT}" "Verify ${profile_auth_path} is writable and retry."
      return 1
    fi
  fi

  return 0
}

cq_auth_activate() {
  local account="$1"
  shift
  local force=0 profile_mode auth_path backup_path

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --force)
        force=1
        ;;
      *)
        cq_error "unknown option for activate: $1" "Use --force to proceed while Codex Desktop is running."
        return 1
        ;;
    esac
    shift
  done

  if ! cq_account_exists "${account}"; then
    cq_error "account not found: ${account}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  auth_path="$(_cq_account_auth_path "${account}")"
  if [[ ! -f "${auth_path}" ]]; then
    cq_error "stored profile auth not found: ${auth_path}" "Run 'codex-quota import-active ${account}' or store credentials before activation."
    return 1
  fi

  profile_mode="$(_cq_profile_read_mode "${account}")" || return 1

  if cq_detect_desktop_running; then
    if [[ "${force}" -eq 0 ]]; then
      cq_error "Codex Desktop appears to be running" "Close Codex Desktop and retry, or use --force knowing Desktop may not pick up credentials until restart."
      return 1
    fi
    cq_warn "Codex Desktop appears to be running; credentials may not apply until you restart or refresh Desktop."
  fi

  if ! cq_auth_sync_active_profile_before_activate "${account}"; then
    return 1
  fi

  backup_path="$(cq_backup_active_auth)" || {
    cq_error "cannot create mandatory backup of active credentials" "Ensure ${CQ_BACKUPS_DIR} is writable and retry."
    return 1
  }

  if ! cq_copy_file_atomic "${auth_path}" "${CQ_CODEX_AUTH}"; then
    if [[ -n "${backup_path}" ]]; then
      printf 'Restore previous credentials with:\n'
      printf '  cp %q %q\n' "${backup_path}" "${CQ_CODEX_AUTH}"
    fi
    return 1
  fi

  if ! cq_active_write "${account}" "activate" "${profile_mode}"; then
    if [[ -n "${backup_path}" ]]; then
      printf 'Restore previous credentials with:\n'
      printf '  cp %q %q\n' "${backup_path}" "${CQ_CODEX_AUTH}"
    fi
    return 1
  fi

  printf 'Activated account: %s\n' "${account}"
  printf 'Reopen or refresh Codex Desktop and verify the expected account appears.\n'
  if [[ -n "${backup_path}" ]]; then
    printf 'Restore previous credentials with:\n'
    printf '  cp %q %q\n' "${backup_path}" "${CQ_CODEX_AUTH}"
  fi

  return 0
}

cq_auth_login() {
  local account="$1"
  local account_dir

  if ! cq_account_exists "${account}"; then
    cq_error "account not found: ${account}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  if ! cq_require_command codex; then
    return 1
  fi

  account_dir="$(_cq_account_dir "${account}")"

  if ! CODEX_HOME="${account_dir}" codex login --device-auth; then
    cq_error "codex login failed for account ${account}" "Retry login or verify network access and codex CLI availability."
    return 1
  fi

  cq_ensure_file_mode "${account_dir}/auth.json" 600
  cq_profile_sync_email_from_auth "${account}" >/dev/null 2>&1 || true

  printf 'Login completed for account: %s\n' "${account}"
  if [[ "$(_cq_profile_read_mode "${account}")" == "desktop_preserving" ]]; then
    printf 'Credentials stored under the profile only. Run '\''codex-quota activate %s'\'' to switch Codex Desktop.\n' "${account}"
  fi
  return 0
}

cq_auth_logout() {
  local account="$1"
  local profile_mode account_dir auth_path

  if ! cq_account_exists "${account}"; then
    cq_error "account not found: ${account}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  profile_mode="$(_cq_profile_read_mode "${account}")" || return 1

  if ! cq_require_command codex; then
    return 1
  fi

  account_dir="$(_cq_account_dir "${account}")"
  auth_path="${account_dir}/auth.json"

  if ! CODEX_HOME="${account_dir}" codex logout; then
    cq_error "codex logout failed for account ${account}" "Retry logout or inspect account credentials manually."
    return 1
  fi

  if [[ -f "${auth_path}" ]]; then
    if ! rm -f "${auth_path}"; then
      cq_error "cannot remove account auth file: ${auth_path}" "Check permissions and retry."
      return 1
    fi
  fi

  if [[ "${profile_mode}" == "desktop_preserving" ]] && cq_active_match_account "${account}"; then
    cq_warn "stored profile credentials were cleared; default ${CQ_CODEX_AUTH} was not modified"
  fi

  printf 'Logged out account: %s\n' "${account}"
  return 0
}

cq_auth_delete_stored_auth() {
  local account="$1"
  local profile_mode auth_path

  if ! cq_account_exists "${account}"; then
    cq_error "account not found: ${account}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  profile_mode="$(_cq_profile_read_mode "${account}")" || return 1

  if [[ "${profile_mode}" != "desktop_preserving" ]]; then
    cq_error "delete-auth is only supported for desktop_preserving profiles" "Use 'codex-quota logout ${account}' for cli_isolated profiles."
    return 1
  fi

  auth_path="$(_cq_account_auth_path "${account}")"

  if [[ ! -f "${auth_path}" ]]; then
    cq_error "stored profile auth not found: ${auth_path}" "Nothing to delete for account ${account}."
    return 1
  fi

  if ! rm -f "${auth_path}"; then
    cq_error "cannot delete stored profile auth: ${auth_path}" "Check permissions and retry."
    return 1
  fi

  printf 'Deleted stored profile auth for account: %s\n' "${account}"
  return 0
}

cq_auth_use() {
  local account="$1"
  shift
  local account_dir

  if ! cq_account_exists "${account}"; then
    cq_error "account not found: ${account}" "Run 'codex-quota list' to see registered accounts."
    return 1
  fi

  account_dir="$(_cq_account_dir "${account}")"

  if [[ $# -eq 0 ]]; then
    set -- codex
  fi

  CODEX_HOME="${account_dir}" exec "$@"
}
