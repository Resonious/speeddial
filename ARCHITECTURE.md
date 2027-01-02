# SpeedDial Architecture

Monorepo, pure Dart/Flutter, no code generation anywhere (no build_runner, no freezed,
no riverpod codegen). All JSON is hand-written `fromJson`/`toJson`. Performance is the
top priority: avoid avoidable allocations, rebuild only what changed, keep hot paths free
of per-frame work.

## Layout

```
packages/protocol/   pure Dart, zero deps beyond SDK. Implements PROTOCOL.md exactly:
                     models, SessionEvent union, JSON-RPC 2.0 codec (peer for both sides),
                     and the explainer SVG-subset parser/validator (`src/explainer/`) so
                     the daemon rejects exactly what the app could not draw. Also renders
                     the OAuth callback page (`src/oauth_callback_page.dart`) that the
                     daemon and the app's loopback listener both serve.
packages/daemon/     Dart CLI + library. Spawns ACP and Ante agent CLIs, owns
                     session/project bookkeeping (SQLite), git/gh operations, WebSocket
                     JSON-RPC server.
packages/app/        Flutter app (desktop + mobile + web). Three-pane control surface.
packages/wear/       Standalone Wear OS Flutter target. Reuses the app's daemon client/store
                     graph and exposes only connection bootstrap, project/session browsing,
                     session creation, and compact chat/send/permission flows.
```

Packages resolve independently, connected by explicit path dependencies. Run
`dart pub get` in `packages/daemon` or `packages/protocol`, and `flutter pub get`
in `packages/app` or `packages/wear`. The daemon and protocol require only the
Dart SDK; Flutter clients must never enter their dependency resolution.

## Package conventions

- SDK: Dart `^3.13.0`; app uses Flutter `>=3.47.0`.
- Lints: `package:lints/recommended.yaml` (protocol, daemon), `package:flutter_lints/flutter.yaml` (app).
- Errors across the wire use the PROTOCOL.md error codes. Inside the daemon, throw
  `DaemonError(code, message, [data])` (defined in protocol package) and let the server
  translate; never hand-roll error JSON at call sites.
- No global mutable state outside explicit store/manager classes.
- Tests: `package:test` for protocol/daemon, `flutter_test` for app. No network, no real
  agent CLIs, no real git remotes in tests — use fakes/fixtures/local temp repos.

## Daemon

Entrypoint `bin/speeddial.dart`, package name `speeddial_daemon`.

When `serve` starts inside the SpeedDial workspace on `main`, the CLI supervises
an updatable source worker (requires Dart on PATH for compiled CLI launches).
The worker records HEAD at boot, checks on idle transitions and every minute
while idle, and runs noninteractive `git pull --ff-only`. A changed HEAD triggers
a graceful worker restart after all turns, permission waits, and session startup
operations finish. The supervisor preserves arguments, working directory, and
credentials and forwards termination signals. Git failures are logged and retried
on the next idle check. Other repositories, branches, and embedded daemons do not
auto-update. No wire API changes are involved.

CLI and embedded daemon startup claim exclusive ownership of their session database
before opening/migrating it or restoring interrupted turns. `DaemonStore.forDaemon`
holds an exclusive SQLite transaction in a separate `<database>.daemon-lock` sidecar
for the store's lifetime; another daemon using the same database is rejected even
on a different port. The sidecar is never deleted, and process death releases the
lock automatically. Ordinary store connections remain available for inspection.
This prevents a failed duplicate launch from marking another daemon's live turns
as restart errors. Ownership is also released when startup/binding fails.

