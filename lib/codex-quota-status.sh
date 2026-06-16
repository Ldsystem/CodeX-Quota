#!/usr/bin/env bash
# Status aggregation and table formatting. Source only; never print token values.

if [[ -n "${CQ_STATUS_LOADED:-}" ]]; then
  return 0
fi
CQ_STATUS_LOADED=1
CQ_STATUS_WARNINGS=()

_STATUS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=codex-quota-auth.sh
source "${_STATUS_LIB_DIR}/codex-quota-auth.sh"
# shellcheck source=codex-quota-quota.sh
source "${_STATUS_LIB_DIR}/codex-quota-quota.sh"

# Per-account report globals set by cq_status_collect_account (normalized auth facts):
#   CQ_STATUS_ACCOUNT              account name
#   CQ_STATUS_EMAIL                email from profile.json
#   CQ_STATUS_MODE                 desktop_preserving | cli_isolated | -
#   CQ_STATUS_ACTIVE               yes | no | ?
#   CQ_STATUS_AUTH                 yes | no (compact authenticated column)
#   CQ_STATUS_ACCESS               yes | no | ?
#   CQ_STATUS_REFRESH              yes | no | ?
#   CQ_STATUS_PLAN                 plan column
#   CQ_STATUS_SUBSCRIPTION_EXPIRES subscription expiry column
#   CQ_STATUS_FIVE_HOUR_LEFT       5H LEFT column
#   CQ_STATUS_FIVE_HOUR_RESET      5H RESET column
#   CQ_STATUS_WEEKLY_LEFT          WEEKLY LEFT column
#   CQ_STATUS_WEEKLY_RESET         WEEKLY RESET column
#   CQ_STATUS_RESET_CREDITS        AVAIL RESET column (rate_limit_reset_credits)
#   CQ_STATUS_WARN                 comma-separated compact warning labels
#   CQ_STATUS_HAS_AUTH_JSON        1 when auth.json exists (maps to hasAuthJson)
#   CQ_STATUS_HAS_ACCESS_TOKEN     1 when access token field present
#   CQ_STATUS_HAS_REFRESH_TOKEN    1 when refresh token field present
#   CQ_STATUS_AUTHENTICATED        1 when auth.json parses and access token present

_cq_status_reset_account_report() {
  CQ_STATUS_ACCOUNT=""
  CQ_STATUS_EMAIL="-"
  CQ_STATUS_MODE="-"
  CQ_STATUS_ACTIVE="no"
  CQ_STATUS_AUTH="no"
  CQ_STATUS_ACCESS="no"
  CQ_STATUS_REFRESH="no"
  CQ_STATUS_PLAN="-"
  CQ_STATUS_SUBSCRIPTION_EXPIRES="-"
  CQ_STATUS_FIVE_HOUR_LEFT="-"
  CQ_STATUS_FIVE_HOUR_RESET="-"
  CQ_STATUS_WEEKLY_LEFT="-"
  CQ_STATUS_WEEKLY_RESET="-"
  CQ_STATUS_RESET_CREDITS="-"
  CQ_STATUS_WARN=""
  CQ_STATUS_HAS_AUTH_JSON=0
  CQ_STATUS_HAS_ACCESS_TOKEN=0
  CQ_STATUS_HAS_REFRESH_TOKEN=0
  CQ_STATUS_AUTHENTICATED=0
  CQ_STATUS_WARNINGS=()
}

_cq_status_read_profile_mode() {
  local name="$1"
  local profile_path line key value mode=""

  profile_path="$(cq_profile_path "${name}")" || return 1

  if [[ ! -f "${profile_path}" ]]; then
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
    return 1
  fi

  printf '%s' "${mode}"
}

