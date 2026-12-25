# Android QA Matrix

## Pending Request Identity

Source implementation now scopes approval/input responses and dismissal state
by `(serverId, runtimeKind, requestId)` on both mobile platforms. Rust captures
the originating runtime from the event; neither platform guesses it from the
active conversation. Rust and iOS regression suites and both Android JVM variants
pass; all three `UserInputCardTest` instrumentation cases pass on API 35. Live
multi-server/provider behavior remains manual QA, not inferred from compilation.

| Check | Coverage |
| --- | --- |
| Same numeric/string ID on two servers and two runtimes | Rust reducer and response-routing regression tests |
| Resolved notification and server removal preserve sibling requests/seeds | Rust reducer regression test |
| Original numeric versus string JSON-RPC ID preserved on selected runtime | Rust response-routing regression test |
| Dismissal does not hide another server/runtime prompt | iOS XCTest and Android `UserInputCardTest` |
| Runtime changes reset Compose answer selection | Android `UserInputCardTest` |

## Scope

This matrix covers Android app-server behavior and the mobile parity checks that
must stay aligned with iOS.

## Automated Regression Scaffolding

Run Android unit tests:

```bash
./gradlew :app:testDebugUnitTest
```

Current automated checks:

- `RuntimeFlavorConfigTest`
  - validates startup mode/build config parity (`ENABLE_ON_DEVICE_BRIDGE`, `RUNTIME_STARTUP_MODE`)
  - validates canonical app runtime transport declaration (`APP_RUNTIME_TRANSPORT`)
- `SavedServerTransportTest` and `RealtimeWebRtcTransportTest`
  - validate persisted transport selection and WebRTC request shaping
- `ChatGPTOAuthLoopbackServerTest`
  - validates the loopback callback response and OAuth error paths
- `ChatGPTOAuthRefreshTest`
  - validates that a token refresh is saved only over the login it belongs to,
    keeps the stored refresh token when the server sends none, and never undoes
    a sign-out or a newer login
- `ActiveTerminalRegistryTest` and `GhosttySurfaceSnapshotTest`
  - validate remote-terminal selection and Ghostty surface behavior
- `ActiveTurnWidgetTest`
  - checks the home-screen widget's labels for zero, one, many, and more than 99
    active turns; the widget content takes only that count, so it receives no
    prompts, models, context, or tool details
- Composer, snapshot, session-derivation, and rendering tests
  - cover payload shaping, snapshot projections, session grouping, Markdown,
    slash commands, response errors, and text sizing

## Manual Matrix

### Background relay custody and ingress

Both native apps forward typed provider inputs and opaque wakes into the shared
Rust relay coordinator. Android initializes process-owned custody from
`RemoraApplication`, so FCM and WorkManager do not depend on an Activity or
`AppModel`. The SDK's installation-ID mode uses `register`, `onRegistered`, and
`onUnregistered`; the legacy `getToken` API is disabled in this mode.
The relay addresses FCM HTTP v1 messages with `message.fid`. Legacy registration
tokens require fresh SDK installation-ID registration; the relay does not infer
or convert them. Provider installation IDs remain distinct from Remora relay
installation IDs in opaque wake data.

Android retains only encrypted SDK input and its local generation. Relay host
bindings, remote registration receipts, cursors, repair and ACK decisions remain
Rust-owned. WorkManager persists only the validated content-free wake envelope;
appending work preserves callbacks arriving during a repair without cancelling
that repair. Foreground, startup and completed pairing paths replay current
provider input, including input first received before any host was enrolled.

| Gate | Coverage |
| --- | --- |
| Opaque storage CAS, tombstones, concurrent writers and corrupt data | `RelaySecretStoreTest` |
| App-file anchor rollback, missing file/key, real Keystore encryption | `RelayNativeCustodyInstrumentationTest` |
| Process configuration without Activity or UI state | Run `RelayColdStartInstrumentationTest` alone |
| Token replay, stale unregister, exact generations and zeroized buffers | `PushTokenInputStoreTest`, `BackgroundRelayIngressTest` |
| Invalid or expired wakes do not block foreground repair | `OpaqueWakeHintDecoderTest`, `BackgroundRelayIngressTest` |
| Custom provider without OpenAI auth stays connected, no login redirect | `ServerAccountPresentationTest` |

The anchor uses independent Android Keystore commit markers to reject restoring
older app files while the OS/Keystore remains trusted. It does not claim optional
hardware antirollback or resistance to a compromised OS restoring the entire
Keystore. Keystore custody is unavailable rather than reset when ciphertext
exists but its key is missing. Emulator tests do not prove physical-device
locked-state delivery, Firebase project credentials, or real provider delivery.

#### Verified September 9, 2026

After rebuilding the final Rust/JNI sources, debug and release JVM tests passed
with 262 and 266 tests respectively, no failures or skips. Release JVM tests
used non-provider Firebase resource fixtures; the installed debug app was built
without those fixtures. Debug assembly, test APK assembly, and lint passed;
lint retained three version advisories and eight allocation hints, with no errors.

