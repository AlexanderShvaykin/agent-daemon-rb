# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

## [0.25.0] - 2026-12-25

### Added
- Reliable Mattermost mention delivery (WebSocket liveness + off-reactor REST reconciliation, stdlib only):
  - `Mattermost::Listener`: replaces Faye's fire-and-forget `ping: 30` with callback-tracked `ping`/`pong` heartbeats (`heartbeat.interval_seconds`, default 30s; `heartbeat.timeout_seconds`, default 90s), authentication `hello` timeout (`heartbeat.auth_timeout_seconds`, default 15s), connection-generation fencing so delayed `:close` events from dead sockets are ignored, and a single-flight reconnect guard so simultaneous failures cannot schedule duplicate reconnects.
  - `Mattermost::Reconciler`: optional REST-API recovery loop (`reconciliation.enabled`, default `false` for backward compatibility) running in its own per-listener thread outside EventMachine so a hung REST API never stalls the reactor or other listeners. Runs on startup, after each successful reconnect, and periodically (`reconciliation.interval_seconds`, default 60s), handles channel and thread pagination, applies mention/DM rules equivalent to WebSocket, re-reads with `overlap_seconds` (default 60s), skips and records commands older than `max_replay_age_seconds` (default 1800s) for manual review instead of auto-executing them, and only advances the channel cursor when REST and work-item writes succeed.
  - `Mattermost::CheckpointStore`: atomic per-listener JSON state store (`<state_dir>/<listener_id>.json`) holding per-channel cursors, recorded `stale_skips`, and the latest `health` metrics snapshot. First enable anchors cursors at the current time without backfilling history.
  - `Mattermost::WorkItemStore`: single mutex-synchronized atomic YAML publisher shared by WebSocket and REST (`inbox -> done -> failed` lifecycle check plus bounded in-memory seen set), strictly deduplicating by `post_id` (multiple commands in one thread produce separate work-items).
  - `Mattermost::Metrics`: per-listener observability metrics (`websocket_state`, `last_pong_at`, `last_confirmed_at`, `reconnect_count`, `last_reconcile_at`, `recovered_mentions`, `duplicates_prevented`, `stale_skips`, `rest_errors`, `state_errors`) and structured JSON log events. `Reactor#metrics` exposes snapshots across listeners.
  - Config validation and defaults for `trigger.heartbeat` and `trigger.reconciliation` (with `state_dir` resolving relative to `project_path`, or defaulting to `mentions/<name>/state` when enabled).

## [0.24.2] - 2026-12-03

### Fixed
- Agents no longer inherit the daemon's rbenv ruby. A daemon started through an rbenv shim passed `RBENV_VERSION`, `RBENV_DIR` and the version's `bin` dir in `PATH` to every agent, so `ruby`/`bundle` in a project ran the daemon's version instead of the project's `.ruby-version`. When `RBENV_ORIG_PATH` is set, the child's `PATH` is restored from it and the three rbenv variables are unset; a runner's `env:` still overrides. rbenv records `RBENV_ORIG_PATH` only once per process tree, so a daemon launched from under another rbenv-run process gets that process's original `PATH`.

## [0.24.1] - 2026-11-19

### Fixed
- Mattermost replies exceeding the server's character limit are delivered as one short post with the complete text attached as `reply.md`, preserving the original channel and thread.
- Invalid Mattermost messages and HTTP 400 rejections when uploading a reply or creating its post move to `failed/` instead of retrying forever. Configuration, authentication, rate-limit and transient server failures remain retryable.

## [0.24.0] - 2026-11-15

### Added
- `pachca` trigger: `threads_require_summon: true` ignores replies in threads that never summoned the agent — nobody named it there, and it has not posted there. A bot hears every thread in the chats it belongs to, and without this each reply costs a full agent run only for the agent to decide to stay silent. Posting counts as summoned so that a thread the agent opened by answering in the channel keeps working. Checked cheapest first — the reply itself, the message the thread hangs off, then the thread — and a summoned thread is remembered for the life of the process. A failed read lets the message through rather than swallowing it; a rate limit is still raised. Off by default.
- `basecamp` trigger: a poller over the Basecamp notification inbox that turns "@agent, have a look" on a card, to-do or message into an agent run. Listing plus marking read is an explicit ack, the same shape as the `github` and `pachca` triggers, so this needs no webhook and no public URL — 37signals' own connector takes the other road and pays for it with a tunnel to the machine. Gates cheapest first: `type` in `trigger.kinds` (default `Mention`, because Basecamp's own product announcements arrive in the same inbox), `bucket_name` in `trigger.projects`, author in `trigger.allowed_users`.
- Assignments were the obvious queue and are the wrong one: a to-do assigned to the agent has no ack short of completing or unassigning it, both of which change somebody's board, and an assignment records what to do but never who asked — so the allowlist every other trigger enforces would have had nothing to check.
- The trigger reaches Basecamp through 37signals' `basecamp` CLI rather than over HTTP, the one place the triggers differ from each other. Basecamp is OAuth 2.1: no personal access token exists, an access token lives two weeks, and holding one means holding a refresh token and writing the rotated result back somewhere. This daemon owns no store, so an HTTP client would have had to invent one; the CLI refreshes on its own and the agent needs it installed anyway to answer, so the credential has exactly one keeper. No dependency comes with it — `Open3` and `JSON` are stdlib — but a binary must exist on the host, so `trigger` has no token key and a misconfigured host fails on the first poll rather than at config load.
- `trigger.allowed_users` matches a numeric person id or a display name, never an email address: Basecamp masks those in API responses for everyone but the authenticated user, so a list of addresses would silently match nobody. Projects are matched by name because that is all a notification carries — the bucket id appears only inside its URLs, so a rename narrows the scope to nothing.