```
lib/src/agents/     AgentClient transport boundary shared by the session engine.
lib/src/acp/        ACP (Agent Client Protocol) client over newline-delimited JSON-RPC
                    stdio. Spec: https://agentclientprotocol.com — implements:
                    initialize, authenticate, session/new, session/load,
                    session/prompt, session/cancel, session/set_mode, session/set_model;
                    notifications session/update (variants: user_message_chunk,
                    agent_message_chunk, agent_thought_chunk, tool_call, tool_call_update,
                    plan, available_commands_update, current_mode_update, usage_update);
                    agent→client requests: session/request_permission, fs/read_text_file,
                    fs/write_text_file (sandboxed to the session cwd; terminal/* → error),
                    elicitation/create (form mode only, advertised as the
                    `elicitation.form` client capability; `acp_elicitation.dart` maps
                    choice/text properties and `<key>_other` companions to provider
                    questions — Antigravity's ask_question uses it and silently skips the
                    question when the capability is missing).
                    Agent request IDs (strings or integers) are echoed unchanged in
                    success, error, and cancellation responses.
                    Session creation/resume uses existing provider credentials; advertised
                    login methods are not automatically invoked (Claude uses terminal login).
                    Claude Code creation and resume append SpeedDial guidance through the
                    adapter's `_meta.systemPrompt` preset extension, preserving its native
                    system prompt. The guidance tells Claude to wait for finite background
                    work, inspect its results, and finish dependent work before ending the
                    turn; intentionally persistent services may remain running.
                    Explicit busy prompt rejections (the agent is running its own
                    background turn — OMP continues subagent-driven work after
                    yielding) are retried with backoff until the agent accepts or
                    the turn is cancelled, never surfaced as turn errors; other
                    request failures are reported separately from process exits.
                    ACP has no standard session permission policy; the built-in OMP provider
                    selects its native yolo mode through its launch command, while custom ACP
                    providers retain the engine's auto-resolution fallback.
lib/src/codex/      Codex's native `codex app-server --stdio` JSONL transport. Initializes
                    the app server, starts/resumes threads with `danger-full-access`
                    because SpeedDial worktrees and localhost tooling must stay usable,
                    starts/steers/interrupts turns, applies model and reasoning-effort
                    settings, resolves command and patch approvals, injects MCP server
                    configuration as required (30-second startup budget) on both start and
                    resume so Codex does not omit a pending bridge from the model's tools,
                    appends explicit SpeedDial tool-discovery guidance to the effective Codex
                    developer instructions on start/resume,
                    and maps native message, reasoning, command, file-change,
                    MCP, collaboration, web-search, image, plan, review, usage, compaction,
                    and lifecycle notifications into the shared agent update stream.
lib/src/ante/       Ante's `ante serve --stdio` JSONL client. Reports the resolved upstream
                    provider to the engine, which persists that identity separately from
                    the provider-qualified public model id. The active model picker exposes the usable
                    catalog across providers, with provider filters and model search. Choosing a
                    row updates provider/model together and adopts effort options atomically.
                    Forks copy the upstream before lazy startup; legacy
                    forks retain the source native session id for a provider lookup on
                    their first send. Starts/resumes sessions, sends `UserInput`,
                    recreates empty sessions after process loss or settings reload
                    without requiring a native save (preserving provider/model and effort),
                    handles approval pauses, and maps message/thought
                    deltas, tool progress, usage/context accounting, extension/MCP refresh,
                    info blocks, shell output, background TaskEnd completion receipts,
                    compaction, and errors into the shared agent update stream. Native `Agent` tool progress is flattened into tagged
                    top-level subagent activities instead of one growing output block.
                    Native `TodoWrite` calls become shared plan updates so
                    every provider uses the same checklist UI. Catalog data comes from
                    `ante catalog`. Only the
                    daemon-owned `speeddial` MCP descriptor is merged into the selected
                    native Ante settings in a private transient `ANTE_HOME`; non-settings
                    state links back to the real home, native MCP entries remain direct,
                    and the transient directory is removed on process exit. New sessions
                    are seeded with the settings default model/provider (serve mode
                    ignores them when StartSession omits a model). Effort controls mirror
                    live model's `supported_efforts` (legacy `effort_options` also supported),
                    falling back to its catalog declaration. Empty lists disable the control;
                    absent declarations expose Ante's six ordinal levels (min through max),
                    which Ante resolves against the provider's built-in ladder. `default` clears an
                    override instead of forcing reasoning onto models that omit one. Ante
                    always uses the plain server launch because that subcommand rejects
                    default-run permission flags; yolo is selected per session so approval
                    pauses are not generated.
                    `/provider`, `/rewind`, and `/fork` use native idle-only controls.
                    The engine persists Ante turn ids against user-message sequences;
                    provider switches invalidate those boundaries. Native forks at completed turn boundaries resume
                    their saved snapshots without reinjecting copied text. Rewind only
                    truncates local history after Ante accepts it, and publishes a durable
                    historyRewound marker with a monotonically increasing sequence.
                    ChatStore applies that marker during live delivery and reconnect,
                    removes stale cached conversation/derived state, and filters stale
                    history pages. Message actions and slash aliases share the same operations; partial-message forks keep portable semantics.
lib/src/freehand/   FreehandClient wraps `freehand acp` (AcpClient) to expose live
                    connection-qualified `model` (`<Connection>/<model>`) and `thought_level`
                    config options until Freehand adds native ACP config options. It reads
                    `$FREEHAND_HOME/config.json` and the session's `sessions/<id>/config.json`,
                    discovers selectable models across all ready Freehand connections in
                    parallel (via Freehand's Python interpreter when available, falling back
                    to saved connection lists / `freehand models` / `$FREEHAND_HOME/models.json`),
                    exposes zero-network local connection catalogs to `ProviderRegistry`,
                    resolves per-model effort levels from synced/bundled metadata (defaulting to
                    Freehand's five levels), and applies model or connection switches by
                    atomically updating `config.json` (converting `transcript.json` via
                    Freehand when moving a non-empty transcript across incompatible wire APIs)
                    and reloading the session via `session/load` while suppressing replayed
                    history updates. Legacy unqualified model ids resolve cleanly against the
                    configured connections. Native ACP config options take precedence
                    automatically if advertised.
lib/src/mcp/        BuiltInMcpServer: daemon-owned MCP server injected into every
                    compatible provider session. Agents advertising
                    `mcpCapabilities.http: true` (such as Antigravity) connect directly
                    to the daemon's loopback Streamable HTTP `/mcp` endpoint (zero
                    subprocess startup, authenticated via session-bound `Authorization`
                    and `X-SpeedDial-Session-Id` headers); stdio-only ACP agents,
                    Codex, and Ante (via its transient home) launch the hidden stdio
                    bridge (compiling a temporary `.dill` kernel snapshot in the
                    background when running from source so stdio startup stays ~100ms).
                    Ante fresh sessions append the shared session-title instruction to the
                    configured system-prompt append, preserving user text. Resume restores
                    saved prompts without overrides, so resumed user turns carry a short
                    title-tool reminder as transport context (not a separate user event).
                    This guidance is only injected when the built-in MCP server is configured.
                    Built-in tools dispatch in-process (for HTTP `/mcp`) or bridge over
                    an authenticated, session-bound loopback WebSocket (for stdio) to
                    query projects/session history (including archived
                    sessions), browse message-only transcript pages, archive or restore
                    other sessions, set the calling session’s summary/title, persist an
                    attachment and emit an image event, or validate and emit an explainer
                    (`show_explainer`; a short description points agents at
                    `{"help": true}`, which returns the format reference with a worked
                    example that a test keeps valid).
                    McpProxySession owns
                    the matching managed upstreams for that bridge connection, starts stdio
                    servers in the session cwd, drives Streamable HTTP JSON/SSE sessions,
                    qualifies (capping names at 48 characters with a deterministic hash
                    suffix so harness prefixes stay within 64-character model limits), sanitizes,
                    aggregates tool descriptors (stripping regex-lookaround `pattern` constraints
                    model providers reject), routes calls, and closes every upstream
                    with the bridge. Managed commands, URLs, environment values, headers,
                    and OAuth tokens never enter provider configuration. Each upstream has a
                    15-second total connection/initialization/tool-listing budget; initial
                    `tools/list` waits at most 3.5 seconds so tight preload deadlines
                    (such as Antigravity's 5-second preload) never drop built-in tools
                    while slow upstreams finish connecting in the background for
                    `discover_mcp_tools`.
                    Healthy tools survive with named warnings for failed upstreams; late
                    connections are closed and subsequent listings can retry. Always-advertised
                    discovery and invocation tools let agents retry missing upstreams, read
                    discovery warnings, and invoke recovered tools despite a cached harness
                    catalog. LiveMcpProxy checks matching saved profiles and effective credentials
                    before each bridge listing/invocation, replacing stale McpProxySession
                    snapshots even during running turns or for agents that cannot resume.
                    Upstreams whose connection inputs are unchanged move to the new snapshot, so
                    one server's edit or token rotation never restarts stateful stdio servers.
                    In-flight operations retain their old snapshot until they finish; retired
                    upstreams then close without interrupting or replaying calls.
                    OAuth callbacks can
                    terminate at the daemon or at a temporary native-app localhost listener;
                    app-received callbacks are validated and completed through authenticated RPC.
                    The same hidden
                    subprocess entry works from the daemon CLI and native Flutter
                    executable. Profiles are daemon-wide or scoped to multiple selected projects; a project
                    receives both matching sets. The persisted project_ids JSON array migrates
                    existing single-project scopes without changing access. Settings show explicit
                    “Available to” labels and a multi-select project editor. HTTP OAuth 2.1 authorization-code + S256
                    PKCE discovery, registration, callback handling, and refresh live in
                    server/mcp_oauth_service.dart. Routine token refreshes park no agents; only
                    recovery from a failed status does. Repeated identical refresh failures remain
                    retryable without repeatedly parking the project's agent sessions.
lib/src/providers/  Provider registry. Built-ins:
                      omp    → ["omp", "acp"]                              (ACP)
                      claude → ["npx", "-y", "@agentclientprotocol/claude-agent-acp"] (ACP)
                      codex  → ["codex", "app-server", "--stdio"]          (Codex)
                      ante   → ["ante", "serve", "--stdio"]                (Ante)
                      goose  → ["goose", "acp"]                            (ACP)
                      antigravity → ["agy", "acp"]                         (ACP)
                      freehand → ["freehand", "acp"]                       (ACP)
                    Antigravity also appears in Harnesses settings when agy is installed;
                    version detection and updates use agy --version and agy update.
                    OMP also defines a native yolo launch command selected per session; provider
                    overrides do not inherit those harness-specific arguments. Ante selects yolo
                    in its StartSession operation instead of its server launch command.
                    `~/.speeddial/config.json` may add/override providers:
                    {"providers":{"<id>":{"name":"...","command":["...",...],
                    "protocol":"acp|codex|ante","catalogCommand":["...",...]}}}
                    `protocol` defaults to `acp`; `catalogCommand` is used only by Ante.
                    Models come from a static list, `modelsCommand`, or — for
                    Ante — `catalogCommand`, which yields provider-qualified
                    ids ("cerebras/gemma-4-31b") because model ids collide
                    across Ante's upstream providers. The Ante catalog is
                    filtered to providers the user can actually run:
                    credential references (or 0.2 auth descriptors) that
                    resolve (env key set, secret or OAuth sign-in stored in
                    the Ante home's auth/credentials/, or auth/ until Ante
                    migrates it on the first credential lookup; helpers always
                    count), plus settings-named providers. Availability = command[0]
                    resolvable via PATH (or absolute exists).
lib/src/harnesses/  HarnessService detects supported installed CLIs
                    (OMP, Claude Code, Codex, Ante, Goose, Google Antigravity, Freehand), probes their versions, and
                    runs their native update commands. Daemon-managed
                    environment values are overlaid on probes, updates, and new
                    agent processes.
lib/src/buddy/      Multi-Buddy proactive companion engine (`BuddyEngine`, `BuddyStore`,
                    `buddy_voice.dart`, `watcher_runner.dart`, `buddy_prompt.dart`). Each Buddy owns an
                    isolated `<db-dir>/buddies/<id>/buddy.db` (WAL, `busy_timeout = 5000`,
                    `STRICT` tables, FTS5 `messages_fts`, `memos`, `watchers`, `turns`,
                    `events`, `attachments`) that agents may query and modify directly.
                    Trusted config and watcher-script SHA-256 approvals live in
                    `speeddial.db`. Sessions always run in `yolo` mode, use native
                    boot system-prompt appends where supported (Claude, Codex, Ante)
                    or a hidden first-turn preamble otherwise, rotate on idle/token/turn
                    limits, support `NO_REPLY` silent heartbeats plus direct `messages`
                    inserts, receive the built-in `speeddial` MCP bridge (daemon-wide
                    profiles + search/image/explainer + Buddy-only `start_session` and
                    `send_session_message` for spawning and replying to regular SpeedDial
                    sessions), wake automatically on delegated sub-session turn completion
                    (`sub_session` turn source) with configurable sub-session harness/model/thinking
                    defaults (defaulting to Buddy's own setup), guard proactive turns against
                    stalled/dangling background tasks (post-reply stall recovery, general
                    inactivity timeout, reply-preserving cancel, and live active-turn status
                    metadata), support full-duplex Gemini Live
                    Interactions voice calls (`buddies.call.*`: daemon mints interaction-scoped
                    ephemeral tokens while keeping `GEMINI_API_KEY` daemon-side, silently seeds
                    recent `buddy.db` history, proxies the Buddy's full SpeedDial + enabled MCP
                    toolset alongside read-only `buddy.db` peek/memo tools, persists coalesced
                    call transcripts back into `buddy.db`, and rotates any warm harness client
                    on hangup; Android owns screen-off Opus WebRTC + Bluetooth earbud routing in
                    `BuddyCallService.kt`), and keep `DaemonAutoUpdate` busy while running.
lib/src/engine/     SessionEngine owns live AgentClient processes per session, maps
                    transport updates to protocol SessionEvents, assigns seq, persists
                    via SessionStore, and broadcasts to listeners. It preserves provider
                    message/thought ids and assigns turn-scoped synthetic ids when a
                    provider omits them, making logical streamed content daemon-owned.
                    Ante Question pauses use the same parked-request lifecycle with typed
                    question/answer payloads; choices and free-text notes return through
                    respondPermission. Questions bypass yolo auto-approval and expire on
                    provider resume, turn end, cancellation, or exit.
                    Handles permission requests (parked until respondPermission, or
                    auto-resolved as a yolo fallback), cancel, process exit, and turn
                    lifecycle. After restoring sessions, it archives unpinned sessions
                    inactive for 72 hours and repeats the check every minute without
                    requiring clients. A partial SQLite activity index selects only
                    eligible rows, with a latest-event lookup excluding recent
                    background output; running/permission-waiting/preparing/resuming
                    sessions, sessions with open (unchecked) `session_notes`, and
                    in-flight turns are excluded. The
                    per-project autoArchiveKeep minimum (default 5) counts only
                    unarchived non-pinned sessions, including active/preparing
                    ones within that project. Indexed counts and per-project
                    activity queries limit oldest-first candidates to each
                    project's excess without loading every session.
                    Archival uses the normal metadata persistence/broadcast
                    path and clears done.
                    Disposal cancels the timer. DaemonConfig reads autoArchiveHours
                    (default 72; 0 disables archival), autoArchiveKeep
                    (default 5; 0 removes the minimum), and autoSleepMinutes
                    (default 30; 0 disables automatic sleep)
                    from ~/.speeddial/config.json for standalone and embedded startup
                    with independent --auto-archive-hours, --auto-archive-keep, and
                    --auto-sleep-minutes overrides for serve. Runtime edits through
                    `daemon.updateSettings` persist in SQLite `daemon_settings`.
                    A 1-minute housekeeping pass puts quiet, load-capable idle agents
                    to sleep to free memory (never sleeping sessions with active turns,
                    pending permissions, queued messages, or running background tasks);
                    archiving also stops idle live agents. Live sessions track running
                    background tasks (subagents, background shell commands, Claude
                    `_meta.claudeCode.task`, and between-turn agent output) and decorate
                    every broadcast/returned `Session` with `asleep`, `canSleep`,
                    `waking`, and `backgroundTasks`. Unexpected idle agent exits are
                    observed via the update stream's `onDone` and broadcast `asleep`.
                    Invalid settings fail before opening the store. Restoring
                    or unpinning starts a fresh activity window; restart errors also
                    advance activity so interrupted turns remain visible.
                    ArchiveService previews daemon-wide archive storage and clears
                    an explicit confirmed session-id snapshot. It measures file
                    contents asynchronously without following symlinks and queries
                    SQLite event/attachment payload sizes without loading histories.
                    Canonical cwd groups deduplicate forked worktrees and preserve
                    surviving sessions, main/nested projects, and external paths.
                    Git validates linked-worktree registration before force removal;
                    failures retain session records for retry. The engine serializes
                    cleanup against session mutations, stops idle agents before
                    worktree removal, broadcasts normal removals, and drains cleanup
                    before shutdown. Branches/shared Git objects remain.
                    The update subscription lives for the agent's lifetime
                    rather than one turn, so updates arriving between client turns
                    (an OMP background wakeup after a finished subagent) are persisted
                    instead of dropped, and a prompt parked behind such an agent-busy
                    turn surfaces as a `session`-kind agentActivity instead of an
                    error. Sessions with no sent turn have nothing to resume on any provider
                    (Claude saves on the first prompt; Codex drops empty rollouts), so
                    they start a replacement thread instead of `session/load`.
                    Inline tool-result images and provider-reported image
                    file reads are deduplicated into attachment-backed tool content. MCP
                    injection supports ACP, Codex, and Ante. ACP
                    receives structured attachments; Codex receives native text, image,
                    and audio inputs and saves other binary files to private transient disk
                    paths referenced in text input; Ante inlines UTF-8 text attachments and
                    materializes images as transient `@` file mentions for Ante's native
                    context resolver and saves other binary files as tool-readable paths. Tool progress persists lifecycle metadata rather than
                    repeated accumulated output; terminal tool content/raw payloads are
                    bounded before they enter history.
lib/src/notifications/  Opt-in ntfy.sh completed-turn publishing plus centralized
                    mobile FCM push delivery (`PushNotifier`). The engine
                    collects the latest logical message while a turn is active,
                    and notifies on completed turns, parked permission/question
                    requests, turn errors, and proactive Buddy replies. Delivery
                    runs independently of turns and failures are logged without
                    changing outcomes; shutdown drains pending deliveries.
                    `NtfyNotifier` posts directly to ntfy.sh; `PushNotifier`
                    posts to the centralized `speeddial.sh/api/push/send` relay
                    (overridable via `pushRelayUrl` / `--push-relay-url`) so
                    daemons never hold Firebase credentials, respects the
                    per-daemon `mobilePushEnabled` setting, and automatically
                    prunes stale devices when the relay returns HTTP 410
                    (`UNREGISTERED` / `INVALID_TOKEN`).
lib/src/store/      Bundled SQLite (package:sqlite3 build hooks; no system SQLite runtime
                    dependency) at ~/.speeddial/speeddial.db (override with --db or
                    SPEEDIAL_DB). Tables: projects, sessions, session_events,
                    attachments (message and MCP-displayed image payloads, FK-cascaded
                    with their session; events carry metadata only, `attachments.read`
                    serves blobs; uploads over 8 MiB are file-backed under
                    ~/.speeddial/files/attachments, staged by upload_store.dart
                    in files/uploads), mcp_servers, mcp_secrets, mcp_oauth, and
                    daemon_environment. MCP static secrets, OAuth client
                    secrets, and access/refresh tokens stay
                    daemon-side; public reads expose only credential names and OAuth
                    connection metadata. Daemon environment values are likewise
                    write-only over the public API. SQLite database/WAL files are
                    restricted to owner access (0600) on POSIX hosts. WAL mode,
                    foreign keys on. Events are stored as JSON blobs + seq.
                    Session/event substring queries back MCP search.
lib/src/git/        GitService: shells out to `git` (never libgit2). Parses porcelain v2
                    for status, --no-color unified diffs, branch lists; fetch and
                    worktree add/remove back per-session worktrees. mergeIntoBase
                    merges a session branch back into its base branch (fast-forwarding
                    the local base to origin first when the remote moved ahead).
                    SummaryWatcher recomputes per-session git summaries every ~15s
                    while clients are connected (fetching base branches every ~2min,
                    and refreshing PrService's pull request cache every ~1min)
                    and reports changed projects so the server broadcasts
                    `git.changed`. PrService uses `gh pr create` and `gh pr list`; the
                    list fails silently. All ops take an absolute repo path.
                    A session's pull request badge is attributed by receipt, not by
                    cwd: the engine claims the URL printed by each of the session's
                    own finished `gh pr create` calls (pull_request_receipt.dart,
                    stored in `session_pull_requests`), and the cwd branch is only a
                    fallback for pull requests no session claimed. Forks share their
                    source's cwd and agents `cd` into other checkouts, so the cwd
                    branch alone hangs one pull request on every sibling.
lib/src/server/     WebSocket server (dart:io HttpServer + WebSocketTransformer) speaking
                    PROTOCOL.md. JsonRpcPeer from the protocol package does framing. FsService
                    confines project browsing, including symlink resolution. Binary chat-link
                    downloads accept any readable daemon-host file, resolving relative paths
                    from the session cwd.
lib/src/client.dart DaemonClient: Dart client for the same protocol (used by the CLI
                    subcommands to talk to a running daemon).
lib/src/local_daemon.dart  LocalDaemon: in-process daemon (same engine/store/server as
                    `serve`) without CLI arg parsing, discovery file, or
                    signal handling. Configurable bind interface, port
                    (default loopback + OS-chosen), and auth token; a
                    non-loopback bind requires a token (ArgumentError
                    otherwise, mirroring `serve` policy). `url` reports a
                    connectable host (`0.0.0.0` → `127.0.0.1`, `::` →
                    `[::1]`, IPv6 literals bracketed). Started/stopped by the
                    embedding app; exported via the public library.
```