The installed emulator APK matched the local build's SHA-256:
`92ded21427361747d37d6488e0e1bd490284d506fbd6b7cf8f142acf948be6e3`.
Separate cold-start and real Keystore custody instrumentation each passed one
test. The real SSH/background-resume runner passed one test in 22.622 seconds
with exactly one model request. Screenshot and accessibility evidence confirmed
the ordered user/completion messages, resumed lifecycle, and no active turn.
Scoped runtime logs contained no crash, JNI failure, Rust panic, ANR, security
cutover failure, or relay configuration failure. Fixture cleanup completed and
the app was relaunched; the emulator remains available.

Local evidence is in `/tmp/remora-android-final-verified-*.log`; the resume
runner's `ARTIFACTS` line identifies its screenshot and accessibility dump.
These gates verify emulator custody and authoritative SSH repair, not live
FCM/APNs, hosted inference, production TLS, or physical-device wake behavior.

### Remote background completion

`RemoteTurnResumeJourneyTest` is opt-in because it needs disposable OpenSSH and
a running Codex app-server. With the emulator booted, run from the repository
root after building/installing the current app:

```bash
make android-emulator-fast
adb -s emulator-5554 install -r apps/android/app/build/outputs/apk/debug/app-debug.apk
cd apps/android && ./gradlew :app:assembleDebugAndroidTest
cd ../..
python3 apps/android/scripts/verify-remote-resume.py
```

The runner requires Docker Desktop, `codex`, and `adb` on PATH. It starts an
isolated real Codex app-server, a delayed local Responses provider, and a
loopback-only disposable SSH account. The test backgrounds the real activity,
cuts its TCP forwarding transport, then resumes and checks that authoritative
hydration returns an inactive turn and exactly one completed message after its
user prompt. Both messages must be visible before the screenshot is captured;
cleanup verifies the fixture's saved host, credential, and trust pin are gone. This
does not prove hosted-provider authentication, live push, or physical-device
suspension. Missing fixture arguments skip the test in ordinary instrumentation
runs; the runner requires exactly one passing execution and one model request.

`--serve` exposes the same fixture for an iOS simulator for up to ten minutes.
Read the mode-600 `connection.json` at the printed artifact path locally; do not
copy its password into reports. iOS uses `127.0.0.1`, Android uses `10.0.2.2`.
The runner removes its container, credential file, and app-server process on
normal completion, timeout, or interruption; synthetic logs remain for review.

### Upstream adoption regression checks

These checks cover the September 2026 selective upstream pass. Automated coverage
is listed explicitly; a passing host test is not a device-workflow verification.

| Workflow | Expected behavior | Automated coverage |
| --- | --- | --- |
| Open an unavailable thread | Both apps return failure for the requested `ThreadKey`; neither substitutes another active conversation. | iOS `AppModelConversationObservationTests`; Android compilation and existing unit suite. |
| Attach during an active turn | Both composers keep attachment controls available while generating. | Native compilation; manual attachment/send check still required. |
| Change model and reasoning effort | Shared dispatch preserves supported effort, chooses the advertised default for unsupported effort, and omits effort for models without it. Runtime-scoped aliases and collaboration settings follow the same policy. | Rust `normalizes_turn_reasoning_against_runtime_scoped_model_metadata`. |
| Load earlier messages during updates | Shared pagination rejects stale history after replacement, rollback, deletion, or session replacement; accepted pages preserve live streamed items. | Rust pagination regressions. |
| Answer an Android question | Option selection recomposes and exposes radio semantics. Answer state resets for another server/thread/request and follows question IDs through reordering. | Android `UserInputCardTest` instrumentation against the overlay card. Inline composer integration remains a manual check. |

Rust response routing now uses the same server/runtime/request identity as both
native clients; [record 001](../../../plans/001-request-identity.md) documents the
end-to-end change and collision tests.

| Architecture regression | Automated coverage | Remaining manual check |
| --- | --- | --- |
| Slow request does not block events/control; loss triggers repair | Rust held-response, queue-loss, cancellation-capacity, and reconnect-retirement tests | Sustained live remote stream and background/reconnect cycle |
| Failed or uncertain sends preserve submitted and newer drafts | Both native durable recovery-store suites; real Android Keystore restart/explicit-restore instrumentation; both native builds | Home/conversation recovery with attachments during delayed provider failure and OS process termination; no automatic resend |
| Recovery does not block editor updates or lose cancelled submissions | Both native off-main transaction tests; Android real-Keystore 6 MiB attachment measurement; cancellation during begin/restore; separate-process journal recovery with zero sends | Physical-device latency and locked-device custody |
| Android projection preserves current navigation and canonical empty history | Projection-owner, navigation-fence, and thread-cache JVM tests; Rust rollback regression | Rapid switching/backgrounding during live streaming |
| Coalesced or missing activation updates do not pin navigation | JVM tests cover same-subscription resync, A/B/A, and later canonical selection | Live subscription lag under load |
| Delayed question-response refresh cannot restore stale state | Rust session/event/history fencing and bounded worker lifecycle tests | Live response followed immediately by rollback/removal |

Initial September 8 local gates: 250 debug JVM tests, 254 release JVM tests,
3 prompt UI instrumentation tests, 1 encrypted recovery instrumentation test,
debug assemble, and lint (0 errors, 2 SDK/version warnings, 8 hints).
Release JVM tests use non-provider Firebase fixtures only;
the final installed debug APK and instrumentation use normal debug configuration.

