# SpeedDial Protocol v1

Wire protocol between the SpeedDial daemon and UI clients.
Transport: **WebSocket, text frames, newline-free JSON-RPC 2.0**, one message per frame.
Default endpoint: `ws://127.0.0.1:7331/ws`.

All timestamps are ISO-8601 UTC strings. All IDs are URL-safe random strings (16+ chars).
Money/cost values are decimal USD strings.

## Envelope

Request:  `{"jsonrpc":"2.0","id":<int|string>,"method":"<name>","params":{...}}`
Success:  `{"jsonrpc":"2.0","id":<same>,"result":{...}}`
Failure:  `{"jsonrpc":"2.0","id":<same>,"error":{"code":<int>,"message":<string>,"data":<any?>}}`
Notification (server→client, no `id`): `{"jsonrpc":"2.0","method":"<name>","params":{...}}`

Error codes: standard JSON-RPC (-32700, -32600, -32601, -32602, -32603) plus:
`-32001` unauthenticated, `-32002` not found, `-32003` conflict, `-32010` provider unavailable,
`-32011` agent process error, `-32020` git error.

## Auth

If the daemon requires auth (default when bound to non-loopback, or `--token` given), the
client's first request MUST be `auth.authenticate`. All other requests before that fail
with `-32001`. Loopback connections without a configured token skip auth.

As the sole exception besides `auth.authenticate`, `daemon.info` is always answered
pre-auth — it returns `authRequired: true` on a token-gated daemon — so clients can
probe whether a token is needed before authenticating.

- `auth.authenticate {token: string}` → `{ok: true, daemon: DaemonInfo}`

## Models

```ts
DaemonInfo = {
  version: string,            // semver
  protocolVersion: 1,
  authRequired: boolean,
  providers: ProviderInfo[],
  voiceAvailable?: boolean,   // default false when absent; true when a Gemini API key
                              // (GEMINI_API_KEY or GOOGLE_API_KEY) is available for Buddy voice calls
}

DaemonSettings = {
  autoSleepMinutes: int,      // idle minutes before stopping a resumable session's agent
                              // process; 0 disables automatic sleep (default 30)
  mobilePushEnabled: boolean, // whether this daemon sends mobile push notifications to
                              // registered devices (default true; absent on older daemons)
}

PushPlatform = "fcm"

PushDevice = {
  id: string,                 // client-generated stable per-install device ID
  platform: PushPlatform,     // "fcm"
  name: string | null,        // optional human-readable device name (e.g. "Google Pixel 9")
  updatedAt: string,          // ISO-8601 UTC timestamp of last registration/refresh
}

PushTestResult = {
  sent: int,                  // devices that accepted the test push
  failed: int,                // devices whose delivery failed
  removed: int,               // stale/unregistered devices automatically pruned
}

ProviderInfo = {
  id: string,                 // "omp" | "claude" | "codex" | "ante" | "goose" | "antigravity" | "freehand" | custom
  name: string,               // display name
  available: boolean,         // command resolvable on this host
  command: string,            // resolved spawn command (display/debug)
  protocol: "acp" | "codex" | "ante", // wire protocol; tells clients where model
                             // selection lives — Ante initially selects the upstream provider at
                             // session creation; /provider can switch it later;
                             // ACP/Codex advertise config options on the live session
  models: string[],           // selectable model ids, may be []
                             // Ante entries are provider-qualified
                             // ("cerebras/gemma-4-31b"): model ids collide
                             // across Ante's upstream providers. Only upstream
                             // providers the user can actually run are listed:
                             // the catalog is filtered to credentials that resolve
                             // (env key set, or a secret or OAuth sign-in stored in
                             // the Ante home's `auth/credentials/`, or `auth/` before
                             // Ante 0.3 migrates it; helpers always count), plus
                             // providers named by the Ante settings (`provider`,
                             // `provider_model` keys) and providers that need no
                             // credential. Ante 0.2 `auth` descriptors resolve the
                             // same way. Entries are
                             // grouped by upstream provider in catalog order, with
                             // the settings-chosen default model first per provider
                             // — Ante initially selects the provider at session creation, so
                             // clients present a provider picker and submit the
                             // provider's first entry.
                             // Freehand entries are connection-qualified
                             // ("OpenRouter/openai/gpt-6.3-astra",
                             // "Google Gemini/models/gemini-4-neon"): Freehand
                             // users configure named connections in
                             // `$FREEHAND_HOME/config.json`. `ProviderInfo.models`
                             // enumerates ready connections locally (active
                             // connection first, each connection's default model
                             // followed by any saved model list); live Freehand
                             // sessions and `buddies.probeModels` discover the full
                             // model lists across all ready connections in parallel.
  sandboxModes: SessionSandboxMode[], // selectable isolation modes; [] when provider-managed
}

HarnessInfo = {
  id: string,                 // "omp" | "claude" | "codex" | "ante" | "goose" | "antigravity" | "freehand"
  name: string,               // display name
  version: string,            // installed CLI's version output
}

NativeCommand = {
  name: string,             // name without the leading slash
  description: string,
  argumentHint?: string,    // shown when the operation accepts free-form text
  kind: "builtin" | "skill", // skill is discovered from the active harness
}

Project = {
  id: string,
  name: string,
  path: string,               // absolute path on the daemon host
  addedAt: string,
  lastActiveAt: string,
}
McpTransport = "stdio" | "http"
McpAuthType = "none" | "oauth" | "oauth_localhost"
McpOAuthStatus = "not_connected" | "authorizing" | "authorized" | "expired" | "error"

McpServerProfile = {
  id: string,
  projectIds: string[],      // selected project IDs; when both projectIds and buddyIds are [], daemon-wide
  buddyIds: string[],        // selected Buddy IDs; when both projectIds and buddyIds are [], daemon-wide
  projectId: string | null,   // legacy first project, or null when no projects selected
  name: string,
  transport: McpTransport,
  enabled: boolean,
  command: string | null,      // stdio only
  args: string[],              // stdio only
  url: string | null,          // HTTP only
  secretNames: string[],       // configured env/header names; values are never returned
  authType: McpAuthType,
  oauthStatus: McpOAuthStatus,
  oauthClientId: string | null,
  oauthClientSecretConfigured: boolean,
  oauthScopes: string[],
  oauthExpiresAt: string | null,
  oauthError: string | null,
  createdAt: string,
  updatedAt: string,
}

McpOAuthFlow = {
  flowId: string,
  authorizationUrl: string,
}


SessionStatus = "idle" | "running" | "waitingPermission" | "error" | "closed"
SessionSandboxMode = "workspaceWrite" | "unrestricted"

Session = {
  id: string,
  projectId: string,
  providerId: string,
  title: string,
  status: SessionStatus,
  preparationStep: string | null, // current operation (e.g. "Fetching origin/main");
                             // absent on older daemons; null when ready/unknown
  preparing: boolean,        // default false when absent; worktree/provider not ready
                             // true + error means preparation failed; send retries
  model: string | null,       // current model id — agent-reported when the provider
                              // advertises a model config option, else a local preference
                              // (for Ante: provider-qualified, e.g. openrouter/google/gemini-4-argon;
                              // for Freehand: connection-qualified, e.g. OpenRouter/openai/gpt-6.3-astra)
  models: string[],           // selectable model ids advertised by the agent (ACP config
                              // option); empty when the provider has none (for Ante: the
                              // qualified models across usable catalog providers; for Freehand:
                              // connection-qualified models across all ready connections)
  cwd: string,                // working dir of the agent (project path or worktree)
  baseBranch: string | null,  // base branch the session's worktree was created from
  thinkingLevel: string | null,   // current agent thinking level (e.g. omp's "auto");
                              // Ante uses "default" for no explicit effort override;
                              // null when the provider exposes no thinking-level option
  thinkingLevels: string[],   // selectable levels advertised by the agent (ACP config
                              // option); empty when the provider has none. Ante mirrors
                              // the selected model's supported_efforts and prepends
                              // "default", which clears an explicit effort override. Legacy
                              // effort_options is accepted; explicit empty lists disable the
                              // control. With no live or catalog declaration, Ante accepts
                              // min/low/medium/high/xhigh/max and resolves them internally.
  sandboxMode: SessionSandboxMode | null, // selected provider isolation; null when provider-managed
  yolo: boolean,              // native no-prompt mode where supported; daemon fallback otherwise
  shortPrompt: boolean,       // Ante's compact prompt set; other providers ignore it
                              // (absent on pre-short-prompt daemons, defaulting false)
  completionRevision: int,    // increments whenever a turn reaches terminal idle successfully
  done: boolean,              // latest completion has not been acknowledged by a client
  asleep: boolean,            // default false when absent; true when no live agent process runs
                              // for this resumable session (auto-slept, slept, archived, parked
                              // for reload, or after daemon restart); wakes on wake or send
  canSleep: boolean,          // default false when absent; true when a live agent runs, supports
                              // session/load, and can be put to sleep now via sessions.sleep
  waking: boolean,            // default false when absent; true while the daemon is respawning
                              // and resuming this session's agent process
  backgroundTasks: string[],  // default [] when absent; titles of active background tasks
                              // (subagents, background commands, or agent background work) on
                              // the live session; non-empty while idle means "in background"
  createdByBuddyId?: string | null,   // set when initiated by a Buddy via start_session
  createdByBuddyName?: string | null, // display name of the initiating Buddy
  pinned: boolean,            // defaults to false when absent; pinned sessions sort first
  archived: boolean,
  createdAt: string,
  lastActivityAt: string,     // last accepted user message, terminal turn outcome, unpin, or restore
  updatedAt: string,
}

SessionNote = {             // a to-do item attached to a session
  id: string,
  sessionId: string,
  projectId: string,         // the session's project
  text: string,              // trimmed, 1–4000 UTF-16 code units
  done: boolean,             // checked off
  createdAt: string,
  updatedAt: string,
  doneAt: string | null,     // when it was last checked off; null while open
}

FileEntry = { name: string, path: string, isDir: boolean, size: int, modifiedAt: string }
SessionSearchCursor = { lastActivityAt: string, id: string }
SessionSearchResult = {
  session: Session,
  projectName: string | null, // null when the project has been removed
  excerpt: string,           // plain text around the match, at most 322 UTF-16 code units
}
SessionSearchPage = {
  results: SessionSearchResult[],
  nextCursor: SessionSearchCursor | null,
  indexing: boolean,         // saved messages are still being indexed; results may be incomplete
}
FileDownloadChunk = { name: string, size: int, offset: int, revision: string, data: string } // bounded base64 payload
FileDownload = { name: string, size: int, data: string } // full file payload, base64 encoded

ArchiveFailure = { sessionId: string, message: string }
ArchivePreview = {
  sessionIds: string[],       // explicit archived snapshot eligible for deletion
  worktreeCount: int,         // unique removable worktrees, shared forks counted once
  worktreeBytes: int,         // estimated regular-file contents; symlinks not followed
  transcriptBytes: int,       // UTF-8 bytes of saved event JSON (not SQLite page allocation)
  attachmentBytes: int,       // saved attachment payload bytes
  retainedWorktreeCount: int, // shared/external worktrees kept when session records are deleted
  blockedSessions: ArchiveFailure[], // active/preparing or unverified/inaccessible worktrees
}
ClearArchiveResult = {
  deletedSessionIds: string[],
  removedWorktreeCount: int,
  failures: ArchiveFailure[], // retained records; partial cleanup is allowed and reported
}

// Attachments (files the user attaches to a message)
OutgoingAttachment = {           // client → daemon payload (sessions.send only)
  name: string,                  // file name incl. extension
  mimeType: string,              // IANA type; "application/octet-stream" when unknown
  data?: string,                 // base64-encoded content (inline), or
  uploadId?: string,             // a complete uploads.begin upload; exactly one of the two
}
Attachment = {                   // metadata carried by userMessage/image events (no payload)
  id: string,                    // daemon-assigned, unique within the session
  name: string,
  mimeType: string,
  size: int,                     // decoded byte count
}
AttachmentData = Attachment & { data: string }   // attachments.read result: metadata + base64

// Message queue (messages sent while a turn runs; see sessions.send `queue`)
QueuedMessage = {
  id: string,                    // daemon-assigned, unique within the session's queue
  text: string,
  attachments?: Attachment[],    // metadata; payloads are persisted and readable via attachments.read
  createdAt: string,
}
SessionQueue = {
  sessionId: string,
  messages: QueuedMessage[],     // oldest first; each becomes its own turn
  canSteer: boolean,             // the live harness accepts input into a running turn
  paused: boolean,               // the last turn was cancelled/failed; delivery waits for the user
}

GitStatusFile = { path: string, indexStatus: string, worktreeStatus: string, staged: boolean }
GitStatus = { branch: string, ahead: int, behind: int, files: GitStatusFile[] }
GitDiff = { path: string, patch: string, isNew: boolean, isDeleted: boolean, isBinary: boolean }
Branch = { name: string, isCurrent: boolean, upstream: string | null }
MergeResult = {
  baseBranch: string,          // branch that received the merge
  sessionBranch: string,       // worktree branch that was merged in
  baseFastForwarded: boolean,  // local base first advanced to origin/<base>
  alreadyUpToDate: boolean,    // base already contained every session commit
  fastForward: boolean,        // merge resolved by moving the base ref (no merge commit)
  commit: string,              // resulting tip of baseBranch
}
RebaseResult = {
  baseBranch: string,          // branch the session branch was rebased onto
  sessionBranch: string,       // worktree branch that was rebased
  baseFastForwarded: boolean,  // local base first advanced to origin/<base>
  alreadyUpToDate: boolean,    // session branch already contained the base tip
  commit: string,              // resulting tip of sessionBranch
}

SessionGitSummary = {
  sessionId: string,
  dirty: boolean | null,       // uncommitted changes (staged, unstaged, untracked) in the
                               // session's cwd; null when unknown (cwd gone / not a repo)
  aheadOfBase: int | null,     // commits on the session branch contained in neither the local
                               // base branch nor its origin ref; null when the session has no
                               // baseBranch or the count could not be determined
  behindBase: int | null,      // commits reachable from the base branch (local or origin) but
                               // not from the session branch — a sibling session merged into
                               // the local base counts immediately; null like aheadOfBase
  mergedIntoBase: boolean | null, // every commit the session branch gained since its creation
                               // is contained in the base branch (local or origin); false while
                               // any commit is unmerged, and false while the branch never gained
                               // a commit of its own (nothing to merge); null like aheadOfBase
  pullRequest: SessionPullRequest | null, // the GitHub pull request the session opened, else its
                               // branch's (see git.sessionSummaries); null when it has none, or
                               // gh is missing or logged out, or the repository is not on GitHub
}

SessionPullRequest = {
  number: int,
  url: string,
  state: "open" | "draft" | "merged" | "closed",
  checks: "passing" | "failing" | "pending" | null, // null when the head has no checks
  review: "approved" | "changesRequested" | "reviewRequired" | null, // GitHub's review decision
}
```