### Changed
- A trigger outage is reported once, and its end is announced. Before, the `SYSTEM:<runner>` alert repeated every `MAX_CONSECUTIVE_ERRORS` failed polls for as long as the outage lasted — found in use, an upstream API answering 522 produced an identical alert every few minutes. Now the alert is written when the streak first reaches the threshold, later failures only log, and the first successful poll writes a `trigger_recovered` system message routed like the alert. A streak that ends below the threshold announces nothing, since it was never reported.
- System message files carry a per-runner sequence number. Two written within the same millisecond — an alert and the recovery right after it — used to get the same name, and the second silently replaced the first.

### Fixed
- Malformed YAML message files move to `failed/` instead of being retried forever and reported as transport outages. Valid messages behind them continue through the queue.

## [0.23.0] - 2026-09-19

### Added
- Runner key `env:` — a Hash of `NAME => String` layered over the process environment for that runner's agent only (configured backend and `fallback_agent` alike), default `{}`. The supervisor runs every workflow in one process, so a per-runner credential such as a reviewer bot's `GITLAB_TOKEN` can no longer be expressed through the shared environment without reaching every agent. `env` is validated at load (Hash, variable-name keys, String values; values are never echoed in errors), excluded from prompt template variables, and values resolved through `secret()` are redacted from console output and history as before.

## [0.22.0] - 2026-09-19