The risk follow-up additionally passed full debug/release JVM suites, lint,
assemble, the Compose recovery journey, and real-Keystore responsiveness and
separate-process recovery instrumentation. The measured synchronous UI stall
was 1,635 ms; the async path kept the maximum observed Main heartbeat gap at
19 ms while the full write/reload took 2,711 ms. This is emulator evidence, not
a physical-device claim. See the [follow-up report](../../../docs/reviews/2026-09-08-remora-follow-up.md)
for final commands, counts, and remaining external gates.
See [the follow-up review](../../../docs/reviews/2026-09-08-remora-follow-up.md) for exact
commands, native build results, and validation limits.

| Area                                    | Expected Android behavior                                                                                               |
| --------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| App launch                              | App launches and can start an embedded or remote app-server session                                                     |
| Connect local runtime                   | Success through the in-process Rust app-server path                                                                     |
| Connect remote server                   | Success                                                                                                                 |
| SSH-discovered remote server            | Prompts for SSH credentials, connects through SSH port forwarding, and never attempts `ws://host:22` directly           |
| Local transport drop                    | Reconnect and one-time reinitialize before next non-initialize RPC                                                      |
| Remote transport drop                   | Reconnect behavior via Rust `AppStore` updates and resumed RPC notifications                                            |
| Thread start/resume fallback sandbox    | `workspace-write` with `danger-full-access` fallback when Linux sandboxing is unavailable                               |
| Thread turn pagination (newer remotes)  | Conversation opens with last 5 turns; "Load earlier messages" fetches older 5-turn pages via `thread/turns/list`        |
| Thread turn pagination fallback         | Capability flips off via response inspection; embedded turns load fully; "Load earlier messages" is hidden             |

## Remote Terminal UX Matrix

The remote terminal screen renders through Ghostty on both platforms; this
section tracks parity between iOS (UIKit + Metal) and Android (Compose +
SurfaceView). Neither app bundles a local shell/rootfs.

| Area                                    | iOS                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | Android                                                                                      |
| --------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| Full-screen surface                     | No bottom composer; the Ghostty surface fills the body                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | Same                                                                                         |
| Accessory bar                           | Esc/Tab/Ctrl/arrows/Paste/Clear/Send-to-AI dock above the keyboard via `inputAccessoryView`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | Compose row anchored above the IME using `imePadding`                                        |
| Tap-to-toggle keyboard                  | Single tap (no selection, no link) toggles the keyboard                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | Same                                                                                         |
| Long-press selection                    | Long-press seeds word selection; drag extends; handles paint via `TerminalSelectionOverlayView`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | Long-press seeds word selection; drag extends; handles painted by a sibling Compose Canvas   |
| Edit menu (Copy / Paste / Select All)   | `UIEditMenuInteraction` anchored at the selection union rect                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      | Compose floating action menu above the selection                                             |
| Pinch-to-zoom font                      | `UIPinchGestureRecognizer` clamps to 10–24 pt and re-grids on settle                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | `ScaleGestureDetector` updates `TerminalConfigPrefs.fontSize` live and re-grids on scale-end |
| BEL haptic                              | `UIImpactFeedbackGenerator(.medium)` + system sound, throttled 250 ms                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | `performHapticFeedback(LONG_PRESS, IGNORE_VIEW_SETTING)`, throttled 250 ms                   |
| OSC8 hyperlink tap                      | Detected through Rust `linkAtPoint`; opens via `UIApplication.shared.open`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | Detected through Rust `linkAtPoint`; opens via `Intent.ACTION_VIEW`                          |
| Cell-grid math                          | Driven by Ghostty `surfaceMetrics`; falls back to font-size-aware estimate on first frame                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | Same path via `nativeSurfaceSize`                                                            |
| Resize on rotation / keyboard show-hide | `layoutSubviews` plus `UIResponder.keyboardWillChangeFrame` triggers                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | `onSizeChanged` re-fires through Compose's `imePadding` insets                               |
| Mouse-tracking apps (vim / htop)        | Single-finger drag forwards to Ghostty when `mouseCaptured`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | Same                                                                                         |
| Remote pairing                         | Discovery opens `RemotePairingSheet`; AVFoundation scans the pairing QR, with paste-JSON fallback. The shared pairing bridge parses the payload, lists agents, connects, and persists credentials.                                                                                                                                                                                                                                                                                                                                                                                                                                  | Discovery opens `RemotePairingSheet`; CameraX + ML Kit scan the pairing QR, with paste-JSON fallback. The same pairing bridge and credential flow applies. |

## Plugin `@`-mention parity (follow-up)

iOS ships `@plugin` mentions in the composer: typing `@` now lists installed
Codex plugins above the file results, selecting one inserts an `@<name>`
chip and emits an `AppUserInput.Mention { name, path }` item on
`turn/start`. Path encoding lives in shared Rust (`PluginSummary` UniFFI
record + `list_plugins` on `AppClient`).

Android does not have an `@`-trigger composer popup yet (no inline
`@<file>` autocomplete either), so plugin mentions are a follow-up. The
shared Rust client and the `AppUserInput.Mention` variant are already
wired through the Kotlin bindings, so the platform side just needs a
composer popup, chip row, and send-time append. Track this alongside the
broader composer autocomplete work.

## Suggested Smoke Steps