CLI (`speeddial <command>`), all bookkeeping commands talk to the running daemon over
WebSocket except `serve` and `token`:
- `serve [--port 7331] [--host 127.0.0.1] [--token T] [--db PATH]` — runs the daemon.
  Writes PID + port + token to `~/.speeddial/daemon.json` for discovery.
  `--auto-archive-hours HOURS` overrides config.json's `autoArchiveHours` (default
  72; 0 disables automatic archival). Settings are read at startup; the supervisor
  preserves the flag across worker restarts.
  `--auto-archive-keep COUNT` overrides the per-project `autoArchiveKeep` minimum
  (default 5; 0 removes the minimum), independently of the inactivity timeout.
  It is preserved across restarts.
  `--ntfy-topic TOPIC` enables completed-turn pushes to ntfy.sh; omitted means
  disabled. `--ntfy-app-url URL` optionally links to a hosted HTTP(S) frontend
  instead of the mobile app. Both flags survive supervised worker restarts.
- `token` — prints/rotates the auth token.
- `projects list|add <path>|remove <id>`
- `sessions list [--project <id>]|create --project <id> --provider <id> [--model m] [--title t] [--base b] [--yolo]|send <id> <text>|cancel <id>|archive <id>|delete <id>|history <id>|attach <id>` (attach = stream session.event notifications to stdout)
- `git status|diff [--staged]|commit -m <msg> [--all]|push|pr [--title t] [--base b]|merge-base --session <id>` — all take `--project <id>`
- Global flags: `--host`, `--port`, `--token` override discovery file.

