# Containerized Codex Sandbox

Run the OpenAI Codex CLI in a disposable Docker container that can access one
explicitly mounted host workspace. Docker remains the outer sandbox; Codex's
nested Linux sandbox is disabled inside that boundary.

## Requirements

- Linux with Docker Engine and the Docker Compose v2 plugin
- A non-root host user that can run `docker`
- An OpenAI Platform API key with Responses API access

The image includes Node.js 22, Codex CLI 0.171.0, Git, curl, ripgrep, jq,
Python 3, common archive tools, and a C/C++ build toolchain. Add any
project-specific SDKs or runtimes to `Dockerfile`.

## Set up an external credential file

The credential file does not need to live in this repository. For example:

```sh
mkdir -p "$HOME/.config/codex"
cp .env.example "$HOME/.config/codex/container.env"
chmod 600 "$HOME/.config/codex/container.env"
```

Edit that external file so it contains:

```dotenv
OPENAI_API_KEY=your-key-here
```

`OPENAI_SECRET` is not a standard Codex CLI authentication variable.
`CODEX_API_KEY` is intended only for a single non-interactive `codex exec`
invocation. This launcher uses the documented API-key login flow so both the
interactive TUI and subcommands work.

The key is never sent to `docker build` or stored in the image. On every run,
the entrypoint reads it from the container environment, passes it to
`codex login --with-api-key` over stdin, removes it from the environment, and
stores Codex's resulting auth cache only in a tmpfs. The cache disappears when
the container exits.

## Run

`run.sh` validates the inputs and launches the service defined in
`compose.yaml`. By default it reads
`$HOME/.config/codex/container.env`; the image builds automatically the first
time:

```sh
./run.sh /absolute/path/to/project
```

Relative workspace paths work too:

```sh
./run.sh ./project
```

Everything after the workspace is forwarded to Codex:

```sh
./run.sh ./project exec "review this repository"
```

### Copy text and attach images

Interactive sessions use inline mode so your terminal handles selection
and scrollback. Drag across text and press `Ctrl+Shift+C` to copy it in
Ubuntu Terminal. Paste text with `Ctrl+Shift+V`. In an existing full-screen
session, hold `Shift` **while dragging**, then press `Ctrl+Shift+C`.

To copy the entire last Codex response, press `Ctrl+O` (the letter O).
In terminals that support OSC 52, `/copy` also works.

Start or resume the session with `run.sh` from your desktop terminal. Copy a
screenshot and press `Ctrl+V` at the Codex prompt. You should see `[Image #1]`
in the draft. If your terminal intercepts that key, use `Ctrl+Alt+V`.

The launcher uses Python 3 on the host with `wl-clipboard`, `xclip`, or the
system Python's GTK 3 bindings (`python3-gi` and `gir1.2-gtk-3.0` on Ubuntu).
It prints the selected backend at startup. Inside the container,
`printenv CODEX_HOST_CLIPBOARD` shows the same backend or why the shortcuts
are unavailable. If it says `missing-tools` on Ubuntu, install
`wl-clipboard` on the host for Wayland or `xclip` for X11, then relaunch.
Codex may show “Copy unconfirmed” because the terminal protocol doesn't
acknowledge clipboard writes. Paste into a desktop app to check the result.

If your terminal reserves both shortcuts, use `./run.sh --attach ./project` from a
second host terminal to stage a clipboard image. For a saved image or another
file, pass its host path. You can supply several files, including files outside
the workspace.

```sh
./run.sh --attach ./project "$HOME/Pictures/screenshot.png"
```

Copy each printed `/attachments/…` path and paste it by itself into the
running Codex prompt. Codex turns a supported image path into an image
attachment. For other files, include the path in your prompt and ask Codex to
read it.

Staged copies are available across launches for that workspace, including when
the workspace is mounted read-only. They are stored under
`${XDG_STATE_HOME:-$HOME/.local/state}/codex-sandbox/attachments/<folder-hash>/`
on the host. You can remove the copies there when you no longer need them.
The container sees this directory read-only and the clipboard is read on the
host only when you use the image shortcut or run clipboard image import.
Set `CODEX_IMAGE_PASTE=0` when launching to disable the host clipboard shortcuts.

### Resume a chat

Each folder keeps its own saved chats across container runs. Use the session
picker to reopen a chat, or resume the most recent one:

```sh
./run.sh ./project resume
./run.sh ./project resume --last
```

A normal launch starts a new chat. You can also enter `/resume` in the Codex
TUI to open the picker.

On the host, chat transcripts are stored in
`$HOME/.local/state/codex-sandbox/workspaces/<folder-hash>/sessions/` by
default. Archived chats are in `archived_sessions/` next to `sessions/`.
If `XDG_STATE_HOME` is set to a non-empty value, it replaces
`$HOME/.local/state`.

To print the exact history directory for a project, replace `./project` with
your folder:

```bash
project="$(cd -- ./project && pwd -P)" &&
hash="$(printf '%s' "$project" | sha256sum)" &&
printf '%s\n' "${XDG_STATE_HOME:-$HOME/.local/state}/codex-sandbox/workspaces/${hash%% *}"
```

The folder hash is the SHA-256 of its resolved absolute path. Relative paths
and symlinks to the same folder share history. Moving or renaming the folder
changes its history key. Chats from already removed containers were stored in
temporary memory and cannot be recovered by this change.

### Launcher options

Override the default credential path for one invocation with `--env-file`:

```sh
./run.sh --env-file /another/private/codex.env ./project
```

You can also set `CODEX_ENV_FILE` in your shell. The precedence order is
`--env-file`, `CODEX_ENV_FILE`, then the default path above.

The workspace is mounted read-write by default. To inspect without allowing
host-file changes:

```sh
CODEX_WORKSPACE_MODE=ro ./run.sh ./project
```

Force a rebuild or select another Codex release:

```sh
CODEX_REBUILD=1 ./run.sh ./project
CODEX_REBUILD=1 CODEX_VERSION=0.171.0 ./run.sh ./project
```

To remove the local image:

```sh
docker image rm codex-sandbox:local
```

## Isolation model

The launcher:

- uses `compose.yaml` as the auditable source of container runtime settings;
- bind-mounts the selected workspace, its dedicated session store, and a
  read-only directory of explicitly staged attachments;
- rejects `/` as a workspace to prevent accidentally exposing the whole host;
- runs as the invoking host UID/GID, not root;
- uses a read-only container root filesystem and ephemeral home and `/tmp`;
- drops all Linux capabilities, enables `no-new-privileges`, and limits PIDs;
- does not mount the Docker socket, host home directory, or credential file;
- leaves outbound networking enabled because Codex must reach OpenAI.

Codex runs with `--sandbox danger-full-access` **inside the container only**.
This avoids weakening Docker with the unconfined seccomp/AppArmor settings and
extra capabilities required to run Bubblewrap inside Docker. It also runs with
`--no-daemon`: containers are disposable, so a background server cannot be
reused, and its package is larger than the intentionally small home tmpfs.

This design isolates host files, but it cannot hide the active API credential
from malicious code that already executes as the Codex user. In particular,
the ephemeral `~/.codex/auth.json` must be readable by Codex and is therefore
also readable by commands Codex launches. Docker administrators can also
inspect a running container's configured environment. Do not use an untrusted
workspace with a high-value key; use a restricted, low-limit project key and
rotate it regularly. A trusted credential proxy is required if the sandbox
must never receive the real key.
