# omp-session-board

Find work that still needs attention, even when its omp session is idle. The **Tasks** view shows
what was delivered, what remains and who goes next. **Sessions** shows activity and tracking for every
session. Add **Session Board** in Tern's widget editor to see handoffs, decisions and reviews without
keeping the panel open.

The project has two halves that only share a [data contract](docs/contract.md), shipped as one Tern plugin:

- `tern-plugin/omp-extension/`: the backend, an omp extension. Every omp main session publishes what its agent is
  doing; a tracked one analyzes tasks and, in full mode, keeps the columns of the active preset.
- `tern-plugin/`: the frontend, a Tern plugin. The board is a host-half block, so it opens and takes clicks in
  every window, remote clients included, even when the plugin is only installed on the host. Its window half
  lists every coding agent Tern runs on this machine (`cx.agents:list()`, the source of Tern's own agent panel),
  so agents without the extension, other agent programs included, show too. It also has omp load the extension
  and keeps both up to date.

Another frontend (a web page) or backend (another agent) only has to read or write the same files.

## Install

For a **paired preview**, use the same extracted package on the host and the client (tested with
Tern 1.0.4). These packages do not self-update or replace an existing omp registration. For a
fresh installation use **Settings → Updates → Link** or `omp plugin link <path-to-omp-extension>`,
then open a new omp session. Existing sessions need not be interrupted. On Windows install
PowerShell 7.2+ (`pwsh.exe`). To share an existing
state directory when shells disagree about home, set `OMP_SESSION_BOARD_DIR` for both Tern and omp.

The instructions below describe a regular installation, not a preview.

Use Tern **1.0.0 or newer** on the host and client, plus omp and git on the machine running the sessions.
The board and settings use Tern's client-side UI Bundle runtime; the toolbar uses native widget cards.
Update Tern before upgrading this plugin. On older Tern releases use the classic Session Board v0.5.3.
If a phone reports that it cannot read named `[ui.<name>]` entries, update Tern **on the phone**.
An older client can report the plugin as failed even when it is ready on the host.

```sh
tern plugin install github.com/ParticleG/omp-session-board/tern-plugin
```

On Windows, use **Link** for a missing registration. An existing installation is not replaced.
On macOS and Linux, a few seconds after it loads, the plugin runs `omp plugin link` on its `omp-extension/` folder, so omp loads the
extension as its plugin `omp-session-board` from there (Settings › Updates says how that went). An earlier
`omp plugin install github:ParticleG/omp-session-board` copy is uninstalled first, so omp loads one copy. Run
`/restart` in a running omp session **when convenient** to load the new extension. Until then the board
still shows the previous extension's activity and current attention columns. Open **Session Board** in the palette
(**会话看板** in Chinese) or `Ctrl+Alt+Shift+Z`, the plugin's default shortcut where it is installed; a remote client
opens it from the palette's block list and needs nothing installed. Change or remove the shortcut in Tern's
Settings › Keyboard (search `session-board`; the row reads `plugin.session-board.open`), which keeps it as `keybinds`
in `settings.json`. Tern leaves the default out when its own keymap already binds those keys.

Upgrading from 0.3.x, which has no updater yet: run the install once more with `--force`
(`tern plugin install --force github.com/ParticleG/omp-session-board/tern-plugin`); the new plugin then moves omp's
own copy over to the link by itself.

To turn the extension off, `omp plugin disable omp-session-board`; the board leaves it that way. To remove
everything: `omp plugin uninstall omp-session-board`, then `tern plugin remove session-board`.

## Updates

The board asks GitHub for a newer version every 6 hours (Settings › Updates: hourly, daily, weekly or off), with
`git ls-remote`. **Update to** picks what counts as newer: **Releases** (the newest `vX.Y.Z` release, the default)
or **Latest commit** (the newest commit on `main`, released or not). When there is one, the head shows **Update
to vX.Y.Z**; it asks first, then installs it: the new version is cloned into the plugin's data folder and handed
to `tern plugin install --force`, which replaces the plugin and reloads the board. The omp extension comes with
it. With **Install updates automatically** on, the board installs each update as soon as it finds it.

Running omp sessions keep the extension they started with: cards of sessions on an older build show **restart**,
and the head counts them; once an update lands, omp itself says so in each such session and shows **board update:
/restart** in its status line. Run `/restart` there: omp restarts with the same flags, resuming the session and its
running subagents, and loads the new extension.

A copy linked from a git checkout (`tern plugin link`) is checked but never replaced; update it with `git pull`.

## Toolbar

Use **Edit widgets** to place, move or remove **Session Board**. If you used only the former multicolor
shortcut, add the native widget once. The icon stays when counts are zero. **Needs you** counts distinct
live sessions waiting for input or asking for a decision, a manual step or an acceptance check. **Working**
is independent: a session can have unfinished business while its next turn runs. A failed run is red;
permission requests, choices and handoffs are not failures.

On the **local** board, choose **Settings › General › Toolbar card width**: Compact (360 px),
Standard (480 px), Wide (560 px), or Custom (320–720 px). The setting stays on that machine,
even when its toolbar shows another host. The card fits within 90% of the window. Drag its
lower-right corner to resize it until it closes. Long titles shorten before the **Go** button.

**Follow up** is a suggestion, not a blocking request. For idle or sleeping untracked omp sessions, the
host reads the end of the local session log, using omp's existing recap and suggested reply plus
up to 520 characters from the final answer. It checks who should act, and can keep a question from
an earlier turn across a resume or a routine agent message. It never sends a reply, starts a Writer
or posts a notification for a suggestion. No suggestion does **not** mean the task is finished:
signals may be missing, delayed, ambiguous or outside the bounded history. Use **Track** for ongoing
Writer analysis when you need a deeper assessment.

This feature uses Bun on the host and the standard `~/.omp/agent/sessions` directory. Connected board
clients can see the hints and inspect their supporting recap and draft. The board keeps these in
memory. Turn off **Settings › Tracking › Local follow-ups** on the host to stop reading session
logs. Writer tracking is a separate setting.

**Lightweight task analysis** is optional and off on a fresh install. Enabling it sends filtered
answer, recap and draft excerpts from up to three recent turns per eligible session to the host's
configured `@smol` provider. This can incur charges. Filtering is not a guarantee of anonymity.
An independent, tool-free `omp` process handles up to nine sessions per call. It distinguishes
questions for you, work to continue, external waits, completed work (including handoffs) and
uncertain cases. Suggestions do not change the state of your session or mark a task resolved.

The host caches up to 1,024 decisions by answer and model, not the excerpts, in the plugin data
directory. Reopening the board does not reclassify cached answers. With no available model the
board uses local rules, and retries a failed batch once after five minutes. When the provider reports
an exhausted quota, all sessions using that model share a cooldown. Cached results and local rules
remain available. The board does not switch providers. On a Mac where only
interactive zsh loads the provider environment, the local administrator can set
`{\"interactiveZsh\":true}` in `semantic.json` in that directory; `\"enabled\":true` sets the initial
choice for this host only. An explicit switch setting takes precedence.

Hover for a breakdown by host, with analysis coverage and up to six session previews. The local
machine comes first. Each host with previews gets a turn before another gets a second. For more
than four hosts, **Next hosts** cycles through pages; the toolbar counts all pages. **View more**
shows how many sessions are hidden and opens that host's board. **Earlier turn** beside
a Tern location means the suggestion came from a previous turn, not a new request. A card prioritizes failures,
blocking questions and actions, then work to continue, follow-ups, running sessions and recent replies. Below the
omp title you can see the Tern session, tab number and any custom tab name. Search for the custom name
in Tern's sidebar; it replaces the pane title there. **Go** uses the live session identity, never the
name or a remembered pane number. The window that requested the jump confirms the destination; the
hover card stays open. Reading a reply never resolves a task. When no unique pane can be verified, use
the board to inspect the session; **Resume** is a separate action for exited sessions.

On hosts with pane hibernation (on by default for idle omp and ACP chats on macOS and Linux
in Tern 1.0.6), a sleeping omp pane is not an exited session. The board keeps outstanding
decisions, reviews and next steps from available tracked snapshots in the counts. Local follow-ups
can also read the last stopped turn of a uniquely identified sleeping pane without a board snapshot,
including after a restart. The same opt-in and charges apply to lightweight analysis during sleep.
Sleeping sessions do not count as working. Opening the board, hovering and refreshing never wake them.
Choose **Wake and go** to wake the original pane and jump there, not start a second copy.
The board waits for the host to confirm the same session file, pane and tab. A timeout or
identity change stops the jump without marking a reply read. If ownership is uncertain,
check the host and refresh before trying again.

After `omp -r` in an existing remote shell, Tern may show the agent before the connecting window
knows its session file. **Go** can still locate it when the live backend and host agree on the file
and pane, and the window confirms that exact remote pane and tab. A conflicting file or ambiguous
destination still blocks the jump. No reconnect or restart is needed for this check.

With the same preview installed on the client and each host, the toolbar adds the counts from
all attached hosts, even with every board closed. Changing the active host doesn't change the scope.
The same session ID on two hosts counts separately. A host that stops answering or runs an incompatible
version is marked unavailable, not counted as zero. **Partial** means some counts may be missing.
Click the toolbar to open the current host's board, or use a host's own button in the card.
Boards remain single-host. Only the active host can deliver reminders. The window reads existing
summaries, without starting analysis or forwarding one host's agent data to another.
With only a remote installation, Tern may show a different host's widget. That read-only preview
names its source; use the block list to open the full board.

When clients share a window key, Tern synchronizes a split's focused pane. The toolbar therefore
allows jumps only to single-pane tabs in that case. Use the tab list for splits. The full board's
CLI jump can reveal a tab to every client sharing that key, so it is disabled while shared.
Only a confirmed toolbar visit can acknowledge a completed reply on the user's behalf.

## The board

**Tasks** groups work by next step. A run can stop with the code committed but tests and deployment
still outstanding. Such a task belongs under **To continue**, not **Completed**. One session may have
several tasks. Select one for its goal, deliveries, remaining steps and evidence. Resolve, defer for
one hour, reopen or abandon an individual item. Marks are local to this host and the reported task
revision. They do not send messages, run commands or change omp Goal or Todo. A materially changed
task can need attention again.

**Sessions** includes untracked, archived and exited sessions. A **New reply** means a turn ended and
the reply hasn't been viewed. It is not evidence of completion. A failed analysis is separate from
a failed run; prior results stay visible with a stale indicator.

Use the list and details side by side in a wide pane or open details in a narrow pane. Search by
omp title, Tern session or custom tab name with **⌘F** or **Ctrl+F**. Select with ↑ and ↓, read with
⌘Enter and jump with Enter. Esc returns from a
compact detail or clears the search. Sorting, searching and filtering run locally and do not acknowledge
replies.

Local windows report their own agent observations to the host. A window going away doesn't overwrite
another window's observations. Without a reporting window the board uses `tern inspect` for omp panes
without the extension; these show only working or idle. The extension still reports its own waits and
background work. A quiet pane doesn't end a run waiting for a child or an approval.

**Cards** show the session name, age, folder and a short preview. Select or expand one to see its actions:

| Card | Buttons |
| --- | --- |
| Running, tracked | Go, Hide, Stop tracking (its card stays, untracked) |
| Running, untracked | Track (omp only), Go, Hide; it has no columns to open. An omp that runs an older extension build starts tracking when it restarts |
| Sleeping (omp) | Wake and go, Hide. Tracking controls are unavailable until the session wakes. |
| Exited (tracked) | Resume (a new tab in the board's session), Hide, Delete. Only sessions omp can reopen: one deleted with `/delete` (or by hand), never written (no reply yet) or in memory leaves the board |
| Archived | Show instead of Hide; Show returns an exited card to Exited, Resume moves it back to the active groups |

Go and Resume use the originating Tern window key. Go checks the live session identity again at click time;
if it is missing or ambiguous, the jump fails without acknowledging the session. Destructive actions ask first.

A tracked card opens to its columns. Each column is a folding section with its status (`fresh`, `stale` while the
writer catches up, `failed`, `pending`) and age, and scrolls inside the height set for it, so cards keep their size
as the content changes. Lists (your messages, git work, tool calls) draw as rows, writer text as Markdown, command
output as code. A session outside a git repository has no git columns; they appear once its folder becomes one.

## Tracking

In an omp session:

| Command | Effect |
| --- | --- |
| `/board` | Toggle tracking |
| `/board on [model]` | Track it; the optional model is this session's own writer model |
| `/board off` | Remove task results, columns and Writer history; keep basic status |
| `/board model <selector>` / `default` | This session's writer model, or back to the board's |
| `/board status` | Tracking, preset, writer state and last error |

**Basic status** uses no model. **Actions only** analyzes the transcript for tasks without collecting
raw message columns, running preset commands or reading Git. **Full tracking** includes the active
preset and task progress in the same Writer update, even when its attention column is hidden. Both
analysis modes can incur model charges. Neither requires `/goal`. New sessions use basic status unless
you enable automatic tracking. In-memory sessions never opt in automatically.

Choose a mode from a session's **Track** menu. Changing the default doesn't switch existing sessions.
Stop tracking before switching a session's mode. A tracked session keeps its mode on resume; `/board off`
opts it out. `/board on` explicitly requests tracking, using Actions only if configured and otherwise
Full tracking.

The first analysis reads a bounded recent transcript, so it may not cover earlier work. Later updates
read new entries and retain tasks not mentioned in the latest turn. The Writer checks its quotations
against those entries; it can still misinterpret them. Raw messages and Git changes start at tracking
time, so an empty history is not proof that nothing was delivered. Reviewing the board never requests
a model update. Use **Retry** to request another attempt after a failed analysis.

## Settings

The gear opens Tern-style preferences, with search: in place of the board (**Full page**, the default) or as a
settings window over the board (**Window**: the board stays live behind it). The nav has three groups:

- **Board**
  - **General**: the board's language (follow Tern, or one the board ships); whether settings open as a full page
    or a window; whether the board opens as a split beside the focused pane (the default) or floating over the tab
    (Tern's glimpse: a click outside it or Esc closes it, dragging its header keeps it); the board's shortcut, shown
    only (Tern's Settings › Keyboard changes it); how long a new reply stays unread;
    keep exited sessions (turning it off asks, then deletes the exited tracked
    cards) and how many days an exited tracked session stays before its card and tracking data are deleted (7 by
    default, archived ones included; 0 keeps them; the omp session itself stays resumable).
  - **Tracking & reminders**: the scope for new tracking, automatic tracking of new sessions and optional
    foreground toasts and system notifications. Both reminders default to off. Changes to a decision,
    handoff or review can notify; periodic refreshes and Tern's own blocking questions do not.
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

Three presets ship: **Status card** (Goal, User messages, Git changes, In progress, Waiting on me, Next),
**Compact** (Goal, Waiting on me, Next) and **Review** (Goal, git diff stat, Risks, User messages).

## Languages

The board speaks Tern's language unless you pick one in Settings › General › Language: English and Simplified
Chinese ship (`tern-plugin/locales/en.toml` and `zh-Hans.toml`), and the board redraws when either changes. The pick
is kept in the plugin's data (`tern.kv`), not in `config.json`. The palette commands and widgets
follow it too; the names Tern takes from the plugin's manifest (the board in the block list and block picker, the
plugin's own name) stay in Tern's language. Built-in presets, columns and templates are named in the board's language (the files
keep only their ids); a name you give one stays as you typed it. Prompt columns are written in the language you
write to the agent in. A remote board uses the host's language; the host supplies translated labels to the client.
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
`tern plugin remove session-board`); it links the omp extension from the checkout too:

```sh
tern plugin link ./tern-plugin
```

Checks:

```sh
(cd tern-plugin/omp-extension && bun install && bun test && bunx tsc --noEmit)
(cd tern-plugin && tern plugin types . \
  && luau-lsp analyze --no-flags-enabled --definitions=@tern=tern.d.luau --platform=standard \
       agents.luau board.luau config.luau view.luau settings.luau host.luau window.luau i18n.luau \
       release.luau update.luau extension.luau snapshot.luau summary.luau ui.luau settingsui.luau \
       guard.luau progress.luau reminders.luau tasklabels.luau navigation.luau toolbar.luau tests/*.test.luau \
  && for t in tests/*.test.luau; do luau "$t"; done)
```

`OMP_SESSION_BOARD_UPSTREAM` (in Tern's environment) points update checks and installs at another git URL, such as
a fork or a local test repository.

While a board is open the host exports its groups to `<tern state>/plugin-data/session-board/rendered.json`
for diagnostics. The file is not a live status feed. The toolbar uses the same in-memory groups, without
exporting the board, migrating configuration or advancing retention cleanup when the last board closes.

## Releasing

1. Set the new version in `tern-plugin/plugin.toml` and `tern-plugin/omp-extension/package.json` (a test checks
   they agree; the board shows the plugin's, each session's state file the extension's).
2. Run the checks, commit and push to `main`.
3. Tag and publish: `git tag vX.Y.Z && git push origin vX.Y.Z`, then `gh release create vX.Y.Z --notes-file NOTES.md`.
   Boards on the Releases channel offer it at their next check.

## License

[MIT](LICENSE)