### Rewind synchronization

A successful native rewind deletes the user event at the chosen sequence and all
subsequent events, then persists and broadcasts `historyRewound` at the original
next sequence number. Sequence numbers are never reused. Clients must remove
cached events in `[beforeSeq, marker.seq)`, including derived usage and permissions,
and apply the marker during history catch-up as well as live delivery. The marker
is retained in full and summary history so disconnected clients reconcile safely.
Attachments remain stored for existing references; filesystem changes are never undone.

### SessionEvent (discriminated union on `type`)

`seq` and `timestamp` are added by the daemon when persisting/broadcasting; clients always
receive them. `sessions.history` returns events ordered by `seq` ascending.

```ts
SessionEvent =
  | { type: "historyRewound", beforeSeq: int } // discard cached events beforeSeq <= seq < this marker
  | { type: "userMessage", text: string, attachments?: Attachment[] }  // attachments omitted when empty
  | { type: "image", attachment: Attachment }          // agent-requested image displayed in the UI
  | { type: "explainer", explainer: Explainer }        // agent-requested interactive explainer (see Explainers)
  | { type: "agentMessageChunk", text: string, messageId?: string } // streaming delta;
                                                        // messageId is stable within the turn
  | { type: "agentThoughtChunk", text: string, messageId?: string } // streaming delta,
                                                        // collapsible; same identity rule
  | { type: "toolCall", toolCall: ToolCall }           // created or updated; match by toolCall.id
  | { type: "plan", entries: PlanEntry[] }             // full replacement
  | { type: "permissionRequest", request: PermissionRequest }
  | { type: "permissionResolved", requestId: string, optionId: string }
  | { type: "usage", usage: UsageInfo }
  | { type: "agentActivity", activity: AgentActivity } // provider lifecycle/background activity; snapshots match by activity.id
  | { type: "turnComplete", stopReason: string }       // "end_turn" | "cancelled" | "refusal" | "max_tokens" | ...
  | { type: "sessionError", message: string, retryMessageSeq?: int } // rejected input eligible for sessions.retry

ToolCall = {
  id: string, title: string,
  kind: string,              // "read"|"edit"|"delete"|"move"|"search"|"execute"|"think"|"fetch"|"other"
  status: "pending" | "running" | "completed" | "failed",
  content: ToolCallContent[], // may be []
  locations: string[],        // file paths touched, may be []
  rawInput: any | null,      // structured payloads; active update events carry metadata only
  rawOutput: any | null,     // completed/failed updates carry bounded content/raw previews
                              // (clients fold snapshots by id)
}
ToolCallContent =
  | { type: "text", text: string }
  | { type: "image", attachment: Attachment }          // payload fetched through attachments.read
  | { type: "explainer", explainer: ExplainerSpec }    // interactive SVG explainer
  | { type: "browserAttention", attention: BrowserAttention, resolved?: boolean, outcome?: "done" | "cancel" }
  | { type: "diff", path: string, oldText: string | null, newText: string }
  | { type: "patch", path: string, diff: string }       // provider-native unified diff for one file
  | { type: "terminal", terminalId: string, output: string }
PlanEntry = { content: string, priority: "high" | "medium" | "low", status: "pending" | "in_progress" | "completed" }

PermissionRequest = {
  requestId: string,
  toolCallId: string | null,
  title: string,
  options: PermissionOption[],
  questions?: UserQuestion[], // nonempty = clarification; never auto-answered by yolo
}
UserQuestion = { header: string, question: string, multiSelect: boolean, options: UserQuestionOption[] }
UserQuestionOption = { label: string, description: string, preview?: string }
UserQuestionAnswer = { selected: string[], note: string | null }
PermissionOption = { optionId: string, name: string, kind: "allow_once" | "allow_always" | "reject_once" | "reject_always" }

AgentActivity = {
  id: string,
  kind: string,               // provider-defined category, e.g. "session" | "extensions" | "info" | "subagent"
  title: string,
  status: "running" | "completed" | "failed",
  details: string[],          // human-readable detail lines, may be []
}

UsageInfo = {
  inputTokens: int,
  outputTokens: int,
  totalTokens: int,
  cost: string | null,
  cacheReadTokens?: int,
  cacheCreationTokens?: int,
  contextUsedTokens?: int,
  contextLimitTokens?: int,
}
```

The daemon assigns `messageId` to every newly emitted agent message and thought
chunk. Chunks with the same type and `messageId` belong to one logical timeline
item even when tool/activity snapshot updates are interleaved. IDs are scoped to
one turn and clients must not merge them across `userMessage`/`turnComplete`
boundaries. The field remains optional only so history persisted by older daemon
versions continues to decode; clients use adjacency-based grouping for those
legacy events.

Activity ids are session-scoped: later snapshots replace the original activity
in place even across turn boundaries. A newly observed id remains a new row,
including when first received after a turn ends.

`subagent` activities report the provider's subagents, which clients gather per
subagent. Codex sends one per subagent interaction, with the subagent's path as
`details[0]` (its thread id follows). Ante sends one per subagent,
`ante-subagent-<toolCallId>`: `running` with the subagent type as `details[0]`
when launched, then `completed` or `failed` with its report as `details[1]`.
Each action the subagent takes is a further activity, `<that id>-step-<n>`.

`compaction` activities mark the agent condensing its context, one id per
compaction: `running` while it works, then `completed` or `failed`. Ante's
settle with the summary as `details[0]`. Claude's harness reports its own as a
"Compact conversation" tool call instead, whose `rawOutput` once completed
carries `trigger`, `preTokens` and `postTokens`. Clients show each as a divider
in the timeline, sized by those counts or by the `usage` events around it.

### Explainers

An explainer is an SVG scene the user pages through. Agents author it with the
`show_explainer` tool. The daemon validates it with the parser in
`speeddial_protocol` (`ExplainerDocument.parse`) before emitting the event;
clients render it natively with the same parser and show a fallback card when
parsing fails, so a newer or older peer never breaks the timeline.

```ts
Explainer = {
  title?: string,                 // ≤ 200 chars
  svg: string,                    // one <svg> document in the subset below, ≤ 200 KiB
  steps?: ExplainerStep[],        // ≤ 100; omitted = one static view
  toggles?: ExplainerToggle[],    // ≤ 8
}
ExplainerStep = { caption: string, set?: ExplainerChanges }      // caption ≤ 2000 chars
ExplainerToggle = { label: string, on?: boolean, set: ExplainerChanges } // label 1-60 chars
ExplainerChanges = { [selector: string]: { [attribute: string]: string | number } }
```

- **SVG subset.** The root `<svg>` needs a `viewBox` (or numeric `width` and `height`).
  Elements: `g`, `rect`, `circle`, `ellipse`, `line`, `polyline`, `polygon`, `path`
  (all commands, including arcs), `text`, `tspan`, `defs`, `marker`, `title`
  (tooltip for its parent), `style`, plus `desc`/`metadata` (ignored). Anything
  else is an error that names the element, including gradients, filters, clip
  paths, masks, images, `use`, `foreignObject`, scripts, event handlers, and SMIL.
- **Attributes.** Presentation attributes: `fill`, `fill-opacity`, `stroke`,
  `stroke-opacity`, `stroke-width`, `stroke-dasharray`, `stroke-linecap`,
  `stroke-linejoin`, `opacity`, `display`, `visibility`, `font-size`,
  `font-weight`, `font-family`, `font-style`, `text-anchor`, `dominant-baseline`,
  `marker-start`, `marker-end`. Also `transform` and each element's geometry. Lengths
  are plain viewBox units (`px` is accepted); `em` is accepted only for
  `dx`/`dy`. Unknown attributes produce warnings and are ignored.
- **Cascade.** Presentation attributes, then `<style>` rules ordered by specificity
  and then source order, then inline `style=""`. Selectors are simple: `tag`, `#id`,
  `.class`, `tag.class`, `*`, and comma lists. Rules with other selectors and
  `@`-rules are skipped with a warning.
- **Paint.** Hex, `rgb()`/`rgba()`, `hsl()`/`hsla()`, CSS named colors, `none`,
  `currentColor` (= `var(--fg)`), `context-stroke`/`context-fill` (inside
  markers), and theme tokens `var(--fg|muted|bg|surface|border|accent|success|warning|danger|info|purple|code)`.
  Clients map tokens to their palette. Unset `fill` paints `var(--fg)`.
- **Steps** accumulate: step *n* applies `steps[0..n].set` over the markup. A
  selector that matches nothing, an attribute that does not apply to a matched
  element, and an unparseable value are all errors. The `text` attribute
  replaces a `text`/`tspan`'s content. **Toggles** apply their `set` over the
  current step, in order, while on.
- **Rendering.** Clients animate between states. Numbers, colors, opacity,
  `points`, transforms (argument-wise when the function lists match, otherwise
  matrix-wise), and same-shape path data tween; other values switch at the midpoint.