### Added
- Supervisor history storage (Story 5.1). A new optional `history:` block in the supervisor config (`enabled`, `database_path`, `busy_timeout_ms`, plus the retry, flush, paging and retention keys later stories read), every key defaulted and range-checked into the single `ConfigError`. The default store is `<config dir>/history/history.sqlite3`; a relative `database_path` resolves against the supervisor config directory.
- `AgentDaemon::Supervisor::History::Database` opens the store in WAL mode with a busy wait (see the Story 5.2 entry below) and `foreign_keys`, and runs versioned migrations in one `BEGIN IMMEDIATE` transaction keyed on `PRAGMA user_version`. Schema v1 holds `supervised_entity`, `run`, `run_event` and `restart_action`. A database newer than the code is refused, never downgraded.
- Storage is owner-only without touching the process umask: the directory is created `0700`, and the database file is pre-created `0600` with `O_EXCL` before SQLite opens it, so the `-wal`/`-shm` sidecars inherit `0600`. An existing file with broad permissions is tightened with a warning; a symlink, a non-regular file, or one owned by another user is refused.
- History is an observer: any failure to open it is one `[History]` log line and `history_state == :degraded`, and the fleet and console run on. `enabled: false` creates nothing on disk.
- The supervisor now writes history (Story 5.2). One `History::Writer` thread, named `history_writer`, subscribes to the `EventBus` before any supervised entity spawns and persists each run (`picked_up` → `started` → `finished`, correlated per entity; only observed events are stored), its ordered lifecycle events, and every restart action (coalesced actor set, request and completion time, source and target generation). Restart actions are no longer in-memory only. Timestamps are stored as ISO-8601 UTC with milliseconds.
- Each drained batch commits in one transaction behind a committed-seq watermark, so re-applying a batch writes nothing twice. A batch that fails is rolled back, logged once as a `[History]` error with its record count, and retried (see the Story 5.3 entry below). A writer that cannot start degrades history like an open failure does.
- The history connection waits on a held lock with sqlite3's `busy_handler_timeout`, which releases the GVL between retries, instead of `busy_timeout`, which held it and would have frozen every runner thread for the wait. `History::Database#busy_timeout_ms` exposes the configured value, since `PRAGMA busy_timeout` reads 0 once a handler is set.
- `history.shutdown_flush_seconds` is now consumed: shutdown waits that long for the writer's final drain, and leaves the store open with a warning naming the number of unflushed accepted records if it did not finish (Story 5.3).
- History no longer loses data silently (Story 5.3). A batch that fails to commit is re-applied up to `history.write_retry_count` times, sleeping `min(100 ms × 2^(n-1), write_retry_backoff_ceiling_ms)` before retry `n`; when retries run out, one `[History] gap:` error names the record count, seq range and retry count, and the writer carries on with later batches. Bus records evicted before the writer read them are one `[History] gap:` warn with the count; nothing is synthesized for them. Log lines never carry field values.
- A writer that lost a batch, or whose thread died unasked, is degraded for the rest of its life, and `Master#history_state` reports `:degraded`.
- Schema v2 adds `run.incomplete`. Before its first write the writer marks every run a previous master left open as `incomplete = 1` (logged once with the count), and a run displaced by a newer run of the same entity is marked the same way; `reason` and `finished_at` stay NULL. A restarted master's rows coexist with the old history. The migration is one-way: an older gem refuses a v2 store (`UnsupportedSchemaError`) and runs with history degraded.
- History stores agent output and error detail (Story 5.4). Schema v3 adds `run_output` (`run_id`, `seq`, `stream`, `text`, unique per run and seq) and the `run` columns `output_truncated`, `output_incomplete` and `error_summary`. The writer observes the same redacted `OutputPipeline` the live tail reads through a bounded, non-blocking `History::OutputQueue`, so producers never wait on SQLite. A run's lines commit before, or with, its completion. Each run keeps at most `output_buffer_bytes` of text: the oldest rows go first, never the newest, and `output_truncated` is set. Lines evicted from the queue set `output_incomplete`. A `failed` run gets `error_summary` as JSON `{"reason":"failed","attempt":N,"last_stderr":...}`; other reasons leave it NULL. `last_stderr` is the last *retained* stderr line, so once `output_truncated` or `output_incomplete` is set it can be older than the real last line, or null. The per-run cap bounds each run, not the store: total growth is bounded only by retention (Story 5.6). Output no run can claim, or still pending at a stop, is dropped with one `[History] gap:` warn carrying counts only. The migration is one-way: an older gem refuses a v3 store and runs with history degraded.
- The console browses persisted history (Story 5.5). `GET /history` lists every persisted run newest first (workflow, entity, work item, attempt, generation, start time and a text result label: `ok`, `failed`, `timeout`, `killed`, `incomplete`, or `running` when no finished event is recorded and the run is not marked incomplete — while the writer is healthy that means the run is still open; a writer that degraded mid-run leaves such rows `running` until the next master marks them `incomplete`). `GET /history/entity?id=` shows one entity's runs and its restart actions, and `GET /history/run?id=` shows one run's identity, transitions, error summary and captured output, with explicit notices for a truncated beginning, incomplete capture, and no output. Paging is exclusive seek pagination on `(started_at, id)` with `history.page_size` rows per page (now consumed), so runs inserted between pages never repeat. Entities no longer in the fleet stay listed with an "absent from current fleet" badge. Every page gains a primary Fleet / History navigation, and the entity page links to its persisted history. History pages are static snapshots without the live-update script; since they carry no stream, a new `HistoryAuthorization` middleware between `Auth` and `App` re-checks GitLab group membership on every history request (still at most one GitLab lookup per 60 s recheck interval), so a revoked operator is redirected to login and loses access to persisted output within that interval instead of at `session_ttl`.
- The console reads through `History::Reader`, a second, lazily opened, `query_only` SQLite connection built by the master next to the writer and closed before it at shutdown; the writer's connection is never shared. A malformed or unknown id is the existing non-disclosing 404. When history is disabled or a read fails, the history pages answer 503 "History unavailable" and log `[Console] history read failed: <ExceptionClass>` only; the next request reopens the connection, and the writer and the fleet are unaffected.
- History expires automatically (Story 5.6). The history writer thread prunes at startup and then every `history.prune_interval_seconds`, deleting runs (with their events and output) that finished more than `history.retention_days` ago, crash-incomplete runs by start time (the live master's open runs are never pruned), restart actions by request time, and entities no row references that are no longer in the config — at most `history.prune_batch_size` per transaction, with ordinary writes serviced between batches. The three retention keys are now consumed. No cron, no second process, no `VACUUM`: the file does not shrink, and freed pages are reused. A failed batch rolls back, logs `[History] prune failed: <Class>: <message>`, and is retried at the next interval; shutdown starts no new prune.
- `/history` shows the retention period and the last successful prune ("Not yet run" until the first cycle after a master start), and every history page shows a "History degraded:" warning (`role="status"`, text, not colour) when the writer lost data, the last prune failed, or its status could not be read. The fleet and entity pages never show it, and `/healthz` is unchanged. `History::Writer#status` and `History::Reader#status` expose the snapshot; `Master::HISTORY_READER_FACTORY` now takes `(history_config, status)`.
- `docs/deployment.md` puts the database and its `-wal`/`-shm` files in the threat model and describes retention as a security control.
- `sqlite3` (`>= 2.0, < 3`) is a new runtime dependency, loaded lazily and only by the supervisor. The bound is looser than `~> 2.9` so `gem install` keeps working on Ruby 3.0/3.1 for core-only users.

## [0.21.1] - 2026-09-19

### Fixed
- The fleet list no longer shows a permanently disabled Restart button on every card, which read as a broken control. Each card now carries a "Restart →" link to the entity's detail page, anchored at the working restart control. The action itself stays on the detail page (AC1), so the list still carries no forms and no per-card CSRF tokens.

## [0.21.0] - 2026-09-11

### Added
- A message file may carry `skip: true` instead of a message, and the Messenger archives it without delivering. The line names the file when the agent left no `task_key` in it — nothing obliges it to restate the work item in a file that carries no reply, and the point of logging a silence is being able to check it later. This is how an agent says it deliberately has nothing to add — needed because a trigger with `expects_message_file?` set reads a missing file as a failed run and retries it, so silence and failure have to be told apart and only the agent knows which one it is. Archiving acks the work item: the decision not to answer is final, not deferred. The agent's `reason` is logged at info, because a wrong silence is otherwise indistinguishable from a lost message.

## [0.20.1] - 2026-09-11

### Fixed
- The `pachca` thinking indicator appears only when the message names the agent. A bot sees every message in the chats it belongs to, so reacting to each one put it visibly in the middle of conversations nobody involved it in — and taking the reaction down afterwards does not unsee it. Found in use. An implicit question is still answered, it just gets no spinner first, which is the cheaper mistake; `trigger.thinking_requires_mention: false` restores the old behaviour.
- The names come from one `GET /users/{bot_user_id}`, asked once and cached — a Pachca mention is plain text in the body, with no markup to key on. If that request fails the indicator falls back to always-on rather than never-on: a spinner where none was wanted is a smaller fault than a chat that looks ignored.
- Six attachment tests were defined twice in `test_runner_pachca.rb`, left over from the #12 rebase. Ruby redefines silently, so the later copy won and the suite stayed green while the earlier six never ran — and one of them carried a stale expectation that would have failed. Removed.

## [0.20.0] - 2026-09-08

### Added
- `github` trigger: a poller over the notification inbox that turns "@bot, take a look" on a pull request into an agent run. GitHub's notifications are already a queue — `GET /notifications?participating=true` plus `PATCH /notifications/threads/{id}` is read-plus-ack — so this needs no webhook and no public URL, the same shape as the `pachca` trigger. The agent posts the review itself with whatever CLI it has; the daemon decides when to wake it and who may ask.
- Three gates, cheapest first: `reason` (default `mention`, `review_requested`), a `PullRequest` subject, and `trigger.repos`. Only then is the comment fetched — that costs a request — to check its author against `trigger.allowed_users`. A notification whose comment cannot be read is not acted on: without knowing who asked, the gate cannot be applied, and acting anyway would make the allowlist decorative.
- The runner sets `expects_message_file?`, so the prompt asks the agent to write a one-line report after posting the review. Marking a notification read is a destructive ack, and a run that exits 0 having posted nothing would lose the request silently. The report doubles as a chat notification that a review landed.
- A `mention` must arrive as a comment. A thread comes back unread on *any* activity — a merge, a push, a label, and the review the runner just posted — and GitHub then points `latest_comment_url` at the pull request itself rather than at a comment. Reading an author from that URL yields the PR's author, who is exactly the person likely to be on the allowlist, so the gate opened. Found in use: one pull request reviewed twice, and every merge re-arming the rest. `review_requested` still needs no comment, since nobody types anything to ask for one.
- A comment by the agent itself never summons it, checked before the allowlist rather than through it. With no allowlist every author passes, and a review the agent posts brings the thread back unread — so the runner would have answered itself for as long as it ran. Costs one `GET /user`, asked once. Consequently a notification whose author cannot be read is refused even with no allowlist: acting without knowing who asked was the weaker half of the old rule.

## [0.19.0] - 2026-09-08

### Added
- The `pachca` trigger downloads a message's attachments and puts them in front of the agent: every file's local path in `{{files}}`, and images additionally on the backend's command line. A screenshot is now something the agent can look at rather than a fact it is told about.
- `Backend#run` takes `images:` and `Backend::Codex` turns them into `--image`. Beside the prompt rather than inside it, because a picture cannot be described into one — an agent that opens a PNG through the shell reads bytes. Backends whose CLI has no such flag ignore the argument, and `Runner::Base#run_images` returns nothing by default, so no other trigger changes behaviour.
- Attachments cost one `GET /messages/{id}` per acted-on item, because Pachca's event payload never carries them — its documentation says so outright ("по payload нельзя определить, есть ли у сообщения вложение"). Only items that passed the gates pay it, and message reads are rate-limited at ~10/s.
- The daemon downloads rather than leaving it to the agent, for two reasons: the file must exist before the backend can name it on the command line, and an agent told to fetch a URL may simply not bother. Files land under `<message_dir>/attachments/<message id>/` — the one directory the sandbox is already given, and a subdirectory the Messenger's top-level `*.yml` glob ignores.
- Failures never sink a run: an oversized file (`trigger.max_attachment_bytes`, 25 MB by default), a refusal from storage, or a missing message is logged and the answer goes on without it. `trigger.attachments: false` turns the whole thing off. Filenames come from whoever sent the message, so they decide the basename and nothing above it.

### Fixed
- Attachments on earlier thread messages are seen too. Only the triggering message's files were downloaded, so the ordinary shape — a screenshot, then "что тут не так?" a reply below it — left the agent with nothing to look at, and the transcript did not even name the file. Thread messages arrive from the context fetch already carrying their `files`, so this costs no extra API call: only the download.
- Two caps, because a thread is not a message: `trigger.max_attachments` (10) bounds downloads per run, and `trigger.max_images` (4) bounds how many pictures reach the model — a picture is expensive in a way a line of text is not. What does not fit is still named in the transcript with its path, so the agent can say which one it needs. The question's own images are never displaced by older ones.
- Downloads are filed by message id rather than event id, so two messages in one thread cannot collide over a filename.

## [0.18.0] - 2026-09-08

### Fixed
- A run that exits 0 without writing anything is no longer treated as a success. Agent CLIs report success for plenty of runs that produced nothing: an unauthenticated `claude -p` prints "Not logged in" and exits 0, a sandbox that refused the write leaves the agent explaining it could not save the file, a `message_dir` that does not exist does the same. For `Runner::File` that meant archiving an unprocessed work item — bad, but visible. For `Runner::Pachca`, which acknowledges by deleting the event from Pachca's history, it meant the question was gone and nobody learned it went unanswered. Found in use, on a real question.
- A runner that expects a reply now says so through `expects_message_file?` (default `false`), and a run leaving no new file in `message_dir` counts as a failure: attempt counted, work item kept, next cycle retries, exhaustion still reported through the usual `SYSTEM:<runner>` path. Opt-in because a runner whose agent is expected to act rather than write has no artefact to look for, and demanding one would turn working setups into failing ones.
- The reply check no longer calls a run silent because it reused a filename. Prompts name the reply after the work item ("write your answer to `<event id>.yml`"), so a retry — or a second summons on the same pull request, which GitHub reports under the notification id it used before — writes a name already sitting in `sent/` from the previous run. Comparing names alone declared that run empty and retried an answer the person had already received. The snapshot now carries each name's mtime and a run counts when a name is new *or* has been written again. Found in use, on a review that had been posted to GitHub and delivered to the chat while the daemon reported it as having produced nothing.
- Backend output comes back as UTF-8. `read_nonblock` hands back ASCII-8BIT, and appending a chunk carrying a single non-ASCII byte flipped the whole buffer to binary — so a `Result` stayed UTF-8 only as long as the agent spoke ASCII. Interpolating the binary one into a message raised `Encoding::CompatibilityError`, killing the runner thread at the exact moment it was trying to report a failure. Invalid sequences (a 4096-byte read can land mid-character) are scrubbed rather than raised over. Reaching this needed both a non-ASCII agent and a failure to report, which is why it surfaced only now: the reply check above is the first path that feeds agent prose into `create_error_message`.

## [0.17.0] - 2026-09-07

### Added
- The `pachca` transport attaches files. A reply YAML may carry `files:` — local paths, or a Hash with `path` plus an optional `name` (what the chat displays) and `file_type` (`image` renders inline, `file` attaches) — and the transport uploads each one before posting. The agent writes a path and nothing else: the three-step dance is the daemon's, not the prompt's.
- Uploading is three requests, and the middle one is not Pachca's: `POST /uploads` returns presigned S3 form fields, the bytes go to the storage host directly (no bearer token there — the signature is the authorization) and the returned key is what the message references. The signed policy fixes the field set and their order, and the storage stops reading the form at the `file` part, so the multipart body is assembled by hand rather than through `Net::HTTP#set_form`, which promises no order. The body is binary throughout: a PNG does not survive a transcode.
- The transfer happens at delivery rather than when the agent writes the file, because an upload is an orphan object on the storage until a message references its key — there is nothing to leak and nothing to clean up if the run fails before writing its YAML. A path that cannot be read raises, exactly like a half-written destination does: when the file *is* the answer, sending the text without it would look like a complete reply. `file_type` defaults from the extension because Pachca never infers it from the bytes — a screenshot sent as `file` arrives as a download link.

## [0.16.0] - 2026-09-05

### Added
- `codex` backend: OpenAI's Codex CLI as a first-class option alongside `claude` and `opencode`, selected the same way (`backend: codex`, with an optional `codex.model` and `codex.extra_flags`). It runs `codex exec` with `--sandbox workspace-write` plus an `--add-dir` for every directory the runner writes to. That sandbox choice is deliberate and stated in the class: the agent's whole output is a message YAML written into `message_dir`, so under the safer-sounding read-only sandbox a run would finish successfully having written nothing — and a trigger that acknowledges on success would then discard the work item. Codex's `--dangerously-bypass-approvals-and-sandbox` is *not* the counterpart of Claude's `--dangerously-skip-permissions`: Claude has no sandbox to disable, so copying the flag across would not equalise behaviour but remove a protection. Operators who want it can pass it through `codex.extra_flags`.
- `fallback_agent` now accepts a backend name as well as a `{command, args}` Hash: `fallback_agent: claude`. The Hash form inherits none of the flags a backend builds for itself, so writing a known agent as a raw command means restating `--add-dir`, `--model`, `--agent`, `--output-format` and `--dangerously-skip-permissions` by hand — and getting one wrong yields a fallback that fails exactly when it is needed. Naming the backend keeps its own command-building.

### Changed
- The `FALLBACK_AGENT=1` switch applies to every backend, not just `claude`. Whichever agent a runner normally uses is the one whose quota can run out. Runners without a `fallback_agent` are unaffected, and the switch remains process-wide by design — it exists for the case where one account's quota is exhausted and every runner has to move at once.
- `codex.model` is validated at config load, like `claude.model` and unlike `opencode.model`, so a typo surfaces on startup rather than hours later on the first work item.
## [0.15.1] - 2026-09-05

### Fixed
- Thread context now includes the message the thread hangs off. That message lives in the parent chat, not in the thread, so listing the thread returned every reply and not the question that started it — the one message that made the rest make sense. Found in use: an agent asked to follow up inside a thread it had opened saw only its own answer and reported the context as incomplete. A standalone thread reports no such message and is unaffected; a failed fetch warns and keeps the rest of the transcript.

## [0.15.0] - 2026-09-05

### Added
- `pachca` trigger: a poller over a Pachca bot's event history. Pachca offers only outgoing webhooks and this history endpoint — there is no realtime API — and the history needs no public URL (the bot's "save event history" setting works with an empty Webhook URL), so the daemon stays a purely outbound client and the core gains no HTTP server and no new dependency. Reading plus deleting makes the history a queue with an explicit ack, which lands on `Runner::Base`'s existing hooks unchanged.
- `pachca` transport: `POST /messages` with one bot token. No name-to-id cache and no channel to open first, because Pachca addresses everything by numeric id and a direct message creates its conversation on first contact. Destination by precedence: a `thread` entity pair → `reply_to_message_id` → any other `entity_id` → `user` → `chat_id` → `default_chat_id`.
- Answering "in the thread" is two different calls depending on where the question was asked: a message posted in a channel has no thread of its own, so its thread is created (idempotently) and answered in. The reply YAML states all three routing fields unconditionally and the transport decides — a prompt cannot be trusted to branch on that.
- `Runner::Base#before_attempt`, the first hook that fires *before* the backend rather than after it. `Runner::Pachca` uses it to add an `agent-thinking` reaction, for which Pachca renders a live timer; a run takes minutes, and a chat needs an acknowledgement sooner than that.
- Thread context: for a question asked in a thread, the last `context_messages` messages (default 50) are fetched and exposed as `{{thread_context}}`, the agent's own lines labelled `bot`. A reply in a thread is routinely unreadable on its own. Threads only — a question asked in a channel carries its own context. Above one page of 50 the client pages through the cursor, capped at 500.

