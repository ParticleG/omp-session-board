# omp-session-board

One panel that tells you, for every agent session you run in parallel, where it stands:

| Column | Source |
| --- | --- |
| **Goal** | Column writer model |
| **Decided** | Your own messages, verbatim, recorded when you send them (no model) |
| **Done** | git: commits since tracking started and changed files (no model) |
| **In progress** | Column writer model |
| **Waiting on me** | Column writer model |
| **Next** | Column writer model |

The project has two halves that only share a [data contract](docs/contract.md):

- `omp-extension/`: the backend, an omp extension. `/board` turns tracking on for a session; a tracked session
  writes `~/.local/state/omp-session-board/v1/sessions/<sessionId>.json` every run.
- `tern-plugin/`: the frontend, a Tern window plugin. It draws every state file in one canvas and handles
  hide, show, delete, resume and go-to.

Another frontend (a web page) or backend (another agent) only has to read or write the same files.

## Install

Requires omp and Tern 0.9 or newer.

```sh
omp plugin link ./omp-extension
tern plugin link ./tern-plugin
```

Restart the omp sessions you want to track; Tern loads the plugin right away.

## Use

In an omp session:

| Command | Effect |
| --- | --- |
| `/board` | Toggle tracking for this session |
| `/board on [model]` | Track it; the optional model is the column writer's (default `@smol`, or `OMP_SESSION_BOARD_MODEL`) |
| `/board off` | Stop tracking; the card stays on the board, marked "tracking off" |
| `/board model <selector>` | Change the writer model, e.g. `@smol:high` or `provider/model` |
| `/board status` | Tracking, writer state and last error |

Tracking is stored in the session itself, so `omp --resume` continues it.

In Tern, run **Session Board** from the palette (`Ctrl+Alt+Shift+B`). Each card shows the six columns:

- **Go** focuses the session's pane. **Hide** moves the card into the collapsed **Archived** section, where
  **Show** brings it back and **Delete** stops tracking it (the omp session itself is untouched).
- When omp exits, the card stays, marked exited, with **Resume**: it opens a tab running
  `omp --resume <id>`. **Session Board: keep exited sessions on or off** hides exited cards instead.
- The LLM columns show `fresh`, `stale` (the writer has not caught up with the latest run yet) or
  `failed` (its last attempt failed; it retries on the next run), with their age.
- The status line counts sessions waiting on you.
- **Session Board: track focused omp session** / **stop tracking focused omp session** send `/board on`
  or `/board off` to the focused agent.

### Why there is no tab context-menu item

Tern's plugin API has no hook into the tab context menu: the only plugin menus are right-click menus on rows
of a plugin's own `table` nodes (`TableRow.menu`). The two palette commands above do the same job.

## How the columns are written

Decided and Done are written before each run settles. The other four come from a separate writer model run
by the extension (not omp's advisor: an advisor roster entry would replace the user's default advisor and
could not be switched per session). It works like an advisor: it keeps its own conversation
(`v1/writers/<sessionId>.jsonl`), each update sends only the transcript entries added since the previous
one, and omp compacts its history when it grows. Updates run in the background, coalesce when runs finish
faster than the writer, and retry twice before marking the columns `failed`.

## Development

```sh
cd omp-extension && bun install && bun test && bunx tsc --noEmit
cd tern-plugin && tern plugin types . \
  && luau-lsp analyze --definitions=@tern=tern.d.luau --platform=standard *.luau tests/*.luau \
  && luau tests/board.test.luau
```

The Tern plugin writes what it renders to `<tern state>/plugin-data/session-board/rendered.json`, so scripts
can compare the board with the state files.
