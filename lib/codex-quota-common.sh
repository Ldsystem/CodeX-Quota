#!/usr/bin/env bash
# Shared helpers for codex-quota. Source only; never print token values.

if [[ -n "${CQ_COMMON_LOADED:-}" ]]; then
  return 0
fi
CQ_COMMON_LOADED=1

# Path constants
CQ_HOME="${HOME}/.codex-quota"
CQ_REGISTRY="${CQ_HOME}/accounts.txt"
CQ_ACCOUNTS_DIR="${CQ_HOME}/accounts"
CQ_BACKUPS_DIR="${CQ_HOME}/backups"
CQ_ACTIVE_JSON="${CQ_HOME}/active.json"
CQ_CODEX_HOME="${HOME}/.codex"
CQ_CODEX_AUTH="${CQ_CODEX_HOME}/auth.json"
CQ_HTTP_PROXY="${CQ_HTTP_PROXY:-http://127.0.0.1:7897}"

cq_error() {
  local message="$1"
  local advice="$2"
  printf 'Error: %s\n' "${message}" >&2
  printf 'Advice: %s\n' "${advice}" >&2
}

cq_warn() {
  local message="$1"
  printf 'Warning: %s\n' "${message}" >&2
}

cq_require_command() {
  local cmd="$1"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    cq_error "missing required command: ${cmd}" "Install ${cmd} and ensure it is on PATH."
    return 1
  fi
}

cq_ensure_dir_mode() {
  local dir="$1"
  local mode="${2:-700}"
  if [[ ! -d "${dir}" ]]; then
    cq_error "directory not found: ${dir}" "Create the directory or run a command that initializes storage."
    return 1
  fi
  if ! chmod "${mode}" "${dir}" 2>/dev/null; then
    cq_warn "could not set directory permissions to ${mode} on ${dir}"
  fi
}

cq_ensure_file_mode() {
  local file="$1"
  local mode="${2:-600}"
  if [[ ! -f "${file}" ]]; then
    return 0
  fi
  if ! chmod "${mode}" "${file}" 2>/dev/null; then
    cq_warn "could not set file permissions to ${mode} on ${file}"
  fi
}

cq_init_base_dirs() {
  local dir
  for dir in "${CQ_HOME}" "${CQ_ACCOUNTS_DIR}" "${CQ_BACKUPS_DIR}"; do
    if [[ ! -d "${dir}" ]]; then
      if ! mkdir -p "${dir}"; then
        cq_error "cannot create directory: ${dir}" "Check permissions on ${HOME} and retry."
        return 1
      fi
    fi
    cq_ensure_dir_mode "${dir}" 700 || return 1
  done
}

cq_sha256_file() {
  local file="$1"
  if [[ ! -f "${file}" ]]; then
    return 1
  fi
  shasum -a 256 "${file}" | awk '{ print $1 }'
}

cq_write_json_atomic() {
  local dest="$1"
  local content="$2"
  local dest_dir tmp

  dest_dir="$(dirname "${dest}")"
  if [[ ! -d "${dest_dir}" ]]; then
    if ! mkdir -p "${dest_dir}"; then
      cq_error "cannot create directory: ${dest_dir}" "Check permissions and retry."
      return 1
    fi
  fi

  tmp="$(mktemp "${dest_dir}/.tmp.XXXXXX")" || {
    cq_error "cannot create temporary file in ${dest_dir}" "Check disk space and permissions."
    return 1
  }

  if ! printf '%s\n' "${content}" >"${tmp}"; then
    rm -f "${tmp}"
    cq_error "cannot write temporary file" "Check disk space and permissions."
    return 1
  fi

  cq_ensure_file_mode "${tmp}" 600

  if ! mv "${tmp}" "${dest}"; then
    rm -f "${tmp}"
    cq_error "cannot replace ${dest}" "Check permissions on the destination path."
    return 1
  fi

  cq_ensure_file_mode "${dest}" 600
}

cq_copy_file_atomic() {
  local src="$1"
  local dest="$2"
  local dest_dir tmp

  if [[ ! -f "${src}" ]]; then
    cq_error "source file not found: ${src}" "Verify the source path exists and retry."
    return 1
  fi

  dest_dir="$(dirname "${dest}")"
  if [[ ! -d "${dest_dir}" ]]; then
    if ! mkdir -p "${dest_dir}"; then
      cq_error "cannot create directory: ${dest_dir}" "Check permissions and retry."
      return 1
    fi
  fi

  tmp="$(mktemp "${dest_dir}/.tmp.XXXXXX")" || {
    cq_error "cannot create temporary file in ${dest_dir}" "Check disk space and permissions."
    return 1
  }

  if ! cp "${src}" "${tmp}"; then
    rm -f "${tmp}"
    cq_error "cannot copy to temporary file" "Check disk space and permissions."
    return 1
  fi

  cq_ensure_file_mode "${tmp}" 600

  if ! mv "${tmp}" "${dest}"; then
    rm -f "${tmp}"
    cq_error "cannot replace ${dest}" "Check permissions on the destination path."
    return 1
  fi

  cq_ensure_file_mode "${dest}" 600
}

cq_backup_active_auth() {
  local timestamp backup_path

  if [[ ! -f "${CQ_CODEX_AUTH}" ]]; then
    return 0
  fi

  if ! cq_init_base_dirs; then
    cq_error "cannot create backup of active auth credentials" "Ensure ${CQ_BACKUPS_DIR} is writable and retry."
    return 1
  fi

  timestamp="$(date '+%Y%m%d-%H%M%S')"
  backup_path="${CQ_BACKUPS_DIR}/${timestamp}-auth.json"

  if ! cq_copy_file_atomic "${CQ_CODEX_AUTH}" "${backup_path}"; then
    cq_error "cannot create backup of active auth credentials" "Ensure ${CQ_BACKUPS_DIR} is writable and retry."
    return 1
  fi

  printf '%s\n' "${backup_path}"
}

cq_detect_desktop_running() {
  if command -v pgrep >/dev/null 2>&1; then
    if pgrep -x Codex >/dev/null 2>&1; then
      return 0
    fi
    if pgrep -f '/Applications/Codex\.app/Contents/MacOS/' >/dev/null 2>&1; then
      return 0
    fi
  fi

  if command -v osascript >/dev/null 2>&1; then
    if osascript -e 'tell application "System Events" to exists (first process whose name is "Codex")' 2>/dev/null | grep -q 'true'; then
      return 0
    fi
  fi

  return 1
}
