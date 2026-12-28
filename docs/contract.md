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

After publishing a state, the omp backend replaces `v1/sessions/.<sessionId>.rev` with a random revision
string, without any session content. This is an optional cache hint, not a second source of state. A frontend
must treat a missing state as absent regardless of its hint. The Tern host reads unhinted states directly,
reconciles unchanged hints every 30 seconds, and discards the cache when switching between summary and detail.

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
| `heartbeatAt` | Refreshed at least every 30 s while the backend runs. After 120 s without a heartbeat the backend is stale, not necessarily an exited session. |
| `activity` | `{state, since, message, question}` from omp's events: `working` includes continuations and pending background work; `waiting` lasts until the last question, tool approval or plan review closes; `done` is a successfully settled run, not a completed task; `failed` is a terminal assistant error, not a Writer failure; `idle` includes an interrupted run. `question` describes a wait; `message` is the first line of a reply. |
| `resume` | `{argv, cwd}`: the command that reopens the session. |
| `tracking` | Whether the session is analysed. Untracked files carry no columns, messages or task results and have a disabled Writer. |
| `trackingMode` | `basic` (presence only), `actions` (tasks only), or `full` (tasks and preset). Older backends omit this field: read `tracking` as before. Do not send an actions-only request to one of them: it could start full tracking. |

An untracked session's file is removed when its omp exits. A tracked one stays, with `live: false`, when the board
config's `keepExited` is on and its omp session file exists, and is removed otherwise; a session whose omp file is
gone at exit (`/delete` removes it before omp switches to a new session, a session without a reply was never
written, an in-memory one has none) also loses its writer file. A frontend deletes the state and writer files of a
tracked exited session (`endedAt`, or the last `heartbeatAt` of a crashed process) once its `sessionFile` is gone,
or it exited more than `exitedRetentionDays` ago. It deletes only after watching the file qualify for two minutes
without a pause (after a sleep every heartbeat is old until the backends write again), and never a session Tern
still owns in a pane, including during hibernation. Tern's `hibernated` covers both sleeping and
waking. The host projects this separately from the backend state; a PTY child PID may identify a
shell, and a remote pane may have no reported PID. Neither is a session or messaging identity.

Local follow-ups may read a sleeping pane's stopped turn without resuming it. The host helper
rechecks the unique pane, file and session ID before reading and again before model dispatch.
Only an absent snapshot or an offline or stale, explicitly untracked basic omp snapshot at rest
qualifies. Pending controls, unreadable state and ambiguous ownership disallow the read. The
normal archive and follow-up preferences apply, including the separate model opt-in. A rule
check with no match is not proof of completion. Manual dispositions refer to the original
assistant entry. The decision cache stores opaque keys, decision codes, turn indices, failure
categories and expiry times, never excerpts or provider error text. A quota cooldown applies
across sessions using that model (5 minutes to 24 hours, 15 minutes without a retry hint).

A tracked session adds:

