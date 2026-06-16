#!/usr/bin/env bash
# Quota provider: Codex OAuth usage API with stub fallback. Never prints token values.

if [[ -n "${CQ_QUOTA_LOADED:-}" ]]; then
  return 0
fi
CQ_QUOTA_LOADED=1

_QUOTA_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=codex-quota-common.sh
source "${_QUOTA_LIB_DIR}/codex-quota-common.sh"
# shellcheck source=codex-quota-auth.sh
source "${_QUOTA_LIB_DIR}/codex-quota-auth.sh"

CQ_QUOTA_USAGE_URL="${CQ_QUOTA_USAGE_URL:-https://chatgpt.com/backend-api/wham/usage}"

# Report globals set by cq_quota_fetch / cq_quota_unknown_report for lib/codex-quota-status.sh:
#   CQ_QUOTA_ACCOUNT
#   CQ_QUOTA_SOURCE             provider id (codex-oauth | unknown)
#   CQ_QUOTA_PLAN
#   CQ_QUOTA_SUBSCRIPTION_EXPIRES
#   CQ_QUOTA_FIVE_HOUR_LEFT
#   CQ_QUOTA_FIVE_HOUR_RESET
#   CQ_QUOTA_WEEKLY_LEFT
#   CQ_QUOTA_WEEKLY_RESET
#   CQ_QUOTA_RESET_CREDITS         available rate-limit reset credits
#   CQ_QUOTA_FETCHED_AT
#   CQ_QUOTA_WARN_LABEL         compact non-secret label for WARN column
#   CQ_QUOTA_USER_WARNING       optional user-facing summary line; empty when no warning

_cq_quota_reset_report() {
  CQ_QUOTA_ACCOUNT=""
  CQ_QUOTA_SOURCE=""
  CQ_QUOTA_PLAN="-"
  CQ_QUOTA_SUBSCRIPTION_EXPIRES="-"
  CQ_QUOTA_FIVE_HOUR_LEFT="-"
  CQ_QUOTA_FIVE_HOUR_RESET="-"
  CQ_QUOTA_WEEKLY_LEFT="-"
  CQ_QUOTA_WEEKLY_RESET="-"
  CQ_QUOTA_RESET_CREDITS="-"
  CQ_QUOTA_FETCHED_AT=""
  CQ_QUOTA_WARN_LABEL=""
  CQ_QUOTA_USER_WARNING=""
}

_cq_quota_iso_timestamp() {
  date '+%Y-%m-%dT%H:%M:%S%z'
}

_cq_quota_auth_path() {
  local account="$1"
  printf '%s/%s/auth.json' "${CQ_ACCOUNTS_DIR}" "${account}"
}

_cq_quota_resolve_auth_source() {
  local account="$1"
  local profile_path profile_sha live_sha

  profile_path="$(_cq_quota_auth_path "${account}")"
  CQ_QUOTA_AUTH_SOURCE="${profile_path}"

  if [[ ! -f "${profile_path}" ]]; then
    return 1
  fi

  if [[ ! -f "${CQ_CODEX_AUTH}" ]]; then
    return 0
  fi

  profile_sha="$(cq_sha256_file "${profile_path}" || true)"
  live_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  if [[ -n "${profile_sha}" && -n "${live_sha}" && "${profile_sha}" == "${live_sha}" ]]; then
    CQ_QUOTA_AUTH_SOURCE="${CQ_CODEX_AUTH}"
  fi

  return 0
}