### Changed
- `RateLimitError` moves up to `AgentDaemon` so every polling client can raise the kind `Runner::Base` already treats as pacing rather than failure. `Tracker::RateLimitError` remains as a subclass; existing configs, rescues and tests are unaffected.

### Security
- A `pachca` runner requires `trigger.bot_user_id`. The agent replies into the chat it reads, so without its own id it re-ingests its own answers as new questions and loops.
- An event the runner decides not to act on is deleted too. Otherwise every answer comes back as an event authored by the bot, the author gate drops it, nothing clears it, and once `limit` of them accumulate real questions are pushed off the first page and the runner goes deaf. One bot token must therefore belong to exactly one runner.
- `trigger.allowed_users` gates authors by id. While it is empty the right to command the agent is the right to talk to the bot; the effective scope is logged in one line at startup rather than left to be inferred from the config.

## [0.14.1] - 2026-09-03

### Fixed
- The Messenger now discovers outgoing message files with either the `.yml` or `.yaml` extension, processes the combined queue in lexicographic filename order, and preserves each filename and extension when moving successfully delivered messages to `sent/`.

## [0.14.0] - 2026-09-02

### Added
- Optional per-runner `fallback_agent` configuration for Claude runners. Exact process-wide `FALLBACK_AGENT=1` selects each configured fallback when the backend is constructed; this is startup-time selection, not an automatic retry after Claude fails. Other values, runners without the block, and OpenCode runners keep their existing backend.
- The fallback runs from `project_path` and receives its required `command`, every String in required `args` (an empty Array is valid), and the rendered prompt as one final shell-escaped argument. All OMP options, including permissions, model, agent, and extra directories, must be declared explicitly in `args`; Claude-generated flags are not inherited.
- Configured fallbacks reuse the existing timeout, output, cooperative cancellation, shutdown, and process-group lifecycle. Runner logs report the effective executable.

