# omp-session-board

One panel for every omp session you run in parallel, grouped by who needs you, with a status card for the ones
you track.

![The board: groups by who needs you, a tracked card opened to its columns, a jump to Exited, the writer model menu and the settings pages](docs/media/board.gif)

The project has two halves that only share a [data contract](docs/contract.md), shipped as one Tern plugin:

- `tern-plugin/omp-extension/`: the backend, an omp extension. Every omp main session publishes what its agent is
  doing; a tracked one also keeps the columns of the active preset.
- `tern-plugin/`: the frontend, a Tern plugin. The board is a host-half block, so it opens and takes clicks in
  every window, remote clients included, even when the plugin is only installed on the host. Its window half
  lists every coding agent Tern runs on this machine (`cx.agents:list()`, the source of Tern's own agent panel),
  so agents without the extension, other agent programs included, show too. It also has omp load the extension
  and keeps both up to date.

Another frontend (a web page) or backend (another agent) only has to read or write the same files.

## Install

Requires omp, Tern 0.9 or newer and git, on the machine that runs the sessions:

```sh
tern plugin install github.com/ParticleG/omp-session-board/tern-plugin
```

On **Windows**, install PowerShell 7.2 or newer (`pwsh.exe` on `PATH`). The board checks omp's plugins but
does not change them at startup. For a fresh install, choose **Settings › Updates › Link** or run the
`omp plugin link` command shown there. The board won't replace an existing registration or enable a disabled one.
Choose **Check now** to refresh the registration after linking manually. Update an independent installation
separately, or switch to the bundled copy with `omp plugin uninstall omp-session-board`, then **Check now › Link**.
If Tern and omp see different home folders, set `OMP_SESSION_BOARD_DIR` to the same directory for both.

On **macOS and Linux**, the plugin runs `omp plugin link` on its `omp-extension/` folder a few seconds after it
loads, so omp loads the extension as its plugin `omp-session-board` from there (Settings › Updates says how that
went). An earlier `omp plugin install github:ParticleG/omp-session-board` copy is uninstalled first.

Open a new omp session to load the extension, or run `/restart` in an existing one.
Open the board with **Session Board** in the palette
(**会话看板** in Chinese) or `Ctrl+Alt+Shift+Z`, the plugin's default shortcut where it is installed; a remote client
opens it from the palette's block list and needs nothing installed. Change or remove the shortcut in Tern's
Settings › Keyboard (search `session-board`; the row reads `plugin.session-board.open`), which keeps it as `keybinds`
in `settings.json`. Tern leaves the default out when its own keymap already binds those keys.

Upgrading from 0.3.x, which has no updater yet: run the install once more with `--force`
(`tern plugin install --force github.com/ParticleG/omp-session-board/tern-plugin`); on macOS and Linux the new plugin
then moves omp's own copy over to the link by itself.

To turn the extension off, `omp plugin disable omp-session-board`; the board leaves it that way. To remove
everything: `omp plugin uninstall omp-session-board`, then `tern plugin remove session-board`.

## Updates

The board asks GitHub for a newer version every 6 hours (Settings › Updates: hourly, daily, weekly or off), with
`git ls-remote`. **Update to** picks what counts as newer: **Releases** (the newest `vX.Y.Z` release, the default)
or **Latest commit** (the newest commit on `main`, released or not). When there is one, the head shows **Update
to vX.Y.Z**; it asks first, then installs it: the new version is cloned into the plugin's data folder and handed
to `tern plugin install --force`, which replaces the plugin and reloads the board. The omp extension comes with
it. With **Install updates automatically** on, the board installs each update as soon as it finds it.

When omp loads the bundled extension, running sessions keep the build they started with. Older cards show **restart**,
and the head counts them; once an update lands, omp itself says so in each such session and shows **board update:
/restart** in its status line. Run `/restart` there: omp restarts with the same flags, resuming the session and its
running subagents, and loads the new extension.

A copy linked from a git checkout (`tern plugin link`) is checked but never replaced; update it with `git pull`.

Allow settings writes to finish before reloading the plugin. If several edits are queued when the board closes,
the in-flight write can finish but later edits may be lost. Check the settings after reopening.
A reload while turning off **Keep exited** may interrupt cleanup after some cards have been removed.
Check the remaining cards and the setting before trying again; the board does not replay deletions.

## The board

**Head** (stays put while the groups scroll): the agent count, a bar of each group's share, and a legend whose
entries jump to their group (opening it). At the right, the writer model (a menu to switch it), the version and
the settings button. A narrow board drops the legend's words and the version.

**Groups**, in order: **Need you** (Tern's own: the agent blocks on you, in omp a question, an approval, a plan
review or another dialog), **Decide** and **To do** (the board's: the turn ended with nothing blocking, and a
tracked session's attention column, "Waiting on me", names what the last reply left for you; the writer model
tells whether you have something to choose, answer or approve, or only a step to take yourself, and anything to
decide makes it Decide), **Suggested follow-ups** (optional hints for untracked omp sessions), **Working**,
**Done** (a finished run you have not looked at yet), **Idle**, **Exited**, **Archived**. Groups through Done
start open. Each session counts once and moves between groups as its state changes.

Agent states exist only in Tern windows (`cx.agents:list()`), so the plugin's window half on this machine writes
them to `agents.json` in the plugin's data folder (each agent's last reply kept as one line). An idle agent with
Tern's unseen mark, the one its inbox shows, counts as done; Tern clears it when you look at the pane. Tern does
not report when a state began, so ages count from when the board first saw it. With no Tern window open on this
machine, for example while only a remote client is attached, the board asks the daemon (`tern inspect`): omp
panes show as working or idle only, without need you or done, except sessions running the board extension, which
report their own state. The legend says which applies.

