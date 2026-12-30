#!/usr/bin/env bash
set -Eeuo pipefail

: "${CODEX_HOME:=${HOME}/.codex}"

if [[ -z "${OPENAI_API_KEY:-}" ]]; then
    printf 'error: OPENAI_API_KEY is missing; provide it through the launcher env file\n' >&2
    exit 64
fi

# Force file-backed auth because containers do not provide a desktop keyring.
# CODEX_HOME is a tmpfs mount, so this cache disappears with the container.
umask 077
mkdir -p "${CODEX_HOME}"
printf 'cli_auth_credentials_store = "file"\n' >"${CODEX_HOME}/config.toml"

# Give each ephemeral Codex home the same terminal formatting defaults.
cat >"${CODEX_HOME}/AGENTS.md" <<'MATH'
## Math in terminal replies

Write equations as readable plain text using Unicode symbols and subscripts.
In explanations, avoid raw LaTeX commands and math delimiters. Put longer
equations on separate lines. Use parentheses for fractions and d/dt for
time derivatives when combining marks would be hard to read. For example:

    x(t) = x₀(t) + ε η(t)
    dη/dt = J_f(x₀(t)) η(t)

Preserve literal math syntax in code, files, and quotations, and provide
LaTeX source whenever requested.
MATH

# Keep active and archived transcripts on the same mount so Codex can move
# sessions between them. Share writer locks across containers for this folder.
if [[ -n "${CODEX_WORKSPACE_HISTORY:-}" ]]; then
    for state_dir in sessions archived_sessions thread-writer-locks; do
        mkdir -p "${CODEX_WORKSPACE_HISTORY}/${state_dir}"
        ln -sT "${CODEX_WORKSPACE_HISTORY}/${state_dir}" "${CODEX_HOME}/${state_dir}"
    done
fi

# Remove the key from the environment before either Codex or repository code
# starts. Codex receives it only through stdin and saves its auth cache in tmpfs.
api_key="${OPENAI_API_KEY}"
unset OPENAI_API_KEY
printf '%s' "${api_key}" | env -u OPENAI_API_KEY codex login --with-api-key >/dev/null
unset api_key

# Docker is the outer security boundary. Disable Codex's nested sandbox to
# avoid Bubblewrap capabilities, and disable its background daemon because the
# disposable container cannot reuse it and its package exceeds the home tmpfs.
exec env -u OPENAI_API_KEY codex --no-daemon --sandbox danger-full-access "$@"