### Changed
- `fallback_agent` is validated eagerly as a closed `{command, args}` shape. Unknown keys, a blank/non-String command, and non-String arguments are rejected while configurations without the block remain backward compatible.

## [0.13.0] - 2026-08-19

### Added
- Epic 4 supervisor lifecycle: serialized crash/manual restart intents, per-generation cooperative `CancelToken` propagation across runners, Messenger, and the Mattermost reactor, generation-safe respawn, and ephemeral restart events with actor/request/completion times.
- Authenticated restart control on every supervised entity's console detail page — runners, Messengers, and the global Mattermost reactor — with an explicit fleet-wide confirmation step for the reactor, restart progress and delay visibility, and a configurable `restart_warning_margin_seconds`. The fleet list keeps its disabled placeholder; the working control lives on the detail page.

### Security
- `POST /restart` stays behind default-deny session auth, requires constant-time CSRF validation, accepts its id and confirmation flag only from the form body, derives its actor only from the session, and returns the fixed non-disclosing 404 for unknown ids.
- Every accepted restart emits one `Log.info` line naming the actor and target generation, so a manual restart leaves a record that survives the process.
- Any member of any `allowed_groups` entry may restart any entity: roles are validated but do not gate actions in v1 (FR15), and that includes the fleet-wide reactor.

