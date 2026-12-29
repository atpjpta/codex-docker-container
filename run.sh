#!/usr/bin/env bash
set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly DEFAULT_IMAGE="codex-sandbox:local"
readonly DEFAULT_CODEX_VERSION="0.171.0"

usage() {
    cat <<'EOF'
Usage:
  ./run.sh [--env-file <path>] <workspace> [codex arguments...]
  ./run.sh --attach <workspace> [file...]

Examples:
  ./run.sh ./my-project
  ./run.sh ./my-project resume
  ./run.sh --env-file "$HOME/.config/codex/container.env" ./my-project
  ./run.sh ./my-project exec "review this repository"
  ./run.sh --attach ./my-project ./screenshot.png
  ./run.sh --attach ./my-project  # stage an image from the desktop clipboard
  CODEX_WORKSPACE_MODE=ro ./run.sh ./my-project

Environment:
  CODEX_ENV_FILE       Credential env file; --env-file takes precedence
                       (default: $HOME/.config/codex/container.env)
  CODEX_IMAGE          Local image tag (default: codex-sandbox:local)
  CODEX_REBUILD        Set to 1 to force an image rebuild
  CODEX_VERSION        Codex version used when building
  PNPM_VERSION         pnpm version used when building
  CODEX_WORKSPACE_MODE Workspace mount mode: rw or ro (default: rw)
  CODEX_PIDS_LIMIT     Container process limit (default: 512)
  CODEX_IMAGE_PASTE    Set to 0 to disable host clipboard shortcuts
EOF
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 64
}