| Field | Meaning |
| --- | --- |
| `turn` | Agent runs completed since tracking started. |
| `preset` | `{id, name}` of the board preset its columns follow; `name` is `""` for a built-in preset (see [Names](#names)). In `actions` mode this is `null`, `columns` and `messages.items` stay empty, and neither Git nor preset commands run. |
| `tasks` | Optional versioned task analysis, independent of the preset and its attention columns (below). |
| `messages` | The user's own messages, verbatim (outer whitespace trimmed), recorded when submitted. Slash commands and `!`/`$` lines are not recorded. The newest 200 are kept; `dropped` counts the rest. An optional `entryId` identifies the corresponding user entry. Tree navigation retains recorded messages from the selected branch; clearing the session removes them all. |
| `columns` | The preset's columns, in order (below). |
| `writer` | The column writer: configured `model`, `resolved` model (the fallback's after omp switched to it), `state`, `coveredTurn`, last run time and error, `lastDelta` (the transcript range of the last successful update), `retries` (automatic retries scheduled since the last success) and `retryAt` (when the next one runs; `null` when the writer waits for the next run). |

### Task progress

`tasks` is `{version: 1, updatedAt, items}`. `updatedAt` is the time of the last successful analysis.
An empty `items` array means the Writer found no tasks, not that the work is complete. A missing `tasks`
field means no structured result yet (including an older backend). Only then use the legacy attention columns
for tasks. A task is:

| Field | Meaning |
| --- | --- |
| `id` | Stable within the session and branch, 1–48 ASCII letters, digits, `_` or `-`. |
| `title`, `goal` | Short name, then the user's request including any acceptance criteria. No omp `/goal` is required. |
| `delivered`, `remaining` | Separate arrays of supported results and necessary steps, not a Git diff or optional suggestions. |
| `status` | `active` (still moving), `continue` (stopped with required work left), `decide` (choice or approval), `act` (manual step), `review` (agreed acceptance), `external` (waiting on others), `blocked`, `paused`, `completed`, `abandoned` or `unknown`. A pause or cancellation requires a user instruction; interrupting a run alone does not close a task. |
| `owner`, `next` | `me`, `agent`, `external` or `none`, and the first required step or `""`. |
| `evidence` | Short quotation verified against a single user, assistant, tool result or compaction record in the current transcript delta. Whitespace may be normalised. The Writer interprets the quotation; it is not an independent verification of delivery. |
| `updatedAt` | Time of this task's last change. Reanalysis with the same result does not advance it. |

The Writer returns changes under `$tasks`, not a configurable column ID. The backend merges them by ID,
retaining unresolved items when another topic starts. The latest snapshot holds up to 24 tasks, making room
by retiring the oldest completed or abandoned items first. Invalid changes, duplicate IDs and more than
24 open tasks fail the update instead of dropping open work. There is no second model call for
tasks, even with custom columns. A preset with no prompt columns still gets task analysis. Opening a view,
reading a reply and host-local task marks do not change the session's Writer results or omp Goal or Todo.

`writer.state` distinguishes an analysis in progress (`running`) from a failure (`failed`). On failure keep
the previous result and indicate it may be stale. An `idle` Writer with no result may still be waiting for its
first analysis. Compare `writer.coveredTurn` with `turn` and `writer.invalidatedThrough` before treating a
result as current. Opening another run does not erase unresolved items.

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
| `pending` | Not yet analyzed or read. |
| `fresh` | Written or confirmed for the latest run (`coversTurn` equals `turn`); for raw and command columns, read at the end of the latest run. |
| `stale` | A column awaiting an update or left unconfirmed by the Writer. An omitted attention column stays stale even after a successful analysis; reopening the session does not rerun the Writer for it. |
| `failed` | A prompt column behind while the writer's last attempt failed (`writer.lastError`), or a command that failed, or git that could not be read (`error`). |

A prompt column may ask for a decision only when the writer is idle, `writer.coveredTurn` and the column's
`coversTurn` both equal the current `turn`, the update has a timestamp and the column is fresh. An omitted
attention column remains `unconfirmed: true` until an explicit replacement, even on same-turn reanalysis. An aborted
run invalidates the previous decision without incrementing `turn`. The optional `writer.invalidatedThrough`
identifies the last invalidated turn, including turn zero. A retry after a restart cannot reconfirm an invalidated
decision with an unchanged (`null`) value. Old text is still available for reading.

Raw columns are read when tracking starts and at the end of every run, before the run settles; raw columns on
`user_messages` also update as the user types. Command columns run at the same moments, in the background. Prompt
columns follow when the writer finishes. `updatedAt` is when a column was last written or confirmed.

### Writer deltas

The first task analysis reads a bounded recent transcript starting no earlier than the latest compaction
summary, including work before tracking. It need not cover the whole conversation; the first delta has
`fromEntry: null`. This does not backfill raw user messages or Git changes. A current legacy card waits for
its next normal update. Subsequent updates send only the entries after `writer.lastDelta.toEntry` and
the current task list. A missing cursor restarts from the recent tail (`reset` indicates a cursor miss).
Tree moves, branch rollbacks and `/clear` discard the previous branch's task results and Writer history.
Failed and superseded updates cannot advance the successful cursor.
When a refused request requires rebuilding the Writer's conversation, the replay supplies context only.
Only records in the original delta can support task changes.

## Configuration

`v1/config.json`, `{"schema": "omp-session-board/config@1", …}`. The backend writes the defaults when the file
is missing and re-reads it when it changes; a field it cannot read takes its default unless noted below.

| Field | Default | Meaning |
| --- | --- | --- |
| `commandShell` | `"pwsh"` on Windows, `"sh"` elsewhere | Interpreter for command columns. An unknown value fails the column. Missing in older files: custom commands still use `sh -c`, but on Windows exact built-in commands run as PowerShell equivalents. Windows needs PowerShell 7.2+ and for `sh` commands the first `sh.exe` on `PATH`. |
| `autoTrack` | `false` | Automatically start **full** tracking on new main sessions, except in-memory ones. An explicit `/board off` wins. |
| `autoTrackActions` | `false` | Equivalent opt-in for `trackingMode: "actions"`. Keep `autoTrack` false so older extensions cannot start a full preset. |
| `trackingMode` | `full` | Default when starting tracking. `basic` disables automatic tracking; `actions` and `full` use the Writer. An absent mode keeps legacy behavior; an explicit `null` or invalid mode disables automatic tracking. Tracking stays off by default. Already tracked sessions keep their chosen mode on resume; existing tracked sessions without a mode remain full. |
| `notifyForeground`, `notifyBackground` | `false` | Separate opt-ins for foreground and background reminders; neither starts tracking. |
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
| `track` | Starts full tracking with `mode: "full"`. With no mode, legacy `track` and `/board on` use actions if configured, otherwise full. Stop before switching a tracked session's mode. |
| `track-actions` | Starts actions-only tracking. This distinct action is ignored by older processes; they would interpret `track` with an unfamiliar mode as full consent. |
| `untrack` | Stops tracking: clears tasks, columns, messages and Writer history; the session stays listed by its presence. |
| `retry` | Requests another attempt at a failed analysis now, including after automatic retries ran out. Does not enable tracking or rerun the main agent. |

The backend watches the control folder and applies a request at once (at the latest at its next 30 s heartbeat),
then deletes it. A request for a session whose backend is not running stays until that session starts, which
applies it: an exited session the board deleted resumes untracked.