1. Connect the embedded default server, start a thread, send a turn, toggle network off/on, and send another turn.
2. Force-stop and relaunch the app; confirm initialization and the thread list recover.
3. Connect a remote server and run `thread/list` plus `turn/start`.
4. Verify account read/login status refresh still updates the UI after reconnect.

## Thinking-indicator Minigame (iOS + Android)

Gated by Settings → Experimental → "Thinking minigame" (off by default on
both platforms). The shimmering "Thinking..." indicator becomes tappable
while the assistant is generating; tapping it spins up an ephemeral thread
on `gpt-5.3-codex-spark` (low reasoning, fast tier) and renders the
returned `show_widget` HTML in a bottom-40% overlay that hides the
composer.

| Check                                                     | iOS                                                                                                                                                                              | Android                                                                                                                                                              |
| --------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Indicator is non-interactive when flag off                | "Thinking" shimmer has no tap effect                                                                                                                                             | Shimmer has no clickable ripple                                                                                                                                      |
| Tap while thinking opens overlay immediately              | Slides in with skeleton                                                                                                                                                          | Slides in with skeleton                                                                                                                                              |
| Skeleton swaps to rendered widget on completion           | WidgetWebView (no zoom, theme-injected)                                                                                                                                          | MinigameWebView (no zoom, themed)                                                                                                                                    |
| Composer is hidden while overlay is up                    | `ConversationBottomChrome` returns `EmptyView` from `safeAreaInset`                                                                                                              | Composer `Column` is omitted                                                                                                                                         |
| Last message is not occluded                              | safeAreaInset reserves overlay height in scroll inset                                                                                                                            | LazyColumn has trailing spacer / overlay sits over nav bar inset                                                                                                     |
| Close (X) restores composer + idles overlay               | `dismissMinigame()` cancels in-flight task                                                                                                                                       | `dismissMinigame()` cancels coroutine                                                                                                                                |
| Repeat tap on a fresh assistant turn generates a new game | New ephemeral thread per request                                                                                                                                                 | New ephemeral thread per request                                                                                                                                     |
| Bridge globals stubbed in minigame mode                   | `WKUserScript` at `.atDocumentStart` no-ops `sendPrompt`/`saveAppState`/`loadAppState`/`structuredResponse`, and the matching `WKScriptMessageHandler` registrations are skipped | `evaluateJavascript` in `onPageStarted` injects stubs; the matching `@JavascriptInterface` registrations are skipped (`WidgetBridge` for openLink/height/ready only) |
| Light + dark mode rendering                               | Widget uses host CSS variables that adapt automatically                                                                                                                          | Same                                                                                                                                                                 |
| Minigame is NOT saved as a regular widget                 | Waiter intercepts `show_widget` so `auto_upsert_saved_app` is skipped, and `start_minigame` does not call `saved_app_upsert` itself                                              | Same — single shared Rust path                                                                                                                                       |
| Ephemeral thread is torn down                             | `thread/archive` after waiter resolves or times out                                                                                                                              | Same                                                                                                                                                                 |
| Generation timeout (~30s)                                 | Overlay shows failure card with "Try again"                                                                                                                                      | Overlay shows failure card with "Try again"                                                                                                                          |

## Settings — Server Connection Editor (iOS + Android)

Tapping a saved server row in Settings opens the inline editor. Local servers are
name-only; Remora Link paired servers are name-only; everything else allows
mode + host/port/wake-MAC + URL editing. Save persists, Save & Reconnect
disconnects and re-establishes the chosen transport.

| Check                                      | iOS                                                                                                      | Android                                                                                                          |
| ------------------------------------------ | -------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| Tap saved server row opens editor          | `SettingsServerSheet.edit` opens `SettingsServerConnectionEditor` form sheet                             | Tap or row-menu "Edit" opens `ServerEditSheet` ModalBottomSheet                                                  |
| Local server: only name editable           | Editor displays "managed automatically" copy; only Save & Restart action shown                           | Same — `ServerEditSheet` shows the same copy and uses "Save & Restart"                                           |
| Remora Link paired server: only name editable | Editor shows paired-pairing-metadata copy; mode picker hidden                                         | Same — mode picker hidden, message visible                                                                       |
| Switch to Direct Codex + Save & Reconnect  | Persists, disconnects, calls `serverBridge.connectRemoteServer`                                          | Same — `reconnectController.reconnectServer` reconnects via persisted record                                     |
| Switch to WebSocket + Save & Reconnect     | Persists, disconnects, calls `serverBridge.connectRemoteUrlServer` with `ws://` or `wss://`              | Same — record stores `websocketURL`; reconnect dispatches via Rust `ReconnectController`                         |
| Switch to SSH + Save & Reconnect           | Persists, dismisses editor, opens `SSHLoginSheet`; connect uses `serverBridge.startRemoteOverSshConnect` | Persists, dismisses editor, opens shared `SSHLoginDialog`; connect uses `serverBridge.startRemoteOverSshConnect` |
| Validation errors surface inline           | Alert "Invalid Server" with localized reason, dismiss returns to editor                                  | Same — `AlertDialog` with reason; dismiss returns to editor                                                      |
| Save (no reconnect)                        | Persists `SavedServerStore` + calls `store.renameServer`, leaves connection intact                       | Same                                                                                                             |
| Remove server                              | `SavedServerStore.remove` + closes SSH session + disconnects bridge                                      | Same                                                                                                             |

