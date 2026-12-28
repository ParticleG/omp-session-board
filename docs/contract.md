# Data contract

Backends (the omp extension today) publish one JSON file per agent session and read a shared board
configuration. Frontends (the Tern plugin today) read those files, edit the configuration, and send requests
through control files. Either side can be replaced without touching the other as long as it keeps this contract.

## Directory

`$OMP_SESSION_BOARD_DIR`, else `$XDG_STATE_HOME/omp-session-board`, else `~/.local/state/omp-session-board`.
On Windows the last choice uses `USERPROFILE` unless an existing board has a `v1` directory under
`$HOME/.local/state/omp-session-board` or `USERPROFILE` is unset. An explicit board directory takes precedence
even when Tern and omp inherit different home folders.

| Path | Writer | Readers | Content |
| --- | --- | --- | --- |
| `v1/sessions/<sessionId>.json` | backend | frontends | Session state, `omp-session-board/session@2` ([schema](../schema/session.v2.schema.json)) |
| `v1/config.json` | frontends (backend writes the defaults once) | both | Board configuration, `omp-session-board/config@1` |
| `v1/models.json` | backend | frontends | Model selectors the backend can resolve, for model pickers |
| `v1/control/<sessionId>.json` | frontends | backend | One pending request (below) |
| `v1/writers/<sessionId>.jsonl` | backend | backend | The column writer's own conversation; a frontend deletes it only with an exited session it deletes |

`sessionId` matches `^[A-Za-z0-9._-]+$` and does not start with `.`. For omp it is the session id that
`omp --resume <id>` accepts. A frontend skips session files with any other `schema` value (a backend of an older
version still running writes `session@1`; it moves to `session@2` when that process restarts).

### Atomicity

Every writer writes a file to a hidden temporary file in the same directory, then renames it over the target, so
a reader sees the old file or the complete new one. Readers ignore names starting with `.` and any file that fails
to parse (the backend keeps the last config it could parse).

## Session state

Validated by [`schema/session.v2.schema.json`](../schema/session.v2.schema.json) (JSON Schema 2020-12). Times are
ISO 8601 UTC strings.

Every omp main session publishes a file while it runs, tracked or not:

| Field | Meaning |
| --- | --- |
| `sessionId`, `title`, `cwd`, `sessionFile` | Identity. `title` is the session name, else the folder name. `sessionFile` is the omp session file `omp --resume` reopens, `null` for an in-memory session; omp writes it only once the session holds a reply. |
| `backend` | `{kind, pid, version, commit}` of the process that writes the file; `version` is the extension's (absent from backends before 0.4.0) and `commit` the commit its Tern plugin was installed from, when known (Tern's install from git, or the board's updater), so a frontend can tell which sessions still run an older build. |
| `tern.pane` | Tern pane id the backend runs in (`TERN_PANE`), or `null` outside Tern. |
| `live`, `endedAt` | `live` is `false` once the backend exited cleanly. |
| `heartbeatAt` | Refreshed at least every 30 s while the backend runs. A live file whose heartbeat is older than 120 s belongs to a process that died without exiting. |
| `activity` | `{state, since, message, question}` from omp's own events: `working` (a run is going), `waiting` (an `ask` form, a tool approval or a plan review is open; `question` says what), `done` (the last run ended; `message` is the first line of its last reply), `idle` (nothing ran since the process started). |
| `resume` | `{argv, cwd}`: the command that reopens the session. |
| `tracking` | Whether the session is summarised. Untracked files carry no columns, messages or writer state. |

An untracked session's file is removed when its omp exits. A tracked one stays, with `live: false`, when the board
config's `keepExited` is on and its omp session file exists, and is removed otherwise; a session whose omp file is
gone at exit (`/delete` removes it before omp switches to a new session, a session without a reply was never
written, an in-memory one has none) also loses its writer file. A frontend deletes the state and writer files of a
tracked exited session (`endedAt`, or the last `heartbeatAt` of a crashed process) once its `sessionFile` is gone,
or it exited more than `exitedRetentionDays` ago. It deletes only after watching the file qualify for two minutes
without a pause (after a sleep every heartbeat is old until the backends write again), and never a session Tern
shows running in a pane.