**Cards** show, folded, the session name and age, its state with the agent's question or last reply, and its
folder. Buttons at the right:

| Card | Buttons |
| --- | --- |
| Running, tracked | Go, Hide, Stop tracking (its card stays, untracked) |
| Running, untracked | Track (omp only), Go, Hide. Cards with follow-up hints open to details instead of columns. An omp that runs an older extension build starts tracking when it restarts |
| Exited (tracked) | Resume (a new tab in the board's session), Hide, Delete. Only sessions omp can reopen: one deleted with `/delete` (or by hand), never written (no reply yet) or in memory leaves the board |
| Archived | Show instead of Hide; Show returns an exited card to Exited, Resume moves it back to the active groups |

Go and Resume act through the `tern` command line from the host, so they reach remote windows too. Destructive
actions ask first in a strip at the bottom (Enter confirms, Esc cancels).

A tracked card opens to its columns. Each column is a folding section with its status (`fresh`, `stale` while the
writer catches up, `failed`, `pending`) and age, and scrolls inside the height set for it, so cards keep their size
as the content changes. Lists (your messages, git work, tool calls) draw as rows, writer text as Markdown, command
output as code. A session outside a git repository has no git columns; they appear once its folder becomes one.

### Suggested follow-ups

Turn on **Settings › General › Suggest follow-ups** on each host where you want suggestions
(off by default). Local rules look for possible
replies, choices, reviews and unfinished work in live, untracked omp sessions that are done or idle. Suggestions
are guesses, not pending questions or decisions. The widget counts them separately and shows their kind,
source, age and a brief reason, which may come from the recap. **Go** opens the session without dismissing the hint.
Expand the board card to see its source, any short omp recap and any suggested reply (not sent). An earlier
turn is labeled, for example after a session resumes.
**Dismiss hint** returns the card to Done or Idle. **Restore hint** brings it back. Dismissal applies only to
that answer, even after you resume the session. The board remembers one dismissal per session for up to
512 sessions, dropping the oldest answer first.

This needs Bun on the host. The board checks only files named by eligible sessions under `~/.omp/agent/sessions`,
reading the header and up to the last 256 KiB. Hidden, exited and tracked sessions are skipped. Local rules make
no model calls or changes to omp. Connected windows can see the same hints, including expanded details. The board
stores the dismissal by session and answer ID and time, not the text.

**Analyze follow-ups with @smol** is a separate opt-in, off by default. It sends filtered excerpts of stopped
assistant replies, recaps and unsent drafts to the provider selected for omp’s `@smol` role on this host. This
may be a remote service and may cost money, even with the board closed. Filtering is not a guarantee that all
sensitive information is removed. Leave it off if these excerpts should not leave the host. Model suggestions
are labeled; they never send a reply, start tracking, trigger notifications or count as confirmed actions.
Waiting, completed, handed-off and unclear assessments stay on the normal Done or Idle card.

Local rules remain available while analysis runs or if it fails. The host caches opaque answer keys and decision
codes, not excerpts, in `semantic.sqlite` in the plugin data folder. Turning model analysis off leaves local rules
on. Turning **Suggest follow-ups** off disables both and clears the hints. Neither switch can recall data already sent.

## The widget

Tern's widget bar can hold a **Session Board** widget: add it with **Edit widgets…** in the palette. It counts the
sessions waiting for input, a decision or a manual step, suggested follow-ups and work in progress. It leaves
out zeros and keeps its icon when there are none. The counts stay current with no board open. Click to open or focus the board.

With the plugin on the client, the widget adds up the counts from all connected hosts running a compatible
version. Hover to see up to four hosts per page and six previews shared among them, with questions and
actions first. **Next hosts** cycles through the pages without changing the totals. Each host lists its
own session titles, tab locations when known and the first line of a pending question or action.
Group headings use the board's status colors. **Open board** and **View N more** open that host's board.
If a board is showing Settings, these buttons leave it alone and find or open a session list.
Clicking the widget itself or using the shortcut opens the focused host's board.

On the **local** board, choose **Settings › General › Toolbar card width**: Compact (360 px),
Standard (480 px, the default), Wide (560 px), or Custom (320–720 px). The setting stays on that
machine, even when its widget shows another host. The card fits within 90% of the window. Drag its
lower-right corner to resize it until it closes. Long titles shorten before the **Go** button.

**Go** finds the live omp session on the host listed above it and moves focus in the window you clicked in.
If a remote window missed the session file after `omp -r`, Go can still find the pane when the running
extension and host agree and the same pane and tab are still there. It won't guess between duplicate IDs,
jump to a different file with the same ID, or resume an exited session. When several clients
share a Tern window key, Go refuses split tabs: Tern syncs the selected pane within a tab. Only a
confirmed visit to a finished reply clears its unread mark. Visiting does not resolve a to-do.

When a host disconnects or stops answering, its previews and counts drop out. The other hosts still update.
An older host may have no previews; you can still open its board. A client without the plugin gets a
single host's counts only and can open the board from the palette. Each machine keeps its agent feed local.
Hosts send their previews to the client, not to each other. A suggestion can quote a short reason from an
omp recap. Open the card on that host's board for the rest of the recap and any unsent draft.

## Tracking

In an omp session:

| Command | Effect |
| --- | --- |
| `/board` | Toggle tracking |
| `/board on [model]` | Track it; the optional model is this session's own writer model |
| `/board off` | Stop tracking and forget its columns (it stays listed) |
| `/board model <selector>` / `default` | This session's writer model, or back to the board's |
| `/board status` | Tracking, preset, writer state and last error |

The board's **Track** and **Stop tracking** buttons do the same. With **Track every session** on, new sessions are
tracked without asking, except in-memory ones (`omp --no-session`: no session file), which nothing can
resume; `/board on` still tracks one. `/board off` still opts a session out. Tracking is stored in the session, so
`omp --resume` continues it.

Tracking also publishes structured [task progress](docs/contract.md#task-progress) to the session file.
The Writer updates tasks and columns together. It can report unfinished work from a previous turn even
after the agent stops. A tracked preset without prompt columns now also uses the Writer. Untracked
sessions do not. The classic board displays preset columns, not the new task list.

For tasks without preset commands, Git or raw columns, set `trackingMode` to `actions` in `v1/config.json`
before starting tracking with the new extension. `autoTrackActions` is a separate opt-in; leave `autoTrack`
off so an older extension cannot start full tracking. Existing tracked sessions keep their mode until
tracking is stopped. Older backends ignore actions-only board requests.

## Settings

The gear opens Tern-style preferences, with search: in place of the board (**Full page**, the default) or as a
settings window over the board (**Window**: the board stays live behind it). The nav has three groups:

- **Board**
  - **General**: the board's language (follow Tern, or one the board ships); whether settings open as a full page
    or a window; whether the board opens as a split beside the focused pane (the default) or floating over the tab
    (Tern's glimpse: a click outside it or Esc closes it, dragging its header keeps it); the board's shortcut, shown
    only (Tern's Settings › Keyboard changes it); track every session; how
    long a finished run stays in Done; keep exited sessions (turning it off asks, then deletes the exited tracked
    cards) and how many days an exited tracked session stays before its card and tracking data are deleted (7 by
    default, archived ones included; 0 keeps them; the omp session itself stays resumable).
  - **Writer model**: the model, from the roles and models omp resolves or any selector you type, and how much of
    its own history it keeps; its fallback model; automatic retries of a failed update (how many, the first wait,
    exponential backoff).
- **Columns · *the active preset***
  - **Preset**: which preset tracked sessions follow; rename, duplicate or delete it; add a column (its page opens).
  - **One page per column**, in card order: its label, icon, what it reads (transcript, your messages, agent
    replies, last reply, tool calls, git work, nothing), how it is extracted (raw, a command fed the source on
    stdin, or a prompt for the writer model, each with presets to start from), how many items it keeps; on the
    card, its height, whether it marks what waits on you and its position; remove it.
- **Plugin**
  - **Updates**: the installed version and the last check (**Check now**), an update to install, how often to
    check, releases or the latest commit, automatic installs, and whether omp loads the extension from this plugin
    (**Link** sets it up again).
  - **About**: the board folder, and how to track a session.

Three presets ship: **Status card** (Goal, Decided, Done, In progress, Waiting on me, Next), **Compact** (Goal,
Waiting on me, Next) and **Review** (Goal, git diff stat, Risks, Decided).

Command columns run in the session folder and read their source from stdin. New Windows configurations use
PowerShell (`[Console]::In.ReadToEnd()`); macOS and Linux use `sh -c`. In older configurations, custom commands
still use `sh -c` (on Windows, the first `sh.exe` on `PATH`); unchanged built-ins work without `sh.exe`.
See [commandShell](docs/contract.md#configuration) before moving commands between systems.

## Languages

The board speaks Tern's language unless you pick one in Settings › General › Language: English and Simplified
Chinese ship (`tern-plugin/locales/en.toml` and `zh-Hans.toml`), and the board redraws when either changes. The pick
is kept in the plugin's data (`tern.kv`), not in `config.json`. The palette command and the status line count
follow it too; the names Tern takes from the plugin's manifest (the board in the block list and block picker, the
plugin's own name) stay in Tern's language. Built-in presets, columns and templates are named in the board's language (the files
keep only their ids); a name you give one stays as you typed it. Prompt columns are written in the language you
write to the agent in. A board opened from a remote client speaks the host's language, since the host draws it.
The omp extension's own messages (`/board`, the restart notice) stay English, as omp's are.

To add a language, copy `en.toml` to `locales/<tag>.toml`, using the tag Tern reports (`zh-Hans`, not `zh-CN`), and
translate it; a test checks that every catalog has the same keys and arguments.

## How prompt columns are written

A separate writer model run by the extension, not omp's advisor (an advisor roster entry would replace the default
advisor and could not be switched per session). It keeps its own conversation
(`v1/writers/<sessionId>.jsonl`); each update sends only the transcript entries added since the previous one, with
the columns' instructions and the deterministic facts (your messages, git work, other sources a column names), and
omp compacts its history past the history limit (64K tokens by default), so an update never resends more than
that. Updates run in the background and coalesce when runs finish faster than the writer. A failed request falls
back to the fallback model when one is set (omp's own fallback chain, which returns to the writer model once it
recovers); a failed update is taken back out of the writer's conversation, so retries never pile up its prompt,
and a request the provider refuses outright (400, 413, 422) starts the conversation over, the columns keeping their
values. The columns then show `failed` and the update is retried by itself: after the wait the provider names (an
exhausted quota), else after the configured minutes, doubled each time up to an hour, at most the configured
number of times; the card's writer line shows when. Runs that end before then wait for that retry instead of
spending one, and choosing another writer model retries at once. A role selector without a level (`@smol`) uses
the level configured for that role.

## Development

Link the plugin from a checkout instead of installing it (remove an installed copy first:
`tern plugin remove session-board`); for the omp extension, follow the same [platform instructions](#install):

```sh
tern plugin link ./tern-plugin
```

Checks:

```sh
(cd tern-plugin/omp-extension && bun install && bun test && bunx tsc --noEmit)
(cd tern-plugin && tern plugin types . \
  && luau-lsp analyze --definitions=@tern=tern.d.luau --platform=standard \
       agents.luau board.luau cardwidth.luau followups.luau guard.luau navigation.luau summary.luau toolbar.luau \
       config.luau view.luau settings.luau host.luau window.luau i18n.luau \
       release.luau update.luau extension.luau tests/*.test.luau \
  && for t in tests/*.test.luau; do luau "$t"; done)
```

`OMP_SESSION_BOARD_UPSTREAM` (in Tern's environment) points update checks and installs at another git URL, such as
a fork or a local test repository.

The plugin writes what the board shows, open or not, to `<tern state>/plugin-data/session-board/rendered.json`, so
scripts can compare the board with the state files.

## Releasing

1. Set the new version in `tern-plugin/plugin.toml` and `tern-plugin/omp-extension/package.json` (a test checks
   they agree; the board shows the plugin's, each session's state file the extension's).
2. Run the checks, commit and push to `main`.
3. Tag and publish: `git tag vX.Y.Z && git push origin vX.Y.Z`, then `gh release create vX.Y.Z --notes-file NOTES.md`.
   Boards on the Releases channel offer it at their next check.

## License

[MIT](LICENSE)