## App

`HoverReset` wraps the app navigator and clears abandoned mouse/stylus hover
tracking on touch input or loss of app focus. This dismisses tooltips and prevents
layout changes from triggering them at a stale pointer position. Real pointer
events restore hover tracking; touch long-press tooltips remain available.

The desktop embedded daemon owns its engine, SQLite store, and WebSocket server
on a dedicated Dart isolate. The UI exchanges only startup configuration, endpoint,
errors, and shutdown signals with that worker; regular requests still use WebSocket
JSON-RPC. Shutdown waits for daemon cleanup and worker exit, including when startup
is still in progress. Synchronous daemon work must never run on the UI isolate.

Chat and Wear timelines cache completed turns and rederive only the mutable tail.
They read a read-only live event view instead of copying loaded history on each
update; permission requests are tracked incrementally in `ChatStore`. Paging or
refetching history invalidates the turn cache. Late snapshots of an activity
from a sealed turn also invalidate it so the original card updates in place. Streamed Markdown refreshes at most
every 100 ms and flushes the final text immediately when the turn stops. Code
highlighting waits until streaming stops, runs in serialized background batches on
native platforms, and uses a bounded shared cache. Large code blocks remain fully
visible as plain text (8,000-character native / 2,000-character web highlight limit;
32,000 characters per batch). Web highlighting uses the main thread.

The latest terminal session error offers Continue while connected and ready. It
sends “Keep going” through ChatStore, reusing the baking/delivery effects without
consuming the composer draft or staged attachments. Pending sends suppress repeat
activation; failed sends show a notice and allow another attempt.

Package name `speeddial_app`. No third-party state management: plain `ChangeNotifier`
stores + `ListenableBuilder`. One inherited-widget accessor `AppScope.of(context)`
(lib/src/scope.dart) exposing the store graph. Deps: `web_socket_channel`,
`shared_preferences`, `flutter_markdown_plus`, `syntax_highlight`, `collection`,
`speeddial_daemon` (path dep — the desktop build embeds the daemon in-process).

