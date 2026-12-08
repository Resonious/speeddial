# SpeedDial

A fast agent development environment (ADE) written entirely in Dart and Flutter.
Control `omp`, `claude`, `codex`, `goose`, Google Antigravity, and `freehand` coding agents from one three-pane UI —
desktop, mobile, or web — against any number of local or remote daemons.

Inspired by [T3 Code](https://github.com/pingdotgg/t3code) and
[Paseo](https://github.com/getpaseo/paseo); built in Flutter for speed.

## Components

| Package | What it is |
| --- | --- |
| `packages/protocol` | Wire protocol (models + JSON-RPC 2.0 codec). Zero dependencies. |
| `packages/daemon` | CLI daemon: ACP agent sessions, SQLite bookkeeping, git/`gh` ops, WebSocket API. |
| `packages/app` | Flutter UI: daemons/projects/sessions rail, agent chat, files/git panel. |

The daemon talks to agent CLIs over [ACP](https://agentclientprotocol.com)
(newline-delimited JSON-RPC over stdio):

- `omp` → `omp acp` (native)
- `claude` → `npx -y @agentclientprotocol/claude-agent-acp`
- `codex` → `npx -y @zed-industries/codex-acp`
- `goose` → `goose acp` (native; install [goose](https://goose-docs.ai) and run `goose configure` first)
- `antigravity` → `agy acp` (Google Antigravity; make `agy` available on the daemon host’s PATH)
- `freehand` → `freehand acp` (native; install [FreeHand](https://github.com/microsoft/FreeHand) and make `freehand` available on the daemon host’s PATH)

Claude uses the [Claude Agent ACP adapter](https://github.com/agentclientprotocol/claude-agent-acp),
which requires Node.js 22+ and npm (`npx`) on the daemon host. Sign in with
`claude /login` on that host before creating a session (or configure the
provider credentials in the daemon environment settings). The adapter is fetched
by `npx` on first use; no separate wrapper needs to be installed.

Add or override providers in `~/.speeddial/config.json`:

```json
{
  "providers": {
    "my-agent": { "name": "My Agent", "command": ["my-agent", "--acp"] }
  }
}
```

## Run the daemon

```bash
cd packages/daemon
dart pub get  # Dart SDK only; Flutter is not required
dart run bin/speeddial.dart serve --port 7331
# non-loopback bind or --token enables auth:
dart run bin/speeddial.dart serve --host 0.0.0.0 --token "$(openssl rand -hex 16)"
```

The daemon writes `~/.speeddial/daemon.json` (mode 0600) with host/port/token
for CLI and UI discovery.

Sessions are automatically archived after 72 hours without conversation activity.
The daemon retains at least five unarchived, non-pinned sessions in each project
when that many exist, archiving that project's oldest eligible sessions only while
it is above the minimum. Pinned and already archived sessions do not count.
Pinned sessions are always protected. Running turns, permission waits, and sessions
still preparing count toward the minimum and remain protected from archival.
The daemon checks at startup and every minute, even with no UI connected.
Background output between turns also counts as activity.
Archiving preserves transcripts, attachments, and worktrees. Restoring or unpinning
a session starts a fresh inactivity window.

Set `"autoArchiveHours": 168` in `~/.speeddial/config.json` to use one week, or
`"autoArchiveHours": 0` to disable automatic archival. Set `"autoArchiveKeep": 10`
to retain ten non-pinned sessions per project, or `"autoArchiveKeep": 0` to remove
the minimum.
Both settings apply to standalone and built-in desktop daemons; restart after
changing them. Values must be non-negative whole numbers. Invalid settings fail
startup. Standalone flags override each setting independently:

```bash
dart run bin/speeddial.dart serve --auto-archive-hours 168
dart run bin/speeddial.dart serve --auto-archive-keep 10
dart run bin/speeddial.dart serve --auto-archive-hours 0   # disable
```

The keep count applies to automatic archival; explicitly archiving a session or
clearing the archive still follows the user's request.

To permanently clear an archive, open the daemon's actions menu in the app and
choose **Clear archive…**. Review the estimated worktree, transcript, and attachment
storage, then confirm deletion. This removes the previewed archived sessions and
their exclusive daemon-managed worktrees, including uncommitted/untracked files.
Shared worktrees, project directories, Git branches, and shared Git history are
kept. Restored or active sessions are retained, and cleanup failures remain available
for retry. Transcript sizes describe stored payloads; SQLite may reuse deleted space
instead of shrinking its database file.

To receive completed-turn notifications, subscribe to a topic in the ntfy app
or at `https://ntfy.sh/<topic>`, then start the daemon with that topic:

```bash
dart run bin/speeddial.dart serve --ntfy-topic speeddial-your-random-suffix
```

Notifications use the session title, a completion checkmark, and the agent's
final message with Markdown formatting. Earlier commentary, thoughts, and tool
output are excluded. Cancelled/failed turns and turns without an agent reply
send nothing. Omitting `--ntfy-topic` disables the feature. Delivery failures
are logged to stderr and do not affect the session or delay another turn.

Tapping the notification or **Open SpeedDial** opens that chat in the Android
or iOS app. Install a build with session-link support and configure the session's
daemon in the app first; the link contains no connection credentials. For a
hosted web app, supply its URL instead (and configure the daemon in that browser):

```bash
dart run bin/speeddial.dart serve --ntfy-topic speeddial-your-random-suffix \
  --ntfy-app-url https://your-speeddial-app.example/
```

Replies longer than ntfy's 4,096-byte message limit show a Unicode-safe preview
ending in `…`; open the chat to read the full reply. Choose a hard-to-guess topic:
anyone who knows an unprotected topic can subscribe to it. See the
[ntfy publishing documentation](https://docs.ntfy.sh/publish/) for formatting
and topic details.

## CLI

Every UI operation has a CLI equivalent against a running daemon:

```bash
dart run bin/speeddial.dart projects add ~/code/myrepo
dart run bin/speeddial.dart sessions create --project <id> --provider omp --title "fix login"
dart run bin/speeddial.dart sessions send <id> "add tests for the auth flow"
dart run bin/speeddial.dart sessions attach <id>        # live event stream
dart run bin/speeddial.dart git status --project <id>
dart run bin/speeddial.dart git commit --project <id> -m "wip" --all
dart run bin/speeddial.dart git pr --project <id> --title "Add auth" --draft
```

Add `--json` for machine-readable output. Exit codes: 0 ok, 1 usage, 2 daemon
unreachable, 3 daemon error.

## Run the UI

```bash
cd packages/app
flutter run -d linux          # or android / an emulator / chrome
flutter run -d web-server --dart-define=demo=true   # demo mode, no daemon needed
```

Add a daemon from the left rail ("Add daemon": name, `host:port` or full
`ws://` URL, token). Layout adapts: three columns on wide screens; drawer +
modal sheets on narrow ones.

## Wire protocol

See [PROTOCOL.md](PROTOCOL.md). JSON-RPC 2.0 over WebSocket at `/ws`; token
auth; sessions stream normalized events (message chunks, tool calls, plans,
permission requests, usage) with per-session `seq` for gap detection.

## Development

Each package resolves independently. The daemon and protocol need only Dart;
the app and watch client need Flutter:

```bash
(cd packages/protocol && dart pub get)
(cd packages/daemon && dart pub get)
(cd packages/app && flutter pub get)
(cd packages/wear && flutter pub get)
dart analyze packages/protocol packages/daemon packages/app
(cd packages/protocol && dart test)
(cd packages/daemon && env -u SPEEDIAL_TOKEN dart test)
(cd packages/app && flutter test)
```

Conventions (no codegen, hand-written JSON, ChangeNotifier stores) are in
[ARCHITECTURE.md](ARCHITECTURE.md); the look and motion (the "oven" theme) are in
[DESIGN.md](DESIGN.md).