For a request with nonempty `questions`, respond with `optionId: "answer"` and
one `answers` entry per question, in order, or `optionId: "dismiss"` without answers.
Selections are exact option labels; a free-text answer has an empty selection and a note.
Empty selection and note leave a question unanswered. Invalid answers return `-32602`
and leave the request pending. Question resolution uses `answer`, `dismiss`, or `expired`
in `permissionResolved.optionId`. Ante questions expire on TurnResume/TurnEnd; ordinary
cancellation and process failure also invalidate pending requests. ACP agents ask through
form `elicitation/create` (e.g. Antigravity's `ask_question`): each choice or text field
becomes a question, a `<field>_other` companion receives the note, and the question
expires when the turn ends or is cancelled.

## Methods

### Daemon
- `daemon.info {}` → `DaemonInfo`
- `daemon.settings {}` → `{settings: DaemonSettings}` — returns the daemon's current runtime
  settings (`autoSleepMinutes`, default 30; `mobilePushEnabled`, default true)
- `daemon.updateSettings {autoSleepMinutes?: int, mobilePushEnabled?: boolean}` → `{settings: DaemonSettings}` — validates
  and persists runtime settings in daemon SQLite, applies them immediately (re-arming or
  cancelling the idle-sleep check, enabling or disabling mobile push delivery), and broadcasts
  `daemon.settingsUpdated`. Non-integer or negative `autoSleepMinutes`, or non-boolean
  `mobilePushEnabled`, returns `-32602`.
- `providers.list {}` → `{providers: ProviderInfo[]}`

### Mobile push notifications
- `push.register {deviceId: string, platform: PushPlatform, token: string, name?: string}` →
  `{device: PushDevice}` — upserts a mobile push device registration in daemon SQLite and
  broadcasts `push.devicesUpdated`. Tokens are write-only and never returned over RPC.
  `deviceId` must match `[A-Za-z0-9._-]{1,128}`; `token` must be 1–4096 non-whitespace chars.
- `push.unregister {deviceId: string}` → `{ok: true}` — removes a registered device if present
  (idempotent) and broadcasts `push.devicesUpdated` when removed.
- `push.list {}` → `{devices: PushDevice[]}` — lists registered devices newest-updated first
  (without tokens).
- `push.test {deviceId?: string}` → `PushTestResult` — sends a test notification through the
  centralized push relay (`https://speeddial.sh/api/push/send` by default) to the specified
  device or all registered devices, pruning stale unregistered tokens. Returns `-32002` when
  a specific `deviceId` is not registered.

### Harnesses
- `harnesses.list {}` → `{harnesses: HarnessInfo[]}` — returns only installed built-in
  harnesses (OMP, Claude Code, Codex, Ante, Goose, Google Antigravity, and Freehand) and probes each with its native `--version`
  command
- `harnesses.update {id: string}` → `{harness: HarnessInfo}` — runs the installed harness's
  native `update` command and returns its newly probed version; errors `-32002` for an unknown
  harness, `-32009` when an update is already running, `-32010` when it is not installed, and
  `-32011` when the updater fails

### Environment
- `environment.list {}` → `{names: string[]}`
- `environment.update {set?: {[name: string]: string}, remove?: string[]}` →
  `{names: string[]}`

Environment values are write-only and remain in daemon SQLite; public clients receive only sorted
names. Names must match `[A-Za-z_][A-Za-z0-9_]*`. `environment.update` atomically removes requested
names and sets/replaces supplied values (a name in both inputs is set). The saved values overlay the
daemon process environment for every harness process started after the update, including new and
resumed sessions. Live harnesses that support `session/load` are disconnected (idle ones
immediately, running ones before their next prompt) so their next turn resumes in a fresh process
with the new environment; harnesses that cannot resume keep their original environment.

### Projects
- `projects.list {}` → `{projects: Project[]}`
- `projects.add {path: string, name?: string}` → `{project: Project}` — errors `-32602` if path missing or not a directory; a leading `~` or `~/` expands to the daemon user's home (`$HOME`, else `%USERPROFILE%`)
- `projects.remove {id: string}` → `{}` — also archives its sessions; does NOT touch the filesystem
- `projects.rename {id: string, name: string}` → `{project: Project}`
### MCP servers
- `mcp.list {}` → `{servers: McpServerProfile[]}` — newest first (`createdAt` descending)
- `mcp.create {name: string, projectIds?: string[], buddyIds?: string[], projectId?: string, transport: McpTransport, enabled: boolean,
  command?: string, args?: string[], url?: string, secrets?: {[name: string]: string},
  authType?: McpAuthType, oauthClientId?: string, oauthClientSecret?: string}` →
  `{server: McpServerProfile}`
- `mcp.update {id: string, projectIds?: string[], buddyIds?: string[], projectId?: string | null, name: string,
  transport: McpTransport, enabled: boolean,
  command?: string, args?: string[], url?: string, secrets?: {[name: string]: string},
  removeSecretNames?: string[], authType?: McpAuthType, oauthClientId?: string,
  oauthClientSecret?: string}` → `{server: McpServerProfile}`
- `mcp.delete {id: string}` → `{ok: true}`
- `mcp.oauth.begin {id: string, redirectUri: string}` → `{flow: McpOAuthFlow}` — discovers
  protected-resource and authorization-server metadata, dynamically registers a public client
  when no client ID is configured, and returns an authorization-code URL with S256 PKCE
- `mcp.oauth.complete {id: string, flowId: string, callbackUri: string}` →
  `{server: McpServerProfile}` — validates and completes a browser callback received by the app;
  its origin and path must match the flow redirect URI and it must carry the matching OAuth state
- `mcp.oauth.status {id: string, flowId: string}` → `{server: McpServerProfile}`
- `mcp.oauth.disconnect {id: string}` → `{server: McpServerProfile}` — deletes access and refresh
  tokens while retaining client registration settings

`stdio` requires a command; each entry in `secrets` becomes an environment variable. `http`
requires an absolute HTTP(S) URL; each secret becomes an HTTP header. Secret values are stored only
on the daemon and never returned—`secretNames` lets clients replace or remove them. When creating a
profile, `projectIds` and `buddyIds` select the projects and Buddies that can use its tools; when
both are empty (or omitted), the profile applies daemon-wide to every project and every Buddy
(including future ones). Every selected ID must exist; duplicates are collapsed. On update, omitting
scope fields preserves the current scope. Explicit empty `projectIds` and `buddyIds` make the
profile daemon-wide. `projectIds` takes precedence over the legacy `projectId`
field (one project or null for all). Responses include both arrays and a legacy first-project
view. A legacy update echoing that first project preserves the full selection (for example,
when an older client toggles a server); use `projectIds`/`buddyIds` to explicitly narrow it.
Scope, profile, or OAuth changes also reload affected Buddy sessions (disposing idle Buddy clients
immediately and rotating active ones on their next turn) alongside affected regular sessions.
Existing single-project profiles migrate to a one-element array. Changing scope retains stored
secrets and OAuth credentials. Removing a project removes it from each selected scope; a profile
whose last selected project is removed is deleted, never made daemon-wide.
Daemon-wide and matching project profiles are combined. Names remain unique case-insensitively
across the daemon, and `speeddial` is reserved for the built-in bridge.

Enabled matching profiles are not passed to agent processes. Every compatible agent receives only
the daemon-owned `speeddial` bridge: agents advertising `mcpCapabilities.http: true` connect
directly to the daemon's loopback Streamable HTTP `/mcp` endpoint (authenticated with session-bound
`Authorization: Bearer <secret>` and `X-SpeedDial-Session-Id` headers), while stdio-only agents
spawn the daemon's stdio bridge (using a temporary kernel `.dill` snapshot when running from source
to avoid per-session JIT startup). After that bridge authenticates, the daemon opens the
matching upstream stdio processes in the session cwd or Streamable HTTP connections, performs MCP
initialization, follows `tools/list` pagination, and forwards `tools/call`. HTTP supports JSON and
SSE responses, resumable SSE event IDs, protocol/session headers, and best-effort session deletion.
OAuth access tokens are refreshed before provider startup and terminate at the daemon proxy.
Upstream commands, environment values, URLs, and headers are never included in agent MCP
configuration.

