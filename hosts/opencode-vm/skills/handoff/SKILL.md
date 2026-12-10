---
name: Handoff
description: Put session artifacts into a human-readable session folder and keep the TUI title, folder name, and paths in sync. Use at the start of a session and whenever you create deliverables in the handoff share.
---

# Handoff

## What this skill owns

- one session folder per OpenCode session;
- the TUI title and the folder name are the same string;
- `SESSION.md` maps the stable `OPENCODE_SESSION_ID` to that folder;
- incoming files in `inbox/` are moved into the session's `inputs/`;
- the session folder path is the same on the host and in the VM.

The agent should not invent paths or run the individual steps by hand. Run the
script and use the path it prints.

## Root

The handoff root is `/home/fkngoose/Opencode/handoff`, the same absolute path
on the host and in the VM. Set `HANDOFF_ROOT` to override.

## Workflow

At the start of a session, before writing deliverables:

```sh
bash scripts/handoff.sh init --title "short human title"
```

The script:

1. normalizes the title to `YYYY-MM-DD-<slug>`;
2. finds an existing folder by `OPENCODE_SESSION_ID` in `SESSION.md`;
3. renames that folder and the TUI title if the title changed;
4. creates the folder and `SESSION.md` when there is no match;
5. moves everything from `<root>/inbox/` into `<folder>/inputs/`;
6. prints the session folder path.

Use the printed path for every deliverable. Do not create a second folder for
the same session.

If files arrive after the session started:

```sh
bash scripts/handoff.sh inbox
```

To find the current folder again:

```sh
bash scripts/handoff.sh path
```

## Rules

- One session, one folder. The folder name is exactly the TUI title.
- `SESSION.md` is the lookup key. Do not delete it.
- Do not write into the handoff root directly; only `inbox/` and
  `sessions/<title>/`.
- Input files live in `<folder>/inputs/`. Deliverables live in the session
  folder next to `SESSION.md`.
- If a session has independent deliverables, use subdirectories inside its
  folder.
- Do not edit or move another session's folder.
- Subagents use the parent session's folder when the parent passes one;
  otherwise they run `init` with their own `OPENCODE_SESSION_ID`.

## Apply sequences

`~/Opencode/handoff` and `~/Opencode/ro` use the same absolute paths in the VM
and on the host.

A patch apply sequence looks like this:

```sh
cd ~/nixos-config
git apply --check ~/Opencode/handoff/sessions/<title>/<patch>.patch
git apply ~/Opencode/handoff/sessions/<title>/<patch>.patch
```

Add `sudo nixos-rebuild switch` only when the user asks to deploy. Do not add
backups, commits, pushes, or service restarts unless requested.