```
lib/main.dart                hidden native MCP subprocess dispatch, then runApp; desktop builds start an embedded in-process daemon
                             (lib/src/local_daemon/) on a dedicated Dart isolate from the persisted
                             EmbeddedDaemonStore config and auto-add a
                             non-persistent "This computer" endpoint; web/mobile
                             skip embedding. SpeedDialApp is a WidgetsBindingObserver
                             that stops the embedded daemon on app shutdown.
lib/src/scope.dart           AppScope inherited widget + store graph
lib/src/theme.dart           light + dark Material 3 themes (GitHub palettes), monospace accents, dense
lib/src/api/daemon_client.dart    DaemonClient: WebSocket JSON-RPC client per PROTOCOL.md
                                  (auth, reconnect with backoff, request map, notification
                                  stream, seq-gap detection + history refetch, resume
                                  liveness probe that catches half-dead sockets)
                                  Endpoint address/token edits transfer the existing notification
                                  feeds to the replacement connection and trigger a resync after
                                  authentication. Stores and active chat watches keep their
                                  subscriptions; final disposal closes the feeds.
lib/src/api/fake_daemon.dart      FakeDaemonClient: in-memory scripted implementation used
                                  by widget tests AND by --demo mode; simulates streaming
lib/src/files/                    Chunked file transfers and platform save pickers/browser downloads.
lib/src/oauth/                    Conditional native localhost OAuth callback listener; binds
                                  an ephemeral loopback port and forwards the callback URI to
                                  the daemon. Web builds expose an unsupported stub.
lib/src/local_daemon/         embedded in-process daemon (desktop only). Conditional
                             import: local_daemon_native.dart (linux/macos/windows)
                             backs LocalDaemonController with speeddial_daemon's
                             LocalDaemon; local_daemon_stub.dart (web/mobile) reports
                             unsupported. embeddedDaemonSupported gates startup.
lib/src/state/               stores: ConnectionsStore (daemon add/remove/connect,
                             persisted), ProjectsStore, SessionsStore, ChatStore
                             (per-session event buffers, incremental adjacent chunk
                             append, optimistic outgoing messages held from send until
                             the daemon's `userMessage` echo retires them — the echo's
                             seq is remembered as delivered; a rejected send drops the
                             entry, and an acknowledged entry that never matches is
                             dropped at turn end), and the shared presentation-neutral session timeline
                             fold used by both the full client and Wear (logical content
                             identity plus tool/activity snapshot replacement),
                             NotesStore (per-daemon session notes: loads on first ask, follows
                             note.updated/note.removed/session.removed, reloads on resync and
                             retries on connection change; optimistic check-off/delete with
                             rollback), FileTransferStore (active transfers and dismissible receipts),
                             ShareStore (floating files and staged attachments), GitStore, McpStore, DaemonConfigStore (installed
                             harnesses + write-only environment names), DraftsStore
                             (per-daemon/session composer text persisted locally),
                             RepliesStore (in-memory replies to selected timeline text, staged
                             per daemon/session until a send succeeds),
                             SettingsStore (theme mode and per-project new-session
                             choices persisted locally),
                             EmbeddedDaemonStore (persisted
                             interface/port/token of the built-in daemon; restart
                             errors surfaced for its settings page). Stores NEVER hold
                             BuildContext.
                             SessionLinkStore resolves notification links across
                             saved daemon connections, caches only the matching
                             session, and selects daemon/project/session together.
                             Failed and ambiguous lookups retain and rethrow an
                             error; superseded lookups cannot replace selection.
lib/src/ui/shell.dart        responsive shell: >=1000px → three columns (left rail
                             draggable from 240–480px, chat flexible, right 360;
                             side panes collapsible) with a top-bar Home button
                             (mirrored into Linux's GTK header bar) showing Home
                             state and cross-daemon unread count; <1000px →
                             chat full-screen, left = Drawer, right = ModalBottomSheet,
                             and a tiny bottom Home chip (`home/home_chip.dart`,
                             with the same unread badge) placed inline in the
                             composer's usage footer (and tucked below the Buddy
                             composer) while the keyboard is closed.
                             On mobile, right swipes across the full session width
                             reveal the left drawer using its native drag transition.
                             The chat gets a shorter touch slop than the drawer so
                             wide tables and code blocks win sideways drags.
lib/src/ui/title_marquee.dart horizontal marquee for overflowing single-line top-bar
                             titles: rests, glides smoothly with soft edge fades, rests
                             at the tail, and eases back; no ticker or mask when the
                             title fits or under reduced motion.
lib/src/ui/flame.dart        hand-painted flame glyph (flickering seamless loop, blaze, small
                             warm ember or blue pilot light; `steady` holds it lit but still;
                             arbitrary custom colors derive HSL root/body/tip/core palettes
                             and ease via repaint-only tint animation) marking agent work in
                             the rail and chat. An optional `FlameFace` (`flame_face.dart`)
                             turns it into the Buddy character (`buddy/buddy_status_glyph.dart`),
                             configured with `BuddyColorPicker` (`buddy/buddy_color.dart`) and
                             forwarded as `buddyColor` through push notifications.
lib/src/ui/toast.dart        showToast/showToastOn: app notices and failures (info, success,
                             error tones) stacked below the top bar in the root overlay so
                             they never cover the composer; close button, hover holds the
                             timer, repeats restart instead of stacking, at most three.
                             Use instead of SnackBar (Wear keeps SnackBars).
lib/src/ui/left/             tabbed rail: Sessions keeps the selected daemon's project/session
                             hierarchy and connection controls; row-local Materials keep
                             selection ink inside scroll/expansion clips. The shared lazy
                             SelectedItemScrollView marks offscreen selections with still
                             edge buttons that reveal the selection using lazy index seeking,
                             then align the measured row; user scrolling cancels the seek.
                             It measures nested session rows when expanded and
                             the project header when collapsed. Inbox lists sessions across
                             every configured daemon (pinned first, then activity), with
                             a daemon/project chooser for new sessions. Session rows show
                             title, status chip, provider badge, and daemon/project in Inbox;
                             their status mark is a live flame while running and an
                             oven-timer ping while waiting on permission. While the
                             session's daemon is out of reach (connecting, reconnecting,
                             failed) an in-progress status is only the last one heard:
                             flame, ping and chip go grey and still, and the chat's turn
                             row reads "Reconnecting…" / "Daemon unreachable".
                             New-session branch picker keeps the selection in the form
                             and opens a bounded list with a fresh, empty search above it.
                             New-session sheet (provider, worktree branch, yolo,
                             and short prompt —
                             model/thinking are picked in the
                             composer on the live session), pin/unpin/rename/archive/delete menus
lib/src/ui/home/             the center pane when nothing is selected (`HomePane`, shown by
                             ChatPane): greeting and summary, daemons still connecting
                             (with Retry), every Buddy across active daemons, and Unread —
                             sessions whose completion is unacknowledged (`done`) or that wait
                             on permission, honouring the hide-Buddy-sessions setting. Loads
                             projects, sessions and Buddies once per reachable daemon; the
                             stores keep them live. Unread rows reuse SessionRow; ones that
                             arrive while it shows rise in through FreshArrival.
lib/src/ui/settings/         daemon-scoped MCP profile list/editor, installed
                             harness/version list with update actions, write-only
                             daemon environment editor, per-daemon mobile push
                             notification settings with registered device
                             management and test delivery (`push_settings_page.dart`),
                             idle session sleep settings (`daemon_settings_page.dart`),
                             and the built-in daemon's
                             interface/port/token settings (apply restarts the
                             embedded daemon and repoints its endpoint); stored
                             secret values are never read back into Flutter.
                             ArchivePage, opened through each daemon's Clear archive
                             action, previews transcript/attachment/worktree storage
                             and requires explicit confirmation for permanent deletion.
                             State and errors live in SessionsStore; partial failures
                             update removed-session caches before surfacing the error.
lib/src/ui/chat/             timeline (virtualized centered CustomScrollView, reversed), message bubbles
                             with non-selectable localized timestamp captions and full date/time tooltips
                             (`message_timestamp.dart`, shared with queued messages and Wear chat),
                             a Restore banner for archived sessions (search results also
                             restore and open sessions through SessionsStore),
                             a placeholder conversation while a session's history first loads
                             (history_skeleton.dart: faint bubbles from the bottom up under a
                             warm glint, shown only once the wait outlasts a blink, going cold
                             under the retry card if the fetch fails; the conversation
                             crossfades in over it), a catch-up after a reconnect
                             (catching_up.dart: past a blink, a strip rises from the composer
                             with a small flame and a shimmering "Catching up…" while a warm
                             haze breathes over the stale timeline; when the missed events land
                             the haze blooms, the strip folds away, the rows they brought rise
                             into place in reading order and a view at the live end lands in
                             sparks; rows already showing stay put),
                             MCP-displayed images with lazy attachment payload loading,
                             a shared image renderer and full-screen viewer (`chat/image_viewer.dart`)
                             for raster and SVG (`flutter_svg`, with theme-aware `currentColor`)
                             user, agent, tool, composer, and Markdown images, with pan/zoom and
                             original-byte downloads through the platform saver (adding an image
                             extension from attachment MIME metadata when the display name lacks one),
                             markdown + syntax-highlighted code blocks, Mermaid flowcharts drawn
                             natively (`chat/mermaid/`: subset parser, layered layout, painter;
                             anything unsupported stays a code block), MCP `show_explainer`
                             explainers drawn natively (`chat/explainer/`: the shared
                             `speeddial_protocol` SVG-subset parser validates in the daemon and
                             parses again here; the scene bakes each settled step/toggle state
                             into a Picture and tweens between states from the tree; steps,
                             toggles, `<title>` tooltips, arrow keys, full-screen view; captions
                             reserve the tallest step at the current width/text scale so paging
                             never shifts the timeline or resizes the full-screen diagram; a parse
                             failure shows a fallback card), remote file links that
                             transfer in bounded 256 KiB RPC chunks with progress/cancellation,
                             offer Download (system save picker) or Float (the shared-file card).
                             Transfers and dismissible completion/error receipts live in
                             FileTransferStore across session changes. Native downloads spool to disk;
                             desktop saves replace the chosen destination only after transfer success,
                             Android stages in the cache directory returned by the native
                             downloads channel (`getCacheDirectory`) and exports through the
                             system picker without whole-file buffers (returning the SAF content URI),
                             and web hands browser Blobs to the browser with an explicit handoff receipt.
                             Completed native receipts carry their saved path or Android content URI
                             and offer an Open action (`file_transfer_banner.dart`, `openDownloadedFile`):
                             desktop opens via the host launcher, Android via `ACTION_VIEW` with read-URI
                             permission, and iOS via `UIDocumentInteractionController`. On mobile
                             (Android and iOS), `.html`/`.htm` chat links and downloaded HTML receipts
                             open inline in a sandboxed native WebView viewer (`chat/html_viewer.dart`,
                             backed by `HtmlWebViewFactory` / `WKWebView` over `sh.speeddial/html_view`,
                             bounded to 16 MiB) with Download/Float (reusing staged bytes) or Open externally.
                             Floated files use ShareStore and the protocol’s 8 MiB attachment cap,
                             compact collapsible tool-call rows (kind icon; the agent's own words
                             for the call — a shell tool's `description`, Codex `commandActions`,
                             readable MCP names, or for a call titled only with a Claude Code
                             tool's name what its input did ("Read lines 40–79 of main.dart",
                             "Search “retry” in src") — over the command cleaned of login-shell
                             wrappers, `cd <dir> &&`, env assignments and long paths, or the
                             file's path (tool_call_summary.dart); expandable raw
                             input/content/diff, capped in height with a scrollbar of its own;
                             a run's latest line left open fades through from one call's
                             details to the next as the box eases to its new height),
                             including lazily loaded image outputs. Rows stay collapsed until
                             tapped. Tool calls and the thinking among them fold into one run
                             (`ToolRunItem`, tool_run.dart; providers think between calls more
                             often than not) that soon settles at its height however many steps
                             come: what the agent last thought and what it last did, a line
                             each — the end of the thought running on as it streams, its start
                             fading off the left (tail_text.dart, thought_line.dart), and the
                             call's description typed out, backspaced and retyped for each new
                             call (typed_text.dart; its command moves into its details). The
                             thought gets its own line because Claude thinks in a burst just
                             before the call it leads to, which would otherwise replace it at
                             once. A rolling "N tool calls · M thoughts" appears once steps
                             are out of sight and opens every step. A call still unfinished in a
                             running turn — whatever its status, since Claude never reports
                             calls as running — is on the heat: its icon glows, a glint
                             sweeps its title (heat_shimmer.dart) and its running time ticks
                             (tool_call_heat.dart); it cools back down once done. While the
                             daemon is out of reach the pane derives the turn as not running,
                             so nothing in it (heat, ember, "Thinking…") claims to be going.
                             A permission request gating a
                             tool call in view folds into that row (pending/denied flagged, the
                             chosen option in its details); other requests and questions take one
                             line with their answer. An agent message first seen while it is
                             being written types itself out behind a glowing ember, at a
                             steady pace that quickens to work off a backlog, however the
                             provider delivers it (typewriter.dart: a clip and a cursor over the
                             laid-out markdown, measured in paint; the bubble grows a line at a
                             time; progress is kept per row so scrolling back does not retype).
                             Freshly typed text glows behind it like hot metal, a soft amber
                             cooling to nothing within a second, so a message that lands at
                             once sweeps through in a wave of heat; sparks stay sparse at speed
                             rather than spraying dust. The ember waits at the end while the
                             message may go on, then goes out with a pop once it is done: a
                             flash, a burst of sparks the air soon slows, and wisps of smoke
                             like a delivered message's steam; a compaction, by any harness, as
                             a divider (`CompactionItem`, compaction.dart: "Reducing the
                             conversation…" shimmering while bubbles rise off the line, then
                             "Conversation reduced · 313k → 48k tokens" from the harness's
                             counts or the usage around it, opening to the summary when there
                             is one);
                             plan panel, permission banner with option buttons, composer
                             (multiline, Enter send / Shift+Enter newline, file attachments
                             via file_picker with image thumbnails + file chips,
                             model + thinking/effort selectors fed by the provider, stop button while running), expandable provider
                             activity cards, a single reserved footer line for compact
                             context used/limit/percentage and optional cost estimate
                             (exact counts in a tooltip; no turn token totals). A leading `/` opens a
                             filtered menu of commands discovered from the live session.
                             Message queue (queued_messages.dart): while a turn runs the
                             composer keeps accepting drafts and files; send (a filled
                             "queue" button beside Stop) calls `sessions.send` with `queue`,
                             and the daemon's queue (ChatStore.queueFor, fed by
                             `sessions.queue` + `session.queue`) sits above the draft as
                             still dough rows: Steer (harness `canSteer`, running) or Send
                             now (idle/paused), Edit (re-fetches files, unqueues, merges
                             into the draft) and Remove. A message leaving the queue pops in
                             the timeline like a confirmed send.
                             Replies (replies.dart): selecting timeline text adds Reply to the
                             selection menu, which opens an inline reply box beside the text;
                             the reply stages as a composer chip that opens to the quote and
                             an editable reply. Replies need no protocol field: they ride
                             ahead of the message text as `<reply><quote>…</quote>…</reply>`
                             blocks (`formatMessageWithReplies`), and the user bubble parses
                             them back into chips that expand to the quote and the reply.
                             "Oven" turn feedback (oven.dart): sent messages appear at once
                             as veiled "baking" bubbles laid out like their final rows,
                             pop with a glow and steam when the echo replaces them, and a
                             rejected message shakes back into the composer, which blocks
                             another send while one is in flight. The timeline's live end
                             carries a flame row: Preheating… (sent or no output yet), a
                             per-turn cooking verb, Keeping warm… (pilot light) while
                             waiting on permission; it goes out in smoke when the turn ends.
                             Subagents (Codex `subagent` activities, one per interaction, by
                             path; Ante's, one per subagent plus one per action it takes, by
                             the subagent's activity id; older Ante history's Agent tool calls
                             and their progress) gather into one crew per turn
                             (`SubagentCrewItem`, subagent_crew.dart) instead of a card per
                             update: while the turn runs, a little spot at the
                             end of its flame row — a small flame per subagent, flaring as it
                             reports — opens to the list; once the turn ends, the crew takes
                             one line ahead of its divider, the flames gone cold. An opened
                             subagent reads as a log: its actions as tool-style lines (Ante's
                             `Name(key="value", …)` progress parsed back into the tool call it
                             made, subagent_action.dart, and summarized like a tool row; tap
                             for the arguments), its own words without terminal styling, and
                             its report rendered as a message.
                             Codex compact/review/skills and Ante compact/context/skills dispatch
                             through their native transports, with the usual turn events.
lib/src/ui/right/            Notes (notes_panel.dart): every open note across daemons and
                             projects, grouped by session, the selected session first with
                             an add field and its checked-off notes behind a "N done" toggle;
                             tap a note to edit, a group header to open its session. A
                             note checked off elsewhere lingers struck through, then folds
                             away (note_check.dart pops the check). Session rows in the rail
                             carry a SessionNotesBadge ("1/5" done/total); the top-bar
                             toggle shows the open count.
```