_cq_quota_jwt_payload_json() {
  local jwt="$1"
  local part encoded pad_len

  part="${jwt#*.}"
  part="${part%%.*}"
  [[ -n "${part}" ]] || return 1

  encoded="$(printf '%s' "${part}" | tr '_-' '/+')"
  pad_len=$((4 - ${#encoded} % 4))
  if [[ "${pad_len}" -lt 4 ]]; then
    encoded="${encoded}$(printf '=%.0s' $(seq 1 "${pad_len}"))"
  fi

  base64 -D 2>/dev/null <<<"${encoded}" || base64 -d 2>/dev/null <<<"${encoded}"
}

_cq_quota_jwt_claim() {
  local id_token="$1"
  local jq_filter="$2"
  local payload

  payload="$(_cq_quota_jwt_payload_json "${id_token}")" || return 1
  printf '%s' "${payload}" | jq -r "${jq_filter}" 2>/dev/null
}

_cq_quota_format_subscription_expires() {
  local raw="$1"

  [[ -n "${raw}" && "${raw}" != "null" ]] || {
    printf '-'
    return 0
  }

  if [[ "${raw}" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi

  printf '%s' "${raw}"
}

_cq_quota_format_left_percent() {
  local used="$1"

  if [[ -z "${used}" || "${used}" == "null" ]]; then
    printf '-'
    return 0
  fi

  local used_int="${used%%.*}"
  local remaining=$((100 - used_int))
  if ((remaining < 0)); then
    remaining=0
  fi
  printf '%s%%' "${remaining}"
}

_cq_quota_format_reset_at() {
  local reset_at="$1"

  if [[ -z "${reset_at}" || "${reset_at}" == "null" ]]; then
    printf '-'
    return 0
  fi

  date -r "${reset_at}" '+%m-%d %H:%M' 2>/dev/null \
    || date -d "@${reset_at}" '+%m-%d %H:%M' 2>/dev/null \
    || printf '%s' "${reset_at}"
}

_cq_quota_normalize_plan() {
  local plan="$1"

  if [[ -z "${plan}" || "${plan}" == "null" ]]; then
    printf '-'
    return 0
  fi

  printf '%s' "${plan}" | tr '[:upper:]' '[:lower:]'
}

_cq_quota_apply_subscription_from_id_token() {
  local id_token="$1"
  local plan expires

  [[ -n "${id_token}" ]] || return 1

  plan="$(_cq_quota_jwt_claim "${id_token}" '
    .["https://api.openai.com/auth"].chatgpt_plan_type //
    .chatgpt_plan_type //
    empty
  ')" || plan=""

  expires="$(_cq_quota_jwt_claim "${id_token}" '
    .["https://api.openai.com/auth"].chatgpt_subscription_active_until //
    .chatgpt_subscription_active_until //
    empty
  ')" || expires=""

  if [[ -n "${plan}" ]]; then
    CQ_QUOTA_PLAN="$(_cq_quota_normalize_plan "${plan}")"
  fi

  if [[ -n "${expires}" ]]; then
    CQ_QUOTA_SUBSCRIPTION_EXPIRES="$(_cq_quota_format_subscription_expires "${expires}")"
  fi

  [[ "${CQ_QUOTA_PLAN}" != "-" || "${CQ_QUOTA_SUBSCRIPTION_EXPIRES}" != "-" ]]
}

_cq_quota_apply_usage_json() {
  local body="$1"
  local plan primary_used secondary_used primary_reset secondary_reset reset_credits

  plan="$(printf '%s' "${body}" | jq -r '.plan_type // empty' 2>/dev/null)"
  if [[ -n "${plan}" ]]; then
    CQ_QUOTA_PLAN="$(_cq_quota_normalize_plan "${plan}")"
  fi

  primary_used="$(printf '%s' "${body}" | jq -r '.rate_limit.primary_window.used_percent // empty' 2>/dev/null)"
  secondary_used="$(printf '%s' "${body}" | jq -r '.rate_limit.secondary_window.used_percent // empty' 2>/dev/null)"
  primary_reset="$(printf '%s' "${body}" | jq -r '.rate_limit.primary_window.reset_at // empty' 2>/dev/null)"
  secondary_reset="$(printf '%s' "${body}" | jq -r '.rate_limit.secondary_window.reset_at // empty' 2>/dev/null)"
  reset_credits="$(printf '%s' "${body}" | jq -r '.rate_limit_reset_credits.available_count // empty' 2>/dev/null)"

  CQ_QUOTA_FIVE_HOUR_LEFT="$(_cq_quota_format_left_percent "${primary_used}")"
  CQ_QUOTA_WEEKLY_LEFT="$(_cq_quota_format_left_percent "${secondary_used}")"
  CQ_QUOTA_FIVE_HOUR_RESET="$(_cq_quota_format_reset_at "${primary_reset}")"
  CQ_QUOTA_WEEKLY_RESET="$(_cq_quota_format_reset_at "${secondary_reset}")"
  if [[ -n "${reset_credits}" && "${reset_credits}" != "null" ]]; then
    CQ_QUOTA_RESET_CREDITS="${reset_credits}"
  else
    CQ_QUOTA_RESET_CREDITS="-"
  fi

  [[ "${CQ_QUOTA_FIVE_HOUR_LEFT}" != "-" || "${CQ_QUOTA_WEEKLY_LEFT}" != "-" ]]
}

_cq_quota_read_oauth_credentials() {
  local auth_path="$1"

  CQ_QUOTA_ACCESS_TOKEN="$(jq -r '
    (.access_token? // .accessToken? // .tokens.access_token? // .tokens.accessToken?)
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null)" || CQ_QUOTA_ACCESS_TOKEN=""

  CQ_QUOTA_ACCOUNT_ID="$(jq -r '
    (.tokens.account_id? // .account_id? // .accountId?)
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null)" || CQ_QUOTA_ACCOUNT_ID=""

  CQ_QUOTA_ID_TOKEN="$(jq -r '
    (.id_token? // .idToken? // .tokens.id_token? // .tokens.idToken?)
    | select(. != null and (. | type == "string") and length > 0)
  ' "${auth_path}" 2>/dev/null)" || CQ_QUOTA_ID_TOKEN=""
}

_cq_quota_call_usage_api() {
  local auth_path="$1"
  local tmp_body

  _cq_quota_read_oauth_credentials "${auth_path}"

  if [[ -z "${CQ_QUOTA_ACCESS_TOKEN}" || -z "${CQ_QUOTA_ACCOUNT_ID}" ]]; then
    CQ_QUOTA_USAGE_HTTP_CODE="000"
    CQ_QUOTA_USAGE_BODY=""
    return 1
  fi

  tmp_body="$(mktemp "${CQ_HOME}/.quota-response.XXXXXX")" || {
    CQ_QUOTA_USAGE_HTTP_CODE="000"
    CQ_QUOTA_USAGE_BODY=""
    return 1
  }

  local -a curl_args=( -sS --connect-timeout 5 --max-time 15 )
  if [[ -n "${CQ_HTTP_PROXY:-}" && "${CQ_HTTP_PROXY}" != "0" && "${CQ_HTTP_PROXY}" != "off" && "${CQ_HTTP_PROXY}" != "false" ]]; then
    curl_args+=( --proxy "${CQ_HTTP_PROXY}" )
  fi

  CQ_QUOTA_USAGE_HTTP_CODE="$(curl "${curl_args[@]}" -o "${tmp_body}" -w '%{http_code}' \
    -H "Authorization: Bearer ${CQ_QUOTA_ACCESS_TOKEN}" \
    -H "ChatGPT-Account-Id: ${CQ_QUOTA_ACCOUNT_ID}" \
    -H "User-Agent: codex-cli" \
    "${CQ_QUOTA_USAGE_URL}" 2>/dev/null)" || CQ_QUOTA_USAGE_HTTP_CODE="000"

  CQ_QUOTA_USAGE_BODY="$(cat "${tmp_body}" 2>/dev/null || true)"
  rm -f "${tmp_body}"
  return 0
}

_cq_quota_fetch_oauth() {
  local account="$1"
  local auth_path="$2"
  local usage_ok=0 subscription_ok=0 refreshed=0 may_refresh=0

  if ! cq_require_command jq; then
    CQ_QUOTA_WARN_LABEL="jq-unavailable"
    CQ_QUOTA_USER_WARNING="quota provider requires jq"
    return 1
  fi

  if ! cq_require_command curl; then
    CQ_QUOTA_WARN_LABEL="curl-unavailable"
    CQ_QUOTA_USER_WARNING="quota provider requires curl"
    return 1
  fi

  _cq_quota_read_oauth_credentials "${auth_path}"

  if _cq_quota_apply_subscription_from_id_token "${CQ_QUOTA_ID_TOKEN}"; then
    subscription_ok=1
  fi

  if [[ -z "${CQ_QUOTA_ACCESS_TOKEN}" || -z "${CQ_QUOTA_ACCOUNT_ID}" ]]; then
    CQ_QUOTA_WARN_LABEL="quota-unavailable"
    CQ_QUOTA_USER_WARNING="missing OAuth credentials for quota lookup"
    return $((subscription_ok))
  fi

  if _cq_auth_may_refresh_file "${auth_path}"; then
    may_refresh=1
    cq_auth_refresh_if_needed "${auth_path}" >/dev/null 2>&1 || true
    _cq_quota_read_oauth_credentials "${auth_path}"
  fi

  _cq_quota_call_usage_api "${auth_path}"

  if [[ "${CQ_QUOTA_USAGE_HTTP_CODE}" == "401" && "${refreshed}" -eq 0 && "${may_refresh}" -eq 1 ]]; then
    if cq_auth_refresh_file "${auth_path}"; then
      refreshed=1
      _cq_quota_call_usage_api "${auth_path}"
    fi
  fi

  if [[ "${CQ_QUOTA_USAGE_HTTP_CODE}" == "200" ]] && _cq_quota_apply_usage_json "${CQ_QUOTA_USAGE_BODY}"; then
    usage_ok=1
  fi

  if [[ "${usage_ok}" -eq 1 ]]; then
    CQ_QUOTA_WARN_LABEL=""
    CQ_QUOTA_USER_WARNING=""
    return 0
  fi

  if [[ "${subscription_ok}" -eq 1 ]]; then
    CQ_QUOTA_WARN_LABEL="quota-partial"
    CQ_QUOTA_USER_WARNING="subscription metadata available; usage API unavailable"
    return 0
  fi

  CQ_QUOTA_WARN_LABEL="quota-unavailable"
  CQ_QUOTA_USER_WARNING="quota provider unavailable"
  return 1
}

# cq_quota_unknown_report <account>
cq_quota_unknown_report() {
  local account="$1"

  _cq_quota_reset_report
  CQ_QUOTA_ACCOUNT="${account}"
  CQ_QUOTA_SOURCE="unknown"
  CQ_QUOTA_FETCHED_AT="$(_cq_quota_iso_timestamp)"
  CQ_QUOTA_WARN_LABEL="quota-stub"
  CQ_QUOTA_USER_WARNING="quota provider unavailable"
  return 0
}

# cq_quota_fetch <account>
# Uses Codex OAuth usage API when profile auth.json is present; otherwise stub.
cq_quota_fetch() {
  local account="$1"
  local auth_path

  _cq_quota_reset_report
  CQ_QUOTA_ACCOUNT="${account}"
  CQ_QUOTA_FETCHED_AT="$(_cq_quota_iso_timestamp)"

  auth_path="$(_cq_quota_auth_path "${account}")"
  if [[ ! -f "${auth_path}" ]]; then
    cq_quota_unknown_report "${account}"
    return 0
  fi

  _cq_quota_resolve_auth_source "${account}" || true
  auth_path="${CQ_QUOTA_AUTH_SOURCE:-${auth_path}}"

  if _cq_quota_fetch_oauth "${account}" "${auth_path}"; then
    CQ_QUOTA_SOURCE="codex-oauth"
    return 0
  fi

  if [[ "${CQ_QUOTA_PLAN}" != "-" || "${CQ_QUOTA_SUBSCRIPTION_EXPIRES}" != "-" ]]; then
    CQ_QUOTA_SOURCE="codex-oauth-partial"
    return 0
  fi

  cq_quota_unknown_report "${account}"
  return 0
}
