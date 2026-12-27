---
name: new-project
description: Create a new project on this machine and connect it to Remote Control, so that sessions can be started in it from claude.ai and the Claude app; also connect an existing folder, list the connected projects, find out why one is offline, or disconnect one. Use when the user asks for a new project, a new folder to work in, or a bridge - "new project", "start a project for", "connect this folder", "I do not see my project in the app", "заведи новый проект", "создай проект", "подключи папку", "neues Projekt anlegen".
---

# A project with its own bridge

Answer the user in the language they write in.

A project is a directory. A *bridge* is a systemd user unit, `claude-rc@<name>`, that serves it: with
it the project appears on claude.ai/code and in the Claude app, and sessions can be started there. One
bridge per directory. `~/.local/bin/claude-rc-init --help` lists every option.

## Before you begin

- Look at what is there: `systemctl --user list-units 'claude-rc@*' --no-pager`. The settings of each
  are in `rc-<name>.env`, in the directory that `systemctl --user cat claude-rc@x | grep ^EnvironmentFile=` names.
- Put a new project beside the present ones: the parent directory of their `WORKDIR=`. If they disagree, or
  there are none, ask.
- You need a name. Take the user's, in Latin letters, digits and dashes, lower case. Ask only if the
  request gives you nothing to go by.

## A new, empty project

```bash
mkdir <parent>/<name>       # without -p: a directory that is there already is the next case
~/.local/bin/claude-rc-init <parent>/<name> --trust
```

`--trust` is right here: the user has asked for this directory and there is nothing in it yet.

Then, in the new directory, a short `CLAUDE.md`: what the project is for, in the user's words, and what they
have already decided. Every later session reads it first, and none of them knows this conversation. If there is
to be code or anything worth a history, also `git init`.

## A directory that has something in it, or a cloned repository

`--trust` lets the directory run commands as the user: hooks, MCP servers and settings in its `.claude/` and `.mcp.json`
start without another question, in every later session there. So first run it **without**:

```bash
~/.local/bin/claude-rc-init <directory>
```

If it refuses because the directory is not trusted, read its `.claude/` and `.mcp.json`, tell the user in plain words what would run,
or that there is nothing, and repeat with `--trust` only after a yes.

## Check, and tell the user

```bash
systemctl --user is-active claude-rc@<name>
journalctl --user -u claude-rc@<name> -n 30 --no-pager
```

It is up when the unit is `active` and the journal shows an address with `environment=env_...`; that takes some
seconds. Give the user that link and the name under which the project appears in the app. This session
stays in its own project: work on the new one belongs into a session started there.

## If it does not come up

- **not trusted:** see above. **got no answer / Enable Remote Control:** the user has to run
  `claude remote-control` once in a terminal and say yes.
- **the login has ended:** the user runs `claude auth login` in a terminal; the bridge comes back by itself.
- **already serves this directory:** there is a bridge already; look at that one instead of making a second.
- Anything else: quote the journal to the user. Do not edit the unit, and do not write one of your own.

## Disconnect a project

Only when the user asks for it, and look first whether sessions are at work there: stopping the bridge ends them.
`systemctl --user disable --now claude-rc@<name>`. The files of the project stay. To make it permanent, also move
its `rc-<name>.env` aside. Delete a project's directory only if the user has asked for exactly that.

Restarting a bridge, too, cuts off whatever its sessions are doing: ask before you restart one, above all the one this
session runs in.
