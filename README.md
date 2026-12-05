# omp-session-board

One panel for every omp session you run in parallel, grouped by who needs you, with a status card for the ones
you track.

```text
Agents 6                                   ✦ @smol · deepseek-flash ⌄   v0.2.0  ⚙
████████▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇▇░░░░░░░░░░░░
● 1 need you  ● 2 working  ● 2 done  ● 1 idle
⌄ Need you 1
  [π] API: Migrate billing                                 3m ago   → ⊘ ■ ⌄
      Question  Pick schema A or B?                    ~/work/api
⌄ Working 2 …
```

The project has two halves that only share a [data contract](docs/contract.md):

- `omp-extension/`: the backend, an omp extension. Every omp main session publishes what its agent is doing; a
  tracked one also keeps the columns of the active preset.
- `tern-plugin/`: the frontend, a Tern plugin. The board is a host-half block, so it opens and takes clicks in
  every window, remote clients included, even when the plugin is only installed on the host. Its window half
  lists every coding agent Tern runs on this machine (`cx.agents:list()`, the source of Tern's own agent panel),
  so agents without the extension, other agent programs included, show too.

Another frontend (a web page) or backend (another agent) only has to read or write the same files.

## Install

Requires omp and Tern 0.9 or newer, on the machine that runs the sessions.

```sh
omp plugin link ./omp-extension
tern plugin link ./tern-plugin
```

Restart omp sessions to load the extension. Open the board with **Session Board** in the palette
(`Ctrl+Alt+Shift+B` where the plugin is installed); a remote client opens it from the palette's block list.

## The board

**Head** (stays put while the groups scroll): the agent count, a bar of each group's share, and a legend whose
entries jump to their group (opening it). At the right, the writer model (a menu to switch it), the version and
the settings button. A narrow board drops the legend's words and the version.

**Groups**, in order: **Need you** (Tern's own: the agent blocks on you, in omp a question, an approval, a plan
review or another dialog), **Decide** and **To do** (the board's: the turn ended with nothing blocking, and a
tracked session's attention column, "Waiting on me", names what the last reply left for you; the writer model
tells whether you have something to choose, answer or approve, or only a step to take yourself, and anything to
decide makes it Decide), **Working**, **Done** (a finished run you have not looked at yet), **Idle**, **Exited**,
**Archived**. The first five start open. Need you, Working, Done and Idle follow the agent's state as Tern reports
it, so together with Decide and To do they count as Tern's Agents panel does; cards move between groups as the
state changes.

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
| Running, untracked | Track (omp only), Go, Hide; it has no columns to open. An omp that runs an older extension build starts tracking when it restarts |
| Exited (tracked) | Resume (a new tab in the board's session), Hide, Delete. Only sessions omp can reopen: one deleted with `/delete` (or by hand), never written (no reply yet) or in memory leaves the board |
| Archived | Show instead of Hide; Show returns an exited card to Exited, Resume moves it back to the active groups |

Go and Resume act through the `tern` command line from the host, so they reach remote windows too. Destructive
actions ask first in a strip at the bottom (Enter confirms, Esc cancels).

A tracked card opens to its columns. Each column is a folding section with its status (`fresh`, `stale` while the
writer catches up, `failed`, `pending`) and age, and scrolls inside the height set for it, so cards keep their size
as the content changes. Lists (your messages, git work, tool calls) draw as rows, writer text as Markdown, command
output as code.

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

## Settings

The gear opens Tern-style preferences, with search:

- **General**: track every session; keep exited sessions (turning it off asks, then deletes the exited tracked
  cards); how many days an exited tracked session stays before its card and tracking data are deleted (7 by
  default, archived ones included; 0 keeps them; the omp session itself stays resumable); how long a finished run
  stays in Done; the writer model, from the roles and models omp resolves or any selector you type.
- **Columns**: the active preset; rename, duplicate or delete presets; per column its label, icon, what it reads
  (transcript, your messages, agent replies, last reply, tool calls, git work, nothing), how it is extracted (raw,
  a command fed the source on stdin, or a prompt for the writer model, each with presets to start from), its height,
  how many items it keeps, and whether it marks what waits on you; move, add and remove columns.

Three presets ship: **Status card** (Goal, Decided, Done, In progress, Waiting on me, Next), **Compact** (Goal,
Waiting on me, Next) and **Review** (Goal, git diff stat, Risks, Decided).

## How prompt columns are written

A separate writer model run by the extension, not omp's advisor (an advisor roster entry would replace the default
advisor and could not be switched per session). It keeps its own conversation
(`v1/writers/<sessionId>.jsonl`); each update sends only the transcript entries added since the previous one, with
the columns' instructions and the deterministic facts (your messages, git work, other sources a column names), and
omp compacts its history when it grows. Updates run in the background, coalesce when runs finish faster than the
writer, and retry twice before marking the columns `failed`. A role selector without a level (`@smol`) uses the
level configured for that role.

## Development

```sh
cd omp-extension && bun install && bun test && bunx tsc --noEmit
cd tern-plugin && tern plugin types . \
  && luau-lsp analyze --definitions=@tern=tern.d.luau --platform=standard \
       board.luau config.luau view.luau settings.luau host.luau window.luau tests/*.test.luau \
  && luau tests/board.test.luau && luau tests/config.test.luau
```

The board block writes what it renders to `<tern state>/plugin-data/session-board/rendered.json`, so scripts can
compare the board with the state files.