### Known limitations
- Restart activity is bounded and in-memory and does not survive supervisor restart; durable persistence remains Epic 5.
- The fleet-wide reactor confirmation is a UI step, not an authorization boundary — a client already holding a valid session and CSRF token can post `confirmed=fleet-wide` without visiting the page.

## [0.12.0] - 2026-08-11

### Added
- `agent: null` in a runner suppresses the `--agent` flag entirely, so a runner can run on the CLI's own default agent. Omitting the key keeps the `task-analyst` default, as before. Both backends honour it — `Backend::OpenCode` reads the same key and would otherwise have died on `nil.shellescape`.
- Optional `claude.model` key → `--model <value>` for the `claude` backend, mirroring the existing `opencode.model`. Absent means the CLI picks the model. Together with `agent: null` this is what lets a cheap, agent-less watchdog runner exist.

### Changed
- `Config` validates both new values at load and collects them with every other config problem: `agent` must be `null` or a non-empty String, and `claude.model` (when present) a non-empty String. `opencode.model` deliberately keeps its existing runtime `ArgumentError` — the asymmetry is documented, not an oversight.

A config that sets neither key builds a byte-for-byte identical command; there are no breaking changes.

## [0.11.0] - 2026-08-10

### Added
- Optional `description:` and `support:` (`owner`, `runbook`, `on_failure`) keys, accepted both at the top of a workflow config and inside a single `runners` entry. The daemon ignores them; they exist so someone on support who did not write the config can tell what a flow is for and what to do about it.
- The console renders them: one clipped description line under each entity and workflow name on the fleet page, and the full text plus the support block on the entity page — as two independent sections, the entity's own followed by its workflow's. `on_failure` keeps the operator's line breaks (`white-space: pre-wrap`).

### Security
- Descriptions are operator prose rendered escaped, never parsed as markdown. `support.runbook` is validated as an `http(s)` URL at config load, and the console re-checks the scheme before emitting an `<a href>` — a URL that fails renders as text. Descriptions do not pass through the Redactor, so they must not contain secrets.

## [0.10.1] - 2026-08-08

### Fixed
- The terminal panel's `out`/`err` stream labels are painted again. Story 3.6's hanging indent (`text-indent: -2.7rem` on `.terminal-line`, which keeps a wrapped continuation line out of the gutter column) inherits, and an `inline-block` applies it to its own first line box — so the label's glyphs rendered 2.7rem to the left of their span, outside the scroll container. The label's box, hit-testing, computed style and `textContent` all remained correct, so this was invisible to every DOM-level check; the user-visible effect was that stdout and stderr became distinguishable by colour alone at every viewport width (WCAG 1.4.1). Fixed by resetting `text-indent` on the label rather than dropping the hanging indent.

## [0.10.0] - 2026-08-08

### Added
- Epic 3 supervisor terminal: a single-ingress output pipeline with secret redaction, a bounded per-run output buffer with a sequence-cursor snapshot contract, and a server-rendered run-output panel on the entity page.
- Authenticated live output streaming multiplexed onto the existing `GET /events` connection — `output`, `output_run`, `output_lagged`, and `output_state` frames, resumable through `Last-Event-ID`, with lagged-cursor recovery and run-change resets. A viewer still costs exactly one Puma thread.
- Terminal panel autoscroll that follows new output only while the operator is at the bottom, plus an accessible "newer output below" control when they are not.

### Security
- Record text is attacker-influenceable and is treated as such end to end: JSON-encoded on the wire, inserted with `textContent` in the browser, escaped in every HTML attribute, and never interpolated into log messages. Redaction stays at the single pipeline ingress; the console opens no second path to raw backend bytes.
- `/events` rejects malformed, unknown, and non-runner entity ids with the existing fixed non-disclosing 404 before the hijack, and reduces any cursor value that is not a non-negative base-10 integer to "no cursor" rather than trusting it.