## Sidebar + Picker Parity Checklist

### Session Sidebar (iOS only)

Android has no sidebar or navigation drawer — the Compose shell navigates
straight from `HomeDashboardScreen`, so these checks apply to iOS alone. On
iOS the sidebar is the `sidebarDashboard` column of the `NavigationSplitView`
in `HomeNavigationView.swift`, which only exists at regular width; compact
width uses a plain `NavigationStack` with no sidebar.

- Sidebar column stays unmounted at compact width; local UI controls persist when the split view reopens it.
- Search + server filter + forks filter produce stable grouping and lineage chips.
- Showing/hiding the sidebar column does not trigger excessive recomposition/signpost churn in idle state.

### Thread List Consistency

- Refresh (`thread/list`) prunes non-authoritative placeholder threads unless they are currently active.
- Notification-only placeholder rows disappear on next refresh once inactive.
- No regressions in thread switching, forking, or session search after placeholder pruning.

### Directory Picker

- Primary action: one-tap `Continue in <last folder>` appears when recents exist.
- Top controls remain visible while list scrolls: connected server chip/status + search.
- Breadcrumb + `Up one level` navigation always reflects current path.
- Bottom CTA is sticky and mirrors path state: `Select <path>` (or disabled helper text).
- Error state exposes both `Retry` and `Change server`.
- `Clear recent directories` requires destructive confirmation.
- Back behavior parity:
  - Android: `Back` navigates up before dismissing sheet.
- iOS: dismiss is blocked while not at root; cancel navigates up first.

### Appearance

- Chat wallpaper can be chosen from the photo library, persists across relaunch, and can be removed from Settings.
- Conversation screen and appearance preview both render the selected wallpaper instead of the fallback theme gradient.

### Conversation Selection

- Settled assistant markdown supports long-press selection/copy.
- Reasoning text supports long-press selection/copy.
- Command output supports selection/copy and still scrolls vertically.
- Error text supports selection/copy.
- Code blocks support selection/copy and still scroll horizontally.
- Markdown links remain tappable after selection support changes.

## Home Dashboard Zoom + Swipe Reply Parity (mirrors iOS b96961b3 + 52ff299d)

Ported in parallel with the iOS "new ui" and "new ui stuff" commits. Each
item must render identically to the iOS `HomeDashboardView` on zoom-1/2/3/4
for the matching state.

| Feature                        | Check                                                                                                                                                                                                                                                                                                       |
| ------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Zoom toolbar button            | Top-right of header cycles 1→2→3→4→3→2→1 with icon matching level (ViewQuilt→ViewList→ViewAgenda→ViewStream). Persists across app restart via `DashboardZoomPrefs` SharedPreferences.                                                                                                                       |
| Pinch-to-zoom                  | Pinch on home LazyColumn crosses level thresholds (`pinchAccumulator ± 0.4 → 1 level`), emits haptic on transition, does not steal single-finger vertical scroll.                                                                                                                                           |
| Zoom 1 (scan)                  | Title + StatusDot only; no meta/body/chips.                                                                                                                                                                                                                                                                 |
| Zoom 2 (glance)                | + time · server · workspace meta line. Tool-activity label + pulsing dots appear only when `isActive && isToolCallRunning(hydratedItems)` — pure thinking falls through to server metadata.                                                                                                                 |
| Zoom 3 (read)                  | + modelBadgeLine (server icon + server + model + fork/subagent) with trailing inline stats, + user-message quote `>` prefix, + compact tool log (1 row), + response preview capped at 25% screen.                                                                                                           |
| Zoom 4 (deep)                  | Tool log expands to 3 rows; response preview cap rises to 50% screen; preview scroll-anchors to bottom when overflowing.                                                                                                                                                                                    |
| Response preview crossfade     | New assistant-block id flip triggers Crossfade on the preview; preserved on empty new-turn assistant items via `displayedAssistantMessage` walking back to last non-empty.                                                                                                                                  |
| TurnStopwatchChip              | Live 1Hz tick while turn active (end=null) via `produceState` + `delay(1000)`; static elapsed when ended. Format `<60s → "Xs"`, `<3600s → "Xm" or "XmYs"`.                                                                                                                                                  |
| Tool log grouping              | Consecutive exploration commands (read/search/listFiles `HydratedCommandActionKind`) collapse into `⌕ Explored N files, M searches, K listings` summary row; other tool kinds render as single-line rows with `toolIconForName` glyph.                                                                      |
| inlineStats chips              | Turn count, tool count, diff `+N/-N`, TurnStopwatchChip, token % (warning tint ≥80%). Left text truncates first; chips stay pinned.                                                                                                                                                                         |
| recentUserMessage              | `>` chip prefix + FormattedText at `RemoraFont.conversationBodyPointSize × textScale`. Only shown when message exists and differs from title.                                                                                                                                                               |
| StatusDot shimmer              | Active state gets both the 800ms alpha pulse AND a 2s linear-gradient sweep overlay.                                                                                                                                                                                                                        |
| Home hydration                 | Home list calls `appModel.externalResumeThread(session.key)` — not `client.readThread` — so the server attaches a live listener and cards update without opening the thread.                                                                                                                                |
| Swipe reply                    | Android: right-swipe on a home row reveals the reply affordance (`SessionReplySwipe` via `SwipeableRow.leadingAction`), left-swipe reveals hide (`trailingAction`). iOS: the equivalent lives in the UIKit `HomeSessionsScrollView` (`Views/HomeSessionsScrollView.swift`), whose row `UILongPressGestureRecognizer` drives the same two affordances through `Callbacks.onReply` / `Callbacks.onHide` past a 120pt commit threshold. Both platforms: past the commit threshold reply opens the quick-reply modal, and the send path resumes the thread before `startTurn` to avoid "thread cannot be found" on cold launches. |
| SavedProjectStore              | Last-selected server + project persist across app restart via Rust `preferencesSetHomeSelection` / `HomeSelection`. Wired through `RemoraApp.kt`.                                                                                                                                                           |
| StreamingMarkdownView bodySize | Optional `bodySize` parameter thread through to TextView font size; opt-in by response preview and by direct consumers that need parametric sizing.                                                                                                                                                         |

