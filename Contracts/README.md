# Public contracts

`openapi.yaml` is the canonical source for the REST routes, errors and shared JSON payloads.
`websocket.yaml` describes the persistent lifecycles of Session hold, log follow, screen stream and
Network events and the multiplexed `/v0/observations` channel, references the common OpenAPI schemas and specifies the binary `TRS1` envelope.
The current protocol is **0.12** (`ProtocolVersion::CURRENT` in the daemon, `TrailProtocolVersion.current` in the
apps' client; `info.version` 0.12.0 in both contracts). Rotating any device over REST
(`/v0/device-orientation-changes`) and the `orientation` command of the screen stream are the same rotation and
apply to any device, foldable or not.

Local clients can open a trusted build with `POST /v0/instances`, read the collection with
`GET /v0/instances` or the `instances` topic, and close a copy with `POST /v0/instance-discards`
and `Trail-Confirm: true`. Each instance has an explicit temporary ID for Session operations and
Scenarios. Instances never enter device discovery, automatic selection or the remote listener.

The authorized flow is **schema → Rust and Swift**. Domain types do not generate YAML.

- Rust: `rust/crates/trail-api/build.rs` generates the types at build time; `trail-wire` maps them to the daemon's
  domain and `trail-client-models` to what the CLI and the MCP server show.
- Swift: the types (`Components`, `Operations`) are generated once in the `TrailAPITypes` target
  (`accessModifier: package`); `TrailClient` generates only the client, with `additionalImports: [TrailAPITypes]` and
  `internal` access; `TrailCoreAPI` generates its own types and client (`package` access). The bindings come from the
  `OpenAPIGenerator` plugin (SwiftPM) at build time, and `TrailClient` maps them explicitly to its models.

Nothing generated is committed. The Swift plugin writes to `.build/plugins/` on every build, from `openapi.yaml` +
`openapi-generator-config.yaml` in each of the three targets (the canonical YAML stays in `Contracts/openapi.yaml`, with
a symlink in the target). These input files must stay non-excluded so the plugin finds them in `target.sourceFiles`. A
normal build may report them as `unhandled` entries; that is cosmetic. To inspect the generated Swift by hand:

```sh
swift package --allow-writing-to-package-directory generate-code-from-openapi --target TrailAPITypes
```

`skill-commands.md` is the CLI command of each MCP tool as `trail guide commands` writes it.

`daemon-registry.schema.json` is the standalone contract for local discovery between client and
daemon. It is not a REST API and is therefore not part of the OpenAPI.

`fixtures/` holds versioned golden examples. They are not operational state. `platforms/` reserves
platform contracts that are not materialized yet.

Protocol:

- `/v0` pins the public major;
- `X-Trail-Protocol-Version` carries `major.minor` on every connection, and the daemon answers in the version
  the connection asked for: response header, `metadata`, channel events and errors;
- on one Mac, client and daemon only speak the same version: any other fails closed with `protocol_mismatch`.
  For automatic replacement, `POST /v0/daemon/retire` asks the local daemon to stop only when idle.
  A busy daemon keeps serving and reports `daemon_unavailable` with reason `daemon_busy`. An open app
  instance counts as busy, because stopping the daemon deletes its data.
  A daemon older than 0.7 has no such route: the client reads its sessions and platform setup, and uses the
  explicit stop only when no client, claim, device in use or download holds it. A refusal, or activity that
  cannot be read, never authorizes a forced stop.
  An explicit stop uses `POST /v0/daemon/shutdown` with `X-Trail-Shutdown-Intent: stop`.
  Older clients used the same route for replacement. Without the header, shutdown also checks for active work.
  A confirmation for a device operation never counts as an instruction to stop the daemon.
- Trail Mobile may be older than the Mac. The remote listener speaks every version from
  `ProtocolVersion::MINIMUM` (**0.5**) to the current one; outside it, `protocol_mismatch` carries `requested`,
  `supported` (the newest) and `minimum`. See [Compatibility with Trail Mobile](#compatibility-with-trail-mobile);
- product and protocol versions only go up;
- `/v0/device-presentations` opens Xcode 26's `Simulator.app`, never implicitly. Trail does not open
  Device Hub, because attaching it disconnects the device's HID surface and Trail's own mirror
  is already how you look at a device;
- platform without a toolchain: `notConfigured` in `AdapterHealth`/`HostReadinessStatus`,
  `HostReadinessResponse.configurationRequired` and `DeviceListResponse.notConfigured`;
- `/v0/device-sound-outputs` (read) and `/v0/device-sound-output-changes`: where a device plays on
  the Mac (a physical iPhone or iPad only while its sound comes over USB with its screen). Any client chooses the output and whether agents are heard; muting during an agent's use lasts as long as that use;
- `/v0/device-folds` (fold read) and `/v0/device-fold-changes` (explicit change of
  posture, pose or angle, never implicit): the state carries `pose` and `orientation`, the request
  accepts `pose`, `unfolded` = 180°, and a wait that does not arrive fails with `timeout`;
  `ScreenGeometry.display` carries panel, posture and rotation of the native buffer;
- `DeviceFrameDescriptor.sessionId`/`generation` are optional: absent when the
  daemon returns the portrait frame of the device type/AVD without a Session (device off, starting or
  still without a Session); present on the live frame (real rotation);
- WebSocket events carry their own version and per-connection sequence;
- network capture is traffic (Capture is only gallery image/video):
  routes `/v0/network-traffic`, `/v0/network-traffic-states`, `/v0/network-traffic-stops`, field
  `trafficId`, state `intercepting`, header `X-Trail-Traffic-ID` and reason `trafficStopped` on the
  events WebSocket. The `captureId` key
  remains only in the handshake with the dylib injected into iOS (internal guest protocol).
  From protocol 0.11, an explicit start can inspect HTTP traffic from a running debuggable Android
  app (source `debug`). An automatic start sends `javascriptOnly: true` to require Metro and avoid
  attaching a debugger or configuring a proxy. On physical iOS devices, an
  explicit start reads the HTTP requests iOS records for an app signed for development (source `debug`, mechanism
  `ios-http-archive`). Trail asks iOS to record that app only and discards the requests of other apps before they are
  saved, shown or logged; every client says so before the start. A stop that the device did not confirm ends with reason
  `ios_http_cleanup_pending` and is repeated when the device is back. A device that can’t record returns
  `ios_http_unavailable` instead of configuring a proxy;
- a Capture is a `.trailcapture` package (format v1):
  ULID id, `name` without a date, readable device/app, `thumbnail`/`previewLook`; video without `sessionId`/
  `generation` and `stoppedAt` → `endedAt`; error `unsupported_capture_format` for a package of a newer format;
- a package can also be addressed by path: `/v0/captures/read` and `/v0/capture-exports` accept `captureId`
  or `path` (exactly one), `/v0/capture-imports` copies a package into the gallery keeping the id;
- `Capture.frame` (2D frame stored in the package: geometry + one PNG per layer), so the client
  can draw the frame without the device;
- `/v0/device-preparations` (`prepareDevice`, local only) uses Xcode on request to mount the developer disk image on a connected iPhone, renews its Session and signals `hostReadiness`.
- `/v0/device-restarts` (`restartDevice`): retires the Session like stop and
  restarts the device (Android: guest `adb reboot` in the same emulator process; iOS: shutdown +
  boot). A device that is off is only turned on (`wasStopped`). Never unlocks the screen;
- `SessionProbeResponse.deviceLock` (`locked`/`unlocking`/`unlocked`, absent when the
  platform has no lock that holds the Session). An Android with a lock screen publishes the Session
  without the Runner: stream, screenshot and input (touch/text/keys through the Emulator's gRPC) work so the user
  can unlock; whatever needs the Runner fails with `device_not_ready` + `reason=device_locked`. Trail
  never unlocks on its own;
- `CameraDescription.fitSources`: the sources whose `fit` (contain/cover) changes what the
  app sees. Android: image and video (Trail composes the file onto the emulator canvas); the webcam is
  left out because the emulator crops the Mac camera by itself and the runtime reports `cover`.
- `CameraSource.mirror` (optional) and `CameraDescription.mirrorSources`: horizontal mirroring, like a selfie
  camera. Absent = default for the kind (webcam on; image and video off). Android: no source
  mirrors (`mirrorSources` empty) and the runtime reports `mirror` false.
- `CameraRuntimeSnapshot.captureState` (`waiting`/`streaming`/`closed`, optional): on the iOS Simulator,
  tells whether the target app has an open capture session; the live producer (webcam/video) only runs in
  `streaming` (the Mac camera light only turns on when the app uses the camera). Absent when the
  platform does not observe the app's capture sessions (e.g. Android Emulator).
- the `/v0/accessibility-settings` catalog is the device's PLATFORM catalog: only the
  settings it has, in canonical order (Android does not list `reduce-transparency` or
  `button-shapes`; iOS does not list `display-size`). Keys `invert-colors` (Android: color
  inversion; iOS: Smart Invert) and `display-size` (Android only: density in dpi, `wm density`). The values
  are the platform's own steps, raw: iOS text size `XS`…`XXXL`, `AX1`…`AX5`; Android
  `0.85x`…`2x` (`font_scale`), and the current value is added to the steps when it falls between them (`1.6x`). Restore
  accepts the full snapshot of the device's catalog (1–10 items).
- `/v0/protected-screens` (`getProtectedScreen`): the screen the guest keeps out of
  every capture (Android `FLAG_SECURE`), which the stream and screenshot show as black. `kind`
  `lockScreen` (PIN/password/pattern bouncer, with `credential`), `biometricPrompt` (fingerprint
  sheet) or `application` (secure app window, with `packageName`). Absent = nothing protected;
  always absent on the iOS Simulator. Read on the host via ADB, it answers with the device locked;
- simulator profiles (`/v0/simulator-profile-catalogs`, `/v0/simulator-profiles`,
  `/v0/simulator-profile-changes`, `/v0/simulator-profile-measurements`) and the error
  `simulator_feature_disabled` (409): an action that needs a service the lean simulator profile
  turned off does NOT run, and the error carries the feature, the labels and the remediation. No presets: a
  lean device has everything off except what the person turned on; the wallpaper gallery goes
  with the `wallpaper` feature, and removing the Apple widgets is an explicit choice. Trail
  never turns anything back on by itself;
- `/v0/device-takeovers` (`takeOverDevice`) and the error `device_in_use` (409): every
  Trail on a Mac sees the same devices, but only one drives each device. While another Trail (another
  build, worktree or data folder) has a session on it, opening a session answers `device_in_use` with who
  holds it (`holderDataHome`, `holderProcessId`, `holderSince`, `holderExecutable`, `holderBuild`).
  `takeOverDevice` asks the other Trail to end its session and release the device, and reserves it for this
  daemon. Only at the user's request; Trail never takes a device from another Trail by itself;
- `DevicePose`: the pose is the shape
  of the fold (angle + lit panel), and the physical orientation says how the device is held. `pose` in the
  state ignores orientation; only `tent` and `laptop` rotate the device to theirs (`landscapeLeft`)
  when the request carries no `orientation`; `closed`, `book`, `open`, posture and angle leave the
  device as it is. A change whose
  panel lights up right after the wait timeout (up to 3 reads, 700 ms) completes in the runtime, the same
  for CLI, MCP and desktop;
- `DeviceDescriptor.hardwareModel` (iOS Simulator device type, `hw.device.name` of the
  AVD; the client picks artwork/3D model by it, never by name), `DeviceFoldState.supportedPoses`
  (required: the poses the device can reach, in `DevicePose` order; the Pixel Fold has no `tent`,
  rejected with `pose_unreachable`) and `Capture.hardwareModel` (the 3D model the Capture's foldable is
  drawn on);
- `errorDetails` (optional) on both `stream.error` events of `/v0/screen-streams`: the same
  details a REST error carries (allowed keys only), so the client can act on the cause — for example
  `reason=emulator_control_token_unavailable` (Emulator opened outside Trail → "Reopen through Trail").

- `ProtectedScreenResponse.captureShowsProtectedScreens` (optional): the stream and
  screenshots of this device show protected screens anyway (Android Emulator, through the
  host's own composition, gRPC), so the client draws nothing in their place; the screen is still reported because the device
  asks for the credential. Absent (= false) otherwise.
- `heading`, `checkable` and `checked` (optional) on `AccessibilityNode` and
  `PerceptionElement`: absent = not observed, `false` only when observed, `checked` only on a
  `checkable` node. They stay out of `stableId`, the snapshot fingerprint and identity. iOS: `AXTraits` bits
  `header` (1<<16) and `toggleButton` (1<<53), role `AXHeading`, `AXValue` 0/1 of the
  switch; iOS Perception (host AX tree) does not observe them (always absent). Android: `isHeading` (API
  28+), `isCheckable`, `isChecked`.
- the element action `fill` (`ElementFillAction`, kind `fill`): replaces the whole
  value of the field, empty `text` clears; `type` still only appends. The receipt echoes the field
  afterwards in `ActionReceipt.typedField` and never compares it with `text` (an input mask may format
  it; judging is the caller's). The action is never resent; `action_outcome_unknown` keeps its meaning. `textUTF8ByteCount` accepts 0
  (clear only). The Android Runner's private protocol has the `fill` kind.
  On iOS, text the US keyboard cannot type (emoji, symbols outside the
  layout; Latin accents are typed by dead key) is refused before touching the field with
  `input_unsupported`, `reason=untypeable_character` and the details `unsupportedCharacter` /
  `characterOffset` (in characters);
- iOS perception from a single source: `ElementQuery.label` (exact label, never the
  value) and all query fields combinable (logical AND; a repeated id narrows by `label`/`value`/`role`,
  then `index` in document order); `PerceptionSnapshot.keyboardVisible`.
  `target_not_actionable` carries `reason` (`disabled`, `offscreen` with `x`/`y`,
  `no_activation_point`, `covered` with `cause`/`coveringElementId`). On iOS, Perception and the input
  target come from the host's accessibility tree, not from the Runner.
- `agent` projection only: `PerceptionElement.clippedFields`
  (text fields clipped for display at 80 characters ending in `…`; an identifier is never
  clipped; the query matches the full text or exactly the clipped form) and
  `PerceptionSnapshotResponse.offscreen` (per-side hint, `above|below|left|right`, with `count` and up to 5
  texts: content whose center is outside the viewport ±1% — never becomes an element or a target). And
  `ActionReceipt.typedField` (`value`, `secure`, `clipped`): the field after an element `type` or `fill`, read
  from the completion's `terminalSnapshot`, with no extra read; a secure field is never echoed. `PerceptionSnapshotResponse.readiness` (`ready|loading|blank|transitioning`): `settled` only
  closes with `ready`; at the cap, `timedOut` with that screen in `terminalSnapshot`; `change` ignores it.
  Fixes that apply to all projections: `truncated` only when a limit cut something
  (`truncationReason` = `source:<reason>`, `element_budget`, `byte_budget`; filtering scaffolding or
  off-screen content does not truncate); `checked` enters the snapshot fingerprint; `keyboardVisible` in the `agent` projection (keyboard
  keys never become elements; the keyboard counts as open only with part of it on screen; Android reads it from the input
  method window);
  a snapshot of an app in `background`/`not-running` is refused with `application_not_foreground`/`application_not_running`
  and detail `presence` (applies to all, existing codes); a `settled` wait without
  `baseline`/`visualBaseline` ends with the screen quiet over the window since the start (`changed: false`);
- the element wait and tolerant lookup. `POST /v0/synchronization-waits` accepts
  `policy.mode = element` with `element` (`ElementWaitCondition`: `query` = the input's `ElementQuery`,
  `until` = `appears|disappears|actionable|hasText`, `text` only with `hasText`);
  `applicationId` required, no `baseline`/`visualBaseline`, semantic signal.
  The element is read in Perception with the same `ElementQueryResolver` as tap (on iOS Perception is already
  the host AX tree); "covered" = the tap's tree rule + the platform hit-test. Response: `SynchronizationResult.mode = element`, `terminal` =
  `satisfied|timedOut|failed` (new `satisfied`), `element` (`ElementWaitOutcome`: `state` = last
  state seen `notFound|ambiguous|offscreen|disabled|moving|covered|textMismatch|present|actionable`,
  `matchedBy`, `textMatchedBy`, `candidateCount`, `element`, `coveredBy`) and `terminalSnapshot` (the last read). An ambiguous query fails
  immediately (`failed`, `target_ambiguous`), like tap; `disappears` treats ambiguous as present.
  `InputResolution.matchedBy` = `exact|tolerant`: tolerant lookup (trim + NFC + case-insensitive,
  text fields only, never an identifier) runs when the exact one finds nothing and is only accepted with one
  candidate (otherwise `target_ambiguous` with detail `matchedBy=tolerant`).
  Input with `completion.mode = element` = `invalid_argument`;
- `POST /v0/full-page-screenshots` scrolls a vertical container, joins verified overlaps into a PNG and leaves
  the screen where capture stops. The response reports the page count and stop reason. Closing the request
  cancels capture. Scrolling can load content, send analytics or mark items as seen.
- scrolling to an element. `POST /v0/scrolls` (`scrollUntil`): `until` =
  `ElementWaitCondition` (`appears|actionable|hasText`; `disappears` = `invalid_argument`); without `until`
  it scrolls one page; `direction` = `auto|up|down|left|right` (where the content advances); `within` =
  the container's `ElementQuery`; `maxSwipes` 1…50 (10); `timeoutMs` 1…60000 (30000). Response: `scroll`
  (`ScrollOutcome`: `swipes`, `direction`, `containerId`, `reachedEnd`), `element` (`ElementWaitOutcome`) and
  `terminalSnapshot`. Errors with `swipes`/`direction` in the details: `target_not_found` (`reason` =
  `end_of_list|max_swipes|text_mismatch`), `target_not_actionable` (`covered|disabled`), `target_ambiguous`,
  the new code `scroll_container_not_found` (404) and `timeout`. `InputActionRequest.scrollIntoView` (element
  actions only) runs the same scroll first and the receipt gains `scroll`. `PerceptionElement` gains
  `scrollable`, `canScrollForward`, `canScrollBackward` (optional, outside `stableId` and the fingerprint;
  `canScroll*` Android only). The Android Runner's private protocol carries the scroll fields on the node.
- the accessibility tree (`POST /v0/accessibility-trees`) uses the generic canonical
  format: request
  `AccessibilityTreeRequest` with `detail` (`standard` default | `full`) and `applicationId` (filter by
  bundle/package); nested response `elements[].children`, `frame` normalized to the viewport (4 decimals),
  canonical `role` (`AccessibilityElementRole`), a single `traits` list (Apple names + `heading`,
  `checkable`, `disabled`, `secure`, `editing`; Android mapped) with `observedTraits` at the top,
  `readingOrder` (the screen reader's linear order), `applicationId` per element only when it differs from the
  top, `coveredBy` (control drawn over the activation point; the touch's `covered` rule), in
  `standard` only what is on screen (a branch entirely outside the viewport is dropped, counted in `offscreenElements`), `nativeRole` and `geometry` only in `full`, `collapsedElements`, `filter`, `truncation`.
  Hit-testing uses the node (`AccessibilityNode`). The Android Runner's private protocol carries `className`,
  `packageName`, `applicationID` and `truncationReason`;
- there is no dedicated alert feature (a system overlay is a regular node;
  no `trail alert` in the CLI and no alert tool in MCP). Permission dialog,
  SpringBoard alert and Android framework dialog appear in the snapshot and the tree as
  regular elements under the `window` with `systemOwner` (on iOS the root of the SpringBoard tree in front of the app
  becomes that `window`; the `agent` projection keeps the window and the compact text shows it as
  `window [system <owner>]`); the agent acts on them by `accessibilityIdentifier` or text, with the same resolver
  as input. A target behind the system surface fails with `system_overlay_present` (409, details
  `snapshotId` and `systemOwner`): the code only says the target is behind it;
- filters and dismissal of the device in `POST /v0/network-flow-queries`: `host` (case-insensitive
  substring of the URL host), `method` (exact, case-insensitive), `status` (code `404` or
  class `4xx`; a flow without a response never matches) and `route` (case-sensitive substring of the path). All
  the ones given must match; they only apply in `list` and the daemon filters the whole ring before `limit` keeps the
  most recent. `deviceId` is optional: the traffic id identifies the device and the daemon resolves it
  (`device_ambiguous` if two devices retain the same id). CLI `trail network flows --host/--method/--status/
  --route`, MCP `trail_network_flows` with the same fields. The body (`trail network body`/`trail_network_export`)
  now decodes `Content-Encoding` gzip/deflate/br on the client (`--raw`/`raw` keeps the captured bytes);
  the wire of `/v0/network-body-reads` does not change;
- the `systemOverlay` state on `ElementWaitState` and `systemOwner` on `ElementWaitOutcome`: an
  element wait (`trail wait element`, `trail_wait`, the scroll's `element`) that finds nothing with a
  system surface (window with `systemOwner`) over the app says `systemOverlay` + `systemOwner`
  (not `notFound`), the same structural rule as the touch's `system_overlay_present`. The wait
  continues until the deadline (the user may answer the dialog) and ends `timedOut` with that state;
- the error code `application_crashed`: an action or wait whose target app died from a
  crash (or was already dead from an earlier crash) returns this code with `crashId`, `kind`,
  `completeness` and the summary in the `details`. The crash collection routes: `POST /v0/crashes/query`
  (`listCrashes`, summary, only user apps unless `includeSystem`), `POST /v0/crashes/read`
  (`readCrash`, `detail` summary|full, `waitMilliseconds` ≤ 30000 for the system report),
  `POST /v0/crash-exports` (`exportCrash`, `crash.json` + raw copies in a folder) and
  `POST /v0/crash-deletions` (`deleteCrashes`, ids or filter). Each crash created or changed
  (`change` created|updated + `CrashSummary`), without coalescing, arrives on the `crashes` topic of
  `/v0/observations`. Also the error code
  `application_not_responding` (Android declared an ANR of the target app during the action or wait; the
  process is still alive), with the ANR's `crashId` in the `details`;
- the app inventory: `POST /v0/applications/details` (`getApplicationDetails`:
  installed/updated at, minimum OS, build type (`buildType` debug|profile|release; profile on Android only), declared URL schemes and domains,
  app size and, with `includeDataSize`, data size, on iOS also the data folder on the Mac, and
  `pushUnavailableReason` from protocol 0.11 when the app cannot receive a simulated push),
  `POST /v0/applications/exports` (`exportApplication`: `.app` on iOS, base APK + splits on Android,
  into a folder on the Mac, without overwriting) and the `clear_data` operation in `performApplicationOperation`
  (terminates and erases the data; the app stays installed and closed).
- `stream.touch` on `/v0/screen-streams`: every touch dispatched on the device by anyone who is not
  the stream's own lease (CLI, MCP, REST, script, another mirror's pointer) reaches every open
  mirror of the device live. Either an action with the full path (`tap`, `doubleTap`, `longPress`, `swipe`,
  `drag`; the element action goes out with the resolved point, after dispatch) or a pointer phase from
  another mirror (`kind: pointer` + `phase`). `driver` `human` (desktop) or `agent`. Best effort, a
  bounded per-mirror queue that drops the oldest, without delaying input; `trail stream` prints the touches;
- the screen reader: `ScreenReaderState` (`enabled`, `reader`: `voiceOver` |
  `talkBack`) in `ActionReceipt.screenReader` and `ScrollResponse.screenReader`; `expectScreenReader` (`on` | `off`)
  optional in `InputActionRequest` and `ScrollRequest`, checked before any effect; error code
  `screen_reader_state_mismatch` (409, details `expected`, `actual`, `reader`); `screenReader` in
  `ToolCapabilityId`. Trail never turns the reader on or off by itself.
- the `/v0/observations` channel (`websocket.yaml`): one connection with several subscriptions by topic (`devices`, `sessions`, `applicationContext`, `crashes`), `observe.welcome` right after the upgrade, latest-only state with `revision`, flow with `offset` and `observe.dropped`, resume by `epoch` + position (`unchanged`, replay or `resync`), a subscription error without closing the connection and without a per-connection `sequence`. A per-device topic accepts in `deviceId` the canonical id as is (the device may be off) or any selector of the REST routes (name, reference, `@started`), resolved before sharing the observation; a selector that does not resolve ends only that subscription with the resolver's error. `DeviceDescriptor.holder` says which other Trail on this Mac holds the device, in `GET /v0/devices` and in the `devices` topic.
- device frame diagnosis and repair: `POST /v0/device-frame-diagnoses`
  (`diagnoseDeviceFrame`: why the device has or lacks a frame, host metadata only, no Session) and
  `POST /v0/device-frame-repairs` (`repairDeviceFrame`: on Android it rewrites the AVD's `config.ini`
  `skin.*` lines with a backup alongside, for the Emulator's own window; it only writes with
  `confirm: true`, otherwise it returns the plan). Trail's mirror does not depend on the repair: with no skin
  declared (or with the declared one missing from the Mac) it uses `<sdk>/skins/<hw.device.name>` by itself. The
  doctor probe gains `shellFrameAdvisories` (a warning per device without a frame; never changes `status`).
  Without a local skin, the Android Studio artwork comes from AOSP (pinned, with a hash) into Trail's data
  folder; the frame request never waits for that download (it answers without a frame and starts it), and the
  `deviceArt` topic of `/v0/observations` (global, state: downloaded `profiles`) signals when the artwork arrives,
  so the client resolves the foldable's frame and 3D again.

- physical device: namespaces `ios-device:<UDID>` and `android-device:<ro.serialno>`,
  `DeviceEnvironment.physical` and `DeviceDescriptor.physicalConnection` (`transports` USB/network,
  `activeTransport`, `hardwareModel`; present exactly on a physical device). A physical device that is not ready comes
  `unavailable` with a stable diagnostic (`device_untrusted`, `developer_mode_disabled`,
  `ddi_missing`, `os_version_unsupported`, `blocked_by_oem`, `requires_unlock`); only devices
  present are listed; Trail never turns a physical device on, off or erases it. The stream gains codec `hevc` (opened event and byte `2` of `TRS1`, length-prefixed
  framing with hvcC in the configuration chunk) — the Swift client refuses HEVC
  (`media_profile`);
- `HostReadinessResponse.pollExceptions`: the `/v0/observations` topics that still
  read on a timer because the platform has no event (Metro startup, Mac camera grant in Settings,
  Android stuck without a Runner, Android MMKV content written by mmap), each with a stable `code`, `topics`, `platforms`, `intervalMilliseconds` and
  `reason`. Informational: does not change `canUseTrail`.
- `TRS1` flag `0x02` with bits 2–3: each epoch declares the interface rotation on the
  panel (`contentRotation`), the same one the frames were straightened with, so the client rotates the
  frame together with the epoch that carries it.
- `ScreenGeometry.cornerRadii` (`topLeft`/`topRight`/`bottomRight`/`bottomLeft`, upright viewport
  pixels): the display's official corner radii, so a frameless mirror clips with the
  real radius. Optional; absent when the platform does not report it (today: physical Android and Emulator API 31+
  with rounded corners). No new field on the stream;
- the device rotation lock ("Auto-rotate"): `/v0/device-rotation-locks` (read) and
  `/v0/device-rotation-lock-changes` (`automatic: true` gives rotation back to the sensor and clears the restore owed to the
  user; `false` locks at the current rotation, with a journal), plus the `rotationLock` topic of `/v0/observations`. Only physical
  Android has the lock; simulator, emulator and iPhone fail `capability_unavailable` (topic `unavailable`). The Android
  Runner pushes the change through `runner.settings.changed` (keys `accelerometer_rotation` and `user_rotation`).
  Rotating the device (`/v0/device-orientation-changes`) still locks rotation;
- pairing and Wi‑Fi connection of physical Android (host-level, no Session): `/v0/physical-device-pairings`
  (QR or code; `code` is `writeOnly` and `qrPayload` only returns to the client that draws the QR while `waitingForScan`),
  `/v0/physical-device-pairing-reads`, `/v0/physical-device-pairing-cancellations`, `/v0/physical-device-connections` and
  `/v0/physical-device-disconnections` (address `IPv4:port` or `[IPv6]:port`, or `deviceId` for all the device's Wi-Fi routes) and `/v0/device-wifi-connections` ("Use over
  Wi‑Fi": turns on wireless debugging over the cable and waits for the network route), plus the global topic `devicePairings` (state of the
  attempts, never code or payload). The global state topic `adbLocalNetworkBlocked` publishes a boolean
  based on ADB evidence, with a snapshot on subscribe and updates by signal. `false` includes the absence of
  evidence of blocking. The global topic `adbServerRestartOffered` publishes `true` when there is a block and the
  adb server was not started by this Trail (restarting through Trail fixes it), from the same signals. Route failure from missing macOS Local Network access: `device_not_ready` with the
  detail `diagnostic=adb_local_network_denied`;
- the error `confirmation_required` (409: the
  operation needs the person's confirmation and did not run; details `effect`, `scope`, `summary`) and, in
  `ApplicationDetailsResponse`, `dataAccess` (`full`/`documents`/`none`) and `distribution`
  (`development`/`adHoc`/`enterprise`/`store`/`system`/`unknown`), both optional. New diagnostic codes
  for physical devices (`SafeDiagnostic.code`): `requires_dev_signed_app`, `signature_invalid_for_udid`,
  `profile_expiring`, `profile_expired`, `simulator_build`, `store_build`, `requires_local_artifact`;
- `/v0/accessibility-service-restarts`: restarts the
  accessibility service that went silent (`axauditd` on a physical iPhone) after the Session confirmation
  (`Trail-Confirm: true`; without it `confirmation_required` and nothing is killed). Response `recovered` + `elapsedMilliseconds`.
  Any other device fails `capability_unavailable`.
- known devices: a remembered physical device never disappears from the list:
  `DeviceDescriptor` gains `presence` (`connected`/`disconnected`, physical only), `known`, `lastSeenMilliseconds`,
  `lastTransport` and `displayState` (`starting`/`stopping`/`off`/`disconnected`/`inUseByOtherTrail`/`needsAttention`/
  `connected`/`on`, derived once in the daemon). A disconnected physical device comes `unavailable` + diagnostic
  `device_disconnected` and without `physicalConnection` (which now exists only while the device is connected); `/v0/device-forgettings` (`forgetDevice`) forgets a remembered physical device: virtual →
  `invalid_argument`, a Session of this daemon on it → new error `device_in_use_by_this_trail` (409). A device operation
  (start/stop/Session…) on a disconnected physical device fails `device_not_ready` with `reason=disconnected`;
- the device usage axis: `DeviceDescriptor.usage` (`state` `free`/`opening`/
  `inUse`/`reconnecting`/`failed`, `requested`, `activeOperations`, `failureCode?`, `clients` = the `deviceDrivers`' `ClientAuthor`
  with a 15 s grace period) and four new `displayState` values (`opening`, `inUse`, `reconnecting`, `failed`). `POST /v0/device-uses` (`useDevice`) requests use of a connected physical device and answers `inUse` or `failed`
  (60 s: `device_not_ready` `reason=use_pending`, the request stays; disconnected: `reason=disconnected`; another Trail: `device_in_use`;
  virtual: `invalid_argument`). `POST /v0/device-use-releases` (`releaseDevice`) stops the use (accepts a disconnected device; the leases
  of other clients end with `device_not_ready` `reason=use_stopped`) and returns `released`. On a physical device nobody asked
  to use, the apps (`desktop`, `remote`) and the daemon's own readings (observation topics, crash capture) open no Session: they
  read through one a `cli` or `mcp` command already opened, or get `device_not_ready` `reason=not_in_use` (retryable; another
  Trail: `device_in_use`), and never keep it from retiring. A topic with an unavailable reading reads again once a command or a
  use request opens the device; `applicationContext` ends with the error, and its observer subscribes again. `GET /v0/physical-device-preferences`
  and `POST /v0/physical-device-preference-changes` read and change `turnOnWirelessWhenPlugged` (default off); the global topic
  `physicalDevicePreferences` pushes the current value and every change. `forgetDevice` refuses a device with a use request; `POST /v0/device-deletions` (`deleteDevice`) shuts down and erases a virtual device (physical → `invalid_argument`, another Trail → `device_in_use`, agent/CLI operation in progress → `device_in_use_by_this_trail`); the device list of `/v0/observations` pushes the result;
- the web mirror: `GET /v0/web-mirror` (`getWebMirror`) and `POST /v0/web-mirror-changes` (`changeWebMirror`,
  `{enabled}`): the mirror page the daemon serves to browsers on this computer, at `http://127.0.0.1:7413/` (the next
  free port when another process holds it; the port is kept). Off by default. CLI `trail web start|status|stop`, MCP
  `get_web`/`set_web`; each change goes out on the global `webMirror` topic of `/v0/observations`. Its listener binds
  `127.0.0.1` only and has its own policy: the exact `Host`; the page's own `Origin` on every `POST` and WebSocket
  upgrade; no bearer token; and only the operations, channels and topics the mirror uses. A browser cannot send
  Trail's headers on a WebSocket, so the listener fills in the current protocol version and the client's name. Like the page's own files, and
  not part of this contract, it also serves `GET /captures/<captureId>/<exportId>`: the finished file of an export the
  page asked for, as a browser download;
- the quit settings: `GET /v0/quit-settings` (`getQuitSettings`) and
  `POST /v0/quit-settings-changes` (`changeQuitSettings`, only the fields sent change): `keepInMenuBar`
  (default true: Trail Desktop's Quit, ⌘Q, closes only the Desktop and Trail stays in the menu bar) and
  `devicesOnQuit` (`ask`/`shutDown`/`keepRunning`, what happens to the devices Trail turned on
  when it quits completely). A single document in the daemon (`quit-settings.json` in the data
  folder) for Desktop, CLI (`trail quit-settings`) and MCP (`get_quit_settings`/`set_quit_settings`); each change goes out on the
  global `quitSettings` topic of `/v0/observations`.
- the capture settings: `GET /v0/capture-settings` (`getCaptureSettings`) and
  `POST /v0/capture-settings-changes` (`changeCaptureSettings`, only the fields sent change):
  `recordsDeviceSound` (default false: the video records the device's sound), `soundReminderSuppressed` ("Don't ask
  again" for the silent-video notice) and `systemAudioPermission` (`granted`/`denied`/`notDetermined`, derived).
  Turning on `recordsDeviceSound` is the gesture that triggers the macOS "System Audio Recording" prompt. A single
  document (`capture-settings.json` in the data folder); each change, and each new permission result, goes out on the
  global `captureSettings` topic of `/v0/observations`.
- platform setup: `GET /v0/platform-setup` (`getPlatformSetup`) returns, per platform, `status`,
  `reason` (stable code), `toolchain`, `system`, `device`, the `plan` (steps `download`/`install`/`create_device`
  with bytes and `blockedBy`) and the `job`, plus the free disk space. `POST /v0/platform-setup-jobs`
  (`startPlatformSetup`, `{platform, confirm, build?, model?}`) creates the daemon job, or returns the one already running;
  without `confirm: true` it refuses with `confirmation_required` and the plan in the details, and low disk refuses with
  `capability_unavailable` (`reason=insufficient_disk_space`, `needBytes`, `freeBytes`).
  Set `components: ["app-instance"]` to install only the optional engine. The component's
  `distribution` lists the supported version, download source and size, license id and whether
  Trail manages the installation. Setting up an outdated or damaged copy replaces it. Read the license with `getPlatformSetupLicense` before passing
  its id in `acceptedLicenses`. A managed engine can be removed locally with
  `POST /v0/platform-setup-components/remove` (`removePlatformComponent`, `{platform, component, confirm: true}`).
  Its job has a `remove` step. The engine's job is in `componentJobs` and runs beside the platform's `job`.
  `POST /v0/platform-setup-cancellations` (`cancelPlatformSetup`, `{platform, component?}`) cancels one job and
  `POST /v0/platform-setup-detections` (`detectPlatformSetup`) detects again now. Facts are always
  re-detected; only the job is remembered (`platform-setup/jobs.json`). Each change goes out on the global topic
  `platformSetup` of `/v0/observations` (value = `PlatformSetupResponse`), with no polling.
- the MCP toolsets: `GET /v0/toolsets` (`getToolsets`) and `PUT /v0/toolsets` (`setToolsets`, whole set
  in `enabled`; `basic` is always included; unknown id = 400). A single document in the daemon (`toolsets.json` in the data
  folder) for Desktop (Settings › Agents), CLI (`trail integrations toolsets`) and MCP (`list_toolsets`, and
  `set_toolsets` with `save`); each change goes out on the global `toolsets` topic of `/v0/observations`, which the MCP
  server follows to send `notifications/tools/list_changed`. An MCP session starts with this document and can turn
  toolsets on or off for itself, which never reaches the daemon.
- `RegionalCapabilities.readOnlyFields` (`RegionalField[]`): fields the device shows and Trail does not
  change. A physical iPhone declares `[timeZone]` (iOS 27 accepts the `TimeZone` write over lockdown and ignores it in
  every case) and `supported.timeZones` no longer exists on it. `regional set --time-zone` and `regional auto
  --time-zone` on it are refused before any write (`capability_unavailable`, `reason`
  `ios_device_time_zone_not_settable`), in set and in dry-run.
- `/v0/device-wifi-connections` accepts a physical iPhone/iPad (same route and same types): it turns on, over lockdown
  and the cable, the device's Wi‑Fi switches and returns once they are on (the Wi‑Fi route shows up later in the catalog, with no wait
  on the host). Without a cable it is `device_not_ready` (`wireless_needs_cable`); a device that does not trust the Mac, or is locked, `device_untrusted`
  or `requires_unlock`.
  `PhysicalDeviceConnection.wirelessSetUp` (`boolean`, optional): the Wi‑Fi connection is enabled for
  this Mac. iPhone: the two lockdown switches (`EnableWifiConnections` and `EnableWifiDebugging`) on, read
  over the cable once per plug of a trusted device and again after Trail turns them on (no polling); network-only is `true`;
  a read that fails leaves the field absent. Android: `true` when there is a network route. Arrives on the `devices` topic like
  any field of the record; a client only offers "use over Wi‑Fi" with `false`;
- there is no device credential route: Trail neither types nor remembers the device's PIN/password. Whoever needs to
  cross the lock screen uses regular input (touch, text, key); `ProtectedScreen` and `/v0/protected-screens`
  stay as they are;
- `modelName` on `DeviceDescriptor` (list, `devices` topic, start/stop/restart): the model's marketing
  name ("iPhone 15 Pro", "Pixel 8"), resolved by the daemon at discovery (Simulator device type name, the iPhone's `ProductType`
  through the Mac's model types, the SDK hardware profile for the AVD, `ro.product.marketname`/`ro.product.model`
  on physical Android). Absent when no catalog names the model; the client shows `hardwareModel`, never `name`.

- remote access (Trail Mobile on iPhone and iPad): `getRemoteAccess`,
  `changeRemoteAccess`, `startRemotePairingSession`, `decideRemotePairing` and `revokeRemoteClient` only
  on the local listener; `submitRemotePairing` and `readRemotePairing` only on the remote listener (TLS, with or
  without a client certificate). The remote listener is separate from the local one (which stays loopback only), requires the
  certificate issued at pairing and allows an allowlist of operations; off by default;
- the device 3D model: `/v0/device-models` (`resolveDeviceModel`) returns only the
  content-addressed descriptor (`kind` `foldable3d`, `format` `usdz` or `androidFoldArt`, `sha256`,
  `byteCount` ≤ 64 MiB, `sourceRevision` = origin (Xcode build + relative path, or the AVD skin) +
  mtime, never an absolute path, `variants`);
  `/v0/device-model-assets` (`readDeviceModelAsset`) reads a block of up to 4 MiB (`offset`/`length`) of the
  file the daemon resolved for that `sha256`, with `X-Trail-Asset-SHA256`,
  `X-Trail-Asset-Byte-Count` and `Content-Range`. A device without a hinge → `capability_unavailable` with
  `reason=device_not_foldable`; a foldable without a model on the host → `capability_unavailable` with
  `reason=model_unavailable`; a file that changed since the resolve (mtime/size/inode) →
  `observation_stale` with `reason=asset_changed` (resolve again). The iOS Simulator's iPhone Duo
  has the active Xcode's V68.usdz (`usdz`); an Android Emulator foldable has the AVD skin artwork
  packaged by the daemon (`androidFoldArt`, `AndroidFoldArtPackage`), from which the client builds the model.
  No app reads Xcode or the Android SDK, only the daemon. The remote
  listener (Trail Mobile) allows `getScreenInfo`, `resolveDeviceModel` and `readDeviceModelAsset`. On the remote listener `/v0/observations` only advertises and accepts the topics `devices`, `fold`, `rotationLock`,
  `deviceArt`, `deviceDrivers`, `physicalDevicePreferences` and `scenarioRun`, and the client is always `remote`. A paired
  device follows a Scenario's Run and ends it (`cancelScenarioRun`); it never starts one, reads a file or learns where the
  Run is written (`runDirectory`), and it names the Run by `deviceId` only (`runId` is `forbidden`);
- remote access client certificate renewal:
  `/v0/remote-client-certificate-renewals` (`renewRemoteClientCertificate`), only on the remote listener and only
  for a paired client, no body: returns a new certificate (base64 DER + `expiresAt`) for the same
  key that authenticated the connection. The client certificate is valid for 90 days; the device renews by itself when
  its own is more than 7 days old. A revoked client does not renew (`unauthenticated`); a certificate that is expired or has a
  validity longer than the one issued today does not authenticate, and the device pairs again. `RemoteClient` gains
  `certificateExpiresAt`. The remote listener listens only on private IPv4
  addresses (RFC 1918) of the `en*`/`bridge*` interfaces, one server per address, never on `0.0.0.0`, and
  follows the network; the status `addresses` becomes where it is listening now (empty without a local network);
- nearby pairing requires protocol 0.12 or later and the same `codeProof` in the submission and the ticket.
  Trail Mobile never retries nearby pairing at an older version. Older versions can still connect, pair by QR
  or use links. A client without a certificate uses the remote listener
  to submit its signing request and follow that request through `/v0/remote-nearby-pairing-updates`.
  The Mac draws the six digits and only its approval window shows them. The digits never travel: each side
  proves to the other that it knows them, bound to the Mac's TLS authority, the device's key, the request and
  the attempt. The device trusts the Mac only after checking its proof, and the Mac offers Allow only after
  checking the device's. Every attempt counts when it starts, three per request. Verification
  does not issue a certificate. Only a separate local approval does. The local `remoteAccess`
  topic omits codes and pairing URLs. An explicit approver read supplies the nearby code while needed.
- `PhysicalDeviceConnection.networkAddress` (`string`, optional): the physical iPhone/iPad's IP when the Mac
  reaches it over the network (usbmuxd network entry); Trail Mobile compares it with its own IPs so it does not list the device it
  runs on;
- `POST /v0/remote-pairing-shown-marks` (local listener only, same caller as the decision; body
  `{requestId}`; idempotent; unknown, expired or already decided request = `target_not_found`, like the decision) and `shown`
  (`boolean`, optional) in `RemotePairingOutcome` (what the device reads) and in `RemotePairingRequest` (the pending list).
  For nearby pairing only the approval window marks the code shown. The device then opens an empty
  field. A shown request that expires counts toward the pause. A link still uses code comparison.
- other WebSocket channels do not promise replay or cursor resume (`/v0/observations` promises it only for `flow` topics, limited to the daemon's ring);
- `/v0/screen-streams` sends versioned text events and binary `TRS1`
  media; authentication/Host/Origin stay under the daemon's same request guard.
- `stream.pointer` and Type/Home/Back through `stream.command` on the same
  `/v0/screen-streams`; App Switcher/Shake in the same union; `hinge` (`degrees`) and
  `orientation` (`orientation`) in the same union, applying the value immediately, with no sweep
  and without waiting for the panel to light (live desktop slider/rotation; poses stay finite in
  `/v0/device-fold-changes`). Pointer goes per frame
  with `contacts` (1–5 fingers, `id` 0–9 stable while the finger is on screen, phase
  `began/moved/ended/cancelled` per finger: fingers go down and up one by one); commands are atomic and all reuse the mirror's
  connection-scoped lease.
- `/v0/network-events` sends only ordered, bounded text JSON, with no
  cursor replay; `dropped` makes loss from backpressure explicit.
- `/v0/device-starts` starts only the selected device; it does not acquire a
  Session or open the Runner.
- `/v0/notification-operations` is local to the host. `send_push` accepts a title, body, string data or
  a combination. Alternatively, `payload` takes the complete JSON object for the target platform.
  The CLI reads `--payload @file.apns` or `--payload @file.json` locally. Only the JSON travels to
  the daemon. A file's optional `Simulator Target Bundle` must match the selected app.
  On an iOS Simulator, data fields go alongside `aps`. Data alone requests a background
  update. Success confirms the simulator accepted the payload. Check the app or the banner to verify
  delivery. A physical iPhone or iPad requires APNs.
  On Android, `payload` accepts `notification` with `title` or `body`, a string-valued `data` object,
  or both. Success confirms the Firebase receiver in the debuggable test app accepted the message.
  `notificationsAllowed` reports the app's notification permission when known. `open_notifications`
  opens the shade on an unlocked Android device. Use the existing perception and input operations with
  the explicit target `com.android.systemui` to inspect and tap a notification.
- `/v0/device-stops` blocks new Sessions, drains owners/streams and retained
  Network/Camera state, confirms the shutdown in the provider and does not erase the device's data.
- `/v0/device-frames` and `/v0/device-frame-assets`. The first resolves a
  single finite Session and returns only descriptor, provenance and hashes; the second reads only the
  daemon's content-addressed cache. Neither exposes a host path, asset URL or synthetic
  frame when the provider offers no physical artwork.
- `/v0/host-readiness` runs only bounded/read-only probes of the
  configured adapters; activity keeps coming exclusively from `/v0/sessions`.

## Compatibility with Trail Mobile

The Mac and Trail Mobile update on different days, so the newer side adapts to the older one: a newer Mac answers in
the app's version, and a newer app asks again in the version an older Mac refused it with. This covers what the remote
listener reaches (`RemoteRequestSecurityPolicy`): its operations, WebSocket channels and topics, and the schemas they
use. Everything else is used on one Mac only and may change freely.

Every contract change raises the minor. A change that **breaks** also raises `ProtocolVersion.minimum`, which
disconnects older apps: it needs the maintainer's agreement and waits until the version that replaces the old form has
been available for at least 30 days. Until then the new form lives beside the old one.

| Change | Effect |
| --- | --- |
| New route, topic or schema | adds; the app does without it on an older Mac |
| New optional field in a request | adds; a client sends it only to a daemon whose version has it |
| New field in a response | adds, but it is left out for a connection of an older version: a 0.5 client refuses unknown fields. The schema marks it optional, because an older Mac never sends it |
| New field or `enum` value in an observation payload | breaks: one payload serves every subscriber, whatever its version |
| New value in a response `enum` | adds only if older versions get a value they know; otherwise breaks |
| Field or value removed or renamed, type changed, request field now required, response field no longer always sent, tighter request limit | breaks |
| Same shape with another meaning or default | breaks |

Because an observation payload is shared, its `metadata.protocolVersion` is the daemon's own version. The connection's
version is the one in `observe.welcome`.