### Notes
- Multi-line secrets (PEM keys, JSON service-account blobs) remain structurally unredactable, because redaction matches complete lines. Access control is the barrier.
- The NFR1 output-to-DOM p95 acceptance protocol has **not** been executed for this release; it requires a production Puma deployment, ~20 runner entities, and 9 concurrent browser sessions. Treat the streaming latency budget as unverified.

## [0.9.1] - 2026-08-05

### Added
- A robot-head favicon on the console, inlined into `<head>` as a data URI. No `/favicon.ico` route is added: the default-deny middleware would answer the browser's unauthenticated probe with a login redirect, so the unauthenticated boundary is unchanged.

## [0.9.0] - 2026-08-05

### Added
- Epic 2 supervisor read model: one master-owned generation-CAS `StateRegistry`, one bounded/drop-oldest `EventBus`, config-rostered `Fleet` liveness, per-entity detail, and newest-first `ActivityLog` timelines.
- Optional single-process Puma console with fail-closed GitLab OAuth, authenticated fleet/detail/activity pages, stable escaped live-content markup, and bare GET/HEAD `/healthz` liveness.
- Authenticated `GET /events` SSE invalidations for state and activity changes, 250 ms observation polling, approximately 15 s heartbeats, reconnect reconciliation through a current-page refresh, exception-safe tail cursor cleanup, and cooperative shutdown of open streams.

### Security
- OAuth access tokens remain only in private server-side sessions; renderers receive an immutable username/CSRF view. GitLab membership is revalidated fail-closed at most once per session per 60 seconds **for sessions with a live SSE stream**, coalescing concurrent streams without holding the session-store mutex over network I/O. Page renders validate the local session only, so a client that never opens the stream keeps its session until `session_ttl` expires.
- Separate bounded multi-tab OAuth pending states, single-use/session-bound callbacks, authenticated-id rotation, validated origin-local deep-link returns, fixed denial responses, and clean rejection of malformed Rack parameter shapes.
- `/events` remains behind the default-deny middleware and carries no agent-influenced payload; browser updates reuse the existing escaped server renderer.

### Notes
- Activity history is bounded and in-memory: it can evict old records and does not survive supervisor restart. Reconnect repairs state gaps from the current registry and retained ring; it does not provide durable replay.
- Each SSE stream occupies one Puma thread. The default `max_threads: 16` leaves request headroom for the supported `<10` concurrent viewers, but operators must size it above their own peak streams plus ordinary requests.

## [0.7.2] - 2026-07-29

### Fixed
- Normalize Mattermost `sender_name` before matching `direct_users`, so the
  event's leading `@` does not prevent an allowlisted direct message from
  reaching its runner.

## [0.7.1] - 2026-07-29

### Changed
- Mattermost runners with a valid `trigger.direct_users` allowlist may now set
  `channels: []` for direct-message-only operation. Runners without that
  allowlist still require a non-empty channel list.

## [0.7.0] - 2026-07-29

### Added
- Optional `trigger.direct_users` allowlist for Mattermost runners. One-to-one direct messages from listed usernames trigger an agent run without an `@` mention; all non-DM posts retain the existing configured-team, channel-allowlist, and mention checks.

## [0.6.0] - 2026-07-23

### Added
- **`agent-supervisor` subsystem**: a new `bin/agent-supervisor <supervisor-config.yml>` entrypoint that runs N whole workflows, each an unchanged `AgentDaemon::Config`, as threads inside one MRI process, instead of one `agent-daemon` process per workflow.
- `Supervisor::Config`: enumerates workflows by unique name, each referencing an ordinary per-workflow config file; fails fast, collecting every problem into one `ConfigError` (duplicate/blank names, an identity-delimiter `:` in a workflow or runner name, a referenced config that fails to load, and colliding `message_dir`/`output_dir`/trigger work-dirs across workflows).
- `Supervisor::Master`: boots every workflow's runners and Messenger, plus exactly one fleet-wide `Mattermost::Reactor` shared across every workflow's mattermost runners. Centralized `SIGINT`/`SIGTERM` handling sets one shared `ShutdownFlag`, then drains every supervised thread (per-thread join timeout, sequential) followed by a last-resort **orphan sweep** that force-kills any straggler's in-flight agent process group (never `Thread#kill`).
- Per-entity supervisor (`RunnerSupervisor`): crash auto-restart with a fixed delay, driven by a non-blocking ~1s tick loop (no blocking sleeps), and a monotonic **generation** counter bumped on every (re)spawn so every published record can be traced to the instance that emitted it.
- Injected **publish seam** (`AgentDaemon::Sinks`): core components (runner, backend, messenger, reactor) report state/events only through a narrow sink protocol with no-op defaults, so the standalone daemon's behavior is completely unchanged (NFR5) while the supervisor can inject real per-generation sink adapters without the core ever naming a supervisor type.
- Centralized logging tagged per `(workflow, runner)` and generation, gated by each workflow's own configured `logging.level`; one shared `$stdout` sink for the whole fleet.
- **Load-time dependency isolation**: the standalone core `require "agent_daemon"` graph (and therefore `bin/agent-daemon`) loads no supervisor file and no supervisor-only dependency (`sqlite3`, the HTTP server gem, the OAuth client gem), guarded by a new test (`test/test_require_isolation.rb`) that shells out to a clean subprocess. `agent_daemon.gemspec` now declares `agent-supervisor` as a second `executables` entry alongside `agent-daemon`.
- `examples/deploy/agent-supervisor.service`: a plain (non-templated) systemd unit for the single master process, with `TimeoutStopSec=120` to comfortably exceed the sequential per-thread drain's worst case.