## Tool Call Card Parity Matrix (iOS + Android)

Renderer contract for this release:

- default collapsed for tool cards, except `failed` cards (default expanded)
- header order: icon, summary/title, spacer, status chip, optional duration chip, chevron
- section order: metadata KV, payload sections (`Command/Arguments/Result/Output/Action`), auxiliary sections (`Prompt/Targets/Progress`)
- parse miss fallback: legacy markdown rendering unchanged

| Tool kind         | Summary rule                                             | Status chip                                   | Expected sections                                             |
| ----------------- | -------------------------------------------------------- | --------------------------------------------- | ------------------------------------------------------------- |
| Command Execution | stripped command + status/duration suffix                | `inProgress`/`completed`/`failed`/`unknown`   | Metadata, Command, Output (if present), Progress (if present) |
| Command Output    | output label fallback (`Command Output`) when no command | usually `unknown`                             | Output text/code                                              |
| File Change       | first basename + `+N files`                              | normalized from `Status:`                     | Metadata, repeated `Change N` metadata + diff/text content    |
| File Diff         | first path basename when available, else `File Diff`     | usually `unknown`                             | Diff panel                                                    |
| MCP Tool Call     | `Tool:` value + status suffix/check                      | normalized from `Status:`                     | Metadata, Arguments/Result, Error/Progress as available       |
| MCP Tool Progress | tool/status fallback or title                            | usually `unknown` unless merged into MCP call | Progress timeline text                                        |
| Web Search        | `Query:` value                                           | usually `unknown`                             | Metadata, Action JSON                                         |
| Collaboration     | `Tool:` value fallback                                   | normalized from `Status:`                     | Metadata, Prompt text, Targets list                           |
| Image View        | basename from `Path:`                                    | usually `unknown`                             | Metadata (`Path`)                                             |

Status normalization parity:

- `inProgress`, `in progress`, `running`, `pending`, `started` -> in progress (amber)
- `completed`, `complete`, `success`, `ok`, `done` -> completed (green)
- `failed`, `failure`, `error`, `denied`, `cancelled`, `aborted` -> failed (red)
- anything else/missing -> unknown (neutral)

## Saved Apps (Generative UI persistent apps)

Generative UI is permanent (no flag). Local-server threads register `show_widget` / `visualize_read_me`; remote-server threads do not. Saved apps are created automatically whenever a local-server model finalizes a `show_widget` with an `app_id` slug — there is no manual "Save as App" button.