The mobile top-bar session title opens `session_title_dialog.dart`: a top-aligned,
scrollable modal with selectable full text and a reduced-motion-aware expansion.

Idle session dots use `lastActivityAt` for a three-hour ember cooldown, refreshed
once per minute only while warm and visible, with no animation ticker. Restoring
or unpinning refreshes that activity timestamp too. Offline dots are gray. Done
sessions replace the ember with a green success dot (keyed separately so the
switcher animates the change).

Performance rules for the app:
- Inbox search filters the rail itself. Cached titles match locally on every keystroke (no
  requests, following renames); queries of 3+ characters also run `sessions.search` on every
  configured daemon in parallel (`state/inbox_search_store.dart`), debounced 250 ms, one round
  in flight, stale replies dropped. Each daemon's hits merge in as it answers, keeping activity
  ordering, with the matched excerpt (query marked in steady ember) under the row; hits not
  yet cached join SessionsStore so rows stay live. A failing daemon gets a status line with
  Retry and doesn't hide the others; `indexing` repeats the search every 500 ms. One page
  (100) per daemon. The "Archived" checkbox adds archived sessions to the list and to the
  search; archived rows show a box icon and offer Unarchive.
- Session search: the rail opens a daemon-scoped modal. Queries debounce for 250 ms and
  coalesce while a request is outstanding; stale replies cannot replace newer text or filters.
  Results use a virtualized list of bounded excerpts and keyset pages. Only the selected result
  enters SessionsStore; searching never fetches transcript pages or the full session list.
  The daemon maintains a SQLite FTS5 trigram index in `store/session_search_index.dart`.
  Transactional triggers mark titles/events dirty; short background batches persist their
  cursor alongside 4 KiB text blocks with 256-character overlap. Streaming only rewrites the
  bounded tail of a message. Existing histories backfill without a startup transcript scan,
  and deletes cascade through the index. File-backed MATCH queries use separate read-only
  connections in isolates so broad searches do not stall daemon/embedded-app event handling.
