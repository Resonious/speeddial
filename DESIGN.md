# DESIGN.md — SpeedDial's look: the oven

SpeedDial's UI has a deliberate theme: **the agent is an oven.** A turn burns as a flame, a sent
message bakes and pops out of the oven, freshly written text glows like hot metal and cools,
compaction simmers down, a reconnect reheats. The effects exist to make real moments legible at a
glance and to make the app a pleasure to watch work. They are part of the product, not
decoration, so new features should get them too, in the same spirit and with the same discipline.

Read this before building or changing anything users see. When you add a new kind of effect, add
it here.

## Moments and their effects

Every effect marks something that actually happened. Reuse these before writing a new painter.

| Moment | Effect | Where (`packages/app/lib/src/ui/`) |
|---|---|---|
| Release build running | Steady ember border and “Building…” label on the download page; clears on completion or connection failure, no motion | `scripts/downloads.html` |
| OAuth redirect lands in the browser | A self-contained page in the landing page's style that follows the system light/dark setting. Success: the check pops once with an ember halo and the heading glows and cools. Failure: a cold red mark, no glow, no motion. Reduced motion shows the end state at once | `packages/protocol/lib/src/oauth_callback_page.dart` |
| External PR link dragged over the app | Steady theme ember border and a clear drop hint; disappears on leave/drop, no ticker in either motion mode | `pull_request_drop_region.dart` |
| Shared or floated file waiting to attach | A raised card in the top right; drag it anywhere (grab cursor, kept fully on screen, the spot holds for later files). It lifts to a deeper shadow while carried and settles on drop; reduced motion swaps the shadow at once | `shell.dart` (`_FloatingShare`) |
| Message/table/quote/code copied | Copy action becomes an ember-colored check and “Copied” for two seconds; no layout movement or continuous animation | `chat/markdown_blocks.dart`, `chat/copy_menu.dart` |
| Image download result | A brief fade into the save receipt; a saved image shows an ember-colored check. Reduced motion shows the result immediately. | `chat/image_viewer.dart` |
| File download complete / mobile HTML preview | Completed download banners show a still ember check and an ember-toned Open action beside a muted Dismiss. On mobile, HTML files preview inline in a full-screen WebView; determinate progress tracks bytes as they stream, indeterminate loading bars stop on load and are omitted under reduced motion, and in-viewer saves reuse the same ember-check receipt fade. | `chat/file_transfer_banner.dart`, `chat/html_viewer.dart` |
| Reply staged from a selection | The inline reply box fades and scales in beside the text; the new composer chip pops with an elastic bounce and an ember halo that cools; the chip's editor and a sent reply's detail ease open. All still under reduced motion. | `chat/replies.dart` |
| Passage replied to | The quoted text keeps a steady ember wash and underline in its message, staged or sent, so answered text is easy to spot; ink-colored in the sender's own bubble. When the reply is staged it flares with a soft glow that cools over 900 ms. No ticker once settled; reduced motion shows the mark at once. | `chat/reply_marks.dart` (`ReplyMarks`) |
| Archived session restored | A success toast (ember check) saying “Session restored”; the archived banner eases away (immediate under reduced motion) | `session_restored_notice.dart`, `chat/chat_pane.dart` |
| Notice or failure (toast) | Drops in below the top bar with a slight overshoot, with a neutral card and a tone icon (info muted, success ember check); only errors tint the card red. Hover holds its plain timer (no ticker while it sits), × or timeout lifts it out and the stack closes up. Never covers the composer. Reduced motion: appears and leaves at once | `toast.dart` (`showToast`) |
| Message sent, not yet confirmed | Pale "dough" bubble under a veil, a warm glint sweeping it | `chat/oven.dart` (`BakingBubble`) |
| Large file uploading with a sent message | An ember crust browns left to right along the dough bubble's bottom edge as bytes go out, under a plain "Uploading… 42%" label; driven by real progress, so it holds still under reduced motion | `chat/oven.dart` (`BakingBubble.upload`) |
| Turn cancelled or failed | The initiating message cools to a still neutral bubble with an outline, info icon and persistent outcome label; cancelled dividers say “Turn cancelled”. No success pop on these bubbles. | `chat/message_view.dart`, `chat/timeline.dart` |
| Message queued during a turn | Rests as still raw dough above the composer (the user bubble under a pale veil, no glint loop); rows rise in once and the tray eases open. A paused queue cools to a neutral outline. Steering or delivery hands off to the timeline's pop | `chat/queued_messages.dart` (`QueuedMessagesTray`), `chat/oven.dart` (`DeliveredPop`) |
| Message saved by daemon | Pops: a small bounce, a warm halo, wisps of steam. Confirms persistence, not agent delivery; cancellation and failure remain visible on the bubble. | `chat/oven.dart` (`DeliveredPop`) |
| Agent's turn | Flame row at the live end: "Preheating…", then a per-turn cooking verb ("Baking…", "Caramelizing…"), "Keeping warm…" with a blue pilot light while waiting on the user, "Reheating…" while waking a sleeping agent, "In background · …" while background tasks run after a turn; goes out in smoke | `chat/oven.dart` (`TurnFlameRow`), `flame.dart` (`Flame`) |
| Inbox search hit | The matched excerpt sits under the row in muted text with each occurrence of the query in bold ember; still, no motion. “Searching…” waits 150 ms before showing so fast searches never flash | `left/session_list.dart` (`SearchExcerpt`), `left/inbox_tab.dart` |
| Selected rail row outside its scroll viewport | Small, still ember up/down button centered at the corresponding list edge; tapping reveals the selected row, with a short ease when already laid out (instant under reduced motion). Distant lazy rows are sought without rendering the entire list. Clears when the selection is in view or filtered out. No ticker, including offline and reduced motion. Selection ink is local to each row, clipped with its content. | `left/selected_item_scroll_view.dart` |
| Session running / waiting (left rail) | Live flame / amber "timer" face (a ring with a centre pip, never a solid dot, so it can't pass for a warm idle ember) that rattles and chimes twice outward; still and frozen mid-chime under reduced motion | `left/session_status_glyph.dart` |
| Session waking / in background / asleep (left rail, chat) | Waking: blue pilot flame (`FlameIntensity.pilot`) and "Waking…" chip / "Reheating…" turn row. In background: twin simmering embers orbiting gently in `running` blue (still under reduced motion, grey and still when offline), "In background" chip with task count and tooltip, and "In background · …" turn row. Asleep: cool hollow ember ring, muted title when unselected, "Asleep" chip, and a still top banner in chat with a one-tap Wake action (no ticker; eases away on wake). | `left/session_status_glyph.dart`, `left/session_list.dart`, `chat/chat_pane.dart`, `chat/oven.dart` |
| Recently idle session | Steady ember dot and halo cool from hot to gray over three hours of inactivity; minute-resolution refresh, no animation ticker. A done session shows a slightly larger green dot in a steady green halo (the same footprint as a hot ember, so it never reads as the smaller mark), swelling in when marked done. Offline dots are cold. | `left/idle_session_ember.dart` |
| Daemon out of reach | Flames grey and still; nothing claims to be live | `Flame(dormant: true)`; the pane derives the turn as not running |
| Agent writing | Typewriter with an ember at the typing point and a few sparks; fresh text glows behind it and cools; the ember pops (flash, burst of sparks, smoke) when the message is done | `chat/typewriter.dart` |
| Tool call running | Icon glows hot, a glint sweeps its title, elapsed time ticks; cools when done | `chat/tool_call_heat.dart`, `chat/heat_shimmer.dart` |
| Busy run of tool calls and thinking | One steady cell: the thought streams on its own line, the call's description types, backspaces and retypes | `chat/tool_run.dart`, `chat/typed_text.dart`, `chat/thought_line.dart` |
| Mobile session title tapped | A rounded title card fades and expands gently from the top over a dimmed backdrop (240 ms ease-out); full selectable text scrolls within the available height. Reduced motion opens and closes immediately. | `session_title_dialog.dart` |
| Note checked off | The round check fills with ember and the tick pops with a springy overshoot inside a warm halo that cools (650 ms). In the open list of another session the note stays struck through for 700 ms, then folds closed (240 ms), taking its session group with it when it was the last; new notes from elsewhere fold open. Unchecking, first builds and reduced motion show the end state at once; no ticker once settled | `right/note_check.dart` (`NoteCheck`), `right/notes_panel.dart` (`NoteFold`) |
| Note count changes (left rail) | The "1/5" notes pill fades through to its new count while easing to its new width, like the pull request pill; ember while notes are open, grey when all are done. Reduced motion swaps it at once | `left/session_list.dart` (`SessionNotesBadge`) |
| Pull request status changes (left rail) | The pill's old status fades out, the new one fades in, and the pill eases to its new width; no ticker once settled, and nothing plays on first show. Reduced motion swaps it at once | `left/session_list.dart` (`_PullRequestBadge`), `pull_request_status.dart` |
| Session renamed (left rail, top bar) | The old name backspaces to what it shares with the new one under an ember caret, then the new name types in; the Linux header bar types the same way (no caret) while the window title takes the new name at once; switching sessions, and reduced motion, swap it at once | `left/session_list.dart` (`SessionRow`), `shell.dart` (`_TopBarTitle`, `_NativeTitleBarSync`), `chat/typed_text.dart` (`TypedText`, `TextTyper`) |
| Session preparing (composer) | Each new preparation step backspaces the last to what they share and types in under an ember caret, about three times a rename's pace so quick steps still read; the hint sits at the far end of the line so the typing never moves it | `chat/composer.dart` (`_PreparationNotice`), `chat/typed_text.dart` |
| Subagents | A crew of small flames that flare as they report, cold once the turn ends | `chat/subagent_crew.dart` |
| Compaction | Divider: "Reducing the conversation…" with bubbles simmering along the line, then "Conversation reduced · 313k → 48k tokens" | `chat/compaction.dart` |
| Catching up after a reconnect | Strip rises with a flame while a haze "reheats" the stale timeline; missed rows rise into place and a view at the live end lands in sparks. Only for a timeline the reader was already looking at: one that opens mid catch-up (switching sessions refreshes it) shows its rows plainly, no rise, no sparks | `chat/catching_up.dart`, `chat/timeline.dart` |
| Saved conversation offline | Still cloud-off notice: “Offline · Viewing saved messages”, with an incomplete-history explanation when needed. No shimmer or success bloom on disconnect. | `chat/history_notice.dart` |
| Saved conversation updating | Existing reheating strip says “Updating conversation…” while saved text stays readable; one latest history page replaces the saved summary, anchored to a surviving visible row, with no rise or fade. While connected the summary shows only if the real page takes over 250 ms, so a quick load never shows two versions; while a session is opening the strip waits a further 700 ms. Failed refresh keeps content and offers Retry. | `chat/history_notice.dart`, `chat/catching_up.dart`, `state/chat_store.dart` |
| Switching sessions | The left session's last frame holds over the pane until the new one has content (400 ms at most), then fades straight into it in 140 ms: never an empty pane, and no effects. Reduced motion swaps at once | `chat/session_handoff.dart` |
| History loading | A ghost of the conversation under a warm glint; dims and stills on failure | `chat/history_skeleton.dart` |
| Landing at the bottom | Sparks fly up off the bottom edge | `chat/landing_sparks.dart` |
| New activity below while scrolled up | Jump button flares like a fanned ember; rises in and sinks out | `chat/latest_button.dart` |
| Home (nothing selected) | A greeting beside a flame that is lit and steady while daemons answer, flickers only while an agent somewhere is mid-turn, and goes grey and still when no daemon answers. Daemons still connecting get a card: a blue pilot light (`FlameIntensity.pilot`) and “Preheating…” while an attempt is in flight; grey and still with “Reheating…” or “Can’t reach it yet” and Retry while waiting to retry; the cards ease shut as daemons connect. Buddies are flame characters (`BuddyStatusGlyph`); Unread holds sessions finished but not yet opened, or waiting on the user. A session that finishes while the home is showing rises into Unread (eases open and fades up, so cards below move rather than jump), then a soft ember halo around its card flares and cools (1.1 s, once); what was already unread shows plainly. On desktop (and Linux's GTK header bar), a top-bar Home button sits beside the rail toggle with an ember active state and unread badge; on narrow/mobile screens, a tiny Home chip with the same unread badge sits inline in the center of the composer's usage footer (and tucked below the Buddy composer) while the keyboard is closed, cooling to grey when all daemons are out of reach. Reduced motion shows everything at once, no halo | `home/home_pane.dart`, `home/home_cards.dart`, `home/home_chip.dart`, `home/fresh_arrival.dart` (`FreshArrival`), `shell.dart` |
| Buddy checking in / speaking / awaiting approval | Buddy is a flame character: one `Flame` with a `FlameFace` that eases between sizes and colours as its status or configured sprite colour changes (280 ms repaint-only tint ease; instant under reduced motion). Each Buddy can pick a `#RRGGBB` sprite colour (defaulting to theme ember) whose root, body, tip, core and blush derive cleanly in HSL for both themes and carry over to its chat turn flame and Android push notifications (tint + flame-character avatar). Speaking is a full blaze that chatters and blinks; quiet checks (heartbeat, watcher, sub-session) burn as a low blue pilot light glancing about (`FlameIntensity.pilot`) with the live check label (falling back to `"Keeping warm…"` on older daemons) and a muted tabular `ElapsedTime` counter in the turn row (omitted while dormant) plus the active check label on Home cards, extinguishing silently on `NO_REPLY`; waking is a drowsy pilot light. Idle is a small, steady warm flame with a content smile (`FlameIntensity.ember`, `steady`); paused and offline Buddies are grey and asleep; an error keeps the Buddy's own sprite colour with a worried face and a crisp red `!` badge tucked in the lower-right corner (with a surface cutout ring so it separates cleanly even on warm sprite colours, hidden while offline), paired with an error tooltip on rail/Home rows and a `Last turn failed` banner with selectable error detail and a Check in action in `BuddyChatPane`. Only working states tick. Faces scale down to two eyes at rail size and get catchlights and blushing cheeks when large (the empty chat shows a 64 px Buddy with `glow`). Pending watcher approvals a steady amber callout border; Buddy-started regular sessions carry a subtle tertiary left hairline and sparkle/Buddy pill in session lists; Buddy's Activity tab lists turns newest first under day headers with relative and clock timestamps (minute-resolution refresh, no ticker), and turns that arrive while it is open rise in once with `FreshArrival`; reduced motion and daemon-unreachable states hold still | `buddy/buddy_status_glyph.dart`, `buddy/buddy_color.dart`, `flame.dart`, `flame_face.dart`, `buddy/buddy_chat_pane.dart`, `buddy/buddy_right_panel.dart`, `home/fresh_arrival.dart`, `left/session_list.dart` |
| Buddy on a voice call | Reuses `BuddyStatusGlyph` inside a rounded call stage (`BuddyCallStage`) that eases open at the top of `BuddyChatPane` on the first frame after tapping Call (instant under reduced motion): while ringing or negotiating WebRTC audio, a double-pulse halo ripples outward behind the waking flame (ember while ringing, blue while connecting; one still ring under reduced motion; grey and still when dormant) and stops the instant the call connects. Live calls burn as a glowing full blaze with a 1 Hz elapsed timer, drop to a blue pilot light while a background DB/MCP tool runs or reconnecting, rest as a steady ember while muted, and cool to dormant grey when the daemon drops. Rolling captions sit in a bordered inset box, and a slim `ActiveBuddyCallStrip` holds at the top of the center pane when browsing elsewhere during a call. Finished calls land in the timeline as collapsible call-icon activity cards (`buddy_voice_call`) | `buddy/buddy_call_view.dart`, `buddy/buddy_chat_pane.dart`, `buddy/buddy_status_glyph.dart`, `chat/timeline.dart`, `shell.dart` |
| Shared browser driving / handoff | Top-bar globe icon carries an amber attention pip when an agent asks for login/2FA and tints ember while open or while an agent drives a tab. Inside `BrowserPane`, observed agent clicks paint a single 450 ms ease-out ember ring (`_AgentRipplePainter`, zero motion under reduced motion), intercepted HTML `<select>` menus open a native theme-aware bottom sheet with ember selection checks and live filtering on long lists (`browser_select_sheet.dart`), an active handoff shows a steady amber rim and banner with “Done — Hand back”, and an unreachable daemon dims the last frame behind a still dormant notice | `browser/browser_pane.dart`, `browser/browser_select_sheet.dart`, `browser/browser_attention_card.dart`, `shell.dart` |
| Overflowing top-bar title | Rests at the start (2 s), glides smoothly across the overflow with soft edge fades to reveal the tail, rests (1.4 s), and eases back; no ticker or mask when the title fits or under reduced motion | `title_marquee.dart`, `shell.dart` |

## Palette

Use the theme's tokens (`Theme.of(context).speedDialColors`, `colorScheme`); never hard-code colors.

- `colorScheme.primary` is the ember: the flame's body, sparks as they cool.
- `flameRoot` is the deep red-orange root. `flameTip` is amber: glints, hot sparks, the afterglow.
  `flameCore` is the pale, white-hot core.
- Status: `running` (blue), `waitingPermission` (amber), `error` (red), `idle` (grey); `border` for
  hairlines.
- **Light vs dark.** White-hot vanishes on a light canvas, so start amber there. Glows are fainter
  on light (see the `glowStrength` values). Over text, add light on dark (`BlendMode.plus`) and tint
  with `BlendMode.multiply` on light, so text keeps its contrast; never wash text with a translucent
  film.

## Motion rules

1. **Mark real moments.** Sent, confirmed, written, done, landed, failed. Nothing animates without a
   reason, and nothing idles on screen for decoration.
2. **One coherent effect beats many particles.** Lots of tiny sparks read as dust or static. Prefer
   a glow, a streak or a pop; keep particles few, and slow them (drag) so they stay near their
   source.
3. **Short, finite, live only.** One-shot effects finish within about a second. Loops (flicker,
   glint, simmer) run only while their thing is actually live, and every ticker stops when it is
   done.
4. **Never jolt the layout.** Sizes ease (`AnimatedSize`, or the size animation a cross-fade already
   has; don't nest them, nested ones stall). Swaps fade through, the old out before the new comes in,
   so text never overlaps. Long content is capped and scrolls within. A view following the bottom
   keeps following.
5. **Patience before loaders.** Anything that may vanish quickly waits out a blink (about 120 to
   150 ms) before showing, so fast paths never flash.
6. **Out of reach means dormant.** When the daemon can't be reached, flames go grey and still and
   nothing claims to be working.
7. **Reduced motion holds still.** Honour `MediaQuery.disableAnimations`: show the end state at once,
   run no tickers. `AnimatedSize` can't take a zero duration, so leave it out instead.
8. **Play once.** One-shot effects play on first build only; rebuilds and scrolling back never replay
   them. State that must survive a row being rebuilt (open or closed, typing progress) lives in
   `PageStorage` under explicit ids, because the timeline rebuilds rows that grow past the screen.
9. **Repaint, don't rebuild.** Drive painters with `repaint:` animations, keep the work in `paint` or
   a render object, isolate with `RepaintBoundary`, reuse `Paint` and `Path` objects. No per-frame
   allocation in `build`.
10. **Clarity first in copy.** Kitchen words add charm ("Preheating…", "Keeping warm…", "Reducing
    the conversation…"), but a label must still say what is happening.

## Giving a new feature its eye candy

1. Name the moment, and pick its kitchen metaphor: baking, simmering, reheating, a pop, steam,
   embers. If nothing fits, a plain, well-eased transition beats a forced metaphor.
2. Reuse the pieces above before writing a new painter.
3. Wire up reduced motion, both themes, and the dormant (daemon out of reach) state.
4. **Look at it** (below), frame by frame, in both themes, and tune until it reads well. Most first
   drafts are too strong, too noisy, or overlap something.
5. Test it: that it plays, that it stops (`tester.hasRunningAnimations` is false afterwards), and
   that it holds still under reduced motion. Break it on purpose and watch a test fail.
6. Add a line to ARCHITECTURE.md and, for a new kind of effect, a row to the table above.

## Seeing and testing effects

- **Render frames in a scratch widget test.** Load real fonts with `FontLoader` (IBM Plex from
  `packages/app/fonts`, Material icons from the Flutter SDK's
  `bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf`), wrap the app in a
  `RepaintBoundary`, pump to fixed times, and write `toImage` PNGs from inside `tester.runAsync`.
  Lay frames side by side (ImageMagick `montage`) to judge the motion, then delete the scratch test.
- **The real app:** the web demo build (see AGENTS.md) in headless Chrome. Demo mode's fake daemon
  delays sends and runs a two-second tool call so the effects show.
- **Assertions:** `paints..circle()`, `..path()`, `..rrect()`, `..line()`, `paintsNothing`, and
  `paints..everything(...)` to count draws. Pump in small steps, since tickers start counting on
  their first frame. Use `FakeAccessibilityFeatures(disableAnimations: true)` for reduced motion.
