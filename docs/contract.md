# Data contract, version 1

Backends (the omp extension today) publish one JSON file per tracked session. Frontends (the Tern plugin
today) only read those files and send requests through control files. Either side can be replaced without
touching the other as long as it keeps this contract.

## Directory

`$OMP_SESSION_BOARD_DIR`, else `$XDG_STATE_HOME/omp-session-board`, else `~/.local/state/omp-session-board`.

| Path | Writer | Readers | Content |
| --- | --- | --- | --- |
| `v1/sessions/<sessionId>.json` | backend | frontends | Session state, [schema](../schema/session.v1.schema.json) |
| `v1/control/<sessionId>.json` | frontends | backend | One pending request (below) |
| `v1/writers/<sessionId>.jsonl` | backend | backend | The column writer's own conversation; private |

`sessionId` matches `^[A-Za-z0-9._-]+$` and does not start with `.`. For omp it is the session id that
`omp --resume <id>` accepts.

### Atomicity

Backends write a session file to a hidden temporary file in the same directory (`.<name>.<pid>.<uuid>.tmp`),
flush it, then `rename` it over the target. A reader therefore sees the old file or the complete new one.
Readers must ignore names starting with `.` and any file that fails to parse.

## Session state

Validated by [`schema/session.v1.schema.json`](../schema/session.v1.schema.json) (JSON Schema 2020-12). Times
are ISO 8601 UTC strings.

| Field | Meaning |
| --- | --- |
| `schema` | Always `omp-session-board/session@1`. A frontend skips files with any other value. |
| `sessionId`, `title`, `cwd`, `sessionFile` | Identity of the session. `title` is the session name, else the folder name. |
| `backend` | `{kind, pid}` of the process that wrote the file (`kind` is `omp`). |
| `tern.pane` | Tern pane id the backend runs in (`TERN_PANE`), or `null`. |
| `tracking` | `false` after the user turned tracking off; the file then stops changing. |
| `live`, `endedAt` | `live` is `false` once the backend exited cleanly; `endedAt` says when. |
| `heartbeatAt` | Refreshed at least every 30 s while the backend runs. A live file whose heartbeat is older than 120 s belongs to a process that died without exiting cleanly. |
| `turn` | Agent runs completed since tracking started. |
| `resume` | `{argv, cwd}`: the command that reopens the session, e.g. `["omp","--resume","<id>"]`. |
| `decided` | The user's own messages, verbatim (outer whitespace trimmed), recorded when submitted. Slash commands and `!`/`$` lines are not recorded. The newest 200 are kept; `dropped` counts the rest. |
| `done` | From git, not a model: `commits` made since tracking started (`baseline` → `head`), and `files` changed since then: compared with the tree as it was when tracking started, uncommitted edits included, so edits the user had already made are not counted (`status` is git's name-status letter, or `??` for files that became untracked since). `repo` is `null` and `error` is set outside a repository. |
| `columns` | `goal`, `inProgress`, `waitingOnMe`, `next`, written by the column writer model. |
| `writer` | The column writer: configured `model`, `resolved` model, `state`, `coveredTurn`, last run time and error, and `lastDelta` (the transcript range of the last successful update). |

### Columns

Each column is `{text, updatedAt, coversTurn, status}`:

| `status` | When |
| --- | --- |
| `pending` | Never written yet. |
| `fresh` | `coversTurn` equals `turn`: written or confirmed for the latest run. |
| `stale` | The session ran since; the writer has not caught up yet (it runs asynchronously). |
| `failed` | Behind, and the writer's last attempt failed (`writer.lastError`). It retries on the next run. |

`updatedAt` is when the writer last wrote or confirmed the column. Decided and Done are written before the run
settles; the columns follow when the writer finishes, so they can lag behind by one or more runs.

### Writer deltas

Each update sends the writer only the transcript entries after `writer.lastDelta.toEntry`. When that entry is
no longer on the session's branch (compaction, `/branch`, `/tree`, `/clear`), the next update starts again from
the latest compaction summary and sets `lastDelta.reset`.

## Control requests

A frontend asks the backend to do something by writing `v1/control/<sessionId>.json` atomically:

```json
{ "schema": "omp-session-board/control@1", "action": "untrack", "at": "2026-11-17T08:00:00.000Z" }
```

| `action` | Backend behavior |
| --- | --- |
| `untrack` | Turns tracking off for the session and deletes its session file and writer history. |

The backend reads and deletes the request at its next heartbeat (within 30 s). A frontend that removes a
session whose backend is not running deletes the session file itself; a backend that resumes the session
later reads the request and stays off.
