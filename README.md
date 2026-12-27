# claude-sessions-mcp

An MCP server for creating and driving Claude Code sessions inside a **running**
Remote Control server, over the REST API the bridge itself uses.

An agent can call in a colleague that is not running yet, hand it a prompt, and
have it start working — as a session that belongs to the project's server, with
its worker under that server, visible in claude.ai and reachable from the other
sessions on the machine. The same tools let you survey and steer every agent
running there from a session opened on a phone.

Runs as a single process per machine (streamable-HTTP on `127.0.0.1`), not as a
stdio subprocess per session.

See [the design](docs/superpowers/specs/2026-09-18-claude-sessions-mcp-design.md)
for the verified API surface, how bridge servers are discovered without any
host-specific configuration, the tools, and the safety rails around spawning
agents.

Also here, and usable without the server: [a systemd unit](#running-the-bridges-under-systemd)
that keeps one Remote Control server per project running.

## Usage

### Build

```bash
npm install
npm run build
```

### Install as a systemd user service

Copy the unit into your systemd user directory and adjust the two paths to
where you checked out this repository:

```bash
cp deploy/claude-sessions-mcp.service ~/.config/systemd/user/
```

Edit `WorkingDirectory=` and `ExecStart=` in the copied unit if the repository
does not live directly under your home directory (the shipped unit assumes
`~/claude-sessions-mcp`). Then enable and start it:

```bash
systemctl --user enable --now claude-sessions-mcp
```

### Register it with Claude Code

```bash
claude mcp add --transport http --scope user sessions http://127.0.0.1:8765/mcp
```

### Environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `HOST` | `127.0.0.1` | Interface to bind. Only `127.0.0.1`, `localhost` and `::1` are accepted — the server spawns agents, so it refuses to start on any other address. Requests carrying a foreign `Host` header are rejected as well. |
| `PORT` | `8765` | Port the server listens on (loopback only). |
| `CLAUDE_SESSIONS_MCP_MAX_SPAWNED` | `6` | Ceiling on sessions this server may have spawned and left active per bridge. |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | Where Claude Code keeps its config, including bridge pointer files. |
| `CLAUDE_CREDENTIALS_PATH` | `<CLAUDE_CONFIG_DIR>/.credentials.json` | Path to the claude.ai OAuth credentials file. |
| `CLAUDE_SESSIONS_TASK_TAG` | `role:scheduled-task` | Tag of the sessions `claude-sessions run` starts. Read by the CLI, so set it where the CLI runs. |
| `CLAUDE_SESSIONS_TASK_TITLE` | `Scheduled task · {task}` | Title of those sessions; `{task}` is replaced with the task's name. Read by the CLI. |

### Requirements

Node.js 22 or newer (the code is ESM and uses ES2023 library features).

Linux only — bridge discovery reads `/proc` to find running Remote Control
servers and their workers. The server must run as the same user as the
bridges it talks to: it reads their process table and the shared credentials
file, both of which are only visible to that user.

The one piece of state the server keeps is its spawn registry: an empty file
per session it has spawned, under `$XDG_STATE_HOME/claude-sessions-mcp/spawned/sessions`
(override the directory with `CLAUDE_SESSIONS_MCP_STATE_DIR`). The spawn
ceiling is counted from it with one status lookup per entry; archived and
deleted sessions are dropped as they are found. It replaces counting by paging
the whole session list, which holds every archived session too and outgrew
the page cap once the history passed 2000 sessions. On first use the registry
is seeded once from the full list. The MCP server and the CLI share it, and a
file per entry keeps their concurrent writes from losing one another's.

Nothing else persists between calls. `wait_for_idle` holds an event stream
open for the duration of that one call, and alongside it polls the session's
status, because archiving a session cuts its turn short without emitting
anything on the stream. Both end with the call: nothing is subscribed or
watched between calls.

### After a bridge restart

A stopped bridge does not release the work leases of its sessions. When it
comes back, it re-queues only the one session its pointer file names; every
other session stays without a worker until the old lease expires (about six
minutes, measured on CLI 2.1.284) **and** a client re-opens it. A user message
alone never gets it a worker. In the claude.ai client this looks like
"Remote Control disconnected" for a bridge that is in fact up.

`claude-sessions reattach <instance>` hands the bridge back every live session
of its environment that has no worker, through the same
`/v1/environments/<env>/bridge/reconnect` call the bridge makes for its own
anchor, which does not wait for the lease. It waits up to a minute for the
bridge to show up, so it can run as an `ExecStartPost=` of the unit that runs
the bridge (the [unit below](#running-the-bridges-under-systemd) has it):

```ini
ExecStartPost=-/path/to/claude-sessions reattach %i
```

It prints a JSON report (`reattached`, `failed`) and exits non-zero only when
the bridge never appeared. `send_message` does the same for the one session it
writes to, when that session has no worker (`reattached: true` in its result).

### Checking whether a session can be reached

`session_status` looks one session up and sends nothing. It reports `state`
(`active`, `archived` or `deleted`; an id that never existed looks deleted),
`worker`, `turn` (the session's status bucket as the API gives it) and
`can_receive`, which is true for every active session: `send_message` wakes one
that has no worker.

`send_message` to an archived or deleted session fails and says that the message
was not delivered. `delivered: true` means the server accepted the message, not
that the session read it: it may be archived before its next turn.

### Switching a session's model

`set_model` changes the model of a live session, effective from its next turn.
It sends the `set_model` control request the Claude apps send: `/model` posted
as a message reaches the session as plain text and does nothing. No turn is
started, and success is reported only once the session's worker confirms, so an
unknown model or a session without a worker is an error. The first turn on the
new model reads the whole conversation without the prompt cache.

### Scheduled task runs

`claude-sessions run <instance>--<task>` runs one task from the project's
`.claude/background/tasks.json`: it spawns a session tagged
`role:scheduled-task` on that bridge, waits for its turn to end (`timeout_min`,
default 60), archives it, prints a JSON report and exits non-zero on failure.
`model` picks the session's model; without it the bridge's default applies.
The tag and the title are settings (`CLAUDE_SESSIONS_TASK_TAG`,
`CLAUDE_SESSIONS_TASK_TITLE`), for hooks that treat such sessions differently.
In a systemd unit, quote a title with spaces:
`Environment="CLAUDE_SESSIONS_TASK_TITLE=Night shift · {task}"`.

A task can declare a `precheck`, a shell command run in the project directory
(with `WORKDIR` set) before anything is spawned. Its stdout lists the work
there is. The run is skipped (`outcome: "skipped"`, exit 0) when that output is
empty, or identical to what it was at the last successful run; state lives in
`$XDG_STATE_HOME/claude-sessions-mcp/tasks/<instance>--<task>.json`, written
only after a successful run, so failed work is retried on the next firing. A precheck that
exits non-zero, or runs over 60 s, lets the task run as if it had none.
`precheck_max_skip_h` forces a run when that many hours passed since the last
real one, as a guard against a precheck that wrongly reports no work.

```json
"alert-watch": {
  "cron": "*/30 * * * *", "prompt_file": "alert-watch.md",
  "model": "claude-haiku-4-5",
  "precheck": ".claude/background/alert-watch-precheck.sh",
  "precheck_max_skip_h": 24
}
```

### Dispatchers

`claude-sessions dispatch <instance> <title>` starts a session tagged
`role:dispatcher` with the prompt from stdin, prints its id and returns at once.
It is meant for a service that receives requests and needs a session to decide
who takes each one; the tag lets hooks tell such a session from a worker. The
`spawn_session` tool does not take tags, so a session cannot give another one a
role.

### Safety rails

- `permission_mode` accepts `auto`, `acceptEdits`, `plan`, `manual` or
  `dontAsk` only. `bypassPermissions` is refused outright, never downgraded.
- Sessions can be spawned only in bridges discovered on this machine, never in
  a raw environment id.
- `CLAUDE_SESSIONS_MCP_MAX_SPAWNED` bounds how many active sessions this server
  may have created per bridge; if that count cannot be established completely,
  the spawn is refused rather than allowed.
- Every created session is tagged `mcp:claude-sessions-mcp` and
  `spawned-by:<caller>`.

## Running the bridges under systemd

Everything above needs a running Remote Control server ("bridge") per project.
`bridge/` holds a systemd user unit for them, `claude-rc@<name>.service`, and the
scripts it uses. `claude remote-control` on its own has failure modes that
`Restart=on-failure` does not see; the unit handles these:

- **A wedged server.** After a network flap a server can stay alive, silent and
  disconnected for good. `rc-heartbeat-guard` reads its output and stops it
  after `RC_SILENCE_LIMIT` seconds of silence with a session attached; systemd
  starts it again.
- **A long outage.** After 12 minutes offline the server exits with status 0 and
  drops its environment, so its link and sessions are lost. The guard restarts it
  before that, which keeps the environment.
- **A flooded journal.** The banner is repainted every second; only lines that
  changed reach the journal, plus the whole banner once an hour.
- **Leftover anchor sessions.** The session a server creates for itself on a
  first start is archived by `rc-anchor-archive`; the environment stays.
- **Sessions without a worker after a restart.** `claude-sessions reattach` hands
  them back.

The measurements behind each of these are in the comments of the files.

### Install

Before the first bridge:

- Linux with systemd, `jq`, `pgrep` and `python3`, and Claude Code at
  `~/.local/bin/claude`.
- **Sign in to Claude Code, and run `claude remote-control` once by hand** as the user the bridges
  will run as. It asks for confirmation the first time, and under systemd nobody
  can answer.
- **`node` on the `PATH` of the systemd user manager**, which is not the `PATH` of
  your shell: a node from nvm, fnm or the like is usually missing there. The
  bridge itself starts without it, but `claude-sessions` does not, so leftover
  anchors stay and sessions get no worker after a restart. Look with
  `systemctl --user show-environment | grep ^PATH=`; to add a directory:

  ```bash
  mkdir -p ~/.config/environment.d
  echo "PATH=$(dirname "$(command -v node)"):\$PATH" > ~/.config/environment.d/50-node.conf
  systemctl --user daemon-reload
  ```

  With a version manager that directory carries the version, so repeat this when
  you change it. `bridge/install.sh` prints a note if node is not found.

Then build this repository's CLI, link it next to Claude Code and install the unit:

```bash
npm install && npm run build
ln -s "$PWD/dist/cli.js" ~/.local/bin/claude-sessions
bridge/install.sh            # --dry-run shows what it would do
loginctl enable-linger       # to keep bridges running while you are logged out
```

The installer puts the unit into `~/.config/systemd/user`, the scripts into
`~/.local/bin` and the skill `new-project` into `~/.claude/skills`, and runs
`daemon-reload`. It never enables, starts or restarts
anything. A file it did not write itself and that differs is copied to
`<file>.bak-<time>` first.

The settings of each bridge live in `rc-<name>.env`, by default in
`~/.config/claude-rc`. `--env-dir DIR` picks another directory. It is written into
the installed unit, and `claude-rc-init` reads it from there, so change it with
the installer and not with a drop-in.

To install for another user from a script, run
`bridge/install.sh --dest-home <their home>` as that user; run as root, it leaves
root-owned files behind that you have to `chown`. `systemctl` is not called then.
Write an `--env-dir` inside that home out in full, or as `'%h/...'`: your shell
expands `~` to your own home.

### Add a project

Ask Claude in any project on this machine: "start a new project for ...", or
"connect this folder". The skill `new-project`, which the installer has put into
`~/.claude/skills`, tells it what to do: it makes the directory, starts the bridge
and gives you the link, and asks before it trusts a directory that has something
in it. By hand:

```bash
claude-rc-init ~/src/my_app             # instance "my-app"
claude-rc-init ~/src/my_app --trust     # if Claude Code does not trust it yet
```

This writes the env file, enables and starts `claude-rc@my-app`, and prints the
link to the environment. `--help` lists the options. Run one server per
directory: two archive each other's sessions.

To write the settings of an instance anew, use `--force`. The old file is kept as
`rc-<name>.env.bak-<time>`, and a running bridge is not restarted.

| Setting | Default | Meaning |
| --- | --- | --- |
| `WORKDIR` | required | The project directory, absolute. |
| `RC_SPAWN` | `same-dir` | `same-dir` or `worktree` (needs a git repository). |
| `RC_CAPACITY` | `8` | Sessions at a time, scheduled task runs included. |
| `RC_TRUST_WORKDIR` | `0` | `1` lets the unit mark `WORKDIR` as trusted, see below. |
| `CLAUDE_CONFIG_DIR` | unset | Where Claude Code keeps its config and login, absolute. `claude-rc-init` writes it if it is set in your shell, which the unit does not see. |
| `RC_SILENCE_LIMIT` | `300` | Seconds of silence, with a session attached, after which the server counts as wedged. |
| `RC_OUTAGE_LIMIT` | `600` | Seconds offline after which the server is restarted. Keep it below 720. |
| `RC_KEYFRAME_EVERY` | `3600` | Seconds between full banners in the journal. |

The two limits are whole numbers of seconds from 1 up, without a unit;
`RC_KEYFRAME_EVERY` may also be `0`, for a full banner at every repaint. With any
other value (`0`, `5m`, `300s`, empty) the guard uses the default and says so in
the journal. Neither check can be switched off; to all but disable the one for
silence, set it to `999999999`, the largest value taken.

An edited env file takes effect at the next restart of the bridge.

### Trust

Claude Code asks once per directory whether you trust it, and
`claude remote-control` refuses to serve a directory that is not trusted.

**Trusting a directory lets it run code as you.** Claude Code then loads the
directory's `.claude/`: settings, hooks, MCP servers, skills and agents. Hooks
and MCP servers are commands that start without another question. Trust covers
everything beneath the directory too, and it is recorded in Claude Code's own
config, so it holds for every later session there and not only for the bridge.

So the unit does not grant it unasked:

- A directory that is trusted already starts, with or without the setting.
- With `RC_TRUST_WORKDIR=1` (what `claude-rc-init --trust` writes) the unit marks
  `WORKDIR` as trusted in place of the dialog. Read the directory's `.claude/`
  before you set it. Removing the line later does not take the trust back.
- Otherwise the start fails at once, and the journal says what to do: run
  `claude` there once and accept the dialog, or give the consent above. systemd
  keeps retrying every 10 s, so the bridge comes up by itself after that;
  `systemctl --user stop claude-rc@<name>` ends the retries. `claude-rc-init`
  checks beforehand and refuses without writing anything.

### Restarts

A restart, by you or by the guard, **kills the workers of all sessions of that
bridge**, and a turn in progress is cut short. The sessions themselves survive:
the environment and its link stay the same, and `reattach` hands every live
session back to the new server, so that it gets a worker again.

`systemctl --user stop` stops a bridge for good; any other exit is followed by a
new start after 10 s.

### Upgrading, or taking over an existing unit

Coming from 0.5.2 or earlier, or from a `claude-rc@.service` of your own:

1. **Set the task labels first, if anything depends on them.** The default tag and
   title of `claude-sessions run` are now `role:scheduled-task` and
   `Scheduled task · {task}`. `CLAUDE_SESSIONS_TASK_TAG` and
   `CLAUDE_SESSIONS_TASK_TITLE`, set where the CLI runs (the unit of your scheduled
   tasks), keep the old ones. To see what they were:

   ```bash
   git show v0.5.2:src/run.ts | grep -E 'role:|title:|caller:'   # write ${task} as {task}
   ```

   These sessions are also tagged `spawned-by:scheduled-task` now. There is no
   setting for that one, so adjust whatever filters by the old value.
2. **Copy the precheck state**, or a task with a `precheck` may run once more than
   needed. It moved to `claude-sessions-mcp/tasks` under `$XDG_STATE_HOME`
   (`~/.local/state`); `git show v0.5.2:src/cli.ts | grep XDG_STATE_HOME` names the
   old directory. The files keep their names.
3. **Only then build.** If `~/.local/bin/claude-sessions` is a link into this
   checkout, `npm run build` switches it at once, for the next scheduled task too.
4. **Check trust.** This unit does not mark `WORKDIR` as trusted by itself, which
   yours may have done. Directories trusted before stay so. For the others see
   [Trust](#trust); `claude-trust --check <dir>` tells.
5. **Run `bridge/install.sh`.** It reads the env directory from the installed unit
   and keeps it, and leaves a copy of every file it did not write. If it cannot
   tell the directory, it stops and asks for `--env-dir`.
6. **Restart the bridges when their sessions are idle.** Until then they run the
   old version.

### Update and uninstall

To update, pull, run `npm install && npm run build` and `bridge/install.sh`
again. The env directory is kept unless you name another one; if you do, move the
env files yourself. Running bridges go on with the old version until their next
restart, including one by the guard. Restart them when their sessions are idle.

To uninstall, for every instance `systemctl --user disable --now claude-rc@<name>`,
then delete `~/.config/systemd/user/claude-rc@.service`; `claude-rc-init`,
`claude-trust`, `rc-heartbeat-guard` and `rc-anchor-archive` in `~/.local/bin`;
`~/.local/state/claude-rc`; and the env files. Finish with
`systemctl --user daemon-reload`. Directories stay trusted; that is recorded in
`~/.claude.json` as `hasTrustDialogAccepted`. The empty
`~/.claude.json.claude-trust.lock` can go too.

## Releasing

The version lives in one place, `package.json`; the server reports it in the
MCP handshake, and a test asserts the two agree.

```
npm run release -- patch | minor | major | X.Y.Z
```

The script refuses a dirty tree or a branch other than `master`, checks that
the target tag is free and that `origin` is not ahead, runs the build and the
tests, then bumps the version, commits and tags `vX.Y.Z`. Pushing is left to
you — it prints the command.

Pushing the tag opens a **draft** release with generated notes
(`.github/workflows/release-draft.yml`); edit it into something worth reading
and publish it by hand. Nothing else reacts to a tag: there is no build to
trigger and nothing to deploy.

Every push and pull request runs the build, the test suite (`npm test`) and the
shell tests of `bridge/` (`npm run test:bridge`); see `.github/workflows/ci.yml`.

Inside Claude Code, `/build [patch|minor|major|X.Y.Z]` walks the whole cycle:
release script, tag push, both workflows, the draft notes, and a restart of the
local service if one is installed. It stops short of publishing the release.

## License

MIT — see [LICENSE](LICENSE).
