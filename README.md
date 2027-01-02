<h1 align="center">Anderton</h1>

<p align="center"><b>One Claude Code or Codex session that runs all the others.</b></p>

<p align="center">
It starts real worker sessions, keeps track of every one, reviews what they build,<br>
and is the one session that deploys.
</p>

<p align="center">
  <a href="https://github.com/davekim917/agent-anderton/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/davekim917/agent-anderton/actions/workflows/ci.yml/badge.svg"></a>
  <img alt="Claude Code plugin" src="https://img.shields.io/badge/Claude%20Code-plugin-d97757">
  <img alt="macOS and Linux" src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/flow-dark.svg">
  <img src="assets/flow.svg" width="100%" alt="You talk to one session, the Anderton. It watches your other sessions, starts a worker session for each task, and is the only session that ships to production. Every worker's brief tells it to report to Anderton by name and not to deploy.">
</picture>

## Why

Claude Code handles one task per session well. Run several on one repo and the coordination falls
to you: which session is sitting on a permission prompt, which one already opened its PR, which one
is about to deploy something nobody reviewed.

Anderton hands that job to a Claude Code or Codex session in your repository. Invoke
`/anderton` in Claude Code or `$agent-anderton:anderton` in Codex.

## What it does

- **Starts full worker sessions.** Each task gets a full Claude Code or Codex session in its own git
  worktree, started from `origin/HEAD`. It loads your user settings and the repo's committed config
  (CLAUDE.md, skills, hooks, plugins) and shares the repo's auto memory. Inside
  [herdr](https://herdr.dev) or tmux it opens in a tab you can watch and type into. New worker
  launches require one of those multiplexers.
- **Receives milestones and blockers.** Workers report a result, a question, a blocker or an answer.
  Claude workers reporting to Claude use SendMessage. Codex workers and Claude workers
  reporting to Codex use their final replies, which the watch reads from the native runtime.
  You can open either worker's tab to see its work.
- **Shows you what's waiting on you.** Before every status report it lists the sessions in the repo
  that have stopped for a person: a finished reply, a permission prompt, a multiple-choice question,
  a tool call stuck for over a minute, a blocked background session. Its own workers report to it
  instead, unless one is stuck on a prompt and can't.
- **Reviews before anything deploys.** Each change gets three questions: is it the right thing to
  build, is it built right ([the engineering bar](skills/anderton/references/good-code.md)), and,
  for data work, are the numbers right. It treats passing tests and a bot review as evidence to
  weigh, not as the decision. Work that falls short goes back to the session that wrote it, with the file, the defect
  and the check that proves the fix.
- **Follows your merge policy.** Who merges, what review a change needs and what needs your OK come from
  your repo's instructions and your own global ones. If they don't say, it asks you once, offers to write
  the answers down, and until you answer it stops at an open PR.
- **Owns deploys.** Workers stop at a PR, or a merge if their brief lets them merge, and report. The
  Anderton deploys using your repo's own steps, and asks you before any restart. A merge that
  deploys on its own counts as a deploy.
- **Turns repeat mistakes into checks.** When the same mistake happens twice, the fix becomes a
  check rather than another instruction. It prefers, in order: a design that can't express the
  mistake, a type, a CI rule, a test, and a written rule only as a last resort. Each new check must fail on the
  original mistake.
- **Cleans up.** Retiring a worker stops its session, closes its tab and removes its worktree. A
  worktree with uncommitted or unpushed work is kept; gitignored files are not.

The scripts enforce one deploying Anderton per repo and do the starting, listing and cleanup. Reviewing,
routing and deploying are instructions the Anderton follows, not a sandbox.

## Quick start

Install the plugin:

```
/plugin marketplace add davekim917/agent-anderton
/plugin install agent-anderton@agent-anderton
```

Installed before the rename, as `anderton@anderton`? Run the two lines above, then
`/plugin disable anderton@anderton`, and restart your running sessions. Only then run
`/plugin uninstall anderton@anderton` and `/plugin marketplace remove anderton`, since running
sessions load their hooks from the old install. The role and worker records in `~/.claude/anderton/`
carry over.

Run Claude Code inside [herdr](https://herdr.dev) or tmux to launch workers. Each worker opens
in a tab or window you can watch and type into.

In the session you want in charge, give it a name (workers report to it by name), then start it:

```
/rename anderton
/anderton
```

Then tell it what you want done:

> Add CSV export to the reports page, and find out why the nightly import is slow. Report back
> before changing the import.

It writes a brief for each task and starts a worker for each. From then on the workers ask the
Anderton, not you. It answers what it can, brings you the decisions that are yours, reviews each
PR, and merges and deploys what passes as far as your merge policy allows.

**Requirements:** Claude Code with `claude agents`, built and
tested on 2.1.312, and support for `--session-id`; `git`, `jq`, `gh`, and Python 3 (`python3`, which reads reports for the
send hook, the sweeps and retirement; `claim.sh`, `spawn.sh` and the launchers refuse to start without it);
and herdr or tmux. It runs on Linux and on macOS,
including macOS's stock bash 3.2.

### Open a Codex Anderton

Install from a local checkout of this plugin into the Codex home you use for the role:

```sh
codex plugin marketplace add /path/to/agent-anderton
codex plugin add agent-anderton@agent-anderton
```

With the local Codex daemon running, open `skills/anderton/scripts/codex-anderton.sh`
from a herdr or tmux pane in the repository and invoke `$agent-anderton:anderton`.
The launcher titles the pane with the thread's id, which is how `spawn.sh` finds the pane
to open that thread's workers beside, and gives its tool shells the pane's context. A Codex
opened another way shows the id only when its home's `config.toml` has `"thread-id"` in `[tui]
terminal_title`, read when Codex starts or resumes. When a Codex claim cannot find its pane, `claim.sh`
prints the line to add and the `codex-anderton.sh resume` command, and changes no file. For a separate Claude profile, set the same `CLAUDE_CONFIG_DIR` Claude
uses before launching Codex. Both coordinators read their claims and worker
records there, under `anderton/`. A custom directory isolates standalone plugin
state. NanoClaw deployment authority comes from `$HOME/.claude/anderton`.

The Codex workflow uses the local thread APIs in Codex CLI 0.171.0 and needs
Python 3. Anderton commands access the control socket, shared registry and worker
worktrees. If the sandbox blocks that access, approve the specific host command
through Codex's approval prompt. The launcher leaves your approval and sandbox
settings alone. The sandbox also blocks the role's handoff store. To let the Anderton update it without an approval each
time, run this once per Codex home (with `CODEX_HOME` set for any but `~/.codex`), then restart Codex:

```sh
skills/anderton/scripts/codex-hooks.sh setup
```

It registers the command guard (below), sets `[features] hooks = true`, and adds the absolute path of
`~/.local/state/anderton` (or `ANDERTON_HANDOFF_DIR`) to `writable_roots` under `[sandbox_workspace_write]` in that home's
`config.toml`, keeping its comments and other settings. It needs Python 3.11 or later. When it cannot edit the file safely
(a symbolic link, invalid TOML, an inline table), or a path holds `..`, it changes nothing and prints the lines to add. A Codex claim prints
the same entry and command while the directory is unlisted or not writable; `claim.sh` never edits `config.toml`. Codex
ignores `[sandbox_workspace_write]` when `default_permissions` names a permission profile, so there that profile needs the
directory. Codex workers open with workspace writes and request Codex's automatic
approval reviewer, which approves or denies their escalations. A command your
managed Codex requirements (`/etc/codex/requirements.toml`) mark `prompt-user`
still needs you; a Codex Anderton directs the operator to the worker pane for
those and for input requests.

The watcher commits a Codex notification after its exact input is visible in a
terminal turn on the claimed thread. A turn the operator interrupted still
retains the notification in its history, so the watcher leaves it there for
the operator to review.

A worker defaults to the provider of the Anderton that starts it, the repository's or a project's. A Codex worker
started that way starts from its Anderton's own home, which an account helper may replace with a fallback account, as
for any new Codex session. Without a role, only a named Claude Code session can start a worker, and only a Claude one;
a Codex or agy session needs a claim for any worker, Claude included. Its default still follows the repository's
Anderton, so where that one runs on Codex or agy it passes `--provider claude`.
Use `--provider claude`, `--provider codex` or `--provider agy` to choose explicitly.
`worker.sh message <name> "<direction>"` appends directions to a Codex worker's
queue in order. A direction that is one word starting with `-` goes after `--`
(`worker.sh message <name> -- -v`); without it, it is refused as a misplaced option. If `message` exits 4, run `worker.sh status <name>` and resend
only when status reports `never arrived` for the direction ID.
`worker.sh` also steers Claude workers from Codex through the Claude worker's
Anderton Stop hook. A Claude session you adopt must already have this plugin
loaded and end a turn to receive those directions. A worker a Claude Anderton
started has no such watcher while it is idle, since its turns ended under that
Anderton: after a take-over, `worker.sh message` types the direction into the
worker's herdr pane instead, only while herdr shows that worker's session there,
idle. A tmux or adopted worker has no recorded pane, so type it in its own pane.
Known limits of that typed direction: herdr reads the pane and then types into it in two calls, so a turn that starts
between them gets the direction while busy, as with the agy watch. And the transcript records typed input as human, so
`retire.sh` holds that worker until `--reviewed-through`. That makes it hold more often, never less. herdr checks the pane's
session and then types into the pane in a separate call, so a `/clear` between the two delivers the direction to the new
session in that pane.

### Open an agy Anderton

Prepare agy as for agy workers (below), then register the skill with agy, from a checkout of this plugin that you keep,
such as the clone Claude Code's marketplace keeps:

```sh
~/.claude/plugins/marketplaces/agent-anderton/skills/anderton/scripts/agy-hooks.sh skill
```

It writes `~/.gemini/config/skills/anderton/SKILL.md`, a short skill that names that checkout's `SKILL.md` and its
scripts by absolute path, since agy shows the model a skill's text but not where it lives. agy sessions started
afterwards list it as `/anderton`, and a pull in that checkout is the update. `agy plugin install` would copy the
scripts under `~/.gemini`, where the guard refuses every command, so they could never run. `skill` refuses a checkout
there and warns about a versioned copy such as Claude's plugin cache, which an update replaces. It refuses to replace
an `anderton` skill it did not write or one another checkout registered, and `skill --remove` removes only its own;
both run under one lock, so two installers cannot both take an empty slot. Once one is registered, `claim.sh` and
`agy-anderton.sh` refuse to run from any other copy of the scripts on disk, judged by the script that actually runs
(through any link) and the scripts it reads, and name the registered one. A registration that cannot be read, or that
`skill` did not write, refuses every copy until you register again.

Start agy in a herdr pane, in the repository, with no permission prompts, and type `/anderton`:

```sh
agy --dangerously-skip-permissions
```

An alias saves typing it, and `agy-yolo --conversation=<id>` then resumes a conversation the same way:

```sh
alias agy-yolo='agy --dangerously-skip-permissions'
```

Under this flag the guard is the gate, as for agy workers. Started plainly, agy runs in its auto mode, whose terminal sandbox runs each
command in a PID namespace of its own and hides herdr's socket. An Anderton there cannot see its pane or the agy
process it runs under, and the sandbox hides most of your home, this checkout included, so `claim.sh` either cannot
start or refuses. Either way `/anderton` stops, claims nothing, and names the relaunch:
`agy --dangerously-skip-permissions --conversation=<id>`, with the id of that conversation, which agy also prints as
it quits. (`--continue` resumes the workspace's most recent conversation, which may be another one.) agy's default mode, the unlabelled one
Shift+Tab reaches, runs commands outside the sandbox but asks before each one it does not auto-approve. There
`/anderton` claims the role, and says once that workers' reports and the watch's messages will wait behind those
prompts, naming the same relaunch. It reads that from the flags agy was started with, so it does not see a mode you
switch to with Shift+Tab afterwards.

Its tool shells carry agy's own variables, not an Anderton's, so the scripts take the identity from the agy process
they run under, found by walking up from the shell: its pid and start time, the checkout at the top of its working
directory, and the herdr pane and socket. Nothing a shell supplies counts: no `ANDERTON_AGY_*` value, nor a Claude Code
or Codex session's variables that leaked in from where agy was started. A command acts as an agy claim's holder only when
it runs under the agy process the claim records, in the claim's pane and socket, so one agy process holds one role. The
role's watch runs beside agy rather than under it; the commands it runs to list and sweep the role's workers read as the
claim, and nothing else it starts acts as the Anderton.

`claim.sh` refuses unless herdr shows that same process, as agy, in that pane and checkout (`herdr pane process-info`,
which herdr 0.9.5 has), and `agy-hooks.sh check` passes against agy's own home, read from the agy process's environment
rather than the shell's `HOME`, and against the workspace roots of every directory from agy's working directory up to
the checkout's top, all of which agy loads hooks from. A workspace root it cannot read refuses the claim. It also refuses
an agy worker's session, by the pane `spawn.sh` recorded for it. The claim records that home and those directories, and
the watch reports a change in any of them. The claim is named `agy-<checkout>`, plus `-<project>` for a named project.
It claims with `claim.sh`, or `claim.sh --project <name>`, as any Anderton does. The role is live while herdr shows that
agy process in that pane, in that checkout, so it survives `/clear`, which starts a new conversation in the same
process, as a Claude Anderton's role does. The claim also records the conversation that agy process has open, read from
the lock agy holds for it in `~/.gemini/antigravity-cli/presence/`, and moves to whatever conversation that lock names
later, at the holder's own turn's end. An agy that resumes that conversation in the same pane (`agy -c`, or
`--conversation=<id>`) after the recorded process ended, from a directory whose workspace hooks the claim checked,
holds the role at once, with its claim id, session id, probe and mailbox, so a notice staged before the resume is
acknowledged once: its turn's end, its inbox listener or `claim.sh` moves the claim to the new process, under the
repository lock, and starts its watch again. Until then its inbox listener has not started, and what is sent to it
waits. A turn's end also starts the
holder's watch again when it has ended. It is free once herdr says the pane is
gone or shows any other process there, or agy was quit and relaunched there on another conversation, or on one whose
lock cannot be read. A claim made before this version records no conversation, so a resume frees it until it is
claimed again. An answer from herdr that is incomplete or that it cannot read is no evidence either
way: the role stays held and its watch keeps running. After an update of these scripts, an agy Anderton's running watch
cannot list its workers: run `claim.sh` again, which replaces it, and `waiting.sh` says so until then.

`skills/anderton/scripts/agy-anderton.sh --name <name>` still opens an agy Anderton the earlier way. It names the role,
starts agy without prompts on a prompt that points it at `SKILL.md`, and leaves the identity to agy's process as
above.

agy's hooks run synchronously at a turn's end and cannot wake an idle conversation, so `claim.sh` starts the role's
watch in the background. The watch runs as long as the role and tells the Anderton what Claude's watch would: blocked
sessions, probe news, peer messages and worker reports, the same ways a Codex Anderton hears them. The claim also records
what agy loads hooks, plugins and agents from for the repository, and the watch tells the Anderton once when any of it
changes.

Nothing is typed into an agy Anderton's pane: the input box is yours. The watch stages each message as a notice with
an id of its own, and the Anderton's inbox listener offers it: `watch.sh --agy-listen <claim>`, which `claim.sh`
tells the agy to run as one of its own background tasks, with `IsDaemon` set. The listener waits for a staged notice,
prints it and ends, and agy hands a finished background task's output to the conversation, waking it if it is idle,
without touching the input box. Its output ends with the command that starts the next listener, carrying
`--ack <id>`; a listener started with that id is the receipt, since only an agy that read the output has it, and only
then does the watch commit the notice (the peer message leaves the mailbox, and block and probe bookmarks advance).
A listener that finds a notice offered by one that has ended, with no receipt, offers it again: a cancelled background
task wakes no one. A listener started in a conversation that `/clear` has since replaced, or for a claim since taken
over, offers nothing new, though one already past its checks when the take-over came can still print a duplicate.
Each listener registers in a file of its own and takes no lock.

At the end of each turn, agy's Stop hook (`watch.sh --agy-stop`, which `agy-hooks.sh register` installs) checks
whether a listener is registered for the conversation; if none is, it keeps the turn going with the command that starts
one, once per turn (at the turn's first stop only, so an agent that does not start one cannot loop). Where the role's
state cannot be written, a listener could not register: the listener says so once, and the hook stops asking. So while no listener runs, notices wait in their sources, the mailbox and the unmoved
bookmarks, and an idle agy with a dead listener hears them at the end of its next turn. Delivery is at least once: a
notice is never lost, and can be shown twice, as when a listener is started without the id. A take-over commits nothing
a holder staged, so the successor's watch, of any provider, tells the successor again from the sources. A probe must
therefore print an item again until its bookmark moves past it, as the probe contract already says.

Verified with agy 1.5.21: a background task's output wakes an idle conversation, with or without `IsDaemon`, and text
left in the input box is kept; a cancelled background task wakes no one; a `Stop` hook's `continue` reason reaches
the model as a system message. agy tells a conversation idle for 30 minutes with background work still running that it
is; with the listener marked `IsDaemon` no such notice came in an hour's idle test.

Workers start from it with `spawn.sh` as from any Anderton. Its default provider is agy, as every Anderton's own
provider is the default for its workers. A Claude worker under it starts in the permission mode your Claude settings give a new
session, and reports in its final replies, as under a Codex Anderton. A Claude worker it inherits, which still reports with `SendMessage`, has
that send held and read from its transcript, as a Codex Anderton reads one. Known limit: a final reply that restates
that milestone in other words can be reported twice after a take-over, by a Codex Anderton too; only a reply with the
same text is dropped.

Like any Anderton, an agy Anderton holds its repository's role, or a named project's with `--project`.

### Prepare agy workers

`spawn.sh --provider agy` starts an agy (Antigravity CLI) worker in its own worktree, in a herdr tab, the way Claude and
Codex workers start. It runs the `agy` on your PATH with your own environment, so it pushes and opens PRs with your
normal `gh` login. agy's guard hook, from your bootstrap checkout, gates every tool call it makes. Three steps, once:

1. **Install agy** the way its README says. It installs to `~/.local/bin/agy` and updates itself:

   ```sh
   curl -fsSL https://antigravity.google/cli/install.sh | bash
   ```

   Run `agy` once, sign in and accept its terms, so it sets up `~/.gemini/config`.
2. **Optionally, install herdr's agy integration:** `herdr integration install antigravity-cli`. It adds a
   `herdr` entry to `~/.gemini/config/hooks.json` that tells herdr each agy pane's session, so later steps act
   only on the session `spawn.sh` started. Without it they act on the agy herdr shows in the worker's pane and
   worktree. Install it before step 3: herdr cannot write the read-only file step 3 leaves. If you install it
   afterwards, run `chmod u+w ~/.gemini/config/hooks.json` first, then repeat step 3.
3. **Register the guard:**

   ```sh
   skills/anderton/scripts/agy-hooks.sh register --guard /path/to/bootstrap
   ```

   It writes a `PreToolUse` entry that runs that checkout's
   `plugins/workflow-agents/hooks/agy-guard.sh` in place, as Claude Code runs the checkout's guard hooks, with a
   3660-second timeout, above the guard supervisor's own deadline. The entry points the guard at the checkout's
   `merge-scope.local.json` and `response-secrets.local.json`, and leaves the dev and lab scopes empty. It keeps
   herdr's entry, TermRover's `termrover` entry when it is exactly what TermRover writes for your home, and the
   `agent-memory` or `host-memory` memory hooks when they are exactly the block described below, and refuses any other
   hook unless you pass `--replace`, which drops them. It refuses links, and leaves the file read-only (0444); rerunning it rewrites the file the same way. It also writes the Anderton inbox's
   `Stop` hook (`watch.sh --agy-stop`) and `PreToolUse` hooks (`watch.sh --agy-timer-gate` on `schedule`, and
   `command-guard.sh --runtime agy` on `run_command`) from the checkout you run it from. agy sessions started
   afterwards load them.

Then start a worker:

```sh
skills/anderton/scripts/spawn.sh --provider agy --model default --effort high <name> brief.md
```

Before it starts agy, `spawn.sh` runs `agy-hooks.sh check`. The check refuses unless all of these hold:

- the registration holds exactly the guard's entry, plus herdr's, TermRover's, the memory hooks' and the inbox's when present;
  TermRover's must be the block it writes for this home: `PreToolUse` and `PostToolUse` (matcher `*`), `PreInvocation`
  and `Stop`, each running `$HOME/.termrover/termrover-hook agy <event>` inside `/bin/sh -c '…; exit 0'` with a
  10-second timeout. An `agent-memory` or `host-memory` entry must run `$HOME/.local/bin/memory-context --runtime agy` on
  `SessionStart` (a flat list) and `$HOME/.local/bin/memory-write-guard --runtime agy` on `PreToolUse` for agy's
  file-editing tools, each with a 10-second timeout and both programs in place, so memory hooks installed in another
  directory are refused;
- the file is read-only, and one JSON object agy's parser reads (after one leading byte-order mark, which agy drops):
  valid UTF-8, no unpaired surrogate escape, no key twice in one object, integer
  timeouts written as integers (agy refuses `10.0` or `1e1` and then skips the whole file, guard included);
- the guard and `bun` are in place;
- neither of agy's other global hook files defines hooks;
- none of the new worktree's workspace roots (`.agents`, `.agent`, `_agents`, `_agent`) names any of those entries.

Otherwise agy would run unguarded, and `spawn.sh` says so and starts nothing.

herdr reports agy ready while agy still shows a screen only you may answer: its terms, again after an update, or
its sign-in. So `spawn.sh` sends the brief only once agy shows its prompt (the footer `? for shortcuts`), within 30
seconds (`ANDERTON_AGY_READY_WAIT`, in half-seconds). On any other screen it closes the tab, undoes the spawn, and
says which screen it found when it knows it ("agy is waiting for its terms screen: run agy once yourself and complete
it."). agy asks whether to trust each new folder, and the trust it saves for a folder does not reach the folders under it
when that folder is your home, where worktrees of a repository at `~/<repo>` sit. So `spawn.sh` trusts the new
worktree for that agy session only, with agy's `--settings`, which is never saved. `--settings` replaces each key it
names for the session, so it carries your saved `~/.gemini/antigravity-cli/settings.json` with the worktree added to
its `trustedWorkspaces`. In a trusted workspace agy loads the worktree's `.agents`, `.agent`, `_agents` and
`_agent` with no prompt, as Claude Code does in a trusted folder; `agy-hooks.sh check --workspace` runs on the
worktree before agy starts, and refuses one whose workspace hooks would replace the guard's. With a model id other than `default`, the id names the effort (`gemini-4-neon-low`), and
`--effort` is not passed, since agy rejects it beside one. agy runs its default model when it does not know the one
named, and says so only in a warning on its screen, so `spawn.sh` reads the screen once more after the prompt shows and
refuses the worker on that warning; `agy models` lists the ids it knows.

agy runs with `--dangerously-skip-permissions`. Its prompting mode would stop on routine commands, which a Claude
worker in auto mode does not, and its auto mode needs a terminal sandbox that a plain Linux host may lack, in which case
agy falls back to prompting. The guard is the gate. `--mode accept-edits|auto|plan` runs that agy mode instead, and
its prompts wait in the pane, where `waiting.sh` lists the worker as blocked. `worker.sh status`, `output` (a screen read) and
`message` go through the worker's herdr pane, only while herdr shows the worker's agy session there, in its worktree or
still running after that worktree was removed. `message` types only into an input box read as empty just before, and
otherwise sends nothing and says so. A `status` of `gone` or `elsewhere` comes with `left` (`exited`,
`replaced` or `moved`) and `why`, and `output` then prints the last message agy logged.

The Anderton's watch, on Claude Code, Codex or agy, wakes it with one line per ended turn, block or exit that points at
`worker.sh output`. A turn is known by its entry in
`~/.gemini/antigravity-cli/brain/<session>/.system_generated/logs/transcript_full.jsonl`, or without that log by herdr's
status, once it has stayed idle for `ANDERTON_AGY_IDLE_WAIT` seconds (120). While the log shows a background task of the
worker's running, the worker counts as working, for half an hour at most. Nothing here reads what the worker was told,
so `retire.sh` holds every agy worker until you pass
`--reviewed-through`, then closes its pane and removes its worktree as for any worker.

agy reloads hooks mid-session. A same-named entry with `"enabled": false` in a workspace `.agent/hooks.json`
switched the guard off on the next turn, and a custom agent that does not inherit customizations runs its subagent
unhooked. So `spawn.sh` records what agy loads hooks, plugins and agents from as the worker starts:

- `~/.gemini/config/hooks.json`, `hooks/`, `plugins/`, `plugins.json` and `agents/`, and the plugins
  `~/.gemini/config/config.json` enables (only its `plugins` key: agy also saves other settings there);
- `~/.gemini/hooks.json`;
- `~/.gemini/antigravity-cli/hooks.json`, `plugins/`, `plugins.json`, `agents/`, `agents.json` and `secplugins/`;
- `hooks.json`, `plugins/`, `plugins.json` and `agents/` in each of the worktree's four workspace roots.

`waiting.sh` compares them on each pass. Each changed state is one header, which your watch tells you once.

**Known limits:**

- The watch detects a change and does not undo it: the worker keeps running until you act. It notices within one
  watch tick (30 seconds by default), and only while your Anderton's watch runs. There is no inotify on macOS, and
  `inotifywait` is not a dependency here, so each tick compares digests.
- Hook files a worktree already has at its base are recorded as they are. `spawn.sh` lists them when it starts the
  worker.
- The 0444 lock stops an accidental write, not a process running as you: such a process can rename over the file or
  chmod it. The guard denies agy's own writes to hook config, and the watch reports any change.
- The dev and lab scopes are off for agy: their approval exemptions do not apply to agy workers.
- agy updates itself, and an update that rewrites its built-in plugins (`~/.gemini/antigravity-cli/builtin`) is not
  watched.
- A link is recorded by where it points, not by what it points at: an edit inside a linked plugin's folder is not
  seen.

### Guard commands by Anderton role

To enforce single-deployer or merge-authority gating mechanically across **Claude Code, Codex, and agy** without adding
Anderton-specific code to your repositories, create `$CLAUDE_CONFIG_DIR/anderton/guards.json` (default
`~/.claude/anderton/guards.json`):

```json
{
  "repos": {
    "/path/to/acme-app": {
      "remotes": ["acme/app"],
      "rules": [
        { "name": "deploy", "scope": "repository", "commands": ["scripts/deploy.sh"] },
        { "name": "merge", "scope": "repository", "commands": ["gh pr merge", "my-tool.sh merge"] }
      ]
    }
  }
}
```

- **`scope`**: `"repository"` (default; repository Anderton only) or `"any"` (repository or any project Anderton).
- **`remotes`**: optional `owner/repo` slugs (case-insensitive) so commands targeting the repo via `--repo`, `-R`,
  `REPO=`, or `GH_REPO=`, from an independent clone whose local git remotes (`remote.<name>.url`, `pushurl`, or
  `gh-resolved`) match, or from a fork whose GitHub parent matches (resolved lazily via `gh` only after a rule pattern
  matches) are gated from any working directory.
- **`claimRoot`**: optional absolute path to another repository whose Anderton claim governs this entry's rules
  (for companion repos whose merges or deploys are controlled by a central repository's Anderton).
- **`commands`**: path-based script patterns (containing `/`, matched directly or via `bash`/`sh`/`.`/`source`/interpreters)
  or token-sequence patterns (basename plus required subcommand tokens in order, skipping intervening flags). Linked git
  worktrees resolve to the canonical repository root, and quoted prose (`echo`, `git commit -m`, `rg`, heredocs) passes
  untouched.
- **Missing vs malformed**: when `guards.json` is absent, the hook is a fast no-op; malformed JSON or an invalid schema
  fails closed naming the config path.
- **Standalone check**: `skills/anderton/scripts/check-claim.sh [--scope repository|any] [--root <path>]` reuses
  `session-lib.sh` as the single canonical claim verifier across Claude Code, Codex, and agy (including resumed agy
  sessions).

Hook registration per runtime:

- **Claude Code**: bundled in `hooks/hooks.json` (`PreToolUse` on `Bash`).
- **Codex**: bundled in `.codex-plugin/hooks.json` when installed via `codex plugin add agent-anderton@agent-anderton`;
  for checkout-local or user-level registration in `${CODEX_HOME:-$HOME/.codex}/hooks.json`, run
  `skills/anderton/scripts/codex-hooks.sh register` (verify with `codex-hooks.sh check`) and enable `[features] hooks = true`,
  or run `codex-hooks.sh setup`, which does both and lets Codex write the handoff store. Then approve hook trust in Codex.
- **agy**: registered under `agent-anderton-agy-inbox` (`PreToolUse` on `run_command`) by
  `skills/anderton/scripts/agy-hooks.sh register --guard /path/to/bootstrap` and verified by
  `skills/anderton/scripts/agy-hooks.sh check --require-command-guard`.

### Cloud workers

`spawn.sh --cloud` starts a worker whose agent runs in its provider's cloud (Claude Code on the web, Codex Cloud or an
agy remote agent). It opens in a herdr tab you can watch and type into, makes no worktree, and builds nothing on your
machine. Without `--cloud` nothing changes: workers run here. It needs herdr, the `gh` CLI signed in, and
`~/.claude/anderton/cloud-envs.json` (under `$CLAUDE_CONFIG_DIR` when set):

```json
{
  "schemaVersion": 1,
  "deny": ["example-org/private-app", "*denied-client*", "denied-client/*"],
  "defaults": {
    "claude": "universal-default",
    "agyByOwner": { "example-org": "example-project" },
    "codexAccountByOwner": { "example-user": "personal" }
  },
  "codexAccounts": {
    "primary": { "codexHome": "/path/to/.codex" },
    "secondary": { "codexHome": "/path/to/.codex-secondary" },
    "personal": { "codexHome": "/path/to/.codex-personal" }
  },
  "repos": {
    "example-org/example-app": { "codex": { "secondary": "example-env-id" }, "agy": "another-project" },
    "example-org/example-site": { "codexAccount": "secondary" }
  }
}
```

- **`deny` comes first.** Each rule is a pattern (`*` also matches `/`), compared in any case with `origin`'s URLs, the
  `owner/repo` they name, the name GitHub has for that repository now, the repository's folder (including any raw or
  symlink path passed to `--repo-dir`), and the calling project Anderton's scope. A match refuses the spawn before any
  cloud CLI runs, whatever `--env` says. So does a file that is missing or not of this shape.
- **`--repo-dir <path>`** targets a checkout of another repository instead of the Anderton's own (useful when several
  Andertons run from one central repository). The target directory is checked against `deny` before and after resolving
  symlinks and Git root, the cloud tab and Claude follow-ups run in that checkout, and the worker stays owned by the
  calling Anderton's claim.
- **The environment** is `--env`, else the repository's entry, else `agyByOwner` for agy, else `defaults`. With none, the
  spawn is refused, except for Codex, which uses the environment it has for the repository.
  - Claude takes `universal-default` (the one `/remote-env` sets) or a self-hosted `ccpool_...` id.
  - Codex takes no `asenvcfg_...` id, which its web settings show: in the file it counts as no entry, and `--env` refuses it.
  - agy opens this machine's default remote project when it does not know the one named. The spawn warns when agy shows another.
- **The Codex account** is an entry of `codexAccounts`, the first of these that is set:
  1. `--codex-account`;
  2. `codexAccount` in the repository's entry (`repos.<owner/repo>.codexAccount`);
  3. the repository owner's in `defaults.codexAccountByOwner`;
  4. the account whose home `CODEX_HOME` names;
  5. `primary`.

  Repositories and owners match in any case, by the name GitHub has now, then by `origin`'s, so a file in which two keys of
  `repos`, `agyByOwner` or `codexAccountByOwner` differ only in case is refused. An account that
  `codexAccounts` lacks, or whose `codexHome` is not a directory, is refused, never passed over for the next. Only
  `primary` needs no entry, unless `--codex-account` names it; without one, the tab gets no `CODEX_HOME` from the spawn.
- **`--base`** is a branch `origin` has (default: its default branch). One that was never pushed, or whose local branch has
  commits `origin` lacks, is refused. `--branch` names the worker's branch (default `anderton/<name>`).
- **Model and effort.** Claude Cloud workers default to `--permission-mode auto` and accept `--mode auto`,
  `acceptEdits`, `default` or `plan` (`--mode bypassPermissions` and unknown modes are refused). `--mode` is still
  refused for Codex and agy cloud workers, and `--speed` is refused for all cloud workers. Codex Cloud has no effort
  option here, so `--effort` does not apply to it, and the spawn says so.

A cloud worker reports in comments on its pull request that start with `RESULT:`, `QUESTION:` or `BLOCKED:`. The watch reads
them with one GitHub request per repository every `ANDERTON_CLOUD_EVERY` seconds (60), and wakes the Anderton once for
each. Only comments by the pull request's author or someone with access to the repository count, and never a fork's
pull request. It also wakes the Anderton when the tab of a Codex or agy worker ends before a `RESULT:`. A Claude session goes
on without its tab, and `worker.sh message` reaches it there; the others are steered through their tab, while it is idle.

`retire.sh` closes the tab only while it shows that worker, idle, and removes the record. It holds for open items as
for any worker, but not for messages typed in the tab, which it cannot read. The cloud session itself is not deleted.

## Questions

**Why full sessions instead of sub-agents?**

A sub-agent runs inside the Anderton's own session and hands back a summary. You can't open it or
talk to it. A worker is an ordinary Claude Code session with its own context, in its own tab, so
you can watch it, steer it, and leave it running for hours. So an Anderton keeps sub-agents to quick
one-shots: a hook refuses it a named background sub-agent, and its watch tells it about one still working
after 10 minutes.

**What does it cost?**

Each worker is a full Claude Code session and uses your plan the same way a session you open
yourself does: three workers cost about what three sessions cost, plus the Anderton itself, which
reads every diff.

**Is it safe to let it run?**

A Claude Code Anderton's workers run in its own permission mode, because a session in a different
mode holds incoming messages until you approve them. If that Anderton runs with permissions
bypassed, so do its workers. A Codex or agy Anderton directs Claude workers through their Stop hook
and pane rather than those messages, so they start in the mode your Claude settings give a new
session (`permissions.defaultMode`), or in the one `--mode auto`, `default`, `acceptEdits` or `plan`
names. A worker `spawn.sh` starts for them never runs with permissions bypassed: `--mode
bypassPermissions` is refused, and each starts with
`--settings '{"permissions":{"disableBypassPermissionsMode":"disable"}}'`, so Claude itself turns down
bypassPermissions mode, whatever your settings default to. A Claude session already running with
permissions bypassed keeps that mode when a Codex or agy Anderton adopts it (`adopt.sh`) or takes over
the role that holds it. The rule against deploying is in every worker's brief, not a sandbox.

**What does "deploy" mean here?**

Whatever your repo says it means. The plugin has no deploy config of its own: the Anderton reads
your CLAUDE.md and docs for the deploy and health-check steps, and goes through your merge gate if
you have one. It asks before deploying when none of them say whether a deploy needs your OK.

**What if the Anderton session ends?**

The workers keep running. Start a new session, give it the same name, and run `/anderton`; it takes
the role once the old session has exited. Then ask the workers where they stand, since a report
sent while no session had that name may not have arrived.

Whether a role has a holder is one judgment, `role_liveness` in `session-lib.sh`: live, vacant, or unknown.
`claim.sh` (without `--take-over`), `release.sh`, `role-message.sh` and nanoclaw's probe all ask it, under the
repository lock. Only a confirmed end is vacant. A read that fails or cannot be resolved is unknown: a registry entry
that cannot be read, a Claude session registered under a new process, an agy process in the holder's pane whose open
conversation cannot be read, or an agy claim that records no conversation. Unknown is never released, claimed over or
reported vacant.

A role with no live holder is not left silent. What is sent to it waits in its mailbox for its next holder, and
`waiting.sh` lists it, with the messages waiting and the commands that re-claim or retire it, until it is held again or
released. The repository Anderton hears of a role newly vacant once, through its probe (nanoclaw's
`scripts/anderton-probe`, its `roles` source); roles already vacant when that source first ran are named in one line.

**`release.sh [--root <path>] (--project <name> | --repository) ['<reason>']`** retires a role that has no live
holder, on purpose. `--project` names a project's role and `--repository` the repository's own, so a project named
"repository" is never taken for it. It refuses any role `role_liveness` does not find vacant (exit 3). A message an
earlier version left in the claim itself goes to the role's mailbox first; the claim then records who released it, when
and why, and one rename moves it to `~/.claude/anderton/released/`. The role's mailbox stays, so whoever claims it next
still receives what was sent to it. Claiming the role again brings it back.

For Codex, resume its exact thread. Closing a pane or restarting the daemon
leaves the claim in place while its watch runs, which outlives both. A thread
no daemon has loaded, with no watch left either (after a reboot, say), leaves
the role vacant, as a Claude Anderton that exited does. Archive the thread to
release its claim, or have the replacement session use `--take-over` after you
authorize it.

**How do I exit, or switch harness?**

1. In the session that holds the role, run `/anderton --handoff` (`$agent-anderton:anderton --handoff` in Codex). It
   changes nothing, and says "safe to exit" or lists what a successor would lose.
2. Once it says safe, or you accept the gaps, exit that session. A Codex thread keeps the role after you close it, so archive it too.
3. Open the other harness in the same repository and claim: `/anderton` in Claude Code or agy,
   `$agent-anderton:anderton` in Codex, naming the project for a project's role.

If the claim is refused because the old one still shows live, or its state can't be read, the new session stops and
tells you which session holds the role. It uses `--take-over` only when you say so.

The new session starts from the role's structured SQLite handoff store, `~/.local/state/anderton/<role key>.db` (`ANDERTON_HANDOFF_DIR`
names another directory, by absolute path), read with `handoff.sh show` and updated with `handoff.sh upsert`/`close` (a pre-existing `<role key>.md` is preserved read-only as migration input until `handoff.sh ack-legacy`). It carries no approval, so the new session asks you again.

**How do I stop everything?**

Ask the Anderton to retire its workers. A plain shell can also retire Claude workers with `retire.sh <name>`; it
lives in the plugin's `skills/anderton/scripts/` folder under `~/.claude/plugins/cache/`. Then
`/plugin uninstall agent-anderton@agent-anderton`. Uninstalling leaves `~/.claude/anderton/` (the role and
worker records), `~/.local/state/anderton/` (the handoff stores) and any worktree that was kept for unpushed work; delete those by hand.

**Can my Claude Code Anderton run a Codex worker?**

Yes, in herdr and tmux. Ask your Claude Code Anderton to use a Codex worker, or
pass `--provider codex` to `spawn.sh`. This requires Python 3 and a running
local Codex daemon with the thread and turn APIs in Codex CLI 0.171.0.

Add `--speed fast` or `--speed ultrafast` to ask for that speed for one worker. Codex falls back to Standard where the account or model doesn't allow it.
The tier is a session override. The account keeps its configured default.

The worker opens in its own worktree and tab. Anderton sends follow-ups to
the worker's Codex thread ID and receives milestone replies and blocker
alerts through its existing watch. Open the worker's tab to handle a Codex
permission prompt or input request.
A Codex worker's pane is titled with its thread ID. `retire.sh` closes only that pane, found by the id it was
opened with wherever it now is, and only while it still shows that thread: after `/resume` or `/new` there, close
it yourself.

**What happens when a Codex account hits its usage limit?**

Nothing changes unless you install a Codex account helper: an executable named by `ANDERTON_CODEX_ACCOUNTS`, or
`codex-accounts` on `PATH`. Anderton asks it, with `CODEX_HOME` set to the home in question:

- `--start-home --same-store [-- <codex options>]` prints the home a new session starts on: only one that reads the
  same conversation store, since the session may move later. When it fails, a warning says so and the session starts on
  `CODEX_HOME`.
- `--move-thread <id> [--message <text>] [-- <codex options>]` marks the account limited and prints the next home,
  which must read the same conversation store, so the thread resumes there as it is. It exits non-zero, marking
  nothing, when a codex still has the thread open, and exits non-zero when no account may take it.
- `--locate-thread <id>` prints the home that last ran the thread.
- `--is-limited` exits 0 while `CODEX_HOME` is marked limited, and 1 once it is not.

The helper decides which accounts qualify, and must print only a home that runs the same hook guards: Anderton runs the
session there as given. An answer it cannot read (an older helper's exit 2) leaves the session where it is.

With a helper, `spawn.sh` and `codex-anderton.sh` start on the home it names, judged under their codex options, and
start that home's daemon if it is not running. When a worker's latest turn failed at the usage limit (Codex's
structured `usageLimitExceeded`, or with no structured kind its own "You've hit your usage limit" sentence), the watch
moves it over sweeps, so no sweep waits:

1. A sweep stops the Codex client in its pane. Until the move ends, `codex-workers.sh message` refuses the worker: a
   turn started then would run on the old account. A loaded thread whose turn failed reads `systemError` until its
   next turn, and counts as waiting on nothing.
2. A later sweep, once the old daemon has let go of the thread (about a minute after its last client leaves), asks the
   helper for the next home and resumes the thread on that home's daemon. Then one write points the worker's record
   there and records the steps still owed: reopen the pane there, and tell the worker to continue without repeating
   completed work.
3. That sweep, or a later one if it was cut short, runs the owed steps. A direction to continue that did not go
   through is retried.

Only the record's writes hold the repository lock, and a sweep takes a step for one worker at most. A thread another
client still has open after three minutes is not moved, and a pane showing another conversation is left alone. If
the new daemon does not start or take the thread, the worker stays on its old home, with nothing to undo. A move that
could not run is retried quietly: the worker continues on its own home once that home's limit has reset, or moves once
the helper names another home.

A Codex Anderton at its limit moves with `codex-anderton.sh --move <thread-id>` after you close its window: it resumes
the thread on the home the helper names. The claim keeps naming the old home until the new home's daemon has the
thread loaded. Then, under the repository lock, the old home's watch is stopped, the claim names the new home, and a
watch for the new home starts. A hand-over that finds the lock held past its ten-second wait logs that next to the
claim (`<claim>.handover.log`) and tries again, ten times. `retire.sh` keeps a worker whose thread a daemon on another
account's home has open. A claim whose hand-over never ran follows its thread when `claim.sh` runs from the home
that last ran it.

**How is it different from firstmate?**

[firstmate](https://github.com/kunchenguid/firstmate) inspired it. firstmate is a full agent
distro: it runs from its own directory, supports many harnesses and backends, adds second mates,
and has a watcher process that notices a stalled crewmate by itself. Anderton is a lighter take for
Claude Code and Codex. Workers report at each milestone and a local watch wakes
the Anderton when an owned session blocks on a person.

**Can I have more than one?**

Yes, one per project. Open an Anderton for each thing you're working on in the same repo
(`claim.sh --project <name>`, or invoke the skill and name the project). One session holds one role. Each Anderton answers to you in its own tab:

- **The repository's Anderton** owns the host: deploys and restarts, the review and merge of host-level
  changes, and work that spans repositories.
- **A project's Anderton** owns its project's work and your calls on it, and takes that work through the
  same merge policy as the repository's Anderton unless you give it another. It sends its deploy requests
  to the repository's Anderton, as `DEPLOY:`, since two sessions that both ship is the problem this exists
  to stop.

Andertons message each other only about something they both touch. A project's Anderton
writes to the repository's Anderton only when its work involves something that one owns or is also touching: a
change it needs deployed, host code they are both changing, a host problem it hit, or a fix that affects
host-level work ("DEPLOY: the export fix, merged in <PR link>; it restarts the shared scheduler"). The
repository's Anderton writes to a project's only when its own change affects that project ("The
shared scheduler moved to a new config path in <PR link>; your nightly export reads the old one"). Any
of them may hand off work another owns, or ask a question only another can answer. None monitors
another's tab or workers, relays a worker's progress, reports routine status upward, or expects another
to approve anything: your approvals come from you. This is the skill's instruction, not a guardrail; no
script checks whether a message is warranted.

`role-message.sh --to <name or scope> '<message>'` reaches an Anderton in your own claim's repository, wherever
you run it from, whatever runtime either end runs; `--root <path>` reaches one in another repository, and with no `--to` it goes to the
repository's Anderton. `role-message.sh -h` prints the usage; a message that is one word starting with `-`
goes after `--` (`role-message.sh --to <name> -- -v`). A name or scope is never looked up machine-wide, where the same name can be another
repository's role: one with no match in the repository fails, saying to pass `--root`. Each message is its own file
in the role's mailbox, `~/.claude/anderton/mailbox/<role key>/`, keyed by repository and scope as the claim file is,
written whole and then renamed into place, so senders need no lock and never overwrite each other. The recipient's watch delivers the oldest first
when that Anderton is idle and deletes it only on the delivery's receipt; a busy lock only delays it. A claim's
re-claim, rebind, `/clear` or take-over never touches the mailbox, and a message is addressed to the role, so
a session that takes the role over receives what its predecessor had not. It refuses only a sender that holds
no role, a blank message, a kind with nothing after it, a word-for-word repeat between the same two sessions within
`ANDERTON_REPEAT_WINDOW` (never from the repository's Anderton), and an address that matches no live Anderton or more
than one, listing the live ones. An address whose only match is a role with no live holder is not refused: the message
waits in that role's mailbox for whoever claims it next, and the sender is told so. Two such roles are refused as
ambiguous. Two Claude Andertons can also use
`SendMessage`.

Each message is written once, to the one place the recipient reads. A claim made by this version records its
inbox (`"inbox": "mailbox-1"`) on every claim, re-claim and rebind. A claim without it is held by an earlier
version, whose watch reads only the claim's single `peerMessage`: the message goes there, and while that is taken
the send fails with "<name> runs an older agent-anderton with a message already pending; it needs
/reload-plugins". A message an earlier version's sender left in `peerMessage` is moved into the mailbox and
delivered once. A message delivered just as the role changes hands, by a take-over or `/clear`, before its receipt
is read, can reach the successor again: a duplicate, never a loss, since it is addressed to the role.

<details>
<summary><b>How it works</b></summary>

The skill is [`skills/anderton/SKILL.md`](skills/anderton/SKILL.md). It reviews
against [`references/good-code.md`](skills/anderton/references/good-code.md).

**What a repository is.** The session's repository, named by its main checkout (or, for a bare
repository, its git dir), so every worktree of it belongs to one repository. Outside a repository,
it is the session's directory. A project is a name within a repository, with its own Anderton.

**`claim.sh`** records the claiming session as the repository's Anderton in
`~/.claude/anderton/<key>.json`. The key is `git hash-object` of the repository root, which the
record also holds. It exits 3 while another live session holds that role; `--take-over`
replaces it. A take-over from another session appends a line to `~/.claude/anderton/takeovers.log`
(when, which role, the holder the claim named and the taker, each with its claim) and prints how the
displaced session hands the role back: the same `--take-over`, run by it once the user says so. A line
it cannot write is a warning; the take-over stands. Every claim opens the role's SQLite handoff store when absent (0600,
under the same key), preserves existing rows and any legacy `.md` read-only, and prints its status summary; one it cannot open is a warning
too. `--project <name>` claims a
named project within the repository instead, with its own Anderton and a key hashed from the root and the name (`--scope`, its earlier name, still works).
One session holds one role per repository: a session holding the repository's role or another
project's is refused (exit 3), `--take-over` included. The record names a Claude Code process (its
pid plus its registry start time) and the session it runs, and the watch keeps both current, so the
role survives `/clear` (same process, new session id), `--resume` (same session, new process) and
`/restart` (same process, new start time). An agy claim survives a resume of its conversation in its pane the same
way (above). It also follows a conversation Claude Code moves into the background (`/background`, `←`), which goes on
there as a new session in a new process while the old one can stay open, idle: the new session gets the role with the
same claim id, probe and mailbox, is told so, and the move is logged in `takeovers.log` with
`"followed": true`. The evidence is the `continued-in` record Claude Code leaves in the old transcript (seen in 2.1.358),
and only while no user or assistant entry follows it, the old session is not in a turn, and the move is later than the
claim's `movesAfter`: when the claim was made, or the time of the move it followed itself. So a take-over back stands, and
over several moves, each with no turn after it, the newest session gets the role. The records of the claim's workers name
the new session from then on, and only it: what the earlier one tells a worker holds that worker's retirement, and a report
made to it before the move may no longer count there. A record that could not be changed doesn't stop the move; the new
holder is told, and `adopt.sh <name>` sets it right. A `/fork` copy leaves no such record and gets nothing. Used again later, the old session does
not take the role back. Known limits: a message sent to the name both sessions carry can reach the old one, and a report
that arrives in the old session and starts a turn there before the new one has started keeps the role in the old one.
Apart from that, the watch takes a role back only for the session that
held it, and never from a live holder; any other session still claims it explicitly, with
`--take-over` while its holder is live.
Codex records its daemon home, thread UUID and original directory. An unloaded
thread still holds its role. If the daemon cannot answer, the claim is treated as
unknown and blocks an ordinary takeover.
An Anderton must release an adopted worker before that session can claim a role.
A worker launched by Anderton must be retired before it can be replaced by a coordinator session.
Changing the worker's Claude display name leaves that claim restriction in place.

**`waiting.sh`** lists the live sessions in the caller's repository (`--all`: every repository) that
wait on a person, leaving out every Anderton in the caller's repository, the repository's and each
project's: each is a tab the user reads directly. Run by an Anderton, it lists only the sessions that
role answers for: the workers it started or adopted, and, for the repository's, a project's workers
once that project's Anderton is gone. A session nobody started is the user's own tab, which reports to no
Anderton until the user asks one to adopt it; only its permission prompts reach the repository's Anderton, through
`--blocked` and so its watch, since `prompt.sh` lets that Anderton answer them. Verified Claude workers keep their recorded
worker name for Anderton commands after a display rename. It lists a
session when:

- the turn ended with Claude's text;
- the registry's `status` says the session is blocked on a permission prompt or an
  `AskUserQuestion`, in the main thread or a sub-agent;
- without that status, a tool call has gone unanswered for over a minute (`PERMISSION PROMPT?`,
  with the tool and the first 200 characters of its input).

It reads `~/.claude/sessions/*.json`, keeps sessions whose process is alive and started when the
registry says, and finds each transcript under `~/.claude/projects/*/<session id>.jsonl`.
Background sessions have no registry entry, so it also reads `claude agents --json`. It lists one
that is `blocked`, and one that is `done` with a turn in the last two days. A worker `spawn.sh`
started is listed, marked `(worker)`, only while the registry or `claude agents` says it is
blocked on a prompt; otherwise it reports to the Anderton.

Then, under `Ready to retire`, it names each recorded worker the caller answers for whose work is
finished, with the reason: its worktree is gone; its HEAD, past the commit it started from, is on
origin's default branch as the cached remote ref has it (no fetch), with how long ago it landed; or,
with `gh` installed, a PR whose head is its HEAD is merged or closed and none for its branch is open.
A worker is left out while any session that may be it is busy: one under its name or recorded id, or
one working in its worktree, so renaming it does not hide it. When `claude agents` fails, no Claude
worker is judged ready, and one line says that background sessions could not be listed. After those reasons, a worker found none of them for, and idle for a day, is listed as
`idle Nd, no finished work found — check its PR`, since one whose work sits in another repository's
worktree leaves its own at its base. Idle time runs from the newest transcript entry of any session
that may be it, else from when it was started. A line notes uncommitted work, or commits no remote branch has, which `retire.sh`
would keep. A Claude worker whose brief is still not in its transcript 5 minutes after it started
(`ANDERTON_UNBEGUN_AFTER`, in seconds) is listed under `Never began its brief`, and the watch tells its Anderton once, then
each hour it stays so, for up to a week. `--blocked` leaves these sections out. `--handoff` prints only the caller's role's handoff file and when it last
changed.

**`spawn.sh --model M --effort LEVEL [--provider claude|codex|agy] [--mode MODE] [--speed standard|fast|ultrafast] [--base REF] [--cloud [--env ID] [--branch NAME] [--codex-account NAME]] <name> [brief-file]`**
starts a full Claude Code or Codex worker labelled `<name>` in a new git worktree at
`$ANDERTON_WORKTREES/wt-<name>` (default: the folder that holds the repository). The base is
`origin/HEAD`, else `origin/main`, `origin/master` or `HEAD`.
New workers open beside the herdr or tmux pane the caller runs in. A failed launch stops there, with
startup details for the operator. Existing background sessions use `claude attach`.

- The pane is the caller's own. A Claude or agy caller's comes from its `HERDR_*` or `TMUX`
  variables, else the herdr or tmux pane herdr reports with its session id or whose shell it runs
  under. A Codex caller's tool shells run under the Codex daemon, which may carry no pane's variables
  or another pane's, so for Codex those variables only name which herdr socket and tmux server to ask
  (else herdr's default socket and tmux's default server), and the pane is chosen only by the thread
  id in its title, as `spawn.sh` and `codex-anderton.sh` set it: the title must hold exactly one thread
  id among its items, as its last item, and that one this thread's, either whole or as Codex's 29-character cut of it, which
  counts only in the one such Codex pane in the thread's directory. herdr's reported session
  does not count for Codex: its Codex hook runs in the daemon too. A Codex whose title does not show
  its id is refused, with a request to reopen it with `codex-anderton.sh resume <thread>`. A shell with a Codex thread
  id is a Codex caller even when it carries a Claude session's variables.
  A pane moved to another tmux session before the window opens refuses too. No pane, or two that match equally, refuses the spawn: the Anderton stops and tells you, and never
  creates a tmux server, tmux session or herdr workspace to host workers.
- Inside herdr, the worker opens in a new tab of the caller's workspace, labelled
  `<name>`, or `<caller>/<name>` when the caller is a named project's Anderton, its name folded to
  lowercase letters, digits and hyphens. If Claude Code stops at a startup prompt, the spawn shows
  the screen, closes the tab and fails. herdr reports the brief sent without knowing whether a turn began, so for a
  Claude worker the spawn waits up to `$ANDERTON_START_WAIT` seconds (default 90 here) for the brief to appear in its transcript,
  pressing Enter again every 5 seconds while herdr names that session in the pane and shows it idle. If it never does,
  the spawn fails and keeps the tab, worktree and record. Known limits:
  - Text a person types in the new tab while the spawn still waits is submitted by that Enter.
  - A permission prompt that opens between the check and the key gets the Enter.
  - A message that quotes the brief's closing line word for word counts as the brief.
  - `/clear` during the start can hide the brief until the session is recorded, so the spawn may fail.
  - The watch is silent about an unsent brief while the worker is busy with another message.

  If the spawn cannot confirm a session it closed has stopped, it keeps the
  worktree and record for `retire.sh`. On a Codex startup issue, the spawn keeps the tab for
  inspection. Worker names in herdr start with a letter and use at most 32 characters.
- With tmux context and no usable herdr context, it opens a new detached tmux window with that same label. The spawn
  waits up to `$ANDERTON_START_WAIT` seconds (default 30) for the session to register: a window
  that closes first fails the spawn, and one still open is kept with a note that it may wait at a
  startup prompt.
- A Claude Code Anderton starts Claude workers in its own permission mode unless `--mode` is
  supplied. A Codex or agy Anderton starts them with no `--permission-mode`, so Claude applies
  your settings' `permissions.defaultMode`, unless `--mode auto`, `default`, `acceptEdits` or `plan`
  names one. `--mode bypassPermissions` is refused there, and the worker starts with
  `disableBypassPermissionsMode` set on its command line, so a settings default of bypass does not apply. Codex workers use workspace writes and request Codex's automatic approval reviewer; managed `prompt-user` rules still need you.
- A worker's status line shows its folder, model and context, not your plan's usage: an Anderton that read the usage in a
  worker's pane held work back to save it. Your own sessions keep your status line. An agy worker keeps agy's own line.
- `--effort` is required (`low`, `medium`, `high`, `xhigh` or `max`), so a worker never runs at the
  default just because nobody chose. The Anderton picks it from your request and says so; a level you
  name wins.
- `--model` is required too, and must be on the allowlist for the worker's runtime, so no worker
  starts on a model by accident or on a mistyped id. For this release only, a spawn without it warns and
  starts on the model spawn.sh chose before (`opus` for Claude, `default` for Codex and agy) while the
  allowlist still has it, and is refused otherwise; the next release refuses it outright. The model `default` passes the runtime no model
  flag, so it runs the model its own configuration names. The built-in lists use family aliases, never
  versioned ids, so they follow each CLI's current model: Claude `opus` and `sonnet`, Codex and agy
  `default`. To change them, write `~/.claude/anderton/models.json` (under `$CLAUDE_CONFIG_DIR` when
  set), a JSON object of lists keyed by runtime, each strongest first, since the skill's rubric reads the first id as the strongest and the last as the lightest, such as `{"claude": ["opus", "sonnet", "haiku"], "codex":
  ["default", "<model id>"]}`. A runtime the file names uses its list in place of the built-in one,
  so to extend a list, repeat the built-in ids; a runtime it leaves out keeps the built-in list. A file
  that is not that shape, with a key other than `claude`, `codex` or `agy` or an id that is empty,
  holds whitespace or starts with `-`, refuses every spawn until it is fixed or removed. The Anderton
  picks the model and effort from the task by the rubric in its skill, and a model or level you name wins.
- `--speed` applies only to Codex workers. `fast` and `ultrafast` request that service tier for
  the worker's launch; it is a request, not an account choice. If the account or model the worker
  starts on doesn't allow that tier, Codex runs it at Standard. `standard` or omitting the flag uses
  the account's configured tier.
- The brief, from the file or stdin, asks the worker to report a `RESULT:`, `QUESTION:`,
  `BLOCKED:` or `ANSWER:` at each milestone. Claude workers reporting to Claude Code use
  SendMessage. Other pairings report in final replies. The brief also sets the rules for sub-agents
  and external actions.
- The worker is recorded in `~/.claude/anderton/workers/<name>.json`, with the herdr or tmux server
  it was opened in and the model and effort it started on, which `waiting.sh --workers` lists beside
  each record (`not recorded` for a worker started before this or adopted; an agy worker on a named model id records no effort, shown as `named by the model id`). For Claude the record reserves its session UUID before opening the worker.
  The startup hook records its process identity. A `/clear` in the same process keeps the worker's
  previous transcript available for unread reports. An older Codex-launched Claude worker can bind
  on its next Stop when its original pane and launch brief still verify its identity. Direct other
  unbound workers in their own panes or retire them and start fresh workers.
- When a worker messages its former Claude Anderton, the SendMessage hook can hold the stale route
  and let its current Codex Anderton read that milestone from the transcript. This applies when
  the repository's Codex Anderton inherits a scoped worker. Recovery of native sends with an unknown
  recipient requires the worker to report again in its final reply.

**`retire.sh <name> [--reviewed-through <ISO time>] [--ended <text>]`** stops that worker, then removes its worktree and record. A herdr tab or tmux
window is closed only when it still carries the label it was opened with, in the server recorded at spawn, and
the worker counts as stopped only when that tab or window is gone and its name has left
`claude agents`; an existing background worker is stopped with `claude stop`. It exits 3 and keeps the
worktree when the worktree has uncommitted changes, or commits since it started that no remote
branch has. Untracked files count whatever `status.showUntrackedFiles` says, and a worktree git
cannot read or compare with its base is kept too. Gitignored files don't count as changes.
A Codex worker whose last turn failed is retired like an idle one, and the output says that the turn failed.

Before it closes anything, `retire.sh` reads the worker's conversation since its last completion report (`RESULT:`) to
its Anderton: a delivered `SendMessage` one, or for a Codex Anderton reading a Claude worker's transcript, a
final reply that is one; for a Codex worker, a completed turn whose final message is one. A question, a block, an
answer or any other send never clears a hold, from anyone: a worker that just asked is not done. Nor does a
`RESULT:` the session sent while it held an Anderton role: `report-gate.sh` records each such send before it is
made (`~/.claude/anderton/role-sends/<session>/<tool id>`, outside `reports/`, which an earlier version's prune sweeps), so what the session holds at retirement does not change it. A
send counts only when it names the Anderton exactly, by name or by its socket; a listing reference after the name
can pick someone else. A message after it
from anyone but that Anderton (typed in the worker's tab, a voice relay, another session, a Codex TUI turn)
holds the retirement: it exits 4, lists each message's time and first line, and writes `<name>.held` beside the
record, which `waiting.sh` (and so the watch) lists until the worker is retired. The Anderton's own messages are
known from the record alone, never from a display name or the caller: the processes Claude Code verified as the
record's spawner session, and for Codex, the client ids of the directions `worker.sh message` recorded sending (on a
record from before that ledger, whose finished directions left no id, the text `worker.sh` adds to each). An
entry a person typed counts whatever its text, apart from the launch brief itself. What Claude Code injects does not
count: tool results, skill bodies, compaction summaries, hook and Stop feedback, system reminders, task
notifications, usage-reset and permission-grant prompts, sub-agent hand-backs and agent-team teammates. A report
counts only on the send's own evidence that it arrived, and a call Claude Code appends again counts once. A conversation it
cannot read is held, never read as quiet, and so is every agy worker, which keeps no transcript.
`--reviewed-through <ISO time>`, not in the future, clears the messages up to that time. On an unreadable
conversation or an agy worker it is the whole evidence, and `retire.sh` says so when it retires on it. Before each close
it reads the conversation again, so a message that arrives while it works holds it too.

It also exits 4 when the worker's last `RESULT:` leaves items open: the lines from its last `Open:` line on, or no such
line at all. `Open: none` passes. `--ended "<text>"` says how each item ended (a worker on it, a question to the user, or
a drop with the reason), and `retire.sh` prints it back. Every brief asks for that line; a worker started before it did
needs `--ended` once. Releasing an adopted session checks the same, but is not held when its conversation cannot be read,
since it keeps running. A worker with no `RESULT:` passes, and so does one whose conversation cannot be read once
`--reviewed-through` covers it. When only the last `RESULT:` cannot be read, the worker is held and `--ended` clears it. `waiting.sh` lists a worker held for this under
`Finished, open items` instead of `Ready to retire`. Known limits:
- The last `Open:` line in a `RESULT:` counts, so an old status quoted after it replaces it. A numbered `3. Open:` line
  is not read as one.
- An adopted session's release right after its `/clear` may read the conversation before it.
- A worker without commits, such as an audit, is in none of `waiting.sh`'s retirement lists. `retire.sh` still holds it.
- A `RESULT:` whose send failed, or that went to someone else, counts too, so its `Open: none` can replace an earlier
  list. It is still the worker's own last word.
- Two `RESULT:`s without an `Open:` line, the second arriving while `retire.sh --ended` works, count as one.

A retirement also clears what killed processes left in `~/.claude/anderton`: `waiting.sh`'s folders and agy listeners'
files, once a day old. It never clears a session's recorded sends, which can hold a retirement back.

**Known limits, the held check:** it guards oversight, not an adversarial worker. A Codex worker's ledger of the
Anderton's directions lives in its record, which a worker with write access to the worker registry can edit. The
ledger keeps the last 500 directions: after 501 with no report between them, the oldest, once its pending entry is
pruned, reads as someone else's message and holds the retirement until reviewed. The Anderton's own messages are known
by the processes its recorded session ran as; one sent from a process of that session that has left Claude Code's
registry reads as another session's.

**`adopt.sh <name>`** makes the calling Anderton answer for a live session the user opened in its
repository, as for a worker it started: it writes a worker record naming the caller, so the session's
messages to it are judged as a worker's and its blocks wake the caller. The record keeps the session's
id, pid and start time. It recognizes the same session on resume, restart or display rename, and the
same process after `/clear`. It refuses a caller holding no
role, another Anderton, and a session another Anderton already answers for. The Anderton then tells
the session by SendMessage that it reports there. `retire.sh <name>` releases an adopted session
without stopping it.
Re-adopting a Codex thread starts reporting at the new adoption point. A change in Anderton for an
existing adoption keeps its report bookmark.

**`watch.sh`** runs as Claude's background `Stop` hook and as the Codex coordinator's detached watcher.
The Codex watcher keeps checking for blockers while a notice is pending. Consecutive requests can
appear as one if the Codex daemon exposes the same turn, request kind and tool item for both.
The Claude hook exits quickly in an ordinary session. In an Anderton, the
repository's or a project's, it keeps running and checks `waiting.sh --blocked` every 30 seconds. The watches share one
answer from `claude agents`, up to 20 seconds old: a background session's block can be told one look plus 20 seconds
after it began, and one answered within that time may never be told. When a session it answers for newly
blocks on a permission prompt or `AskUserQuestion`,
sub-agents included, it exits 2 and Claude Code's `asyncRewake` wakes the holder with the session's
name, even when the holder is idle. The next `Stop` starts it again. So does a resume or a restart in place, through
a `SessionStart` hook, so an idle holder isn't left unwatched; `waiting.sh` names a live, idle one that is. The alert carries none of the
blocked session's text. The hook can't answer a prompt: a background hook can't return a decision.
While a woken holder is mid-turn no watch runs, so a block in that turn is reported when the turn ends.
A Claude holder's watch also reads its own sub-agents' transcripts, beside the holder's, once a minute: a sub-agent
still in one turn after 10 minutes (`ANDERTON_SUBAGENT_LIMIT`, in seconds) wakes the holder once per turn, to let it
finish its current change and send the rest to a `spawn.sh` worker. A transcript nothing has written to for an
hour counts as ended, and so does a turn interrupted or a sub-agent Claude Code marks finished.
One watch runs per role. A later `Stop`'s watch does not signal a running watch of this version: it waits for the
role's lock until that watch ends. A waiting watch leaves once a newer one, still running, has named itself, so
normally only the newest waits. The exception is a watch from a version that took no lock: after a plugin update and
`/reload-plugins`, the next `Stop`'s watch stops a Claude one (and an agy re-claim's watch stops its own role's agy
one), so that update reaches a live role without a restart. From then on, a Claude watch from an earlier install runs
until its next wake or until its session ends, and a waiting watch takes over then; an agy or Codex one keeps watching
after it stages a notice, and hands off cleanly when `claim.sh` re-claims the role (bumping `watchGeneration`), when
`watch.sh` changes on disk between notices, or when its role moves or its session ends.

A role can also name a **probe** (`claim.sh --probe '<command>' [--probe-every <seconds>] [--digest-every <seconds>]`,
probe default 60, digest default `ANDERTON_DIGEST_EVERY=300`; `--no-probe` removes the probe): a plain script that checks
sources outside Claude Code and prints new items, or nothing. The watch runs it on its interval, in the holder's directory,
and paces wakes into two tiers: urgent items (blocked sessions, worker `RESULT:`/`QUESTION:`/`BLOCKED:`/`ANSWER:` reports
and exits, direct peer `role-message.sh` messages, `probe failing:` alerts, `NOT ROUTED`/`NOT FORWARDED` routing failures,
and `[urgent]`-prefixed probe lines) wake immediately (subject to short burst coalescing); routine items (mid-flight agy
worker turn-ends without a report kind, `finished` retirement notices, and untagged custom probe lines) accumulate in a
per-role digest queue and flush together once `--digest-every` elapses, or piggyback early onto the next urgent wake.
Setting `--digest-every 0` (or `ANDERTON_DIGEST_EVERY=0`) disables routine deferral for immediate wakes. Both `probe` and
`digestEvery` belong to the role, so a rebind or take-over keeps them. It reads bookmarks from `$ANDERTON_PROBE_STATE` and writes the
ones it would advance to into `$ANDERTON_PROBE_STAGE`; the watch moves them over only once the holder has
been woken with that output, or when the probe printed nothing. A run that exits non-zero or outlasts
`ANDERTON_PROBE_TIMEOUT` (120 seconds, which ends its whole process group) is a failure: after
`ANDERTON_PROBE_FAILURES` (3) in a row the holder is woken with `probe failing:` and the probe's last
stderr line, at most once an hour, so a probe that fails and recovers by turns cannot loop. A timed-out run's
output and stage are both dropped, since they would come back unchanged every run. Output identical to the last
delivery that moves no bookmark wakes no one, a stage must hold only plain files, and a run of a probe that was
replaced or removed meanwhile is dropped. State lives in `~/.claude/anderton/<key>.probe/` (and deferred routine items in
`~/.claude/anderton/<key>.digest/`). On a probed role, `PreToolUse` gates refuse recurring `CronCreate` (Claude Code)
and `schedule` (`agy`) timers unconditionally, and refuse one-shot timers on autonomous/timer/watch turns after `Stop`
ends the last human turn, while allowing one-shot deadline reminders during an active human turn so the role stays
asleep until `watch.sh` wakes it.

Claude Code ends the watch at the timeout `hooks.json` gives it (14 days), and only the holder's next turn
starts it again. So a watch that has had nothing to tell for 13 days wakes the holder once with "renewing";
ending that turn starts a new watch. Without it, a quiet role would stop being watched without a word.

A machine can also be told what its Anderton roles are doing, with no text from them. Set
**`ANDERTON_EVENT_COMMAND`** in the sessions' environment to a command, and each event runs it once in the
background with one JSON object on stdin: `{claimId, scope, kind, status?, milestoneKind?, links?, worker?}`.
Only a project's role (`claim.sh --project <name>`) emits, never the repository's, and its events are:
- `start`, from the claim (not a rebind) and from each `spawn.sh`, with `worker`;
- `status`: `working` when a Claude holder's or worker's turn starts (a `UserPromptSubmit` hook, which prints
  nothing) and `idle` when it ends (the `Stop` hook), so a long turn shows working throughout; the holder's watch adds
  `waiting` when a worker blocks on a person mid-turn, and `working` when it goes back to work;
- `milestone`, after a worker's `RESULT:`, `QUESTION:` or `BLOCKED:` was sent: its kind and up to ten GitHub
  URLs from the message, never the message itself;
- `done`, from `retire.sh`, with `worker`.
- `warning` with `status` `python3-missing` and `worker`, once per session, when a worker's send hook finds no `python3` (a
  `/reload-plugins` can load the hook without the preflight). The send passes, and Claude is told in the call's context.

Each claim has a `claimId`, kept by the same session through a re-claim, rebind or resume and new for any other
session, so whatever trusts one claim does not trust the next holder of the same scope. A worker's record names
its claim as `spawnerClaimId`. The command never holds a script up or fails it: it runs detached, holds none of
the caller's descriptors, is ended after `ANDERTON_EVENT_TIMEOUT` seconds (3), and its output and exit status are
ignored, and it runs in its own process group, which the timeout ends with `TERM` and then `KILL`. Unset, the prompt
hook returns before reading anything; set, it hands the lookup to a detached job. A scope is passed on only when it
matches `^[a-z0-9][a-z0-9.:-]{0,127}(/[a-z0-9][a-z0-9.-]{0,63})?$`: a lowercase letter or digit, then up to 127
more lowercase letters, digits, `.`, `-` or `:`, then optionally one `/` and a lowercase letter or digit followed by up
to 63 more lowercase letters, digits, `.` or `-`. A project name outside that shape, such as one with a second `/` or
a `:` after the `/`, claims its role and receives messages as usual, and emits nothing. A project name with a newline or
other control character is refused at claim. A link is passed on only as a PR or issue URL rebuilt from its parts. A Codex holder or worker
reports no status, since it has no registry entry. Known limit: a take-over while `spawn.sh` waits for its brief can
record the new holder's claim on a worker the old holder started, so that worker's events show under the new claim.

**`report-gate.sh`** is a hook on `SendMessage`, run before and after each send. It judges two kinds of
message: a worker's to the session `spawn.sh` started it from, and any session's to its repository's Anderton,
named in the claim file, checked to be the live process the record names, and addressed by name, by name
with a listing ref, or by socket. A worker's message, and one from a session that holds no role, is held unless
it opens with `RESULT:`, `QUESTION:`, `BLOCKED:` or `ANSWER:` followed by text (a session that holds no role also has
`DIRECTION:`, for passing on a person's instruction). A worker's kind is what the milestone event and a Codex or
agy Anderton's transcript sweep read; a session that holds no role learns the kinds only from the hold, since
nothing else from the plugin reaches it. One Anderton writing to another live Anderton, in any repository,
needs no kind and may send any, `RESULT:` included: whether it should write at all is the skill's rule (only
about something both touch), not a label's. It is held only for a kind with nothing after it. Any of these is also held when it repeats, word for word, the
sender's last message to that recipient within 30 minutes (`ANDERTON_REPEAT_WINDOW`, in seconds); an
`ANSWER:` is never a repeat, since two questions can have the same short answer. A message counts as sent
only once the send succeeds, so a failed or denied send can be retried. The repository's Anderton's messages
to anyone but another Anderton, messages to anyone else, and sessions in other repositories that hold no role
pass untouched, and the repository is the one the session started in. It only blocks: it prints no decision, so it can't approve a call, and it
allows whenever it can't tell, a crash included. A gate that has not finished in 30 seconds is stopped: Claude Code then
refuses the send in a session that has run code, and lets it through in any other.

**`subagent-gate.sh`** is a hook on `Agent`. In a session that holds an Anderton role, the repository's or a
project's (`claim.sh`'s claim, checked against the live process as every script checks it), it refuses a named
sub-agent that runs in the background: a `name`, and `run_in_background` anything but `false`. The refusal points at
`spawn.sh`. Unnamed one-shots, and `Explore`, `web-fetch` and `claude-code-guide` whatever their flags, start as
before, and no other session is judged. It is a habit guard, not a boundary: an unnamed background sub-agent passes it
(the watch's 10-minute check covers that one), and it allows whenever it can't tell the session is an Anderton, a
crash included. Like `report-gate.sh` it only blocks and prints no decision, and a timeout, after 30 seconds, is
answered the same way.

**`permission-relay.sh`** is a `PermissionRequest` hook. When a Claude Code session, or one of its sub-agents,
is about to ask for a tool's permission, and an Anderton answers for that session, it records the request, with the
full tool input, in a file under `~/.claude/anderton/requests/`. It then waits up to 24 hours for a decision keyed
by that request's id, looking every second in the first minute and every 5 seconds after. Meanwhile the session's own
dialog shows in its tab as usual. Two cases wait 10 minutes. Claude Code shows a background sub-agent's dialog only
once this hook has ended, so a longer wait would keep it out of the tab. And with two requests waiting in one session,
the hook can't tell which of them the tab answered. The 24 hours are the hook's limit, not the prompt's: Claude Code
2.1.358 closes a prompt raised inside a Code Mode script after 2 hours if the session is in auto or `bypassPermissions`
mode. It returns `allow` or `deny` only for a decision whose fingerprint, the sha256 of that exact request file, matches. It never saves a permission, rewrites the input or presses a key. It gives up with no decision, leaving the dialog to the user, when the wait ends or the
session's registry shows the prompt answered in its tab. That registry is the session's, not the request's, so with two
prompts waiting, one answered in the tab can end the other's wait too, leaving it to the tab, or be listed until the
other is answered or 10 minutes pass: an answer you give then still reports exit 0, though the session already acted on
the tab's answer, which is why the script says it handed the answer over rather than that it applied (in a live test of
a main-conversation prompt, a hook's decision that came after the tab's was ignored). It never reaches another request.
A background sub-agent that is stopped ends its request. For the main conversation's prompt, the status moving on
since the hook began without showing the block also counts as answered in the tab. The hook takes an answer only while
15 seconds of its wait remain, enough to take the repository lock and decide ownership, and hands nothing over after
the wait ends. When it stops waiting with no decision, it notes the time and the reason in `<pid>.left` beside the
requests. `prompt.sh` tells that last note when the session is blocked on a prompt no hook holds; the note can be about an
earlier prompt. It takes the answer under the repository lock `claim.sh`, `adopt.sh` and `retire.sh` take, and only
while the claim it was given under is live and unchanged: its id, process and start time, so an answer given before a
restart, a rebind or a take-over is dropped. An Anderton's own
sessions, its session resumed in a new process included, sessions that share their name with another live session, and
sessions whose Anderton runs on Codex or agy, and sessions no live Anderton answers for, get no decision at once. `waiting.sh` lists a request the hook holds while
its session reads busy, as a sub-agent's can, so the watch hears of it. Hooks load at session start, so a session already running when the plugin updates gets
this only after it restarts.

**Updates reach open sessions.** A Claude Code session keeps the plugin folder it started with. Started from there, a
script hands over to the same script of the version Claude Code has installed now, so a fix reaches a running session at
the next call, once that session started on a version that can hand over. It stays with its own version when the
installed one is not clear: two other versions registered, or that script or `session-lib.sh` missing from its folder.
Links inside an installed version are followed: every script in that folder is trusted. Not covered until
`/reload-plugins` or a restart: the skill's text, a hook added or declared differently in `hooks.json`, and
`report-gate.sh`, `subagent-gate.sh` and `watch.sh --turn-start`, which have read their input before they load the
shared code.

**`prompt.sh <name> [yes|no <fingerprint>]`** shows the requests that session's hook is waiting on, each with its full
tool input and fingerprint, and answers one on your word. It runs only under a Claude Code Anderton. Only
the Anderton that answers for the session answers: the one that started or adopted it, or the repository's Anderton for
a session no Anderton answers for. A worker whose project Anderton is restarting in place, or has resumed its session in a new process, stays that
Anderton's until its claim rebinds.
Another Claude Code Anderton in the repository can read the requests but not answer them. The caller is the Claude Code
session its process runs under, from the process tree rather than the environment, so a worker or its sub-agent can
never answer its own request. A Codex or agy Anderton runs under no Claude Code session, and its threads or panes can't
be told apart by the process tree, so its environment would be its only identity: `prompt.sh` refuses it, and the user
answers its workers' prompts in their tabs. A background session with no registry entry has no relay: answer it
with `claude attach`. `AskUserQuestion` isn't covered. Exit 0: the request's hook took the answer and handed it to
the session, where it takes effect unless the user already answered in the tab. 3: refused, nothing answered. 4: the hook took the answer and did not say what became of it.

**Threat model.** Every session here runs as the same Unix user and can read and write the same files, so none of this
is a security boundary against a session that means harm: such a session could write a decision file itself. What it
makes impossible are the mistakes: a session answering its own request, one Anderton answering another's worker, an
answer landing on a request other than the one the user was shown, or a late answer reaching a later request. That your
word triggers an answer is an instruction to the Anderton, not something the scripts can prove.
`test/live-prompt.test.sh` answers real prompts through the hook in a private tmux server, with sessions that load
none of your settings, hooks or plugins.

Every script honours `CLAUDE_CONFIG_DIR` except `agy-hooks.sh`, which works in `~/.gemini`. They need `jq`, `git` and a
POSIX `ps`.

**Tests.** [AGENTS.md](AGENTS.md) says what to run before a push. The suites drive the scripts against a throwaway
Claude Code home, with fake `claude`, `herdr` and `tmux` commands. CI runs them on Linux and on macOS's own
`/bin/bash`, and runs shellcheck.

</details>

## Built with it

Anderton runs the development of [AxisClaw](https://github.com/davekim917/axisclaw), an AI
workforce run from Slack and Discord, where it is the one session that deploys.

## Credits

The name is John Anderton, Tom Cruise's character in *Minority Report*: the one at the wall of
screens who sees everything coming in and steps in before it goes wrong. Parts of the skill are
adapted from [pstack](https://github.com/cursor/plugins) by Lauren Tan; see
[NOTICE.md](NOTICE.md). MIT licensed.