_cq_status_append_warning() {
  local label="$1"
  local existing

  [[ -z "${label}" ]] && return 0

  if ((${#CQ_STATUS_WARNINGS[@]} > 0)); then
    for existing in "${CQ_STATUS_WARNINGS[@]}"; do
      if [[ "${existing}" == "${label}" ]]; then
        return 0
      fi
    done
  fi

  CQ_STATUS_WARNINGS+=("${label}")
}

_cq_status_finalize_warnings() {
  if ((${#CQ_STATUS_WARNINGS[@]} > 0)); then
    local IFS=','
    CQ_STATUS_WARN="${CQ_STATUS_WARNINGS[*]}"
  else
    CQ_STATUS_WARN=""
  fi
}

_cq_status_token_cell() {
  local present="$1"
  local auth_warning="$2"

  case "${auth_warning}" in
    corrupt-auth | jq-unavailable)
      printf '?'
      return 0
      ;;
  esac

  if [[ "${present}" -eq 1 ]]; then
    printf 'yes'
  else
    printf 'no'
  fi
}

_cq_status_resolve_active() {
  local account="$1"
  local profile_auth_path active_sha profile_sha

  CQ_STATUS_ACTIVE="no"

  if cq_active_match_account "${account}"; then
    CQ_STATUS_ACTIVE="yes"
    return 0
  fi

  if cq_active_read; then
    if [[ "${CQ_ACTIVE_ACCOUNT}" == "${account}" ]]; then
      CQ_STATUS_ACTIVE="?"
      _cq_status_append_warning "active-drift"
      return 0
    fi
    CQ_STATUS_ACTIVE="no"
    return 0
  fi

  profile_auth_path="$(_cq_account_auth_path "${account}")"
  active_sha="$(cq_sha256_file "${CQ_CODEX_AUTH}" || true)"
  profile_sha="$(cq_sha256_file "${profile_auth_path}" || true)"
  if [[ -n "${active_sha}" && -n "${profile_sha}" && "${active_sha}" == "${profile_sha}" ]]; then
    CQ_STATUS_ACTIVE="yes"
  else
    CQ_STATUS_ACTIVE="no"
  fi
}

_cq_status_apply_auth_warnings() {
  local auth_warning="${CQ_AUTH_WARNING:-}"

  case "${auth_warning}" in
    corrupt-auth)
      _cq_status_append_warning "corrupt-auth"
      ;;
    jq-unavailable)
      ;;
  esac

  if [[ "${CQ_STATUS_HAS_AUTH_JSON}" -eq 0 || "${CQ_STATUS_AUTHENTICATED}" -eq 0 ]]; then
    if [[ "${auth_warning}" != "corrupt-auth" ]]; then
      _cq_status_append_warning "no-auth"
    fi
  fi
}

_cq_status_apply_quota_warnings() {
  if [[ -n "${CQ_QUOTA_WARN_LABEL:-}" ]]; then
    _cq_status_append_warning "${CQ_QUOTA_WARN_LABEL}"
  fi
}

# cq_status_collect_account <account>
# Populate per-account report globals. Returns 0 when collection completes.
cq_status_collect_account() {
  local account="$1"
  local profile_mode auth_warning access_cell refresh_cell

  _cq_status_reset_account_report
  CQ_STATUS_ACCOUNT="${account}"

  cq_profile_sync_email_from_auth "${account}" >/dev/null 2>&1 || true
  CQ_STATUS_EMAIL="$(cq_profile_read_email "${account}")"

  profile_mode="$(_cq_status_read_profile_mode "${account}" 2>/dev/null || true)"
  if [[ -n "${profile_mode}" ]]; then
    CQ_STATUS_MODE="${profile_mode}"
  fi

  if ! cq_auth_inspect "${account}"; then
    return 1
  fi

  CQ_STATUS_HAS_AUTH_JSON="${CQ_AUTH_HAS_AUTH_JSON}"
  CQ_STATUS_HAS_ACCESS_TOKEN="${CQ_AUTH_HAS_ACCESS_TOKEN}"
  CQ_STATUS_HAS_REFRESH_TOKEN="${CQ_AUTH_HAS_REFRESH_TOKEN}"
  CQ_STATUS_AUTHENTICATED="${CQ_AUTH_AUTHENTICATED}"
  auth_warning="${CQ_AUTH_WARNING:-}"

  if [[ "${CQ_STATUS_AUTHENTICATED}" -eq 1 ]]; then
    CQ_STATUS_AUTH="yes"
  else
    CQ_STATUS_AUTH="no"
  fi

  access_cell="$(_cq_status_token_cell "${CQ_STATUS_HAS_ACCESS_TOKEN}" "${auth_warning}")"
  refresh_cell="$(_cq_status_token_cell "${CQ_STATUS_HAS_REFRESH_TOKEN}" "${auth_warning}")"
  CQ_STATUS_ACCESS="${access_cell}"
  CQ_STATUS_REFRESH="${refresh_cell}"

  _cq_status_resolve_active "${account}"
  _cq_status_apply_auth_warnings

  if ! cq_quota_fetch "${account}"; then
    return 1
  fi

  CQ_STATUS_PLAN="${CQ_QUOTA_PLAN:--}"
  CQ_STATUS_SUBSCRIPTION_EXPIRES="${CQ_QUOTA_SUBSCRIPTION_EXPIRES:--}"
  CQ_STATUS_FIVE_HOUR_LEFT="${CQ_QUOTA_FIVE_HOUR_LEFT:--}"
  CQ_STATUS_FIVE_HOUR_RESET="${CQ_QUOTA_FIVE_HOUR_RESET:--}"
  CQ_STATUS_WEEKLY_LEFT="${CQ_QUOTA_WEEKLY_LEFT:--}"
  CQ_STATUS_WEEKLY_RESET="${CQ_QUOTA_WEEKLY_RESET:--}"
  CQ_STATUS_RESET_CREDITS="${CQ_QUOTA_RESET_CREDITS:--}"
  _cq_status_apply_quota_warnings
  _cq_status_finalize_warnings

  return 0
}

_cq_status_print_row() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "${CQ_STATUS_ACCOUNT}" \
    "${CQ_STATUS_EMAIL}" \
    "${CQ_STATUS_ACTIVE}" \
    "${CQ_STATUS_MODE}" \
    "${CQ_STATUS_AUTH}" \
    "${CQ_STATUS_ACCESS}" \
    "${CQ_STATUS_REFRESH}" \
    "${CQ_STATUS_PLAN}" \
    "${CQ_STATUS_SUBSCRIPTION_EXPIRES}" \
    "${CQ_STATUS_FIVE_HOUR_LEFT}" \
    "${CQ_STATUS_FIVE_HOUR_RESET}" \
    "${CQ_STATUS_WEEKLY_LEFT}" \
    "${CQ_STATUS_WEEKLY_RESET}" \
    "${CQ_STATUS_RESET_CREDITS}" \
    "${CQ_STATUS_WARN}"
}

_cq_status_format_table() {
  if command -v column >/dev/null 2>&1; then
    column -s $'\t' -t
    return 0
  fi

  cat
}

# cq_status_render_table
# Print an adaptive-width status table for every registered account.
cq_status_render_table() {
  local account desktop_running=0 quota_stub_seen=0 quota_data_seen=0 quota_partial_seen=0

  if cq_detect_desktop_running; then
    desktop_running=1
  fi

  {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "ACCOUNT" "EMAIL" "ACTIVE" "MODE" "AUTH" "ACCESS" "REFRESH" "PLAN" "SUB EXPIRES" "5H LEFT" "5H RESET" "WEEKLY LEFT" "WEEKLY RESET" "AVAIL RESET" "WARN"

    while IFS= read -r account || [[ -n "${account}" ]]; do
      [[ -z "${account}" ]] && continue

      if ! cq_status_collect_account "${account}"; then
        continue
      fi

      if [[ "${desktop_running}" -eq 1 ]]; then
        _cq_status_append_warning "desktop-running"
        _cq_status_finalize_warnings
      fi

    case "${CQ_QUOTA_WARN_LABEL:-}" in
      quota-stub)
        quota_stub_seen=1
        ;;
      quota-partial)
        quota_partial_seen=1
        ;;
      "" )
        if [[ "${CQ_QUOTA_FIVE_HOUR_LEFT:-}" != "-" || "${CQ_QUOTA_WEEKLY_LEFT:-}" != "-" || "${CQ_QUOTA_PLAN:-}" != "-" ]]; then
          quota_data_seen=1
        fi
        ;;
    esac

      _cq_status_print_row
    done < <(cq_account_list)
  } | _cq_status_format_table

  if [[ "${quota_stub_seen}" -eq 1 && "${quota_data_seen}" -eq 0 ]]; then
    CQ_STATUS_QUOTA_WARNING_EMITTED=1
  else
    CQ_STATUS_QUOTA_WARNING_EMITTED=0
  fi

  if [[ "${quota_partial_seen}" -eq 1 ]]; then
    CQ_STATUS_QUOTA_PARTIAL_EMITTED=1
  else
    CQ_STATUS_QUOTA_PARTIAL_EMITTED=0
  fi
}

# cq_status_command
# Print status header, table, and non-fatal quota warnings.
cq_status_command() {
  local local_time

  local_time="$(date '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date '+%Y-%m-%d %H:%M')"

  printf 'Codex Account Quota\n'
  printf 'Local time: %s\n\n' "${local_time}"

  cq_status_render_table

  if [[ "${CQ_STATUS_QUOTA_WARNING_EMITTED:-0}" -eq 1 ]]; then
    printf '\nWarning: quota provider unavailable for all accounts; showing authentication status only.\n'
  fi

  if [[ "${CQ_STATUS_QUOTA_PARTIAL_EMITTED:-0}" -eq 1 ]]; then
    printf 'Warning: usage unavailable for some accounts with expired credentials; log in again and run import-active <account>.\n'
  fi

  return 0
}