choose_clipboard_reader() {
    if [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v wl-paste >/dev/null && command -v wl-copy >/dev/null; then
        reader=(wl-paste --no-newline --type)
    elif [[ -n "${DISPLAY:-}" ]] && command -v xclip >/dev/null; then
        reader=(xclip -selection clipboard -out -target)
    elif [[ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]] &&
        timeout 3s /usr/bin/python3 "${SCRIPT_DIR}/gtk-clipboard.py" check 2>/dev/null; then
        reader=(gtk)
    else
        return 1
    fi
}

read_clipboard_image() {
    local destination="$1"
    local -a reader
    local format

    choose_clipboard_reader ||
        die "clipboard images require desktop GTK 3, wl-clipboard (Wayland) or xclip (X11)"

    if [[ "${reader[0]}" == gtk ]]; then
        timeout --kill-after=1s 5s /usr/bin/python3 "${SCRIPT_DIR}/gtk-clipboard.py" read "${destination}"
        return
    fi

    for format in png jpeg webp gif; do
        if timeout --kill-after=1s 2s "${reader[@]}" "image/${format}" \
            >"${destination}/clipboard.${format}" 2>/dev/null; then
            if [[ -s "${destination}/clipboard.${format}" ]]; then
                printf 'clipboard.%s\n' "${format}"
                return
            fi
        elif [[ "$?" == 124 ]]; then
            die "clipboard image read timed out"
        fi
        rm -- "${destination}/clipboard.${format}"
    done
    printf 'No supported image on the desktop clipboard. Copy an image or pass a file.\n' >&2
    return 65
}

stage_attachments() (
    local file name staging batch index
    local LC_ALL=C
    local -a names=()
    umask 077
    for file in "$@"; do
        [[ -f "${file}" && -r "${file}" ]] || die "attachment is not a readable file: ${file}"
    done

    mkdir -p -- "${attachments_dir}"
    staging="$(mktemp -d -- "${attachments_dir%/*}/.incoming.XXXXXXXXXX")"
    trap 'if [[ -n "${staging}" ]]; then rm -rf -- "${staging}"; fi' EXIT
    if (( $# == 0 )); then
        names+=("$(read_clipboard_image "${staging}")")
    else
        for file in "$@"; do
            name="${file##*/}"
            # Keep the extension and use paths that can be pasted as-is.
            name="${name//[^a-zA-Z0-9._-]/_}"
            index=$(( ${#names[@]} + 1 ))
            mkdir -- "${staging}/${index}"
            cp -- "${file}" "${staging}/${index}/${name}"
            names+=("${index}/${name}")
        done
    fi

    batch="${staging##*/}"
    batch="upload-${batch##*.}"
    mv -T -- "${staging}" "${attachments_dir}/${batch}"
    staging=""
    for name in "${names[@]}"; do
        printf '/attachments/%s/%s\n' "${batch}" "${name}"
    done
)

attach_only=false
if [[ "${1:-}" == "--attach" ]]; then
    attach_only=true
    shift
fi

env_file_arg=""
while [[ "${attach_only}" == false && $# -gt 0 ]]; do
    case "${1}" in
        --env-file)
            [[ $# -ge 2 ]] || die "--env-file requires a path"
            env_file_arg="${2}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        *)
            break
            ;;
    esac
done

if [[ $# -lt 1 ]]; then
    usage >&2
    exit 64
fi

# Resolve symlinks before mounting so the displayed path is the exact host
# directory exposed to Codex.
workspace_input="${1}"
shift
[[ -d "${workspace_input}" ]] || die "workspace is not a directory: ${workspace_input}"
workspace="$(cd -- "${workspace_input}" && pwd -P)"
[[ "${workspace}" != "/" ]] || die "refusing to mount the host root directory"

# Keep chat history and the read-only attachment store outside the project.
# Use the resolved host path so these still match when launched via a symlink.
workspace_hash="$(printf '%s' "${workspace}" | sha256sum)"
workspace_hash="${workspace_hash%% *}"
state_dir="${XDG_STATE_HOME:-${HOME}/.local/state}/codex-sandbox"
attachments_dir="${state_dir}/attachments/${workspace_hash}"
if [[ "${attach_only}" == true ]]; then
    stage_attachments "$@"
    exit
fi

env_file_input="${env_file_arg:-${CODEX_ENV_FILE:-${HOME}/.config/codex/container.env}}"
[[ -f "${env_file_input}" && -r "${env_file_input}" ]] \
    || die "credential file is not readable: ${env_file_input}"
env_file="$(cd -- "$(dirname -- "${env_file_input}")" && pwd -P)/$(basename -- "${env_file_input}")"

# Docker env files are intentionally not sourced as shell code. Reject every
# other variable so the container cannot accidentally inherit unrelated secrets.
key_entries="$(grep -Ec '^OPENAI_API_KEY=.+$' "${env_file}" || true)"
[[ "${key_entries}" == "1" ]] \
    || die "credential file must contain exactly one non-empty OPENAI_API_KEY entry"
if grep -Ev '^[[:space:]]*(#.*)?$' "${env_file}" | grep -Ev '^OPENAI_API_KEY=.+$' >/dev/null; then
    die "credential file may contain only OPENAI_API_KEY, comments, and blank lines"
fi

# Refuse credentials readable by group or other users. This check is specific
# to the GNU stat available on the supported Linux host.
env_mode="$(stat -c '%a' "${env_file}")"
if (( (8#${env_mode} & 077) != 0 )); then
    die "credential file permissions are ${env_mode}; run: chmod 600 \"${env_file}\""
fi

env_owner="$(stat -c '%u' "${env_file}")"
host_uid="$(id -u)"
host_gid="$(id -g)"
[[ "${host_uid}" != "0" ]] || die "run this launcher as a non-root host user"
[[ "${env_owner}" == "${host_uid}" ]] || die "credential file must be owned by the current user"

command -v docker >/dev/null 2>&1 || die "Docker is not installed or is not on PATH"
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is not available"

image="${CODEX_IMAGE:-${DEFAULT_IMAGE}}"
codex_version="${CODEX_VERSION:-${DEFAULT_CODEX_VERSION}}"
pnpm_version="${PNPM_VERSION:-10.20.0}"

workspace_mode="${CODEX_WORKSPACE_MODE:-rw}"
case "${workspace_mode}" in
    rw)
        workspace_read_only=false
        ;;
    ro)
        workspace_read_only=true
        ;;
    *)
        die "CODEX_WORKSPACE_MODE must be 'rw' or 'ro'"
        ;;
esac

pids_limit="${CODEX_PIDS_LIMIT:-512}"
[[ "${pids_limit}" =~ ^[1-9][0-9]*$ ]] || die "CODEX_PIDS_LIMIT must be a positive integer"

history_dir="${state_dir}/workspaces/${workspace_hash}"
(umask 077; mkdir -p -- "${history_dir}" "${attachments_dir}")
history_dir="$(cd -- "${history_dir}" && pwd -P)"
attachments_dir="$(cd -- "${attachments_dir}" && pwd -P)"

# Export only Compose interpolation values. The API key remains in the external
# env file and is read directly by Compose for the service at container start.
export CODEX_ENV_FILE="${env_file}"
export CODEX_WORKSPACE="${workspace}"
export CODEX_WORKSPACE_HISTORY="${history_dir}"
export CODEX_ATTACHMENTS="${attachments_dir}"
export CODEX_WORKSPACE_READ_ONLY="${workspace_read_only}"
export CODEX_UID="${host_uid}"
export CODEX_GID="${host_gid}"
export CODEX_IMAGE="${image}"
export CODEX_VERSION="${codex_version}"
export PNPM_VERSION="${pnpm_version}"
export CODEX_PIDS_LIMIT="${pids_limit}"

compose_args=(
    compose
    --project-directory "${SCRIPT_DIR}"
    --file "${SCRIPT_DIR}/compose.yaml"
)

# Rebuild images created before the entrypoint supported persistent history.
if [[ "${CODEX_REBUILD:-0}" == "1" ]] || \
    [[ "$(docker image inspect --format '{{ index .Config.Labels "io.codex-sandbox.workspace-history" }}' "${image}" 2>/dev/null)" != "1" ]]; then
    docker "${compose_args[@]}" build codex
fi

compose_run_args=(run --rm --no-deps)

# Allocate a terminal only when the launcher itself has one, while preserving
# support for non-interactive commands such as `exec` and `--version`.
clipboard_status=disabled
if [[ ! -t 0 || ! -t 1 ]]; then
    compose_run_args+=(--no-TTY)
else
    # Let the host terminal handle drag selection and Ctrl+Shift+C. In full
    # screen Codex requests mouse events and owns the selection itself.
    set -- -c 'tui.alternate_screen="never"' "$@"
fi

if [[ -t 0 && -t 1 && "${CODEX_IMAGE_PASTE:-1}" != 0 ]]; then
    if ! command -v python3 >/dev/null; then
        clipboard_status=missing-python
        printf 'Host clipboard shortcuts unavailable. Install Python 3 on the host.\n' >&2
    elif choose_clipboard_reader; then
        clipboard_status="${reader[0]}"
        printf 'Host clipboard via %s. Ctrl+O (letter O) copies the last response. Ctrl+V pastes an image.\n' "${reader[0]}" >&2
    elif [[ -n "${WAYLAND_DISPLAY:-}" || -n "${DISPLAY:-}" ]]; then
        clipboard_status=missing-tools
        printf 'Host clipboard shortcuts unavailable. Install wl-clipboard on Wayland or xclip on X11.\n' >&2
    else
        clipboard_status=no-display
        printf 'Host clipboard shortcuts unavailable. Start run.sh from a terminal on your Linux desktop.\n' >&2
    fi
fi

compose_run_args+=(--env "CODEX_HOST_CLIPBOARD=${clipboard_status}")
command_args=(docker "${compose_args[@]}" "${compose_run_args[@]}" codex "$@")
if [[ "${clipboard_status}" == disabled || "${clipboard_status}" == missing-python ]]; then
    exec "${command_args[@]}"
fi

exec python3 "${SCRIPT_DIR}/terminal-paste.py" "${SCRIPT_DIR}/run.sh" "${workspace}" \
    "${clipboard_status}" "${command_args[@]}"