Managed tools appear inside the `speeddial` server as
`<normalized-server-name>__<normalized-tool-name>` (capped at 48 characters with a deterministic
hash suffix so harness prefixes like `mcp_speeddial_` / `mcp__speeddial__` stay within model APIs'
64-character tool-name limit); deterministic numeric suffixes resolve
collisions. The bridge preserves each upstream descriptor and result while adding source metadata,
except it strips JSON-schema `pattern` constraints that use regex lookaround: OpenAI- and
Anthropic-family tool-schema validators reject lookaround (`(?=`, `(?!`, `(?<=`, `(?<!`) with an
HTTP 400 that fails every turn, so unsupported constraints are dropped (server-side validation
remains authoritative) and the affected server contributes a warning. A profile that fails to
initialize contributes a warning without hiding the built-in tools or tools from healthy profiles.
Each upstream has a 15-second total discovery budget, including connection, initialization,
and all `tools/list` pages. Initial `tools/list` requests wait at most 3.5 seconds for slow
upstreams so harnesses with tight preload deadlines (such as Antigravity's 5-second preload) always
receive built-in tools and fast upstreams on turn 1; slower upstreams finish discovering in the
background up to their 15-second budget and report a pending warning pointing at `discover_mcp_tools`
(which waits the full 15-second budget and reuses in-flight discoveries). Timed-out
connections are discarded (including those that finish connecting late); a subsequent tool
listing may retry them. The upstream connections close with their authenticated bridge connection.
Exceptions while calling an upstream tool are returned as MCP `isError: true` results,
including the qualified tool name and error detail with configured secret values redacted.
Calls are not automatically replayed after failure, since a tool may have side effects.

Codex receives the daemon bridge with `required: true` and `startup_timeout_sec: 30`
on both thread creation and resume. Codex must finish bridge startup before capturing the
model's tool catalog; optional servers that are still starting can be omitted from a step.
A bridge startup failure fails startup/resume instead of silently proceeding without its tools.

The bridge's MCP initialization instructions describe managed tool discovery under
`speeddial`, including the qualified naming scheme. Agents must inspect available tools
(using their harness's tool discovery when needed) before reporting an integration unavailable;
MCP resource listings and local environment credentials do not indicate tool availability.
They also suggest `show_explainer` when a visual walkthrough would help.
The always-advertised `discover_mcp_tools {query?: string}` MCP tool retries managed discovery
and returns matching descriptors (case-insensitive name/description substring) plus all discovery
warnings in model-visible text. Omit `query` to list all managed tools. The companion
`call_mcp_tool {name: string, arguments: object}` invokes a discovered managed tool through the
existing authenticated bridge, preserving its result and error status. These tools allow recovery
when a harness has cached a startup catalog that omitted an unavailable upstream; calls are never
automatically replayed. Each bridge listing or invocation checks the current enabled profiles for
its project, including effective OAuth credentials. Changed configuration replaces its upstream
snapshot without requiring the agent to resume or the bridge to reauthenticate. Only upstreams whose
transport, command, arguments, URL, or credentials changed reconnect; the new snapshot adopts every
other open connection, so stateful stdio servers survive unrelated changes. Operations already
in flight finish on their original snapshot, whose remaining connections then close; subsequent
operations use the new configuration. OAuth authorization and successful bridge startup do not guarantee that
an upstream's tool discovery succeeded. These are MCP tools, not public app/daemon RPC methods.
When injecting `speeddial`, Codex thread creation and resume also receive explicit developer
instructions to discover external integrations before falling back to web access or reporting
unavailability, and to use `show_explainer` for visual walkthroughs. These append to the effective working-directory `developer_instructions` read
from Codex configuration, preserving existing instructions. MCP initialization metadata alone
is not relied on to guide model tool selection.

Ante still needs a private transient `ANTE_HOME` (0700 with a 0600 settings file on POSIX) so its
server mode can discover the single `speeddial` descriptor. The daemon links non-settings Ante data
back to the user's real home, preserving auth, sessions, memory, skills, and logs, and removes the
transient home when Ante exits. Ante-native MCP entries remain direct and available. A daemon-wide
profile change reloads every compatible session; a selected-project change reloads sessions
in the union of its previous and new project scopes. Idle resume-capable agents are parked immediately and running agents before their
following turn. Agents without resume support retain their process and harness tool catalog, but
bridge discovery and invocation still pick up saved changes. All new sessions receive the saved
configuration. A routine OAuth token refresh reloads no agents, because bridges pick up the new
token on their next operation; only a refresh that recovers a failed server does. OAuth refresh
failures remain retryable, but an unchanged repeated failure does not trigger another agent reload.

Because `ante serve` ignores the settings default provider/model when `StartSession` carries no
model (it resolves the subscription instead), the daemon reseeds new sessions with the Ante
settings defaults it already merges into the transient home.

OAuth applies only to HTTP profiles. `oauth` sends the browser callback to the daemon;
`oauth_localhost` starts a temporary HTTP listener in the native frontend at a
`http://localhost:<ephemeral-port>/oauth/callback` redirect URI, then hands the full callback URI
to the authenticated daemon through `mcp.oauth.complete`. The authorization code and OAuth state
cross the app/daemon connection, while the PKCE verifier, client secret, and resulting tokens remain
daemon-only. The web frontend cannot host a loopback listener and therefore cannot use
`oauth_localhost`.

The daemon implements OAuth 2.1 authorization-code + PKCE,
RFC 9728 protected-resource metadata, RFC 8414 authorization-server metadata, RFC 7591 dynamic
client registration, RFC 8707 resource indicators, refresh tokens, and the token endpoint
authentication methods `none`, `client_secret_post`, and `client_secret_basic`. For `ws` daemon
connections, the app uses the daemon port with the canonical loopback callback host `127.0.0.1`
(`::1` is preserved). The app rejects daemon-callback OAuth through a non-loopback `ws` endpoint
because its HTTP callback would be insecure and unreachable from a remote device. For `wss`
connections, the app
derives an HTTPS callback from the daemon WebSocket URL. Both use `/oauth/callback`; remote HTTPS
deployments must route that path to the daemon alongside `/ws`. Localhost OAuth does not require a
secure daemon connection because the browser callback terminates at the frontend's loopback-only
listener and is handed to the daemon over its already-authenticated WebSocket connection.
Client secrets, access tokens, and refresh tokens remain in daemon SQLite and never cross the
public RPC surface or enter agent configuration. The daemon adds the current
`Authorization: Bearer ...` header only to proxied upstream HTTP requests, refreshes expiring
tokens before session creation/resume, and checks them periodically while running.


### Sessions

Build/plan session modes are no longer exposed. The legacy `mode` field is ignored
on input and omitted from sessions; `sessions.setMode` returns method not found.
Agent task-progress `plan` events remain supported.

- `sessions.findByPullRequest {url: string}` → `{sessions: Session[]}` — resolves
  an HTTPS github.com PR URL with daemon-side `gh pr view --json headRefName`.
  Matches the eight-hex worktree identity at the end of a `speeddial/*-<id>`
  branch against managed `.speeddial-worktrees/*-<id>` session working directories,
  including forks and archived sessions. PR subpage URLs are normalized. Invalid
  URLs and non-SpeedDial branches return an empty list. Missing/unavailable `gh`,
  unreadable PRs, malformed output and the 15-second lookup timeout log a daemon
  warning and return an empty list without a client-facing error.
- `sessions.list {projectId?: string, includeArchived?: boolean}` → `{sessions: Session[]}`
- `sessions.search {query: string, projectId?: string, includeArchived?: boolean,
  limit?: int, cursor?: SessionSearchCursor}` → `SessionSearchPage`
  — searches titles and persisted user messages, agent messages/thoughts, and session errors
  on this daemon. Matches case-insensitive literal substrings, including punctuation and
  spaces; quotes and search operators have no special meaning. Does not search tool payloads,
  attachment contents, or JSON metadata. Trimmed queries require at least 3 Unicode code points,
  at most 256 UTF-16 code units, and no NUL; invalid queries, filters, cursors, or limits return
  `-32602`. Archived sessions are excluded unless `includeArchived: true`.
  Default limit 50, maximum 100, minimum 1. Each session appears once per page, ordered by
  `lastActivityAt` descending then ID descending, regardless of pin state. Pass `nextCursor`
  with the same query/filters for the next page; null means the current results are exhausted.
  Activity can change between pages, so clients should deduplicate session IDs.
  The index builds incrementally for existing histories and new events. While `indexing` is
  true, clients should repeat the first page to obtain newly indexed matches. Index progress
  survives daemon restarts. Identified streamed chunks match across interleaved events;
  legacy chunks without message IDs join only adjacent chunks of the same type. Separate
  messages and turns never concatenate. The public search includes the selected session.
- `sessions.create {projectId: string, providerId: string, model?: string, title?: string, cwd?: string, baseBranch?: string, sandboxMode?: SessionSandboxMode, yolo?: boolean, shortPrompt?: boolean}` → `{session: Session}`
  - Returns and publishes `session.created` immediately after local validation and persistence,
    with `preparing: true`. Git/worktree and provider initialization run in the background.
    `cwd` is the planned path and may not exist yet. `session.updated` clears `preparing`
    when ready and supplies advertised model/thinking options. Preparation failures retain
    the session with `preparing: true`, status `error`, and a `sessionError` event.
    Sending again retries preparation. A failed Ante preparation also advertises the provider's
    `models`, and `sessions.setModel` selects the model that retry uses. Published worktrees are retained on provider failure.
  For Ante, `model` carries a `provider/` prefix taken from a qualified
  `ProviderInfo.models` entry (or a custom typed id such as
  `openai-compatible/<model>`); the daemon pins that upstream provider in
  `StartSession`. The session reports provider-qualified `model` and `models`, spanning
  the usable providers' advertised catalog plus its current model (even if custom).
  A slash inside a model id is preserved; only the first slash separates the upstream.
  Providers with no advertised models cannot be enumerated; a custom creation choice
  remains selectable. `sessions.setModel` can switch provider and model together.
  A provider missing from `ante catalog` fails the start with the reason Ante gave for skipping it,
  rather than letting `ante serve` silently start on a different provider.
  — with `baseBranch`, the daemon runs `git fetch origin <baseBranch>` in the project repo, adds a
    worktree at `<project-parent>/.speeddial-worktrees/<project-name>-<id8>` on a new
    `speeddial/<slug>-<id8>` branch, and uses the worktree as the session `cwd`. The worktree is
    based on `origin/<baseBranch>` when the remote is strictly ahead, on the local branch
    otherwise (local ahead, equal, or diverged). `baseBranch` and `cwd` are mutually exclusive
    (`-32602`); fetch/worktree failures appear as preparation errors in the chat. Deleting the session never touches the
    worktree on disk.
  — with `yolo: true` (default `false`), supported built-in harnesses receive their native
    no-prompt mode: OMP runs with `--approval-mode=yolo`, Ante receives
    `permission_mode: "yolo"` in its new-session operation (its `serve` command rejects
    default-run permission flags), and
    Codex receives `approvalPolicy: "never"` for thread creation/resume and every turn. These
    harnesses normally emit no permission request. If a provider still requests permission
    (including a custom ACP provider, since ACP has no standard permission-policy field), the
    daemon falls back to resolving it: it picks the first `allow_always` option (falling back to
    the first `allow_once`), emits `permissionRequest` and `permissionResolved` back-to-back,
    never enters `waitingPermission`, and continues the turn. A request offering no allow option
    still parks for a client response.
  — with `shortPrompt: true` (default `false`), Ante receives `short_prompt: true` in its
    new-session and resume operations and runs its compact prompt set (condensed system prompt
    and smaller built-in tool descriptions); other providers ignore the flag.
  — `sandboxMode` is accepted only when advertised by the selected provider's
    `ProviderInfo.sandboxModes` (`-32602` otherwise). For compatibility, Codex still advertises
    `workspaceWrite` and `unrestricted`, but always uses and reports `unrestricted`; its
    `danger-full-access` mode disables the filesystem and network sandbox. Permission approvals
    remain independent and continue to follow `yolo`.
  — the daemon adopts the agent's configurable model and effort/thinking options at
    preparation completion: `models`/`thinkingLevels` carry the advertised options and
    `model`/`thinkingLevel` the agent-reported current values. ACP providers use
    `configOptions`; Codex uses `model/list` plus thread settings; Ante uses its
    catalog plus `SessionStart`/`SessionUpdated`, advertises only the selected
    model's effort options, and represents no explicit effort as `default`. A
    `model` argument is applied
    best-effort through the provider transport when a model option exists (the
    updated session reflects the provider-reported model, which may differ when
    the provider rejects it); when the provider advertises none, `model` stays a
    local label as before.
  — without `title`, the session starts as `New session`; the first user message sent to it
    replaces that placeholder (see `sessions.send`).
- `sessions.fork {sessionId: string, seq?: int}` → `{session: Session}` — creates a new idle
  session containing the source session's persisted history through `seq`. `seq` must identify a
  `userMessage` or `agentMessageChunk` event (`-32602` otherwise), so clients can fork from either
  side of any visible exchange. Omit `seq` to fork the complete conversation.
  Ante uses a native snapshot for a complete, idle conversation or a completed assistant turn; arbitrary partial message cuts use the portable transcript handoff. The message button and `/fork [seq]` invoke this same operation. The fork inherits the source provider (including Ante's pinned
  upstream provider), project, cwd/worktree, base branch, model, thinking level, sandbox
  mode, yolo setting, and short prompt setting; it is titled `Fork of <source title>`.
  Attachment payloads referenced by copied user messages or image events are cloned into the new session.
  Portable creation copies history locally without starting an agent. On the first send, the daemon
  starts a fresh provider session and supplies the copied user/agent conversation as
  inherited context with the fork's first new turn. This provider-independent handoff makes
  arbitrary-message forks available even when the ACP agent has no native `session/fork` support.
  For older Ante sessions without stored upstream metadata, the first send resolves it from
  the original saved Ante session. If that identity cannot be recovered, the send fails instead
  of selecting a different provider. Forks created by older daemons without either identity
  must be recreated from the original session.
  The source session and its agent remain unchanged.
- `sessions.retry {sessionId: string, seq: int}` → `{}` — resends the saved user
  message and its original attachments, including file-backed uploads, without reuploading.
  `seq` must equal `retryMessageSeq` on the latest history event, which must be a
  `sessionError`; otherwise returns `-32003`. Missing original input/attachments returns
  `-32002`. Uses the same turn-start acknowledgement and busy checks as `sessions.send`.
  The daemon supplies `retryMessageSeq` for failed queued preparation and ACP request
  rejection before agent output/work. ACP authentication-required (-32000) errors may
  include diagnostic text and still qualify, provided no thoughts, tools, permissions,
  plans, images or explainers were produced. Transport failures and failures after work
  retain Continue semantics; silence alone is not evidence of non-delivery.
  Clients show “Try again” when the field is present and “Continue” otherwise. The field
  survives history reload; older events without it retain their existing behavior.
- `sessions.send {sessionId: string, text: string, attachments?: OutgoingAttachment[], queue?: boolean}` → `{queued?: QueuedMessage}` — starts a turn; errors `-32003` if a turn is already running.
  With `queue: true`, a send that would hit a running turn (or arrives while earlier queued
  messages are still waiting) is appended to the session's queue instead and returned as
  `queued`; the result has no `queued` when the message started a turn. Attachments are validated
  and persisted at enqueue time, so upload ids are consumed then. After a turn completes without
  being cancelled, the daemon starts the oldest queued message as the next turn (its `userMessage`
  is emitted then, and it leaves the queue in the same step). A cancelled or failed turn pauses the
  queue (`paused: true`) until `sessions.sendQueued` or a new turn starts; a send while paused
  starts immediately, and the queue resumes after it. If starting a queued turn fails, the daemon
  pauses the queue and appends a `sessionError` explaining that the message was not sent. The
  turn-completion push notification is skipped while more queued messages will follow. Queues live
  in daemon memory: a daemon restart discards them. Brief maintenance locks (Ante model switches,
  provider controls, native forks) still return `-32003`. Without `queue`, behavior is unchanged.
- `sessions.queue {sessionId: string}` → `{queue: SessionQueue}` — current queue snapshot;
  `-32002` for an unknown session. Clients fetch it when opening a session and on reconnect, then
  follow `session.queue` notifications.
- `sessions.unqueue {sessionId: string, messageId: string}` → `{message: QueuedMessage}` — removes
  a queued message without sending it; `-32002` when it is no longer queued. Its attachment
  payloads stay readable through `attachments.read`, so a client can restore the draft.
- `sessions.sendQueued {sessionId: string, messageId: string}` → `{steered: boolean}` — delivers a
  queued message now. While a turn is running, the harness steers it into that turn
  (`steered: true`): the daemon emits its `userMessage` once the harness accepts it, the turn
  continues, and no `turnComplete` is added. Without steering support (`canSteer: false`) this is
  `-32003` and the message stays queued; a harness failure is `-32011` and also leaves it queued.
  When no turn is running it starts the message as a normal turn (`steered: false`), with the same
  acknowledgement as `sessions.send`, and resumes a paused queue. If the turn finishes while the
  steer is in flight, the message goes back to its place and the queue continues normally
  (`steered: false`).
  Steering transports: ACP agents that advertise `InitializeResponse._meta.steering.supported`
  receive the `_session/steering` request (with `_meta.steering.idleBehavior: "promptRequired"`);
  Codex uses `turn/steer` with `expectedTurnId`; Ante uses its `Steer` operation. Other providers
  report `canSteer: false`.
  While `preparing`, accepts one queued message (including attachments), persists it, sets
  status `running`, and acknowledges immediately. A second send returns `-32003`. The queued
  message is delivered once preparation succeeds, without a second `userMessage` event.
  `sessions.cancel` removes the queued turn while preparation continues; it emits a cancelled
  `turnComplete`. Startup failure or daemon restart preserves the queued message in history
  but does not replay it automatically; the error event explains that it was not sent.
  Native commands return an empty list until ready; command execution and model changes
  during preparation return `-32003`.
- `sessions.commands {sessionId: string}` → `{commands: NativeCommand[]}` — lists native operations available on the live provider session. Codex exposes `compact`, `review`, and enabled skills from `skills/list`; Ante exposes `compact`, `context`, `provider`, `rewind`, `fork`, and discovered skills. Other providers return an empty list.
- `sessions.command {sessionId: string, name: string, arguments?: string}` → `{}` — starts the named native operation. It persists `/name arguments` as the user event and streams provider activity and completion through the normal session event channel. Codex `compact` calls `thread/compact/start`, `review` calls `review/start` (uncommitted changes by default, custom instructions when provided), and skills use structured `skill` input in `turn/start`. Ante `compact`, `context`, and skills use its `Compact`, `ContextReport`, and `SlashCommand` operations. Ante conversation controls complete before acknowledgement and echo the command only on success: `provider [provider] [model]` reports the current/available upstreams or switches via `UpdateSession`; `rewind [seq]` rewinds before a recorded user turn (latest by default) via `RewindSession`; `fork [seq]` calls the same operation as `sessions.fork` (complete by default, or through the message at `seq`), announced through `session.updated` and a source activity receipt. These controls require an idle session. A native refusal leaves local conversation state untouched. Rewind does not undo file changes. Older turns without a recorded native boundary cannot be rewound. A provider switch invalidates earlier rewind boundaries. Unknown commands and unsupported providers fail with `-32602`; an active turn fails with `-32003`. Attachments are not accepted.
  An agent busy with its own background work (OMP keeps running subagent-driven turns
  after yielding to the user) does not fail the send: the daemon holds the prompt,
  surfaces the wait as a `session`-kind `agentActivity`, and delivers the message once
  the agent accepts it. `text`
  may be empty only when `attachments` is non-empty. ACP providers accept text, image, and binary
  attachments. Codex accepts text, non-text images, and audio natively; other binary attachments
  are saved in a private transient directory on the daemon host and passed as text containing
  the file label, MIME type, and absolute path for the agent to process with its tools.
  These files remain available across turns until the agent process exits. Ante accepts text-like attachments (`text/*`,
  JSON/XML/YAML, source code, and SVG): the daemon sends their file label and UTF-8 content through
  Ante's `UserInput` operation. For non-text `image/*`, the daemon writes the decoded image to a
  private transient directory and adds an `@` file mention to `UserInput`, invoking Ante's native
  image-context path; whether the model can inspect pixels depends on its Ante catalog
  `support_vision` capability. Ante accepts other binary attachments too: the daemon writes the
  decoded payload to the same transient directory and adds the file's label and saved path to
  `UserInput`, so the model can inspect it with its own tools.
  General caps: at most 8 attachments, 8 MiB decoded per inline attachment, 16 MiB decoded total
  across attachments of up to 8 MiB; violations are `-32602`, as are malformed base64 payloads,
  text-like payloads that are not valid UTF-8, and unknown, incomplete or repeated `uploadId`s.
  An upload of up to 8 MiB is consumed and treated exactly like the same inline payload. A larger
  upload becomes a file-backed attachment: the daemon moves it into its private files directory
  (read-only, deleted with the session) and never inlines it. ACP receives it as a `resource_link`
  block `{uri: "file:///…", name, mimeType, size}`; Codex and Ante receive text naming the file,
  MIME type, size, and absolute path for the agent to process with its tools.
  For an accepted turn, the daemon persists each payload (fetchable later via
  `attachments.read`) and records the metadata on the turn's `userMessage` event. ACP receives the
  files as prompt content blocks: non-text `image/*` becomes an `image` block; text-like types become
  an embedded `resource` block with `text`; `application/pdf` becomes an embedded `resource` block with
  a base64 `blob`; any other binary becomes a `resource_link` to a read-only copy in the daemon's
  private files directory (deleted with the session), because agents may silently drop blobs they
  cannot interpret. The stored payload stays fetchable through `attachments.read`. Embedded resource
  URIs have the form `speeddial-attachment:///<id>/<name>`. Codex receives
  native `text`, `image`, and `audio` input items.
  The request resolves at turn start — once the `userMessage` event is persisted and the session is
  `running` — not when the agent finishes. The turn's output arrives as live `session.event` notifications,
  ending in `turnComplete`; a client awaiting the response only gates the send, never the whole turn, so a
  connection drop mid-turn errors nothing the caller is still waiting on (the draft is cleared on ack, not
  on turn completion).
  Sessions survive an agent process exit or daemon restart: on the next send, the daemon respawns it and
  resumes the conversation through the provider transport before starting the turn. ACP uses
  `session/load`; Codex uses `thread/resume`; Ante starts the persisted Ante session id and
  suppresses replayed history until the next live `TurnStart`. Errors `-32003` when the session is
  closed or its ACP provider cannot resume (no `session/load` support), `-32010` when the provider
  is unavailable, and `-32011` when the agent failed to resume (its own state is lost). Codex
  removes an empty thread's rollout when app-server exits before its first turn. If the corresponding
  SpeedDial session still has no events, the daemon starts a replacement Codex thread and persists
  its id instead of attempting `thread/resume`. A daemon
  restart that interrupts a turn marks the session `error` and appends a `sessionError` event to
  its history; the session becomes usable again on the next send. An agent exit during a turn
  likewise records an error; the failed turn is not automatically retried. The next send reloads
  the saved provider session while preserving the daemon transcript and session settings.
  A session's `lastActivityAt` advances when the accepted user message starts the turn and again
  when the turn reaches its terminal idle/error outcome, so clients can order sessions by recent
  conversation activity independently of metadata changes.
  Starting another turn clears `done`. A successful terminal outcome (including cancellation)
  increments `completionRevision` and sets `done`; agent errors and archiving clear it. Both fields
  are daemon-persisted and are broadcast through the normal `session.updated` notification.
  A session still titled `New session` is auto-titled from `text`'s first line (whitespace-collapsed,
  capped at 60 characters) right after the `userMessage` event is persisted, and the change is
  broadcast as `session.updated`; explicitly set titles are never overwritten, and an
  attachment-only turn (empty `text`) skips the auto-title. A first line that is entirely a
  JWT-shaped bearer credential also skips auto-title so secrets do not enter navigation chrome.
- `sessions.cancel {sessionId: string}` → `{}` — no-op when no turn is running, including a saved
  session with no agent process; errors not-found only for an unknown `sessionId`.
- `sessions.sleep {sessionId: string}` → `{session: Session}` — stops the session's live agent
  process to free memory while keeping the session, transcript, worktree, notes, and settings
  intact. Also stops any background tasks the agent started. Idempotent when the session is
  already asleep. Returns `-32002` for an unknown session and `-32003` when the session is
  closed, preparing, waking, running a turn, waiting on permission, or its provider does not
  support `session/load`. Broadcasts `session.updated` with `asleep: true`, `canSleep: false`,
  and `backgroundTasks: []`.
- `sessions.wake {sessionId: string}` → `{session: Session}` — respawns a sleeping session's
  agent process and resumes it through the provider transport (`session/load` / `thread/resume`
  / fresh thread for empty or pending-fork sessions) without sending a message. Idempotent when
  already awake. Broadcasts `session.updated` with `waking: true` while reopening, then
  `waking: false, asleep: false` once ready. Returns `-32002` for an unknown session, `-32003`
  when closed, archived, preparing, or unresumable, `-32010` when the provider is unavailable,
  and `-32011` when resume fails (leaving `status: error` and `asleep: true`).
- `sessions.rename {sessionId: string, title: string}` → `{session: Session}`
- `sessions.pin {sessionId: string, pinned: boolean}` → `{session: Session}` — persists pin state and broadcasts `session.updated`; changing pinned from true to false refreshes `lastActivityAt`. Clients sort pinned sessions first, then by activity within each group.
- `sessions.archive {sessionId: string, archived: boolean}` → `{session: Session}` —
  archiving clears `done` and stops any idle live agent process to free memory; restoring an
  archived session refreshes `lastActivityAt` without eagerly spawning its agent (it stays
  `asleep: true` until woken or messaged). Repeating the current archive state preserves
  activity.
- `sessions.archivePreview {}` → `{archive: ArchivePreview}` — estimates storage for
  archived sessions across this daemon. Includes archived pins, excludes active/preparing
  sessions, and reports per-session verification/scan failures in `blockedSessions`.
  Main project directories and registered nested projects are always preserved. Worktrees
  shared with a surviving session or outside daemon-managed paths are retained. Only linked
  Git worktrees under `.speeddial-worktrees` with verified registration are removable.
  File-content estimates exclude shared Git objects, filesystem overhead and symlink targets;
  deleting transcript rows frees reusable database space rather than guaranteeing file shrinkage.
- `sessions.clearArchive {sessionIds: string[]}` → `ClearArchiveResult` — permanently
  deletes only the explicitly supplied snapshot. Clients show the preview and require
  confirmation first, including notice that dirty/untracked worktree files are deleted.
  The daemon rechecks archive/busy state, stops eligible agents, removes each exclusive
  verified worktree through Git, then deletes session events/attachments and emits
  `session.removed` per deleted session. Branches and shared Git history remain.
  Restored/active sessions are retained and reported; already-deleted IDs are no-ops.
  Sessions archived after preview are excluded unless explicitly submitted. Worktree failures
  retain associated session records/history for retry while other groups can succeed.
  Concurrent cleanup or in-flight session startup returns `-32003`; session mutations are
  blocked during cleanup, and shutdown drains it. Missing/non-array/non-string/empty-string
  IDs return `-32602`. An empty array is a no-op. These methods require normal app auth and
  are unavailable to session-bound MCP bridge credentials.
- `sessions.acknowledgeCompletion {sessionId: string, completionRevision: int}` →
  `{session: Session}` — clears `done` only when the supplied non-negative revision still matches
  the session's latest completion. A stale acknowledgement is a successful no-op returning the
  current session, so it cannot hide a newer completed turn.
- `sessions.delete {sessionId: string}` → `{}` — kills the agent process if alive
- `sessions.setModel {sessionId: string, model: string}` → `{session: Session}` — when the
  provider advertises selectable models (`Session.models`), the daemon validates against them
  (`-32602` when not listed) and forwards the change to a live idle agent through the provider
  transport, persisting the provider-reported state (which also carries the current thinking
  level/levels, since those can be model-dependent); without a live agent the choice is persisted
  and reapplied on resume. While a session prepares this is a `-32003` conflict; once preparation
  has failed the choice is persisted for the retry. Providers without a model option keep the legacy local-preference
  behavior (any string is stored verbatim).
  For Ante, choices are qualified `provider/model` ids across usable catalog providers.
  A selection applies both fields with `UpdateSession`, adopts the returned model and effort
  options, and persists the upstream for forks. Ante must be idle; a stopped session is
  resumed before applying the selection, and a busy session rejects with `-32003`.
  Legacy bare ids are accepted on the current upstream. `/provider` uses the same state
  adoption; without arguments the app opens the same searchable model picker.
- `sessions.setThinkingLevel {sessionId: string, level: string}` → `{session: Session}` — sets the
  agent's thinking level (forwarded to a live agent through the provider transport; otherwise
  persisted and reapplied on resume). `level` must be one of the session's `thinkingLevels`;
  `-32602` when it is not or when the session's provider advertises no thinking-level option. The
  returned session reflects the agent-reported state, which may differ from the requested level
  when the agent clamps it.