### Notes
- Isolation is **load-time, not install-time**: once `sqlite3`/`puma`/`rack`/`oauth2` are added as gemspec dependencies in a later release, they are still *installed* on every host that installs this gem, even one that only ever runs the standalone `agent-daemon` CLI.

## [0.5.0] - 2026-06-24

### Added
- `mattermost` **trigger**: an @-mention push trigger that drives an agent run and replies in-thread. A per-runner `Mattermost::Listener` connects over a WebSocket, resolves the bot id and team id once up front, filters `posted` events (not-self + event `team_id` matches the configured `team` + allowlisted `channels` + bot mentioned, so a like-named channel in another team cannot trigger), de-dups by post id, and writes `<post_id>.yml` work-items into an inbox; reconnects use capped backoff (1s→30s, reset on the server `hello`).
- A single shared `Mattermost::Reactor` thread (`:mattermost_reactor`, a peer to the Messenger) hosting every listener — one per process because EventMachine's reactor is a singleton — restarted by `monitor_threads` like any other thread.
- `Runner::Mattermost < Runner::File` consumes those work-items, reusing the file-poll machinery wholesale and exposing the captured fields (`message`, `channel_id`, `root_id`, `sender`, `channel_name`, `post_id`) as `{{...}}` prompt variables.
- `channel_id` (posted verbatim) and `root_id` (threads the post as a reply) reply fields in the message YAML, honored by the `mattermost` transport so a mentioned agent answers back in its originating channel and thread.
- Type-aware config validation for the `mattermost` trigger (`base_url`, `token`, `team`, non-empty `channels` list) with work dirs defaulting to `mentions/<name>/{inbox,done,failed}` under `project_path`. Documented in `examples/config.yml` with a new `examples/prompts/mention.txt`.

### Changed
- The daemon is no longer pure-stdlib: it now declares two runtime dependencies, `eventmachine` and `faye-websocket`, used **only** by the `mattermost` trigger to handle the WebSocket protocol instead of hand-rolling RFC 6455. Every other component (tracker/file triggers, backends, Messenger, transports) remains stdlib-only.

## [0.4.1] - 2026-06-09

### Fixed
- Dropped the hardcoded `--allowedTools '*'` flag from the Claude backend command. Recent Claude CLI versions reject `*` as an allow rule and exit non-zero, which the daemon surfaced as `CLI failed` and moved the task to `failed_dir`. The flag was redundant — `--dangerously-skip-permissions` already bypasses all permission checks.

## [0.4.0] - 2026-06-05

### Added
- Per-cycle **poll interval jitter** in the runner loop (`trigger.jitter`, seconds, default `5`, `0` disables). A fresh random `0..jitter` is added to each wait so independently running pollers — threads or separate daemon processes sharing a trigger source — de-phase instead of firing in the same instant. Shutdown responsiveness is unchanged (the existing chunked, `ShutdownFlag`-polling wait is reused).
- Typed **rate-limit handling** for the Tracker client: an HTTP 429 raises `AgentDaemon::Tracker::RateLimitError` carrying a retry-after duration, taken from the `Retry-After` header (integer-seconds form) or a configured fallback (`tracker.default_backoff`, seconds, default `60`) when the header is absent or unparseable.
- The runner **backs off** for the suggested duration (interruptible by shutdown) on a rate-limit signal and logs it at WARN. A throttle does **not** increment the consecutive-error counter, so it never escalates to a `SYSTEM:<runner>` message — genuine errors still escalate as before.
- Eager validation for both new keys (non-negative numbers), documented in `examples/config.yml`.

## [0.3.0] - 2026-06-04

### Added
- Pluggable Messenger delivery **transports** selected by `messenger.type` (default `webhook`), mirroring the `Backend.for` factory idiom.
- `mattermost` transport: delivers via the Loop/Mattermost bot REST API with a single bot token, reaching any channel by name and DMing any user. Channel/user names resolve to ids (cached for the process lifetime); messages route by optional `channel`/`user` fields with a `default_channel` fallback. stdlib only (`Net::HTTP`).
- Optional `channel` / `user` routing fields in the message YAML the agent writes; specifying both is an error, and the `webhook` transport ignores both.
- Type-aware config validation (`mattermost` requires `base_url`, `token`, `team`, `default_channel`) and a type-aware Messenger start gate.

### Changed
- Internal `loop` terminology renamed to transport-neutral wording: `Messenger#send_to_loop` is gone (logic moved to the `webhook` transport), and "Loop API"/"Loop webhook" log strings now read "message transport"/"Webhook". No config key was renamed — webhook configs keep `webhook_url`.

## [0.2.0] - 2026-06-04

### Added
- Config files are rendered through ERB before YAML parsing, with a `secret('KEY')` helper that resolves environment variables fail-fast and YAML-safe (`.to_json` quoting). Raw `<%= ENV['KEY'] %>` remains available for lenient resolution. Fully backward compatible with tag-free configs.

### Documentation
- Add `docs/secrets.md` covering the ERB render path, the `secret()` contract, the `sops exec-env` run pattern, and the `safe_load`-vs-ERB trust note.

## [0.1.1] - 2026-05-25

### Fixed
- Handle empty webhook URL configuration

### Documentation
- Add systemd deployment guide

## [0.1.0] - 2026-04-24

### Added
- Initial release extracted from private deployment repo
- Daemon engine with thread-per-runner architecture
- Tracker trigger (Yandex Tracker JQL queries)
- File trigger (YAML file polling with archive/failed dirs)
- Claude and OpenCode backend support
- Prompt template engine with {{variable}} substitution
- Messenger thread for webhook notifications (Loop/Slack compatible)
- Error escalation (3 consecutive failures → webhook alert)
- Graceful shutdown with SIGTERM/SIGINT handling
- Configurable logging (stdout or file)