- Timeline: a reversed `CustomScrollView` with history and live slivers growing on
  opposite sides of a fixed origin preserves the reading position. Stable row keys
  and local page storage retain expansion; the down-arrow or a successful local send
  resumes following live events. The down-arrow jumps instantly (an animated scroll over
  long history would only blur past it). Any return to the bottom from far enough away to
  show the down-arrow — the button, a drag, fling or wheel, or following resumed after a
  send — lands in a short spark burst along the bottom edge (landing_sparks.dart);
  wiggles that never leave the bottom do not. The down-arrow rises into view and sinks
  back out (ignoring taps on the way out). While shown, it flares with activity at the
  live end (latest_button.dart): the chat pane counts changes of the newest buffered
  event, which new events and streamed text replace but older pages never touch. Failed
  sends retain the reading position. A touch stops following, so opening something to
  read holds it still; a tap that does not scroll on the newest row (opening the latest
  tool call; a finished turn's divider and the running turn's crew don't count as rows)
  or on the flame row keeps following, so what opens grows into view at the live end.
  Adjacent deltas with the same identity
  append through a `StringBuffer`, while the shared timeline fold joins identified
  content across interleaved replacement snapshots. Notify once per animation frame at
  most (batch via `scheduleMicrotask` coalescing in ChatStore).
- Markdown selection: inline code paints its background outside the text span so it cannot
  cover selection. Its decorated widget sits in a paragraph span so following text
  wraps naturally on the same line. `MarkdownInlineLayout` relaxes the markdown
  library's forced strut only on paragraphs with inline widgets, allowing wrapped
  code to reserve its full height in lists and quotes. Links are plain text spans with a per-href
  `TapGestureRecognizer` (tap opens, secondary tap offers Copy URL) for the same reason:
  any non-text inline widget splits the paragraph into separate lines. Quotes reuse the markdown AST renderer; quotes and fenced code have
  dedicated copy headers excluded from selection, with brief clipboard confirmation.
  Message copy menus offer original Markdown, HTML source, and rich Slack content.
  Slack copies publish HTML and readable plain text together: tables become HTML
  preformatted blocks, not literal backtick fences. Android uses labeled fields
  grouped by row in both representations because Slack can discard preformatted
  HTML; long paths and prose wrap without relying on space-aligned columns.
  Emphasis, links, lists, quotes,
  and code retain HTML structure. `lib/src/clipboard/` uses one browser ClipboardItem
  or the `sh.speeddial/clipboard` native channel: Windows CF_HTML plus UTF-16 text,
  Linux GTK HTML/text targets, Android ClipData.newHtmlText, and iOS pasteboard
  representations. Windows fragment offsets count UTF-8 bytes. A failed rich write
  reports an error instead of silently falling back to the broken text-only path. Table headers offer the same formats
  plus RFC-style CSV quoting, scoped to the table's original Markdown. Download CSV
  saves the same UTF-8 content as `table.csv` through the shared platform file saver,
  with the existing success/error toast and silent picker cancellation. A custom
  table syntax wraps the standard AST so the existing renderer keeps cell layout,
  selection, and scrolling. Conversion runs only on selection; copy confirmations reuse the
  still ember check and expire after two seconds (`copy_menu.dart`, `copy_formats.dart`).
  Tables size columns to their contents and scroll horizontally with a visible scrollbar
  when wider than the message, keeping identifiers and multilingual names readable.
  The timeline strips inherited safe-area padding so nested scrollbars hug their block.
- Diff/code highlighting: compute once per event, cache on the event object; never in
  `build`. Chat syntax spans are cached by language, brightness and code background;
  theme changes discard stale spans, and token colors (including the library's fixed
  bracket palette) maintain at least 4.5:1 contrast against the code background.
- Animations: continuous ones (flame, timer ping, shimmer, a tool call's heat) run only
  while a turn is active, repaint through painters/render objects behind repaint
  boundaries rather than rebuilding, and hold still when the platform requests reduced
  motion.
- No `setState` in panes; only store notifications through `ListenableBuilder` scoped to
  the narrowest widget.

Android phone and watch release builds include `packages/android-jni.pro` to
preserve Kotlin types referenced by the shared-preferences JNI bridge. The
release build script checks the actual R8 mappings before staging APKs; debug
builds and mocked preference tests cannot detect this class of startup failure.

## Wear OS companion app

`packages/wear` is the watch build of the Android application (`sh.speeddial.speeddial`).
The phone and watch APKs must use the same application id and signing certificate so Google Play
Services Wearable Data Layer treats them as one companion application. The phone app publishes its
persistent daemon endpoint snapshot at `/speeddial/endpoints`; the watch consumes that snapshot,
persists it locally, and removes stale watch endpoints when the phone removes them. Embedded desktop
endpoints are never synchronized.

Phone startup registers companion listeners synchronously, then publishes in the
background: Google Play Services delivery must never block the first Flutter frame.

The phone also publishes a compact, activity-sorted session snapshot at `/speeddial/sessions`.
Native watch storage keeps that snapshot available when Flutter is not running and merges live
session changes observed by the open watch app. On launch and resume, the watch fetches a complete
all-project listing from every reachable daemon; those daemon slices replace, rather than append to,
their native cache so deleted sessions and old statuses cannot linger. Unreachable daemons retain
their last phone snapshot. `RecentSessionsTileService` renders the three newest sessions in a
circular-safe Tile; each row carries its daemon/project/session identity and opens that chat
directly. `SessionCountsComplicationService` exposes short- and
long-text count fallbacks plus weighted elements for running/waiting-for-approval sessions and
daemon-persisted unacknowledged completed turns. The weighted elements use blue for in-progress
and green for done; tapping the complication opens an activity-sorted list of those sessions across
all configured daemons. Each watch face controls whether that split appears as a bar, arc, or
another supported layout. Tile
updates are requested whenever the snapshot changes; complication push updates are limited to once
per five minutes and backed by the platform's five-minute periodic refresh.

The watch opens a bidirectional Wear Data Layer channel at `/speeddial/proxy/v1` for each daemon
connection. A foreground `WearableListenerService` on the paired phone opens the actual WebSocket
and forwards its text frames over that channel. Consequently daemon traffic follows the phone's
active network/VPN route (including Tailscale); the daemon does not need to be public or directly
reachable from the watch. The paired Android phone must be connected, and it shows a low-priority
notification while a watch proxy is active. The watch and phone reuse the app's normal JSON-RPC,
authentication, reconnect, and notification handling around this raw-frame transport. Credentials
remain owned and edited by the phone app; the watch has no endpoint-entry UI.

The channel starts with the original uncompressed record format. A new phone advertises `gzip-v1`
in its ready record and enables compressed data records only after a new watch echoes that
capability, so phone/watch updates can be installed in either order. Frames of at least 1 KiB are
gzipped when that shrinks them. Wear also requests 100-event `summary` history pages (verbose
thought/tool/plan/activity detail is projected out) and retains an LRU of three inactive chat
buffers; reopens render immediately while normal sequence reconciliation catches up in the
background.

Watch layouts derive circular-safe header/content/composer insets from their allocated width. This
keeps complete header actions, list rows, empty-state actions, and bottom chat controls inside round
screens down to 192 logical pixels without hardware-type checks.

The reusable watch UI lives under `packages/app/lib/src/ui/wear/` and consumes the same
`AppData`, `ProjectsStore`, `SessionsStore`, and `ChatStore` as the full client. The watch does
not expose files, git mutations, MCP, worktree, project, or daemon settings.
Sessions created on the watch always request YOLO mode (`yolo: true`).

## Verification gates (orchestrator runs these, subagents NEVER do)

- `dart analyze` in packages/protocol and packages/daemon; `flutter analyze` in packages/app
  and packages/wear
- `dart test` in packages/protocol and packages/daemon; `flutter test` in packages/app
- UI: `flutter run -d web-server` + screenshots at desktop (1440x900) and mobile (390x844)
- Wear OS: watch widget tests run from packages/app; `flutter build apk` runs from packages/wear
  sizes

## Deferred (explicitly out of scope for this build)

Voice dictation, E2E-encrypted relay pairing, iOS/Android store packaging. UI must remain
mobile-sized-layout correct (verified via narrow viewport), daemon must not assume
loopback-only networking (token auth + bind flag).

### Mobile incoming shares

`ShareStore` consumes the `sh.speeddial/share` platform channel on Android and
iOS. Android uses `singleTask` with the default app task affinity so incoming
shares return to the existing app and reach its Flutter engine through
`MainActivity.onNewIntent`, preserving the selected chat and in-memory state.
Both reuse floating attachments, composer staging, and project-specific
session creation settings. iOS includes a native Share extension with a project
picker and an App Group inbox; the app imports one file on launch or resume,
then advances after attach or dismiss. The extension has no daemon credentials
and does not send messages. Its immutable inbox entries are published atomically
and consumed by a serial native worker.

Android shares over 8 MiB (up to 1 GiB) never cross the channel whole:
`SharedStreams.kt` keeps the content URI (or a cache spill when the provider
reports no size) and Dart reads it in order through `readShared`, releasing it
with `releaseShared` once sent or dismissed. ShareStore stages it as a
`StreamedAttachment`; `ChatStore.send` uploads it with `uploads.begin`/`append`
one 1 MiB chunk at a time (progress on `OutgoingMessage.upload`, shown by
`BakingBubble`) and sends the upload id. The daemon hands the agent a file path,
not the bytes. iOS shares and the composer's file picker still use the inline
8 MiB limit.

### Notification and chat session links

The protocol package's SessionLink helper builds and parses
`speeddial://session?sessionId=<id>&projectId=<id>` and hosted-web equivalents.
Android/iOS register the `speeddial` scheme and use Flutter's built-in deep-link
delivery. The root app handles initial and incoming route information within
the existing shell, and web startup reads session parameters from `Uri.base`.
Markdown `speeddial://session` links use `SessionLinkNavigation` to call the
same root resolver directly on every platform, including desktop and web.
Successful opens dismiss overlays; failed lookups use the existing error toast.
Ordinary HTTP(S) markdown links continue to open externally.
Links use already saved endpoints and credentials; they never add a connection.
If the same project/session IDs exist on multiple daemons, the app reports the
ambiguity instead of opening an arbitrary copy. Native desktop URL-scheme
registration is not provided; desktop notification links can use a hosted web app.

### Message queue and steering

`SessionEngine` keeps a per-session in-memory queue of messages sent with `queue` while a
turn (or an earlier queued message) is in the way. Attachments are persisted at enqueue time.
Every turn runs through `_runTurn`: a turn that completes uncancelled starts the oldest queued
message as the next turn (removed from the queue in the same synchronous step that emits its
`userMessage`); a cancelled or failed turn pauses the queue until the user sends something.
`sendQueued` steers into a running turn through `AgentClient.steer` — ACP `_session/steering`
(when `initialize` advertises `_meta.steering.supported`), Codex `turn/steer`, Ante `Steer` —
or starts the message as a turn when idle. Queue changes broadcast `session.queue`.

### Session preparation

The wire create operation persists and publishes a session with `preparing: true` before
Git or harness I/O. Persisted `preparationStep` updates describe the current fetch,
base-ref check, worktree creation, agent startup, integration credential preparation,
session opening, or model selection in the composer, including queued turns.
The ready snapshot clears the step. SessionEngine owns background preparation and one accepted queued turn;
the user message and attachments are persisted before acknowledgement. Cancellation drops
the queued turn, deletion/shutdown drain preparation, and errors remain in session history.
Interrupted preparation is retryable by sending again, without automatically replaying an
old queued message. The app preserves ready notifications over a delayed creation reply,
including equal timestamps, and returns the reconciled session to creation callers.
The new-session sheet warms the selected base branch fetch, sharing its
in-flight result with worktree creation (30-second freshness, consumed on use).

Ante provider/model selection and `/provider` share provider switching and state adoption; bare `/provider` opens the model picker. Rewind controls invoke the same session command operation as `/rewind`. The fork button and `/fork [seq]` share `forkSession`, inclusive message boundaries, and navigation to the child. Complete idle Ante conversations use native snapshots; arbitrary message cuts use the portable transcript handoff.

GitHub PR shares and desktop text/URL drops converge in PullRequestLinkStore.
It asks each saved daemon to resolve the PR with gh, opens a single match, or
shows a session chooser for shared worktrees/multiple daemons. Failures log
warnings without interrupting the user. Android delivers text through the
existing share channel; iOS queues URL/text shares in the App Group inbox.
The Linux runner's text_drop.cc accepts GTK text/URI copy drops and sends
hover/text events over sh.speeddial/text-drop to the shell's drop region.
No new dependencies or GitHub credentials enter the UI.

### Release download server

`scripts/build_and_serve.sh` launches the standard-library Python build server.
It serves the repository-owned `downloads.html` immediately, builds on startup or
Enter, and polls the checkout's full HEAD every two seconds. Builds serialize;
a changed HEAD during a build triggers another pass afterwards. Stdin EOF leaves
the watcher running. App, watch, and daemon builds run concurrently in separate
packages, staging into a unique temporary directory before atomically replacing
each download. Failures retain existing artifacts and retry on Enter or new HEAD.
`/status.json` reports build state and each published file's byte size and UTC
mtime (publication time for new builds; existing files retain their original
mtime). The page polls without caching and uses the viewer's local time zone.
This standalone HTTP endpoint does not change the daemon's JSON-RPC protocol.

### Offline conversations

`LocalHistory` records only live user messages and the final agent reply at a
turn's completion, plus turn boundaries and rewind tombstones. One StringBuffer
per active session holds only the latest logical reply; newer message IDs replace
intermediate commentary. Tool output, thoughts, intermediate messages, unfinished
replies, and attachment payloads are never persisted. History-page responses do
not populate the cache. There is no startup/reconnect session crawl or cache
backfill, including for archived sessions. Normal project/session listings still
save their metadata so the inbox can be shown offline.

The v2 cache discards the oversized v1 cache once, preserving connections, drafts,
and settings. `shared_preferences_platform_interface` is now a direct dependency
(already transitive) solely to clear that prefix in one bulk operation: removing
one key at a time would rewrite the entire Linux preference file repeatedly.

SavedHistoryClient is an optional local capability, separate from the wire API.
While connected, ChatStore asks for the latest page first and shows the saved
summary only if that takes over 250 ms, since the two differ and showing both
makes the conversation jump. Offline it shows the summary at once, and fetches
one latest history page on reconnect. It never walks backwards to fill gaps in
the saved summary. Older history stays lazy and is fetched as the reader
scrolls. Reading server history can apply rewind tombstones to invalidate stale
saved messages, but never backfills message text. The timeline anchors visible
rows during replacement. HistoryNotice uses the existing reheating strip while
reachable, and a still offline notice or inline Retry otherwise. Saved summaries
are explicitly incomplete; a failed refresh never clears readable messages.

Cancelled and failed turns annotate their initiating user bubble from persisted
turn events, retaining the outcome after later sends and history reloads.
Cancellation before any reply, thought, tool call or permission request is labelled
“Cancelled before agent response”; this does not assert that the provider never
received the input. Cancelled turn dividers retain their stop reason.

Rejected inputs carry `sessionError.retryMessageSeq`. The error banner offers “Try again”
for that persisted message; `sessions.retry` reuses its text and stored attachments,
including file-backed uploads, through the normal send path. Busy, offline, historical
error and draft-preservation behavior matches Continue. Failures after agent work and
ambiguous process loss retain Continue; an ACP authentication diagnostic is not work.

### Mid-session worktrees

Successful native EnterWorktree receipts are parsed before tool-output truncation,
then verified against Git registration and the project's common Git directory.
SessionEngine serializes directory changes, persists the new cwd through the
existing session.updated stream, and drains changes before turn completion and
teardown. Unknown native creation bases stay null. The built-in new_worktree tool
creates a unique checkout from current HEAD and returns explicit cwd instructions;
MCP cannot change a running harness's default directory. Old checkouts and dirty
files remain intact. Relative MCP image paths query the current session directory.
Managed MCP connections restart in the new cwd on their next use, draining
in-flight calls in the old directory. The Git pane reloads and closes its old diff when the selected session's cwd changes.

The desktop built-in daemon settings include a persisted enabled flag (default true).
Disabling stops the daemon and removes its ephemeral endpoint; the controller and
settings entry remain available to re-enable it. Startup skips disabled daemons.

### Anonymous Noise relay

Opt-in encrypted tunneling (`speeddial serve --relay`, optional `--relay-url` and `--relay-rotate`,
or `relay`/`relayUrl` in `~/.speeddial/config.json`) lets apps connect to a daemon without direct
WebSocket reachability, port forwarding, or accounts.

- **`packages/protocol`**: `noise_nk.dart` implements `Noise_NK_25519_ChaChaPoly_SHA256` (built on
  `package:cryptography`'s pure-Dart X25519, ChaCha20-Poly1305, SHA-256, and HMAC, compatible with
  Dart VM and Flutter Web) plus chunked frame transport within Noise's 65,535-byte packet cap and
  handshake-negotiated RFC 1950 zlib frame compression on native `dart:io` runtimes (falling back
  transparently to uncompressed frames on web and legacy peers).
  `relay.dart` handles `sd1_<pubkey>` copyable IDs, `speeddial://relay?...` QR pairing URIs,
  `speeddial+relay://v1/<pubkey>` endpoint URIs, `roomId`/`hostSecret` derivation, and the 5-byte
  binary multiplexing codec.
- **`site/` (Cloudflare Worker)**: `RelayRoom` (`src/worker.js` + `src/relay_room_core.js`, SQLite
  Durable Object bound as `RELAY_ROOM`) serves `/api/relay/health` and `/api/relay/v1/<roomId>`
  using WebSocket Hibernation and `"ping"`/`"pong"` auto-response. It pins `SHA-256(hostSecret)` in
  DO SQLite (cleaned up via a 30-day idle alarm), multiplexes up to 64 client sockets onto the
  daemon socket, and never sees static public keys or plaintext traffic.
- **`packages/daemon`**: `DaemonStore.getOrCreateRelayKeyPair` persists the X25519 static keypair
  in `daemon_settings`. `RelayConnector` maintains the reconnecting outbound WebSocket, terminates
  Noise_NK per client, and attaches decrypted JSON-RPC channels via `SpeedDialServer.attachClientChannel`
  (blocking loopback-only `internal.mcp*` methods). `qr_terminal.dart` (via `package:qr`) prints a
  compact Unicode half-block QR code and copyable ID on `serve --relay` and `speeddial relay`; the
  auto-update supervisor strips `--relay-rotate` on subsequent worker restarts.
- **`packages/app`**: `NoiseRelayFrameChannel` implements `DaemonFrameChannel` for
  `speeddial+relay://` endpoints inside `WsDaemonClient`, so reconnect backoff, liveness probes,
  auth, notifications, and offline history work identically to direct WebSockets. The Add/Edit
  Daemon dialog supports Direct and Relay modes, clipboard paste, auto-detection of `sd1_...` and
  `speeddial://relay?...` inputs, and confirmation prefill when launched from a scanned QR
  `speeddial://relay` deep link on Android/iOS.

### Shared browser (CDP + Native Viz Compositor + Noise relay)

Daemon-managed Chromium (`packages/daemon/lib/src/browser/`) lets agents manage web dashboards
with persistent login profiles (`~/.speeddial/browser/profiles/<id>`, `0700` on POSIX) and hand
off SSO/2FA/CAPTCHA steps to mobile or desktop clients over both direct WebSockets and the
Noise_NK relay.

- **`BrowserService` + `CdpLazyProxy`**: Lazily boots Chromium (headed inside a private off-screen
  `Xvfb` display on Linux when available, falling back to `--headless=new`, overridable via
  `browserHeadless`/`browserExecutable` in `config.json`) on first client open or first loopback CDP
  request. `CdpLazyProxy` binds `127.0.0.1:0` with DNS-rebinding `Host` checks, exposes
  `SPEEDDIAL_BROWSER_CDP_URL` (expanded in managed stdio MCP args such as
  `chrome-devtools-mcp --browserUrl $SPEEDDIAL_BROWSER_CDP_URL`), and passively observes agent
  clicks/navigations to emit `browser.agentActivity`.
- **Native `viz` compositor pipeline (`VizSidecarBridge` + `packages/viz_sidecar`)**: On Linux,
  `speeddial browser install-viz` installs SpeedDial's patched Chromium (`patches/chromium/0001-speeddial-viz-exporter.patch`)
  and Rust sidecar (`speeddial-viz-sidecar`) from `https://speeddial.sh/releases/viz-browser/linux-x64/latest.json`
  (R2 bucket `speeddial-releases`) into `~/.speeddial/browser/viz-chrome/`. When installed (unless
  `SPEEDDIAL_BROWSER_DISABLE_VIZ=1`), `BrowserService` prefers it automatically, launches
  `speeddial-viz-sidecar` alongside Chromium (`SPEEDDIAL_VIZ_SOCKET`, `--disable-gpu`), and streams
  content-addressed lossless WebP / dynamic JPEG tiles (`browser.tile`) + `cc::ScrollTree` /
  `cc::TouchActionRegion` scene commits (`browser.scene`) to `browser.compositor.subscribe` clients
  while skipping CDP `Page.startScreencast`. Stock Chrome/Chromium falls back transparently to
  `browser.frame` screencast streaming.
- **`BrowserTabController`**: Streams `Page.startScreencast` JPEG frames plus 150ms post-motion
  crisp WebP/JPEG stills into per-client 1-slot conflated mailboxes with `browser.ackFrame`
  backpressure (when no compositor-only pipeline is active). `RelayConnector` bypasses Noise zlib
  compression (`compress: false`) for both `browser.frame` and `browser.tile` notifications so
  encoded image payloads stay fast and E2E encrypted with zero relay server changes.
- **Scoped MCP handoff**: Sessions and Buddies whose enabled MCP profiles include the shared
  browser receive built-in `browser_status`, `browser_open_tab`, `browser_request_attention`
  (blocking until resolved, emitting `BrowserAttentionEvent` and mobile push), and
  `browser_release_attention`. MCP Settings provides a one-click `Shared Browser` preset reusing
  the existing Projects & Buddies multi-select scope editor.
- **`packages/app`**: `BrowserStore` + `BrowserPane` + `BrowserCompositorView` provide
  docked/expanded desktop and full-screen mobile views with 120fps Impeller GPU-tile compositing,
  local scroll prediction + momentum fling, `touch-action: none` pass-through, automatic mobile-fit
  viewport when no agent is driving, 1-tap Desktop (`1280×800`) pinch-zoom toggle, native mobile
  keyboard/IME/password-autofill bar (password fields never echo values over the wire), JS dialogs,
  chunked file uploads, and background stream pausing.