- `sessions.history {sessionId: string, limit?: int, beforeSeq?: int, afterSeq?: int, detail?: "full" | "summary", compact?: boolean}` → `{events: SessionEvent[], hasMore: boolean}` — default limit 200, max 1000; without `beforeSeq` returns the latest page. When `afterSeq` is set, only events with `seq > afterSeq` are returned (combinable with `beforeSeq` for `afterSeq < seq < beforeSeq`, newest `limit` rows ascending by `seq`, with `hasMore` reporting whether older rows remain within that range). `detail` defaults to `full`; `summary` preserves event kinds, ordering, sequence/timestamp metadata, user/agent messages, and permission data while clearing verbose thought text, tool content/raw input/raw output/locations, plan text, activity details, and explainer scenes (`explainer` keeps only its `title`, with `svg: ""`) for compact clients. `compact` defaults to `false`; when `true`, the daemon coalesces consecutive same-kind/same-`messageId` message and thought chunks (carrying the run's last `seq` and `timestamp`), collapses consecutive `usage` ticks, and drops redundant intermediate snapshots of non-legacy tool calls and activities within the page while preserving the page's newest `seq` (and its oldest `seq` whenever `hasMore` is `true` so `beforeSeq` paging never duplicates rows). Non-integer `afterSeq` or non-boolean `compact` returns `-32602`. Legacy oversized tool snapshots are projected as same-id `history` activities, so clients fold a run of redundant snapshots into one bounded row.
- `sessions.respondPermission {sessionId: string, requestId: string, optionId: string, answers?: UserQuestionAnswer[]}` → `{}` — errors `-32002` if request unknown/expired

### Attachments
- `attachments.read {sessionId: string, attachmentId: string}` → `{attachment: AttachmentData}` — fetches one
  attachment's metadata plus base64 payload; `-32002` when the session or attachment is unknown, `-32602`
  for a file-backed attachment (larger than 8 MiB). Payloads are persisted by the daemon and survive
  restarts; they are deleted with their session.

### Uploads
Chunked transfer for attachments too large to send inline (up to 1 GiB). Uploads are staged by the
daemon until `sessions.send` consumes them; they do not survive a daemon restart and are discarded
after one hour without an `uploads.append`.
- `uploads.begin {size: int}` → `{uploadId: string}` — reserves an upload of exactly `size` bytes
  (0 to 1 GiB); `-32602` otherwise.
- `uploads.append {uploadId: string, offset: int, data: string}` → `{received: int}` — appends one
  base64 chunk of at most 1 MiB decoded. `offset` must equal the bytes received so far, and the upload
  may not exceed its declared size; violations are `-32602`, an unknown upload is `-32002`. Clients
  send chunks in order, awaiting each response. The upload is complete once `received == size`.
- `uploads.cancel {uploadId: string}` → `{}` — discards a staged upload; unknown ids are ignored.

### Built-in MCP bridge (daemon-private)

Every compatible provider session includes a daemon-owned stdio MCP server named `speeddial`.
ACP receives it directly in `session/new`/`session/load`; Ante receives it through the transient
home described above. When this server is configured, new Ante sessions append the
session-title instruction to their system prompt, preserving any configured append text.
Resumed Ante sessions receive the reminder alongside user input because `ResumeSession`
restores saved instructions without a prompt override. This transport context does not
alter the user's persisted message or add a turn. It exposes:

- `search_projects {query?: string}` — lists projects whose name/path contains the
  case-insensitive query; an empty query lists all known projects.
- `search_sessions {query?: string, projectId?: string, includeArchived?: boolean, limit?: int}` —
  searches session titles and persisted history across the daemon, excluding the calling session.
  Archived sessions are omitted by default; `includeArchived: true` includes them and every result
  carries its `archived` state. Results contain session/project metadata and a matching excerpt.
  Default limit 20, maximum 100; an empty query returns recent sessions.
- `read_session_transcript {sessionId: string, limit?: int, beforeSeq?: int}` — browses a
  session's transcript as chronological `userMessage`, `agentMessageChunk`, and `sessionError`
  events. Thoughts, tool calls, plans, usage, and lifecycle events are omitted. The newest page is
  returned by default; pass `nextBeforeSeq` from a response as `beforeSeq` to read the previous
  page. Default limit 50, maximum 200. The response also identifies the session and its archive
  state. Archived sessions remain readable.
- `archive_session {sessionId: string}` — archives another session so it is hidden from default
  session lists and `search_sessions`. The target can be restored through the regular SpeedDial
  API or CLI; the calling session cannot archive itself.
- `unarchive_session {sessionId: string}` — revives an archived session so it returns to default
  session lists and `search_sessions`; the calling session cannot unarchive itself.
- `set_session_summary {summary: string}` — sets the calling session’s title to a brief
  summary, trims surrounding whitespace, and rejects empty text. Persists the title and
  broadcasts the existing `session.updated` notification to UI clients.
- `new_worktree {name: string}` — creates a SpeedDial-managed linked worktree on a
  unique branch from the calling session's current HEAD, updates its `cwd` and
  `baseBranch`, and broadcasts `session.updated`. Name is 1–64 ASCII letters,
  digits, hyphens or underscores, starting with a letter or digit. Uncommitted
  files remain in the previous checkout. Returns `{session: Session, instructions: string}`;
  the agent must use the returned absolute cwd for subsequent commands and edits:
  MCP cannot change a running harness's default directory. No fetch is performed.
  Successful native `EnterWorktree` receipts also update `cwd`, after verifying
  that the reported path is a registered linked worktree of the same repository.
  Their creation base is unknown, so `baseBranch` is cleared. Failed calls,
  inputs alone and ordinary transcript text never change the session directory.
- `display_image {path?: string, data?: string, mimeType?: string, name?: string}` — requires
  exactly one of a filesystem path on the daemon host or a base64 payload. Absolute paths and
  symlinks may point anywhere; relative paths resolve from the session cwd, including `..`.
  The decoded image is capped at 8 MiB, persisted as an attachment, and emitted as an `image`
  event; clients fetch it through `attachments.read`. The MCP result also includes MCP image content for the model.
- `show_explainer {help?: boolean, title?: string, svg?: string, steps?: ExplainerStep[], toggles?: ExplainerToggle[]}`:
  with `help: true`, returns the agent-facing format reference and a worked
  example as text and displays nothing. The tool description stays short
  (harnesses truncate long descriptions) and tells agents to request help
  before their first explainer. Otherwise `svg` is required: the tool
  validates the arguments as an `Explainer` (see Explainers) and emits an
  `explainer` event. When invalid, it shows nothing and returns `isError: true`
  with every problem listed, so the agent can fix them all in one retry. On
  success the text result reports the step and toggle counts plus any ignored
  attributes.

The subprocess connects to `/ws` over loopback and must first call
`internal.mcpAuthenticate {secret: string, sessionId: string}`. A distinct random secret and the
session's project/cwd proxy context are registered before provider startup; only the bridge process
receives that session-bound secret. It may then call
`internal.mcpListTools {}` → `{tools: Tool[], warnings: string[]}`,
`internal.mcpCallTool {name: string, arguments: object}` → the upstream MCP call result,
`internal.mcpSearchProjects`, `internal.mcpSearchSessions`,
`internal.mcpReadSessionTranscript {sessionId: string, limit?: int, beforeSeq?: int}`,
`internal.mcpArchiveSession {sessionId: string, archived: boolean}`,
`internal.mcpSetSessionSummary {summary: string}` → `{session: Session}` (the authenticated
session only),
`internal.mcpNewWorktree {name: string}` → `{session: Session, instructions: string}`,
`internal.mcpSessionContext {}` → `{cwd: string}` (both authenticated session only;
image paths use the current directory, including after a native worktree switch),
`internal.mcpDisplayImage`, and `internal.mcpShowExplainer {explainer: Explainer}` → `{ok: true}`
(revalidated; `-32602` with the errors when invalid). It cannot call the public daemon API and receives no broadcasts. Public
clients cannot use the internal methods without the MCP secret.

### Notes

Notes are a per-session to-do list stored by the daemon. They are not sent to the agent.
Deleting a session deletes its notes (no `note.removed` is sent; clients drop a removed
session's notes on `session.removed`). Archiving keeps them. A session with any open note is
never auto-archived (see below); explicit `sessions.archive` is unaffected.

- `notes.list {sessionId?: string, open?: boolean}` → `{notes: SessionNote[]}` — every note on
  the daemon (archived sessions included), or one session's; `open: true` returns only notes
  that are not checked off. Ordered oldest first by `createdAt`.
- `notes.create {sessionId: string, text: string}` → `{note: SessionNote}` — an open note.
  Unknown sessions return `-32002`; empty (after trimming) or over-long text returns `-32602`.
- `notes.update {noteId: string, text?: string, done?: boolean}` → `{note: SessionNote}` —
  edits text and/or checks the note off (`done: true` stamps `doneAt`; `done: false` clears it).
  Unknown notes return `-32002`.
- `notes.delete {noteId: string}` → `{}` — unknown notes return `-32002`.

Every successful create/update publishes `note.updated`; delete publishes `note.removed`.

### Files
- `fs.list {projectId: string, path?: string}` → `{entries: FileEntry[]}` — default path `"."`; skips `.git` internals; dirs first, then name ascending
- `fs.read {projectId: string, path: string, maxBytes?: int}` → `{content: string, truncated: boolean, isBinary: boolean}` — default maxBytes 512 KiB, hard cap 4 MiB; binary files return `isBinary: true` with empty content
- `fs.download {sessionId: string, path: string}` → `FileDownload` — fetches a complete
  binary-safe file for a chat link. Relative paths resolve from the session's `cwd` (or the Buddy's
  workspace directory when `sessionId` is `"buddy:<buddyId>"`), including `..`;
  absolute paths and symlinks may point to any readable file on the daemon host. Directories,
  missing files, and files larger than 64 MiB are rejected with `-32602`.

- `fs.downloadChunk {sessionId: string, path: string, offset: int, revision?: string}`
  → `FileDownloadChunk`. Preferred download API, with no total file size cap. Same path
  resolution as `fs.download`. Each response contains at most 256 KiB
  of decoded bytes; `size` is the total file size, `offset` echoes the requested
  byte offset, and `name` is the basename. Start at offset 0 without a revision;
  subsequent calls must send the returned opaque revision and advance the offset
  by the decoded byte count. Reaching `size` completes the transfer (an empty file
  returns empty data). Negative/out-of-range offsets, missing revisions at nonzero
  offsets, and nonregular files return `-32602`. Changes to the file's size, mtime,
  or ctime between reads return `-32003`; this is change detection, not an immutable
  snapshot or cryptographic integrity guarantee. Reads are asynchronous, and each
  request closes its file handle. Cancellation needs no RPC: stop requesting chunks.
  Clients validate offsets, size, revision, and payload bounds. Older daemons return
  `-32601`; clients may fall back to legacy `fs.download` with its 64 MiB cap.

`fs.list` and `fs.read` paths are relative to the project root; absolute paths are rejected with
`-32602`.

### Git (scoped to the project's repo, or to a session's worktree)

Every `git.*` method accepts an optional `sessionId: string`. When given, the
operation runs in that session's `cwd` instead of the project path — this is
how worktree sessions (see `sessions.create` with `baseBranch`) are inspected
and committed, since their worktree lives outside the project directory. The
session must belong to `projectId` (`-32602` otherwise; `-32002` when unknown).
- `git.status {projectId: string, sessionId?: string}` → `{status: GitStatus}`
- `git.diff {projectId: string, sessionId?: string, path?: string, staged?: boolean}` → `{diffs: GitDiff[]}` — patches are unified diffs for that file only
- `git.prefetch {projectId: string, branch: string}` → `{}` — warms the origin fetch for
  a new worktree session. Shares in-flight work per project path/branch; a successful result
  is reused for up to 30 seconds and consumed by worktree creation. Failure is returned and
  is not cached, so creation retries. Base-ref selection still checks current local refs.
- `git.branches {projectId: string, sessionId?: string}` → `{branches: Branch[]}`
- `git.checkout {projectId: string, sessionId?: string, branch: string}` → `{}`
- `git.createBranch {projectId: string, sessionId?: string, name: string, checkout?: boolean}` → `{}`
- `git.commit {projectId: string, sessionId?: string, message: string, stageAll?: boolean}` → `{commitHash: string}`
- `git.push {projectId: string, sessionId?: string, setUpstream?: boolean}` → `{}`
- `git.createPullRequest {projectId: string, sessionId?: string, title?: string, body?: string, base?: string, draft?: boolean}` → `{url: string}` — uses `gh`; errors `-32020` if `gh` missing/unauthenticated. With `sessionId` given and `base` omitted, the PR targets the session's `baseBranch`; without either, `gh` picks the repo's default branch.
- `git.mergeToBase {projectId: string, sessionId: string}` → `{merge: MergeResult}` — merges the session's worktree branch back into the `baseBranch` the session was created from (`sessionId` is required here and the session must have one, `-32602` otherwise). First fetches `origin/<baseBranch>`; when the remote-tracking ref is strictly ahead of the local base, the local base is fast-forwarded to it first (`baseFastForwarded: true`) — via `git merge --ff-only` in the checkout that has the base branch, or by moving the ref when the base is checked out nowhere. Diverged local/remote base branches error `-32003`. Then the session branch is merged into the (synced) local base: a regular merge (fast-forward or merge commit) in the checkout holding the base branch, or a ref move when the base is checked out nowhere and the merge is a fast-forward; a non-fast-forward merge with no base checkout errors `-32003`. The session worktree must be clean (`-32003` — commit or discard first). Merge conflicts surface as `-32020`; the merge is aborted (`git merge --abort`) and the base checkout returns to its pre-merge state. The session worktree and its branch are left in place.
- `git.rebaseOntoBase {projectId: string, sessionId: string}` → `{rebase: RebaseResult}` — rebases the session's worktree branch onto the `baseBranch` the session was created from (`sessionId` is required here and the session must have one, `-32602` otherwise). The local base is first synchronized with `origin/<baseBranch>` exactly like `git.mergeToBase` (fetch, fast-forward when strictly behind with `baseFastForwarded: true`, `-32003` on divergence). When the session branch already contains the base tip, nothing moves and `alreadyUpToDate` is `true`. Otherwise `git rebase <baseBranch>` runs in the session worktree — unlike a merge this needs no checkout of the base branch, so it works for diverged histories regardless of where the base is checked out. The session worktree must be clean (`-32003` — commit or discard first). Rebase conflicts surface as `-32020`; the rebase is aborted (`git rebase --abort`) and the session branch returns to its pre-rebase tip. `commit` is the new tip of the session branch.
- `git.sessionSummaries {projectId: string}` → `{summaries: SessionGitSummary[]}` — one entry per non-archived session of the project, for the left-rail badges. Computed from local git state only (the request itself runs no fetch): each session's `cwd` is checked for uncommitted changes, and sessions with a `baseBranch` additionally get `aheadOfBase`/`behindBase`/`mergedIntoBase` against the local base branch and the (possibly stale) `origin/<baseBranch>` ref. The daemon's background watcher (see `git.changed`) fetches base branches periodically, so the origin ref drifts at most a couple of minutes behind the remote. `pullRequest` comes from a cache the same watcher refreshes with one `gh pr list` per project about once a minute (sooner after `git.createPullRequest`), so the request itself never calls GitHub. A session shows the newest pull request it opened itself — recorded from its own finished `gh pr create` tool calls (a fork never inherits its source's) and from `git.createPullRequest` with its `sessionId` — when that one is among the repository's 100 newest. Otherwise it falls back to its cwd's current branch, matched against those pull requests ignoring forks and preferring an open pull request over older ones on that branch, unless another session (archived ones included) opened that pull request: sessions sharing a checkout must not all show whatever branch it is on. Any `gh` failure is silent and keeps the last known data. A per-session failure (e.g. a deleted worktree) yields null fields in that session's entry, not a request error.

### Buddies

A daemon may host zero or more persistent, proactive single-stream **Buddies**.
Each Buddy owns an isolated SQLite database at `<db-dir>/buddies/<buddyId>/buddy.db`
(WAL mode, `busy_timeout = 5000`, `STRICT` tables, ISO-8601 UTC timestamps) which
the agent is explicitly allowed to query and modify directly (`messages`,
`messages_fts`, `memos`, `watchers`, `turns`, `events`, plus any agent-created
tables). Daemon-enforced configuration and watcher-script SHA-256 approvals live
in `speeddial.db` so an agent cannot bypass approval rules or safety caps.

Underlying provider sessions run in `yolo` mode and rotate automatically on
inactivity (`sessionIdleMinutes`, default 30), context-token threshold
(`maxContextTokens`, default 100,000), turn-count cap (`maxSessionTurns`, default
20), config changes, or process exit. Harnesses supporting native boot
system-prompt appends (Claude, Codex, Ante) receive the Buddy instructions,
persona, and active memo pad there; other harnesses receive them as a hidden
first-turn preamble. Fresh sessions automatically receive the latest visible
Buddy message plus any unseen user messages.

On proactive turns (`heartbeat`, `watcher`, or `sub_session`), turn events are
buffered until completion; a final assistant reply of `NO_REPLY` (or empty) is
recorded as a silent turn and suppressed from the visible chat timeline and
`ntfy`/mobile push notifications (even if earlier pre-tool commentary was
emitted during the turn). Rows inserted directly by the agent into `messages`
with `role = 'buddy'` are also detected and broadcast as visible Buddy messages.
To prevent a hung tool or dangling background task from trapping a proactive
turn indefinitely, the daemon runs two watchdogs: if a proactive turn emits a
non-`NO_REPLY` final message with no subsequent tool call or thought and then
produces no transport updates for 2 minutes, the daemon cancels and recycles
the live agent process while recovering and delivering that reply; if a
proactive turn produces no transport updates at all for 10 minutes, it is
cancelled, recycled, and recorded as an error so queued work can continue.
Cancelling a proactive turn (`buddies.cancel`) also preserves and flushes a
non-`NO_REPLY` reply when that reply was already the turn's latest substantive
output (pre-tool narration before a cancelled tool remains suppressed), and
force-disposes a wedged agent process if it ignores `session/cancel`.

```ts
BuddyStatus = "idle" | "running" | "checking" | "waking" | "on_call" | "paused" | "error"
BuddyTurnSource = "user" | "heartbeat" | "watcher" | "sub_session" | "reflection" | "voice_call"
BuddyWatcherMatchKind =
  | "exit_zero" | "exit_code" | "non_empty"
  | "stdout_equals" | "stdout_contains" | "stdout_regex" | "on_change"

Buddy = {
  id: string,
  name: string,                  // 1–80 UTF-16 code units
  persona: string,               // 0–4000 UTF-16 code units
  color: string | null,          // optional "#RRGGBB" hex sprite/push color (null = default ember)
  providerId: string,
  model: string | null,
  models: string[],              // last advertised selectable models for provider
  thinkingLevel: string | null,
  thinkingLevels: string[],
  subSessionProviderId: string | null,    // optional harness override for Buddy-started sessions (null = same as Buddy)
  subSessionModel: string | null,         // optional model override for Buddy-started sessions
  subSessionThinkingLevel: string | null, // optional thinking-level override for Buddy-started sessions
  voiceModel?: string | null,             // optional Gemini Live voice model override (null = "gemini-live-duplex-1")
  voiceName?: string | null,              // optional Gemini Live preset voice name (null = "Fola")
  heartbeatMinutes: int,         // 0 disables heartbeats; nonzero must be >= 60 (default 720)
  sessionIdleMinutes: int,       // default 30, >= 1
  maxContextTokens: int,         // default 100000; 0 disables token cap
  maxSessionTurns: int,          // default 20; 0 disables turn cap
  quietHoursStart: string | null,// "HH:MM" local 24h clock, or null
  quietHoursEnd: string | null,  // "HH:MM" local 24h clock, or null
  autoApproveWatchers: boolean,  // default false (1-click approval required)
  paused: boolean,
  status: BuddyStatus,
  dbPath: string,
  unreadCount: int,
  pendingWatcherApprovals: int,
  activeWatcherCount: int,
  memoCount: int,
  activeSessionStartedAt: string | null,
  activeTurnSource?: BuddyTurnSource | null, // non-null while a turn is actively running
  activeTurnLabel?: string | null,           // concise label for an active proactive check (origin + current step)
  activeTurnStartedAt?: string | null,       // ISO-8601 UTC timestamp when the active turn started
  lastTurnAt: string | null,
  nextHeartbeatAt: string | null,
  lastError: string | null,
  createdAt: string,
  updatedAt: string,
}

BuddyMemo = {
  id: int,
  key: string | null,
  content: string,               // 1–1000 UTF-16 code units
  expiresAt: string | null,
  createdAt: string,
  updatedAt: string,
}

BuddyWatcher = {
  id: string,
  name: string,
  script: string,
  cwd: string | null,
  intervalSeconds: int,          // >= 30
  timeoutSeconds: int,           // 1–60
  matchKind: BuddyWatcherMatchKind,
  matchValue: string | null,
  oneShot: boolean,
  edgeTriggered: boolean,
  cooldownSeconds: int,
  enabled: boolean,
  approved: boolean,             // trusted daemon approval state
  lastMatched: boolean,
  lastCheckedAt: string | null,
  lastTriggeredAt: string | null,
  lastExitCode: int | null,
  lastOutput: string | null,
  consecutiveErrors: int,
  createdAt: string,
  updatedAt: string,
}

BuddyTurn = {
  id: string,
  providerSessionId: string | null,
  providerId: string,
  model: string | null,
  source: BuddyTurnSource,
  watcherId: string | null,
  watcherName: string | null,
  spoke: boolean,
  status: string,                // "running" | "completed" | "cancelled" | "error"
  inputTokens: int | null,
  outputTokens: int | null,
  cacheReadTokens: int | null,
  cost: string | null,
  startedAt: string,
  finishedAt: string | null,
}

BuddyVoiceCallSession = {
  callId: string,                // daemon-assigned call id (also the BuddyTurn id)
  buddyId: string,
  interactionId: string,         // Gemini Live Interactions id
  authToken: string,             // interaction-scoped ephemeral token (never the API key)
  webrtcUrl: string,             // POST target for SDP offer/answer (:webrtc)
  model: string,                 // resolved model (e.g. "gemini-live-duplex-1" or "gemini-live-1")
  voice: string,                 // resolved preset voice name (e.g. "Fola")
  startedAt: string,
}

BuddyVoiceTranscriptSegment = {
  id: string,                    // transcript_id from Gemini or client-assigned segment id
  speaker: "user" | "buddy",
  text: string,
  timestamp: string,
}

BuddyVoiceToolResult = {
  callId: string,                // Gemini function_call call_id
  name: string,
  output: string,                // text/JSON payload bounded for the WebRTC DataChannel
  isError: boolean,
  endCall: boolean,              // true when the voice model invoked end_call
}

BuddyVoiceTokenRefresh = {
  interactionId: string,
  authToken: string,
  webrtcUrl: string,
}
```

- `buddies.list {}` → `{buddies: Buddy[]}`
- `buddies.create {name: string, providerId: string, persona?: string, color?: string | null, model?: string, thinkingLevel?: string, subSessionProviderId?: string | null, subSessionModel?: string | null, subSessionThinkingLevel?: string | null, voiceModel?: string | null, voiceName?: string | null, heartbeatMinutes?: int, sessionIdleMinutes?: int, maxContextTokens?: int, maxSessionTurns?: int, quietHoursStart?: string | null, quietHoursEnd?: string | null, autoApproveWatchers?: boolean}` → `{buddy: Buddy}`
- `buddies.update {buddyId: string, name?: string, persona?: string, color?: string | null, providerId?: string, model?: string | null, thinkingLevel?: string | null, subSessionProviderId?: string | null, subSessionModel?: string | null, subSessionThinkingLevel?: string | null, voiceModel?: string | null, voiceName?: string | null, heartbeatMinutes?: int, sessionIdleMinutes?: int, maxContextTokens?: int, maxSessionTurns?: int, quietHoursStart?: string | null, quietHoursEnd?: string | null, autoApproveWatchers?: boolean, paused?: boolean}` → `{buddy: Buddy}`

Buddy sessions also receive two Buddy-only built-in MCP tools on the `speeddial` bridge:
- `start_session {projectId: string, prompt: string, title?: string, baseBranch?: string, providerId?: string, model?: string, thinkingLevel?: string}` — creates a regular SpeedDial session tagged with `createdByBuddyId`/`createdByBuddyName` (defaulting to the Buddy's configured sub-session or own harness/model/thinking level, always `yolo: true`) and sends `prompt`.
- `send_session_message {sessionId: string, text: string}` — sends a follow-up message or reply to an existing session.

When a turn finishes (completes, cancels, or errors) on a Buddy-started session, the daemon automatically wakes the owning Buddy with a `sub_session` turn carrying the session metadata and final reply (or error) so Buddy can inspect, reply via `send_session_message`, or update the user.
- `buddies.delete {buddyId: string}` → `{}` — stops any live process/timers and deletes `<db-dir>/buddies/<buddyId>/`
- `buddies.history {buddyId: string, beforeSeq?: int, limit?: int, includeSilent?: boolean}` → `{events: SessionEvent[], hasMore: boolean}`
- `buddies.send {buddyId: string, text?: string, attachments?: OutgoingAttachment[]}` → `{seq: int}` — enqueues/sends a user message to the Buddy. Accepts the same `OutgoingAttachment` rules and caps as `sessions.send` (up to 10 attachments, inline `data` up to 5 MiB / 10 MiB total or chunked `uploadId` from `uploads.*`; `text` may be empty when `attachments` is non-empty). Inline attachments are persisted in the Buddy's `attachments` table (readable via `attachments.read` with `sessionId: "buddy:<buddyId>"`); oversized uploads are moved to read-only files under the Buddy's workspace `attachments/` directory. Images are sent as `image` blocks, UTF-8 text files as embedded `resource` blocks, inline PDFs as embedded `resource` blobs (or `resource_link` on Freehand), and file-backed or other binary files as `resource_link` blocks pointing to read-only local files.
- `buddies.cancel {buddyId: string}` → `{}` — cancels the Buddy's active turn
- `buddies.markRead {buddyId: string}` → `{buddy: Buddy}` — resets `unreadCount` to 0
- `buddies.nudge {buddyId: string}` → `{}` — triggers an immediate heartbeat check
- `buddies.probeModels {buddyId: string}` → `{buddy: Buddy}` — starts/queries the Buddy's provider to populate advertised `models` and `thinkingLevels`
- `buddies.turns {buddyId: string, limit?: int}` → `{turns: BuddyTurn[]}`
- `buddies.memos.list {buddyId: string}` → `{memos: BuddyMemo[]}`
- `buddies.memos.upsert {buddyId: string, id?: int, key?: string | null, content: string, expiresAt?: string | null}` → `{memo: BuddyMemo}`
- `buddies.memos.delete {buddyId: string, memoId: int}` → `{}`
- `buddies.watchers.list {buddyId: string}` → `{watchers: BuddyWatcher[]}`
- `buddies.watchers.approve {buddyId: string, watcherId: string}` → `{watcher: BuddyWatcher}` — records the current `(script, cwd)` SHA-256 hash in daemon storage and enables polling
- `buddies.watchers.setEnabled {buddyId: string, watcherId: string, enabled: boolean}` → `{watcher: BuddyWatcher}`
- `buddies.watchers.delete {buddyId: string, watcherId: string}` → `{}`
- `buddies.watchers.runNow {buddyId: string, watcherId: string}` → `{watcher: BuddyWatcher, matched: boolean}` — executes an approved watcher immediately
- `buddies.call.start {buddyId: string, model?: string, voice?: string}` → `{call: BuddyVoiceCallSession}` — creates a Gemini Live Interactions session (`store: false`, omitting `input` and passing read-only recent `buddy.db` history, watchers, persona, and memos inside `system_instruction`, plus the Buddy's full SpeedDial + enabled MCP toolset and direct `buddy.db` peek/memo tools), mints an interaction-scoped ephemeral token, marks Buddy `on_call` (deferring proactive turns and blocking concurrent turns/calls with `-32003`), and returns the WebRTC connection details. Returns `-32010` when no Gemini API key (`GEMINI_API_KEY` or `GOOGLE_API_KEY`) is configured in the daemon environment.
- `buddies.call.toolCall {buddyId: string, callId: string, toolCallId: string, name: string, arguments?: object}` → `{result: BuddyVoiceToolResult}` — executes a Gemini `function_call` in-process on the daemon against the call's `BuiltInMcpServer` + `LiveMcpProxy` (all enabled MCP servers and SpeedDial session tools) or Buddy DB / `end_call` tools, bounded for WebRTC DataChannel delivery.
- `buddies.call.appendTranscript {buddyId: string, callId: string, segments: BuddyVoiceTranscriptSegment[]}` → `{accepted: int}` — streams finalized user/buddy transcript segments to the daemon during the call so disconnects never lose the conversation.
- `buddies.call.refreshToken {buddyId: string, callId: string, newInteraction?: boolean}` → `{token: BuddyVoiceTokenRefresh}` — mints a fresh ephemeral token for the active interaction (for `interaction.requires_reconnection` or Wi-Fi↔cellular handoffs); when `newInteraction: true`, creates a replacement interaction seeded with the transcript accumulated so far.
- `buddies.call.end {buddyId: string, callId?: string, reason?: string, segments?: BuddyVoiceTranscriptSegment[]}` → `{turn: BuddyTurn}` — closes the active call (matching `callId` when provided, or whichever call is currently active on `buddyId` when omitted so clients can recover an orphaned or remote call), coalesces and persists the speaker-labeled transcript into `buddy.db`'s `messages` (FTS-indexed, `role: "buddy"`, `source: "voice_call"`), `turns`, and visible timeline `events`, disposes any warm Buddy harness client so the next harness turn rotates fresh and sees the call, and resumes queued proactive work.

### Shared Browser (CDP + Viz Compositor)

All shared-browser RPCs and notifications travel over the existing JSON-RPC WebSocket / Noise_NK
relay tunnel (no extra HTTP endpoints, zero relay-server changes). `browser.frame` and `browser.tile`
notifications skip Noise zlib compression (`compress: false`) so JPEG/WebP image payloads avoid
wasted compression CPU while keeping end-to-end ChaCha20-Poly1305 encryption.

- `browser.status {}` → `{status: BrowserStatus}` (`status.vizCompositor` is `true` when the patched `viz` Chromium + `speeddial-viz-sidecar` compositor pipeline is active)
- `browser.launch {profileId?: string}` → `{status: BrowserStatus}` — lazily launches Chromium (headed inside private `Xvfb` on Linux when available, else `--headless=new`; persistent `~/.speeddial/browser/profiles/<profileId>`)
- `browser.stop {}` → `{ok: true}` — stops Chromium (and `speeddial-viz-sidecar` if running) while keeping persistent profiles on disk
- `browser.tabs.create {url?: string}` → `{tab: BrowserTab}`
- `browser.tabs.close {targetId: string}` → `{ok: true}`
- `browser.tabs.activate {targetId: string}` → `{tab: BrowserTab}`
- `browser.navigate {targetId: string, url?: string, action?: "back" | "forward" | "reload" | "stop"}` → `{tab: BrowserTab}`
- `browser.setViewport {targetId: string, mode: "desktop" | "mobile" | "fit", width?: int, height?: int, deviceScaleFactor?: number}` → `{tab: BrowserTab}`
- `browser.subscribe {targetId: string, maxWidth?: int, maxHeight?: int, quality?: int, maxFps?: int}` → `{tab: BrowserTab, frame?: BrowserFrame}` — starts unicast `Page.startScreencast` + post-motion crisp still captures for this client
- `browser.compositor.subscribe {targetId: string, maxWidth?: int, maxHeight?: int, quality?: int, maxFps?: int}` → `{tab: BrowserTab, compositorActive: boolean, frame?: BrowserFrame}` — subscribes to content-addressed `browser.tile` + `browser.scene` compositor commits when the native `viz` sidecar is active (`compositorActive: true`, skipping `Page.startScreencast`); falls back transparently to `browser.frame` screencast streaming (`compositorActive: false`) when running stock Chrome/Chromium
- `browser.compositor.scroll {targetId: string, scrollNodeId?: int, scrollX: number, scrollY: number, velocityX?: number, velocityY?: number, phase?: "update" | "end", pageScale?: number}` → `{}` — synchronizes local 120fps predicted scroll/zoom state back to Chromium
- `browser.compositor.ack {targetId: string, seq: int}` → `{}` — releases the next conflated `browser.scene` (and only its referenced tiles) for this client, preventing cellular/relay queue bloat during fast scrolls
- `browser.compositor.evict {targetId: string, tileIds: string[]}` → `{}` — reports client-side GPU tile LRU evictions so the daemon/sidecar re-uploads those tiles if referenced again
- `browser.unsubscribe {targetId?: string}` → `{ok: true}`
- `browser.ackFrame {targetId: string, frameId: int, quality?: int}` → `{}` — releases the next conflated frame for this client and optionally updates adaptive quality
- `browser.input.pointer {targetId: string, kind: "tap" | "down" | "move" | "up" | "wheel" | "contextMenu", x: number, y: number, deltaX?: number, deltaY?: number, button?: string, clickCount?: int, modifiers?: int}` → `{}`
- `browser.input.key {targetId: string, type: "keyDown" | "keyUp" | "char", key?: string, code?: string, text?: string, windowsVirtualKeyCode?: int, modifiers?: int}` → `{}`
- `browser.input.insertText {targetId: string, text: string, replaceAll?: boolean}` → `{}`
- `browser.input.blur {targetId: string}` → `{}`
- `browser.dialog.handle {targetId: string, accept: boolean, promptText?: string}` → `{ok: true}`
- `browser.fileChooser.respond {targetId: string, backendNodeId: int, uploadIds?: string[]}` → `{ok: true}` — consumes chunked `uploads.*` files
- `browser.select.respond {targetId: string, selectId: int, selectedIndices?: int[]}` → `{ok: true}` — applies chosen option index/indices to an intercepted HTML `<select>` (omitting `selectedIndices` cancels without changing the selection)
- `browser.attention.resolve {attentionId: string, outcome?: "done" | "cancel", note?: string}` → `{ok: true}` — resolves an active agent/Buddy handoff request and unblocks a parked `browser_request_attention` MCP call

## Notifications (daemon → all authenticated clients)

- `browser.status {status: BrowserStatus}` (broadcast to all authenticated clients)
- `browser.frame {targetId, frameId, format, width, height, data, crisp}` (unicast to subscribed clients; skips Noise zlib)
- `browser.tile {targetId, tileId, format, width, height, dpr, data}` (unicast to compositor-subscribed clients; content-addressed lossless WebP or dynamic JPEG tile; skips Noise zlib)
- `browser.scene {targetId, seq, viewportWidth, viewportHeight, deviceScaleFactor, pageScale, backgroundColor, scrollNodes, hitRegions, quads}` (unicast to compositor-subscribed clients; atomic scene commit referencing cached `tileId`s, `cc::ScrollTree` bounds, and `cc::TouchActionRegion` pass-through hit regions)
- `browser.tilesEvict {targetId, tileIds}` (unicast to compositor-subscribed clients; advises client to drop evicted tile IDs)
- `browser.inputFocus {focus: BrowserInputFocus}` (unicast to subscribed clients; password values never echoed)
- `browser.dialog {dialog: BrowserDialog}` (unicast to subscribed clients)
- `browser.fileChooser {chooser: BrowserFileChooser}` (unicast to subscribed clients)
- `browser.selectMenu {menu: BrowserSelectMenu}` (unicast to subscribed clients when an HTML `<select>` dropdown is intercepted)
- `browser.download {download: BrowserDownload}` (unicast to subscribed clients)
- `browser.agentActivity {activity: BrowserAgentActivity}` (unicast to subscribed clients; observed passively on loopback CDP proxy)

- `buddy.created {buddy: Buddy}`
- `buddy.updated {buddy: Buddy}`
- `buddy.removed {buddyId: string}`
- `buddy.event {buddyId: string, seq: int, visible: boolean, event: SessionEvent}`
- `buddy.memosUpdated {buddyId: string, memos: BuddyMemo[]}`
- `buddy.watchersUpdated {buddyId: string, watchers: BuddyWatcher[]}`

- `session.created {session: Session}`
- `session.updated {session: Session}` — any metadata/status change
- `session.removed {sessionId: string}`
- `session.queue {queue: SessionQueue}` — a session's message queue changed (message queued,
  removed, delivered or steered; paused or resumed). Carries the full snapshot.
- `session.event {sessionId: string, seq: int, event: SessionEvent}`
- `git.changed {projectId: string}` — a daemon-side watcher noticed the project's session git summaries move (a session gained/lost commits or dirty state, a merge/rebase advanced the local base branch under its siblings, a periodic fetch advanced `origin/<baseBranch>`, or a session's pull request changed); clients refresh their badges with `git.sessionSummaries`. Sent at most once per watcher pass per project and only for actual changes; a watcher pass recomputes from local state every ~15s while any client is connected.
- `daemon.settingsUpdated {settings: DaemonSettings}` — daemon runtime settings changed
- `push.devicesUpdated {devices: PushDevice[]}` — registered mobile push devices changed (registered, unregistered, or pruned after FCM reported `UNREGISTERED`)
- `projects.changed {}` — clients refetch `projects.list`
- `note.updated {note: SessionNote}` — a note was created or changed
- `note.removed {noteId: string, sessionId: string}` — a note was deleted via `notes.delete`

`seq` is a per-session monotonically increasing integer starting at 1. Clients use it for
gap detection: on reconnect, refetch history with `beforeSeq` of the oldest known gap.

The daemon automatically puts idle, resumable sessions to sleep after `autoSleepMinutes`
(default 30; 0 disables automatic sleep), checking every minute even without clients.
Only live sessions whose provider supports `session/load` and that are completely quiet
(no active turn, no pending permissions, no queued messages, no active background tasks,
not preparing/waking/maintaining) are put to sleep. Unlike automatic archival, pinned
sessions and sessions with open notes still sleep because sleeping frees only the idle
agent process and loses no conversation state. The default comes from `autoSleepMinutes`
in `~/.speeddial/config.json` (30 when absent), can be overridden at runtime through
`daemon.updateSettings` (persisted in SQLite), and can be overridden for a daemon run
with `serve --auto-sleep-minutes`. When a live session's agent stops unexpectedly while
idle, the daemon removes it from the live table and broadcasts `session.updated` with
`asleep: true` and `backgroundTasks: []`.

The daemon automatically archives unpinned sessions after 72 hours without
conversation activity, checking at startup and every minute even without clients.
Automatic archival retains a minimum of five unarchived, non-pinned sessions in
each project, removing that project's oldest eligible sessions only above its
minimum. Sessions in other projects do not affect this minimum. Pinned and
already archived sessions do not count; running/preparing sessions do count but
cannot be auto-archived. Sessions with open (unchecked) notes likewise count but are
never auto-archived; checking off or deleting the last open note makes them eligible again.
The minimum is `autoArchiveKeep` in config.json or the
standalone `serve --auto-archive-keep` override (default 5; 0 removes the minimum).
The same configured value applies independently to every project on the daemon.
This does not constrain explicit `sessions.archive` or `sessions.clearArchive` calls.
The timeout is configured at daemon startup through `autoArchiveHours` in
`~/.speeddial/config.json` or the standalone `serve --auto-archive-hours` override;
0 disables automatic archival. Running turns, permission waits, preparation, and
resume operations are excluded. Automatic archival emits the existing
`session.updated` notification with `archived: true` and `done: false`, and preserves
history, attachments, and worktrees. Unpinning or restoring restarts the inactivity
window. Recent persisted events, including background output between turns, also
postpone archival. A restart error advances activity so an interrupted turn stays visible.

## Session links

Completion push notifications configured through `serve --ntfy-topic` and mobile FCM
notifications use `speeddial://session?sessionId=<id>&projectId=<id>` (and
`speeddial://buddy?buddyId=<id>` for proactive Buddy replies) to open the mobile app.
With `--ntfy-app-url`, the same query parameters are added to the configured
HTTP(S) frontend URL, retaining its path, existing query parameters, and fragment.
The shared `SessionLink` and `BuddyLink` helpers build and parse these URLs; they contain no
daemon credentials or device-local endpoint IDs. Clients resolve the IDs against
already configured daemons and report missing or ambiguous matches.

## Anonymous Noise Relay

As an opt-in alternative to direct WebSocket connections, a daemon started with `speeddial serve --relay`
(or `relay: true` in `~/.speeddial/config.json`) may connect outbound to the anonymous relay hosted on
the Cloudflare Workers site (`wss://speeddial.sh/api/relay/v1` by default, overridable via `--relay-url`
or `relayUrl`).

### Cryptography (`Noise_NK_25519_ChaChaPoly_SHA256`)

- Each daemon persists a 32-byte X25519 static keypair in daemon SQLite (`--relay-rotate` generates a new
  keypair, invalidating older pairing codes).
- Rendezvous room ID: `roomId = base64url(SHA-256("speeddial-relay-room-v1:" || daemonStaticPublicKey))`.
  The relay server sees only `roomId` and never learns the daemon's static public key.
- Host ownership proof: `hostSecret = base64url(SHA-256("speeddial-relay-host-v1:" || daemonStaticPrivateKey))`.
  The daemon presents `X-SpeedDial-Relay-Host: <hostSecret>` on `?role=daemon`; the Durable Object hashes
  and pins it so neither clients nor third parties can displace the daemon.
- Every client connects to `<relayUrl>/<roomId>?role=client` and performs a 1-RTT
  `Noise_NK_25519_ChaChaPoly_SHA256` handshake (prologue `"speeddial-relay-v1"`) directly with the daemon.
  Because `es = DH(e_client, daemonStaticPublicKey)`, a peer without the daemon's static public key fails
  AEAD verification on message 1 and is closed immediately (`4403`).
- Once established, JSON-RPC 2.0 text frames are UTF-8 encoded, optionally RFC 1950 zlib-compressed
  when both peers advertise `sd-caps:zlib` in the encrypted Noise handshake payloads and the frame is
  at least 512 bytes and shrinks under compression, split into chunks `<= 65000` bytes prefixed by a
  1-byte flag (`0x00` continuation, `0x01` final uncompressed, `0x02` keepalive, `0x03` final zlib),
  and encrypted with ChaCha20-Poly1305 so every Noise packet stays within the 65,535-byte Noise
  maximum. Peers that do not advertise `sd-caps:zlib` (legacy daemons/apps or web runtimes) remain
  uncompressed transparently.
- Daemon `auth.authenticate` applies identically inside the Noise tunnel whenever a daemon token is
  configured. Internal MCP bridge methods remain strictly loopback-only and are rejected over the relay.

### Relay Multiplexing Wire Format (Daemon ↔ RelayRoom Durable Object)

Binary WebSocket frames between the daemon and `RelayRoom` carry a 5-byte big-endian header
`[type: uint8, connId: uint32]`:
- `0x01` (`CLIENT_OPEN`, DO → daemon): new client stream assigned `connId`.
- `0x02` (`CLIENT_DATA`, bidirectional): opaque Noise bytes for `connId` (unwrapped raw binary on client sockets).
- `0x03` (`CLIENT_CLOSE`, bidirectional): client disconnected or rejected by daemon.
- `0x04` / `0x05` (`PING` / `PONG`, bidirectional): binary keepalive; text `"ping"` / `"pong"` is also
  answered via Cloudflare WebSocket auto-response without waking hibernated rooms.
- `0x06` (`DAEMON_READY`, DO → daemon): daemon registration accepted.

Close codes: `4404` daemon offline/disconnected, `4403` rejected/closed by daemon, `4429` room full,
`4409` daemon socket replaced.

### Pairing Formats

- Copyable Relay ID (default relay): `sd1_<43-char base64url static public key>`.
- Pairing / QR URI: `speeddial://relay?k=<pubKey>[&r=<customRelayUrl>][&n=<hostname>][&t=<token>]`.
- Stored app endpoint URI: `speeddial+relay://v1/<pubKey>[?relay=<customRelayUrl>]`.
- `speeddial relay` re-prints the running daemon's QR code and copyable ID from `~/.speeddial/daemon.json`.