| Area                                      | Check                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| ----------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Bootstrap                                 | `AppClient.setSavedAppsDirectory(MobilePreferencesDirectory.path(context))` is called once in `AppModel.init`, before any thread starts. Without this, the Rust `show_widget` finalize hook is a silent no-op.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| Auto-upsert                               | When the model finalizes a `show_widget` with `app_id = "fitness-tracker"` on a local-server thread, the Rust hook calls `saved_app_upsert(directory, originThreadId, appId, title, html, w, h, schema)` and writes to `{filesDir}/RemoraPreferences/apps/saved_apps.json` + `html/<uuid>.html`. No Kotlin-initiated promote call is needed.                                                                                                                                                                                                                                                                                                                                                                                           |
| Saved-as chip                             | Finalized `WidgetRow` whose `HydratedWidgetData.appId` is non-null renders a compact "Saved as `<slug>`" chip below the WebView (11sp mono, accent slug). Tap resolves `SavedAppsStore.appForSlug(slug, threadId)` to a UUID and pushes `Route.SavedApp`. Chip is absent when `appId == null` or the widget isn't finalized.                                                                                                                                                                                                                                                                                                                                                                                                           |
| Home rows (no takeover)                   | There is no home-row takeover. `HomeDashboardScreen` renders `SessionCanvasRow` for every recent session, including sessions that have saved apps originating from their thread — a saved app never replaces its session's row. Saved apps are reached from the Saved-as chip, the Apps list, or a `Route.SavedApp` deep link. Swipe-to-hide on the session works as normal.                                                                                                                                                                                                                                                                                                                                                           |
| Apps list entry                           | Settings sheet "Apps → Saved Apps" row is always visible (no flag gate). Pushes `Route.Apps`.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| Apps list                                 | `AppsListScreen` renders apps newest-updated-first: monogram tile + title + relative timestamp. Swipe-to-dismiss cascades `savedAppDelete`. Empty state explains that saved apps are created automatically.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| Detail relaunch                           | Tapping a row (or a Saved-as chip) pushes `Route.SavedApp(uuid)`. `SavedAppScreen` calls `savedAppGet(dir, uuid)` on enter, hydrates the WebView with `wrapWidgetHtml(html, AppStateInjection(stateJson, schemaVersion))`, and registers `__RemoraAppBridge` via `addJavascriptInterface`.                                                                                                                                                                                                                                                                                                                                                                                                                     |
| State persistence                         | `window.saveAppState(obj)` flows through the bridge into `SavedAppsStore.saveState`, 250 ms trailing-edge debounced per `appId`, landing in `savedAppSaveState`. `SavedAppException.StateTooLarge` logs + swallows.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| Structured response                       | `window.structuredResponse({prompt, responseFormat})` returns a Promise that resolves with parsed JSON. Routes through `__RemoraAppBridge.structuredResponse(requestId, prompt, schemaJson)` → `AppClient.structuredResponse` on an ephemeral hidden thread (`ThreadStartParams.ephemeral = true`). First call per view session creates the hidden thread; subsequent calls reuse it via `remember(appId) { mutableStateOf<String?>(null) }`. Reply flows back via `webView.evaluateJavascript("window.__resolveStructuredResponse(...)")`. Navigating away + returning resets the cache so a fresh ephemeral thread is created. The hidden thread never appears in the thread list (ephemeral threads are absent from `thread/list`). |
| Cold-launch persistence                   | Increment a counter in a saved app, `am force-stop`, relaunch, reopen the app. `loadAppState()` pulls `window._initialAppState` from the seeded state JSON — count survives.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| Update flow                               | "Update" in the top bar opens `SavedAppUpdateOverlay`. Submit calls `SavedAppsStore.requestUpdate(...)` → `AppClient.updateSavedApp(...)`. WebView dims + shimmer overlay. On success: dismiss + detail re-fetch (state preserved because `replace_html` doesn't touch `state/<id>.json`). Failure: retry inline + toast.                                                                                                                                                                                                                                                                                                                                                                                                              |
| Origin server routing                     | Update RPC prefers `originThreadId`'s server → active thread's server → any local server → any connected. No connected server → clear error message.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| View Conversation                         | Top bar has a chat-bubble icon (`Icons.AutoMirrored.Filled.Chat`) that pushes `Route.Conversation(originThreadKey)`. Only rendered when `originThreadId` still resolves to a `ThreadKey` in the current snapshot — gone otherwise.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| Rename / delete                           | Top bar title tap → rename dialog → `savedAppRename`. Overflow "Delete" → destructive confirmation → `savedAppDelete` → pop back to list.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| Same slug in two threads                  | Model emitting `app_id = "fitness-tracker"` in two different origin threads creates two independent saved apps (distinct UUIDs, separate state files). The Apps list shows both, and each thread's Saved-as chip resolves to its own app.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| Regression: timeline widgets with no slug | A `show_widget` call that omits `app_id` (or is pre-R2) renders with the baseline `wrapWidgetHtml(html)` shell, does not trigger auto-save, and shows no Saved-as chip.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| Regression: thread delete                 | Deleting an `originThreadId` thread does not affect saved apps; the `View Conversation` button becomes hidden for those apps but update/state flows still work.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |

## Timeline WebView shell (SW-A0)

The timeline widget WebView shell (`wrapWidgetHtml` in `ConversationTimeline.kt`) is kept at parity with iOS's `WidgetWebView.buildShellHTML`. The shell is loaded **once** per WebView; subsequent content changes push through `window._setContent(html)` / `window._runScripts()` via `evaluateJavascript`, never a full page reload. This is the foundation for SW-A1 (partial widget-HTML streaming) and the fix for the prior "widgets pop in" behavior.

| Area                                  | Check                                                                                                                                                                                                                                                                                                                                                                                                    |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Shell parity                          | `wrapWidgetHtml` emits the full iOS-parity document: theme vars in `:root`, `@keyframes _fadeIn` + `onNodeAdded` fade-in hook, morphdom CDN (`morphdom@2.7.4/dist/morphdom-umd.min.js`), and the `_morphReady` / `_pending` / `_setContent` / `_runScripts` / `_reportHeight` / `_attachHeightObserver` / `sendPrompt` / `openLink` JS. App-mode injection splices before `window._morphReady = false;`. |
| Bridge                                | JS posts `{_type, ...}` messages through `__postWidgetMessage`, which routes: `saveAppState` → `__RemoraAppBridge`, `height`/`sendPrompt`/`openLink`/`ready` → `__RemoraWidgetBridge`, with the iOS `webkit.messageHandlers.widget` fallback (no-op on Android). Both bridges coexist on the saved-app WebView.                                                                                          |
| Shell loads once                      | `AndroidView.factory` calls `loadDataWithBaseURL(..., wrapWidgetHtml(""), ...)` exactly once. `WebViewClient.onPageFinished` flips a per-WebView `widget_webview_shell_ready` tag to `true` and flushes any buffered HTML through `pushWidgetContent`.                                                                                                                                                   |
| Content push                          | Subsequent HTML changes in `AndroidView.update` call `pushWidgetContent(webView, html, runScripts = isFinalized)`, which runs `webView.evaluateJavascript("window._setContent('${escaped}'); window._runScripts();", null)`. `escapeJsString` matches iOS's `escapeJS` (backslash, single-quote, newline, CR, `</script>` → `<\/script>`).                                                               |
| Pre-ready queue                       | HTML changes that arrive before `onPageFinished` are stored on the WebView via the `widget_webview_pending_html` tag; `onPageFinished` flushes them. No content is dropped.                                                                                                                                                                                                                              |
| Dynamic height                        | `__RemoraWidgetBridge.height(px)` posts the reported height through a main-thread `Handler`, clamped to `[200dp, 720dp]`. Compose's `mutableStateOf<Dp>(initial)` drives the WebView's `.height(widgetHeight)` modifier and animates smoothly as the widget grows/shrinks. Initial seed is the declared `data.height`.                                                                                   |
| sendPrompt                            | A widget button that calls `window.sendPrompt(text)` routes through `__RemoraWidgetBridge.sendPrompt` → `onWidgetPrompt` callback in `WidgetRow` → `ConversationScreen` builds an `AppComposerPayload` and calls `appModel.startTurn(threadKey, payload)` — parity with iOS's `sendWidgetPrompt` which also submits a turn immediately.                                                                  |
| openLink                              | Widget call to `window.openLink(url)` routes through the bridge to an `Intent.ACTION_VIEW` in the host Activity, opening the URL in the default browser.                                                                                                                                                                                                                                                 |
| Save-as-App bubble                    | `show_widget` finalize → auto-save (Rust-side) → Saved-as chip appears under the WebView. Shell lifecycle unchanged.                                                                                                                                                                                                                                                                                     |
| Saved app detail                      | `SavedAppScreen` uses the same shell through `wrapWidgetHtml("", AppStateInjection(...))` loaded once, then pushes `payload.widgetHtml` via `pushWidgetContent`. `loadAppState`/`saveAppState` still work. State persists across cold relaunch.                                                                                                                                                          |
| Regression: finalized timeline widget | An existing finalized `show_widget` renders identically to pre-refactor — fade-in animation, tap routing, state persistence of saved-app mode all preserved.                                                                                                                                                                                                                                             |

## Realtime Voice (WebRTC transport)

Replaces the prior WebSocket + base64-PCM audio pump with a platform-native WebRTC peer connection on both iOS and Android. Upstream `thread/realtime/start` receives a client offer SDP via `AppRealtimeStartTransport.Webrtc`; the app-server responds with an answer SDP via `ThreadRealtimeSdpNotification`. All other realtime notifications (transcripts, item-added, handoff, closed, error) continue over the existing RPC WebSocket — only the audio byte path moved to the peer connection.

| Area                                    | iOS                                                                                                                                                            | Android                                                                                                      |
| --------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| Start request carries Webrtc transport  | `AppStartRealtimeSessionRequest.transport == .webrtc(sdp:)` with a non-empty offer SDP (log at session start)                                                  | Same — `AppRealtimeStartTransport.Webrtc(sdp)`                                                               |
| Answer SDP applied                      | `AppStoreUpdateRecord.realtimeSdp` → `RealtimeWebRtcSession.applyAnswer(_:)` → `setRemoteDescription` succeeds                                                 | `AppStoreUpdateRecord.RealtimeSdp` → `RealtimeWebRtcSession.applyAnswer` → `setRemoteDescription` succeeds   |
| Peer connection reaches connected state | `RTCPeerConnectionState.connected` observed via delegate                                                                                                       | `PeerConnection.IceConnectionState.CONNECTED` observed                                                       |
| Bidirectional audio                     | Assistant voice plays back; mic input produces responses                                                                                                       | Same                                                                                                         |
| Transcript deltas (RPC path)            | `ThreadRealtimeTranscriptDelta`/`Done` notifications still render                                                                                              | Same                                                                                                         |
| Client-controlled handoff during voice  | `HandoffManager` receives `HandoffRequested`, `resolveHandoff` / `finalizeHandoff` round-trip completes                                                        | Same                                                                                                         |
| Dynamic tool call during voice          | Argument deltas stream via RPC `ConversationItemAdded`; tool output returns via `resolveHandoff`                                                               | Same                                                                                                         |
| Session stop                            | `RealtimeWebRtcSession.stop()` closes peer + data channel, deactivates `RTCAudioSession`                                                                       | `stop()` disposes peer, restores audio mode, abandons audio focus                                            |
| Session cycle (start/stop x5)           | No leaked peer connections, microphone releases between sessions                                                                                               | No leaked peer, mic indicator clears between sessions                                                        |
| Known non-blockers                      | Per-frame input/output meter animation no longer drives — requires `RTCRtpReceiver.stats` polling to restore (follow-up)                                       | Same flat meter behavior; speaker toggle currently stubbed to a boolean — follow-up to honor runtime routing |
| Regression: custom AEC path             | Retired — `codex-ios-audio` crate + `AecBridge.swift` / `VoiceSessionAudioCodec.swift` were deleted; libwebrtc AEC3 handles echo cancellation natively         | Retired — `AecBridge.kt` deleted; `JavaAudioDeviceModule` enables the hardware AEC + NS                      |
| Regression: SSH-tunneled codex server   | RPC still flows through SSH; WebRTC peer goes direct to OpenAI edge from device. If client runs in fully air-gapped network, realtime voice will not establish | Same                                                                                                         |