A tracked session adds:

| Field | Meaning |
| --- | --- |
| `turn` | Agent runs completed since tracking started. |
| `preset` | `{id, name}` of the board preset its columns follow; `name` is `""` for a built-in preset (see [Names](#names)). |
| `messages` | The user's own messages, verbatim (outer whitespace trimmed), recorded when submitted. Slash commands and `!`/`$` lines are not recorded. The newest 200 are kept; `dropped` counts the rest. |
| `columns` | The preset's columns, in order (below). |
| `writer` | The column writer: configured `model`, `resolved` model (the fallback's after omp switched to it), `state`, `coveredTurn`, last run time and error, `lastDelta` (the transcript range of the last successful update), `retries` (automatic retries scheduled since the last success) and `retryAt` (when the next one runs; `null` when the writer waits for the next run). |

### Columns

Each column is `{id, label, icon, method, source, height, attention, text, attentionKind, items, updatedAt,
coversTurn, status, error}`. `method` and `source` come from the preset (see [Configuration](#configuration));
`items` holds list sources shown raw (`{text, detail, icon, at}`, newest first), `text` everything else. A prompt
column's `text` is CommonMark (paragraphs, `-` lists, bold, code; no headings); a command column's is plain output.
`attentionKind` is the writer's reading of an attention prompt column: `decide` (something to choose, answer or
approve), `act` (only a step the user takes themselves) or `none`; `null` when unclassified (other columns, or a
file from an older backend, which lacks the field).

| `status` | When |
| --- | --- |
| `pending` | Never written yet. |
| `fresh` | Written or confirmed for the latest run (`coversTurn` equals `turn`); for raw and command columns, read at the end of the latest run. |
| `stale` | A prompt column the writer has not caught up with yet (it runs asynchronously). |
| `failed` | A prompt column behind while the writer's last attempt failed (`writer.lastError`), or a command that failed, or git that could not be read (`error`). |

Raw columns are read when tracking starts and at the end of every run, before the run settles; raw columns on
`user_messages` also update as the user types. Command columns run at the same moments, in the background. Prompt
columns follow when the writer finishes. `updatedAt` is when a column was last written or confirmed.

### Writer deltas

Each update sends the writer only the transcript entries after `writer.lastDelta.toEntry`. When that entry is no
longer on the session's branch (compaction, `/branch`, `/tree`, `/clear`), the next update starts again from the
latest compaction summary and sets `lastDelta.reset`.

## Configuration

`v1/config.json`, `{"schema": "omp-session-board/config@1", …}`. The backend writes the defaults when the file
is missing and re-reads it when it changes; a field it cannot read takes its default unless noted below.

| Field | Default | Meaning |
| --- | --- | --- |
| `autoTrack` | `false` | Track every new main session without `/board on`, except in-memory ones (no `sessionFile`: nothing can resume them); a session's own `/board off` still wins. |
| `commandShell` | `"pwsh"` on Windows, `"sh"` elsewhere | Interpreter for command columns. An unknown value fails the column. Missing in older files: custom commands still use `sh -c`, but on Windows exact built-in commands run as PowerShell equivalents. Windows needs PowerShell 7.2+ and for `sh` commands the first `sh.exe` on `PATH`. |
| `keepExited` | `true` | Keep tracked sessions on the board after their omp exits. |
| `exitedRetentionDays` | `7` | Days an exited tracked session is kept before its files are deleted; `0` keeps it. Resuming it later starts with a new state file. |
| `idleAfterMinutes` | `30` | A finished run the user has not looked at shows as "done" this long, then "idle". |
| `writerModel` | `@smol` | Writer model or role selector (with an optional `:level`) for sessions without their own (`/board model`). A role without a level uses its configured one. |
| `writerFallbackModel` | `""` | Selector omp moves the writer to when the writer model fails a request (its `retry.fallbackChains`); empty for none. |
| `writerHistoryTokens` | `64000` | Tokens of writer history before omp compacts it (`compaction.thresholdTokens`); `0` keeps omp's default; otherwise at least 8000. |
| `writerRetries` | `4` | Automatic retries of a failed update, counted from the last success; `0` waits for the session's next run. |
| `writerRetryMinutes` | `5` | Minutes before the first automatic retry. A provider-named wait (`retry-after-ms=` in the error) is used instead, at least a minute. |
| `writerRetryExponential` | `true` | Doubles the wait for each further retry, up to an hour. |
| `activePreset` | `status` | The preset tracked sessions follow. They switch at their next heartbeat or run. |
| `presets` | `status`, `compact`, `review` | `[{id, name, columns}]` |
| `templates` | | `{prompts: [{id, label, prompt}], commands: [{id, label, command}]}` offered by settings editors. |

### Names

Built-in presets, columns and templates have no name in the files: their `name` or `label` is `""` or absent, and a
frontend names them by `id` in its reader's language. The Session Board's catalogs (`tern-plugin/locales`) hold
them as `presets.<id>`, `columns.<id>`, `templates.prompts.<id>` and `templates.commands.<id>`. A name the user
gives is stored and shown as it is. A label equal to the `id` counts as none: backends before 0.5.0 filled it in,
and their files spelled out the English names, which the Session Board drops from `config.json` on its first read.

A column definition is `{id, label, icon, method, source, command, prompt, height, limit, attention}`:

| Field | Meaning |
| --- | --- |
| `id` | `^[A-Za-z][A-Za-z0-9_-]{0,39}$`, unique in its preset; a column keeps its value across preset edits while `id`, `method` and `source` stay. |
| `label` | The column's own name; `""` or absent for a built-in column, named by `id`. |
| `source` | What it reads: `transcript` (prompt columns: what is new since the last update; otherwise the last `limit` lines), `user_messages`, `assistant_messages`, `last_assistant`, `tool_calls`, `git` (commits and changed files since tracking started, measured against the tree as it was then; when the session's folder became a repository only later, or the session was forked from one in another folder, since the backend first saw that repository; a session outside a git repository leaves out the columns that read it), `none`. |
| `method` | `raw` shows the source; `command` runs `command` with `commandShell` in the session's folder, the source text on stdin (15 s limit); `prompt` has the writer model write it following `prompt`. |
| `height` | Lines a frontend shows before the column scrolls. |
| `limit` | Most recent items (or transcript lines) a raw or command source keeps. |
| `attention` | What the column names for the user once the agent's turn has ended with nothing blocking, while it is `fresh`, puts the session in Decide or To do by its `attentionKind` (unclassified text other than "none" counts as Decide). A `stale` or `failed` column still holds an earlier run's text and counts for nothing. |

## models.json

`{"schema": "omp-session-board/models@1", "updatedAt", "roles": [{id: "@smol", model: "provider/id"}], "models":
["provider/id", …]}`, written by each backend when it starts.

## Control requests

A frontend asks the backend to do something by writing `v1/control/<sessionId>.json` atomically:

```json
{ "schema": "omp-session-board/control@1", "action": "untrack", "at": "2026-11-17T08:00:00.000Z" }
```

| `action` | Backend behavior |
| --- | --- |
| `track` | Starts tracking the session (as `/board on`). |
| `untrack` | Stops tracking: clears the columns, messages and writer history; the session stays listed by its presence. |

The backend watches the control folder and applies a request at once (at the latest at its next 30 s heartbeat),
then deletes it. A request for a session whose backend is not running stays until that session starts, which
applies it: an exited session the board deleted resumes untracked.
