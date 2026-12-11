// The Trail skill an agent reads: `SKILL.md` and its references. One source for every surface:
// the MCP server serves it as resources (`skill://trail/...`), `trail guide <topic>` prints it,
// and `trail integrations install-skill` writes it where Claude Code and Codex load skills.
// The `commands` reference is not here: it is generated from the live tool catalog.

import TrailClient

enum TrailSkillContent {
    static let skill = #"""
        ---
        name: trail
        description: Drive, inspect and test mobile apps on iOS Simulators and Android Emulators with Trail (MCP tools or the trail CLI): open an app, read the screen, tap and type, wait for the UI, keep evidence, check accessibility, recover when an action does not take.
        ---

        # Trail

        The Trail MCP tools and the `trail` CLI do the same things with the same rules; this
        skill comes from the Trail that serves it: trust it over older memory.

        ## The loop

        1. **Device.** `list_devices` lists devices (CLI `trail devices list`). Tools that take
           `deviceId` use `TRAIL_DEVICE` or the only started device when you omit it; pass it when
           more than one is started (Trail may ask the user which one). Start one with
           `start_device`.
        2. **App.** `get_app` (operation `context`) says what is on screen; `launch_app` opens an
           app (`relaunch: true` for a clean start).
        3. **Perceive.** `snapshot` with the `applicationId` returns the screen as
           `lines`, one per element: `e12 button "Pay" #pay [disabled]`.
        4. **Act.** `tap` or `type_text` on an element: pass a `query`. Prefer the reference of the
           line you just read, `elementId: "e12"`: it names that element exactly, with or without an
           identifier, however many look alike. It holds for the screen of the last snapshot or action
           result; if the screen changed, the answer is `target_not_found` with reason `stale_ref`:
           read the snapshot again. Without a reference use `accessibilityIdentifier`, else `value` =
           the visible text, plus `role` and `index` to pick one of several. Use a `point`
           (normalized 0…1) only for what the snapshot does not have.
        5. **Confirm.** Give the action `completion: {mode: "change"}` (or `"settled"`) and the
           `applicationId`: the result carries `changed`, `terminal` and the `screen` after it: no
           other snapshot needed. The `wait_for_*` tools wait
           without acting.
        6. **Look** when the tree is not enough: `take_screenshot` returns the screen as an image.

        References: `references/workflow.md` (the loop in detail), `recovery.md` (when something
        does not work), `evidence.md` (screenshots, videos, logs), `accessibility.md`, `commands.md`
        (every tool and its CLI command). CLI: `trail guide <topic>`.

        ## Rules

        - Never guess a coordinate when a query can name the target.
        - One action at a time per device; reading tools (`get_*`, `list_*`, `snapshot`) can run in
          parallel.
        - Erasing is the user's call: `erase_app`, `delete_capture`,
          `forget_device`, `delete_device`, `release_device`, `take_over_device`
          and turning Simulator services on or off need the
          user's yes. Erasing tools ask the user themselves when your client can; else
          they answer `confirmation_required`: ask, then call again with `confirm: true`. After
          `confirmation_declined` do not retry.
        - A locked device takes screenshots and physical input but nothing else: ask the user to
          unlock it, or for the PIN to enter it. Never guess a PIN.

        ## Toolsets

        MCP lists only `basic` (loop, devices, apps) by default. `list_toolsets` shows the other
        toolsets (network, logs, inspector…): ask the user, then `set_toolsets` (CLI
        `trail integrations toolsets set`). The CLI has every command.
        """#

    static let workflow = #"""
        # Workflow

        ## Pick the device

        - `list_devices` lists every device Trail discovers with its state. A device selector is
          a canonical ID, a short reference, the exact name, or a platform (`ios`, `android`) when
          only one device of it is started.
        - `start_device` and `stop_device` (operation `stop` or `restart`) change one; lifecycle always needs `deviceId`.
          An Android Emulator boots from its saved quickboot snapshot; `coldBoot: true` powers it on instead.
        - A known physical device stays listed as `disconnected` until forgotten (`forget_device`).
        - A physical device opens for a directed command and is released by it; `use_device` keeps it open
          (`usage.state` `inUse`) until `release_device`; `release_device` and `take_over_device` (from another Trail) interrupt others and need `confirm`.
        - `probe_session` checks that Trail can hold the device; `deviceLock: locked` means
          the lock screen is up (see recovery).

        ## Get the app on screen

        - `list_apps` lists installed apps; `get_app` (operation `context`) says which app has focus, what is
          on screen, and whether the selected app is present.
        - `install_app` takes an absolute path to a `.app` or `.apk` (`launch: true`
          also starts it, as `trail app install --launch`); `launch_app` starts an app
          (`relaunch: true` restarts it; operation `activate` brings it forward); `terminate_app` stops it;
          `open_url` opens a deep link. `select_app` makes an app the default for later
          calls that omit `applicationId`.
        - For a Debug scenario, pass its launch arguments to that run (`trail app launch`
          accepts a repeated `--arg`). After launch, wait for a landmark of the intended screen
          before testing or taking evidence. A launch can succeed while the snapshot still has
          `readiness: loading`, `blank` or `transitioning`. Use an element wait for the landmark,
          or capture again after the screen settles if it has no accessible landmark.
        - A clean state is `erase_app` with operation `reset` (clears the app's data) — only when the user
          wants it.

        ## Perceive

        - `snapshot` (`applicationId` required) is the agent view of the screen.
          By default (`format: compact`) it is `lines`: `eN role "text" #identifier = "value"`
          and flags (`[disabled]`, `[focused]`, `[selected]`, `[checked]`), with
          `[off-screen below] 3: "a", "b", +1` last. A system dialog drawn over the app (a
          permission, notifications, tracking) is part of the screen: a `window [system <owner>]`
          line followed by its texts and buttons, ordinary elements. `eN` is a handle for reading, not a
          target: act with the quoted text as `value` or the `#identifier`. Text over 80
          characters ends in `…`; that cut form also works as `value`. Alongside: `presence`,
          `keyboardVisible` (its keys are never lines: use `type`/`pressKey`), `readiness` when the
          screen is still arriving (`loading`, `blank`, `transitioning`), `truncated` (a budget cut
          content). `format: full` gives the JSON with
          frames (tenths of a point) and a short `stableId` — a handle to tell elements apart
          across reads, never a target; actions, scrolls and waits take the same
          `format` for their `screen`. When the screen has more than the budget holds, controls (buttons,
          fields, switches, tabs) are kept first and the rest fills what is left.
        - A field's value is read as the app exposes it: a card number or CVV in an app that does
          not mark the field secure appears in clear in the snapshot. Keep such values out of
          reports, evidence and commit messages.
        - Prefer the snapshot to an image: it is smaller and it names targets. Take an image
          (`take_screenshot`) when the snapshot misses something you need to see.
        - A physical iPhone reads only what is on screen (nothing `[off-screen]`) and only the app
          in front: scroll to reach the rest, perceive after the screen settles, and treat a
          target refused as covered as something drawn over it (scroll it clear or dismiss what
          covers it). An element tap lands on the centre of its frame.
        - On a physical iPhone, `hit_test_only` means the snapshot includes web controls found
          by checking visible points. Other controls can still be on screen. If a target is
          missing, inspect the screen image and use `get_accessibility_tree` with a `point` (hit test) at its
          position, or scroll the web view and read the snapshot again.

        ## Act

        - Element input: `tap`, `double_tap`, `long_press`, `type_text`, `fill`,
          `clear_text` with a `query`. Query by `accessibilityIdentifier` first (stable across text and
          language), then by `value` (exact visible text). Add `role` or `index` when several
          match (rows of a list often share one identifier); `target_ambiguous` says so. `type_text`
          with a query focuses the field and appends.
        - To set a field, use `fill`: it replaces the whole value and reads the field back into
          `fill.outcome` — `matched`, `transformed` (a mask formatted it: CPF, phone, date) or
          `unverifiable` (secure or unreadable). An app that re-renders the field late can eat
          keys; when the read-back settles on a different value Trail clears and fills once more
          (`attempts: 2`). A field that is still wrong fails with `fill_verification_failed`: read
          the screen, do not loop. A mask that lands a moment later can leave the echo raw
          (`matched` while the field ends "(11) 98765-4321"); the next snapshot has the final value.
        - Input at a `point` and device input: `tap`/`double_tap`/`long_press` at a normalized point
          (0…1 of the screen), `swipe`/`drag` between points, `type_text` into the focused field,
          `press_key` (`return`, `deleteBackward`, `tab`, `escape`, `space`, arrows; `modifiers` of
          shift/control/option/command for chords such as Shift+Enter), `go_home`, `go_back`, `open_app_switcher`, `shake`, `press_button` (volume, power, action, camera control).
        - Several fingers at once: `tap` and `swipe` take `fingers` 2...5 (a two-finger tap, a three-finger
          swipe; `swipe` is point-only). `pinch` puts two fingers around a `point` or an element's `query`
          (its center): `scale` above 1 spreads them (zoom in), below 1 pinches (zoom out), `degrees`
          turns them (positive clockwise on screen), and both can combine (rotation is `scale` 1 with
          `degrees`); it is not `rotate_device` (the device orientation). `tap` with `fingers` also takes
          a `query`. Fingers that would leave the screen fail with `invalid_argument`.
        - Scroll with `scroll`, never a swipe + snapshot loop by hand: `until: {query}` scrolls
          until that element is actionable (or `appears`, `hasText`), without `until` one page;
          `within` names the container. the element tools also take `scrollIntoView: true`: it scrolls to the element first, then acts.
        - A horizontal carousel (action cards, tabs) scrolls on its own axis: `scroll` with `within`
          a control inside it and `direction` right; a page-level `scrollIntoView` swipes the page
          and ends `end_of_list`.
        - `scrollIntoView` and `scroll` only help for an element that is on THIS screen, past the
          fold. Snapshot first: an element in the snapshot as `[off-screen]` (or known to live
          below on this screen) is worth a scroll; one that is not on this screen at all (the previous
          action navigated away, a modal or another tab is up) is never found by swiping. After
          every action that can change the screen, read the new snapshot before the next target, and
          navigate to the right screen instead of scrolling blindly.
        - A raw `swipe` (from lower to upper point scrolls content up) is for gestures that are not
          a scroll. Durations are optional: swipe 300 ms, long press 650 ms, drag 500 + 500 ms, as in the CLI.

        ## Confirm

        - Every action can wait for its effect: `completion: {mode, signal, timeoutMilliseconds}`.
          `change` returns as soon as the screen changed; `settled` waits for it to stop
          changing and to finish arriving (no spinner, no loading text, no screen mid-push). The
          result's `terminal` is `changed`, `settled`, `timedOut` or `failed`, `changed` says
          whether the screen changed and `screen` is the screen afterwards. `signal` picks
          what counts as change: `semantic` (the tree, default), `visual` (the pixels) or
          `semanticAndVisual`.
        - After an action that loads the next screen (a search, a payment, a step of a form),
          wait for the element you will act on next rather than trusting `settled`: a loader the
          tree does not show can still be running. `wait_for_element` with
          `until: actionable` on that element, then act. Waiting for the loader to `disappears`
          is not enough: the next screen can still be arriving and the snapshot shows the old
          one for a moment; wait for a landmark of the new screen (`appears`).
        - A React Native screen can swallow a tap while a keyboard is up (the first tap on a list
          row after `fill` only dismisses the keyboard) or in the first seconds after a cold
          launch (handlers not attached yet): the action ends `performed · changed` and the screen
          is the same. Confirm with a landmark of the next screen and repeat the tap once.
        - An action that opens another app (a link to Safari, a store) ends `failed` with
          `application_not_foreground`: that is the navigation, not a failure. Read
          `get_app` (operation `context`), then snapshot the app now in front.
        - A drawer opening or an animated screen often ends `timedOut` with `changed: true`:
          snapshot and go on; repeating the tap would act twice.
        - An action that ends `failed` carries a `failureCode` (CLI: `· failure <code>`). On Android
          `session_stale` or `runner_unavailable` right after a tap that opens a screen means the
          Runner restarted while the tap was already delivered: snapshot before anything else and do
          not repeat the tap if the next screen is there.
        - A Continue button that stays disabled after the fields are filled often waits for a terms
          checkbox further down the screen: scroll to the end and read the switches before retrying.
        - A password field often shows no id in the snapshot (it is a `secureTextField` role, or the
          wrapper around it refuses text with `cannot accept text input`): `fill` it by role, and
          never type a secret into a field you cannot see the role of.
        - A PIN or one-time-code input is often boxes drawn over a hidden text field with no area:
          `fill` refuses it. Tap the visible boxes, read the snapshot to confirm the focused field is
          the one you mean, then `type` into the focused element. Typing a secret into whatever has
          focus lands it in the wrong field when the tap did not take.
        - A screen's Back may navigate even while the keyboard shows. To close the keyboard without
          leaving, tap a neutral label on the screen and read the snapshot again.
        - `go_back` closes the keyboard only while the snapshot says the keyboard is shown; with it
          closed, `go_back` navigates back a screen.
        - A control row that scrolls sideways (a carousel of service buttons) is brought into view
          by `scroll` with the element's id; it picks the direction itself.
        - `timedOut` with `changed: false` after an action means nothing visible changed: the
          action may not have taken. Read recovery before repeating it. `timedOut` with
          `changed: true` means the screen changed but had not finished arriving by the timeout:
          `screen.readiness` says why (`loading`, `blank`, `transitioning`); wait again or act on what
          is there.
        - `wait_for_screen_change` waits for a change you did not cause (a loading
          screen). `wait_for_settled` returns as soon as the screen stays still for
          the quiet window, even if nothing changed. `wait_for_screen_change` waits for a change from the screen
          you last read (a snapshot, an action or a scroll); read the screen first.
          To wait for one element instead, use `wait_for_element` with
          `query` and `until` (`appears`, `disappears`, `actionable`, `hasText` + `text`); on
          a timeout `element.state` says why.
        - A change you did not cause in any state the Trail Desktop shows (the device catalog, the
          Sessions, the app context, an app's permissions, the screen gate, the installed apps,
          the Captures…: a device booted, another app took the screen, a prompt was answered):
          `wait_for_state_change` with `topic`; pass the `revision` the previous call returned as `sinceRevision`. Waits that follow
          your own action stay the wait tools above.

        ## Repeat a flow: Scenario

        - A flow you will run again is a Scenario file (`.trailscn`, YAML): one step per line, the
          verbs and selectors you already use (`tap`, `fill`, `type`, `pressKey`, `back`, `home`,
          `swipe`, `scroll`, `waitFor`, `assertVisible`, `assertNotVisible`, `assertText`, `launch`,
          `terminate`, `clearData`, `openUrl`; selector `value`/`label`/`id`/`role`/`index`). A plain
          string is the `value`: `- tap: Salvar`. Each element step waits for its target to be
          actionable first; write `waitFor` only for something that is not the next target.
        - `get_scenario` with `operation=validate` checks it without a device (errors as
          file:line:column); `operation=schema` gives the full grammar. `run_scenario`
          runs it and returns each step's verdict and the evidence folder; secrets go
          in `env` as declared variables (`${PASSWORD}`), never in the file.

        ## Finish

        - Verify the end state with a snapshot or an image, not by assuming the last action worked.
        - Keep what proves it (see evidence).
        """#

    static let recovery = #"""
        # Recovery

        ## An action did nothing (`timedOut`, `changed: false`)

        1. Look: `take_screenshot`. Something may cover the target (a keyboard, an alert, a
           sheet) or the screen may be loading.
        2. Perceive again and check the target: `enabled: false` cannot act; a frame off screen
           needs `scroll` first.
        3. Retarget by `accessibilityIdentifier` or by a different `value`, with `role` to
           narrow it, before falling back to a point.
        4. Repeat an action once at most. A second failure is information: report it.

        ## `target_not_found` / `target_ambiguous` / `target_not_actionable`

        - Not found: the text is not the element's (case and spaces are forgiven only when one
          element is left: `matchedBy: tolerant`), a system dialog covers the app (its elements
          are what the snapshot shows), or it is not on screen yet — wait for it with
          `wait_for_element` with `until: appears`, then snapshot.
        - `scroll` failing: `target_not_found` with `reason` `end_of_list` (it is not in this
          list; try `within` another container or the other direction) or `max_swipes` (raise
          `maxSwipes`); `scroll_container_not_found` (nothing scrolls: act without it);
          `swipes` and `direction` say how far it got.
          A run of swipes that ends `max_swipes`/`end_of_list` on a screen that never showed the target
          means wrong screen, not a short list: do not raise `maxSwipes`; snapshot, check where you are.
        - Ambiguous: add `role`, `label` or `index` (`index` counts matches in snapshot order);
          `accessibilityIdentifier` combines with `label`, `value` and `role`. A drawer the app
          closed can stay in the tree (its buttons read `[covered]`), so a visible text can match
          twice: use the `#identifier` of the one you mean.
        - A control you can see in the image is missing from the snapshot, yet
          `get_accessibility_tree` (the VoiceOver view) lists it: Trail's automation read lost it.
          Tap its normalized `point` from the image and report it as a Trail finding; do not
          give up on the screen.
        - `target_covered` by a fixed bar (a bottom "Pay" bar, a floating panel, a tab bar): the
          field or button is under it; repeat with `scrollIntoView: true` (works on `fill` too)
          before reaching for a point.
        - Not actionable: `reason` says why — `target_not_hittable` (`cause`: `disabled`, `offscreen` with
          `x`/`y`: `scroll`, `zero_size`, `no_activation_point`), `target_covered` (`cause`: what is on top),
          `target_moved` (it moved after it was resolved: ask again).

        ## `system_overlay_present`

        A system overlay (a dialog for notifications, tracking or a permission) covers the app and
        the target is not in it; `details.systemOwner` says who draws it. Its texts and buttons are in the
        snapshot like any other element. Decide the answer with the user — it changes what the app
        may do — then tap the button with `tap`, by its `accessibilityIdentifier` or its
        exact text as `value`. Never answer just to get past it.

        ## A system dialog or another app is on top

        `get_app` (operation `context`) shows which app has focus. A system dialog shows up in the
        snapshot as its own elements after a `window [system <owner>]` line: act on them like the
        app's. Otherwise read it in the image
        and tap by point, or target it with element input naming that app
        (`application: {kind: "identifier", identifier: ...}`) when the snapshot of that app
        shows it.

        ## A snapshot refused with `application_not_foreground` / `application_not_running`

        The app is in the background or not running (`details.presence` in the error), so it draws no
        screen to read. Trail never brings it back by itself: launch or activate it with
        `launch_app` when the task needs it, then snapshot again. An app under a system dialog
        still reads: the snapshot shows the dialog.

        ## `application_crashed`

        The app died from a crash during the action or wait, or was already dead from one. The
        error carries `crashId`: `get_crash` with it gives the exception, message and
        frames (`waitSeconds` waits for the system report). Report the crash; relaunch with
        `launch_app` only when the task goes on.

        ## `application_not_responding`

        Android declared an ANR: the app is alive but its main thread did not answer input for
        5 s. The error carries `crashId`: `get_crash` gives the main thread's stack where
        it was stuck. The system shows a "not responding" dialog; report the ANR, and close or
        wait on the dialog only when the task goes on.

        ## The keyboard covers what you need

        The snapshot says `keyboardVisible` (CLI: `keyboard shown`). What sits under the keyboard
        can be missing from the snapshot or refused as `target_not_found`/`target_not_actionable`
        (often a form's Continue button). Dismiss it first: `go_back` on Android; on iOS press
        `return` when the field allows it — numeric keyboards have none, so swipe the content
        down or tap an empty area above the keyboard. Then perceive again: the layout changes
        when the keyboard goes. Off-screen fields of a long form: `scrollIntoView: true` on the
        `fill` or `tap`.

        ## `accessibility_service_unresponsive` (physical iPhone)

        The phone's accessibility service stopped answering; Trail already tried a fresh
        connection. Ask the user, then `restart_accessibility_service` with `confirm: true`
        (CLI `trail accessibility restart-service --confirm`): VoiceOver restarts and the screen
        may be unreadable for a few seconds. `recovered: false` means it did not come back: stop
        and report.

        ## The device is locked

        `device_not_ready` with `details.reason` `device_locked`, or `probe_session` reporting
        `deviceLock: locked`. Screenshots and physical input work; everything else waits for the
        unlock. Ask the user to unlock it, or type or tap on the lock screen with the input tools, only
        with what the user gave you. Trail never unlocks by itself and never guesses or keeps a
        PIN. Right after an unlock, retry in a few seconds.

        ## A protected screen is black

        `get_screen` with operation `protection` says when the screen is kept out of captures (Android secure
        windows, the lock screen's credential entry). Input still reaches it; work from the
        snapshot and the protected-screen report instead of the image.

        ## A Simulator feature is off

        `simulator_feature_disabled` names the feature. Report it and what it blocks; turn it on
        with `set_simulator_services` (operation `enable`) only after the user says yes.

        ## Errors that will not change by retrying

        `application_not_installed`, `capability_unavailable`, `input_unsupported`: stop and
        report. The error text names what still works.
        """#

    static let evidence = #"""
        # Evidence

        ## Look without keeping

        - `take_screenshot`: the screen now, as an image in the reply; nothing is saved.
          `vision` simulates a vision difference (blurred, protan, deutan, tritan, grayscale).

        ## Keep it in the gallery

        - `capture_screen` (operation `image`): captures the screen into the gallery the desktop shows and
          returns it; the Capture keeps the geometry and the device's state.
        - `capture_screen` with operation `start_video` records until `stop_video` with the
          `captureId`; one video per device. A video records the device's sound when `get_capture_settings`
          says `deviceSound` (iOS Simulator, Android Emulator, Android \#(TrailDeviceSoundRequirement.minimumAndroidMajorVersion)+, iPhone/iPad iOS \#(TrailDeviceSoundRequirement.minimumIOSMajorVersion)+; on the
          iOS Simulator macOS asks once for System Audio Recording when `set_capture_settings` turns it on); `deviceSound` on `capture_screen` overrides it for one video.
          `get_capture` and the `stop_video` reply say whether the sound was recorded.
        - `transfer_capture` (operation `export`) writes a Capture as PNG or MP4, framed in the device (default)
          or not, to a path you choose. `list_captures` and `get_capture` read the gallery.
        - Deleting (`delete_capture`) is the user's call.

        ## What happened, not only how it looked

        - `get_logs`: a bounded backfill of the device's or the app's logs (with JavaScript
          console and errors for a React Native app in Debug).
        - `set_network_traffic` (operation `start`) then `list_network_flows` records the app's requests
          (`relaunch: true` relaunches the app when the proxy needs it, `reattach-required`, and
          returns once it intercepts); `export_network_flows` writes a body or a HAR file.
        - `sample_performance`: CPU, memory and other process metrics for the app.
        - `list_crashes` (with `since`) shows what crashed on the device; `get_crash` gives one
          crash with its frames and the path of its folder.

        ## A good report

        Name the device, OS and app build, the steps you took, what you expected and what happened.
        Include launch arguments or the orientation, appearance and text size if they affect the result.
        For layout problems (clipping, overlap or unreadable text), capture the settled screen at
        the size and orientation that show the problem. For interaction failures, include the target,
        the result of the action and the terminal snapshot. Attach the image or export path and the
        logs or crash report that support the finding.
        """#

    static let accessibility = #"""
        # Accessibility

        ## What a screen reader gets

        - `get_accessibility_tree` (operation `tree`): the device's accessibility tree, as VoiceOver or
          TalkBack reads it, the same shape on iOS and Android: nested `elements`, each with
          `role`, `label`, `value`, `hint`, `frame` (0…1 of the screen), `traits` (only the true
          ones; `observedTraits` says which could be seen) and `readingOrder` (the reader's order,
          only on elements it stops at). `detail: full` adds platform names, empty groups
          and what is scrolled off screen (`standard` shows what is on screen); `coveredBy` names
          the control drawn over one (a tap there lands on the cover); `applicationId` keeps one
          app. A large tree comes back as a file path: read the file.
        - `get_accessibility_tree` with operation `hit_test`: the element at a point.
        - The perception snapshot is an agent view, not the screen reader's: use the tree to
          judge accessibility.

        ## Settings

        - `get_accessibility_settings` lists the platform's settings with their raw steps
          (iOS text size XS…AX5; Android font scale and display size).
        - `set_accessibility_settings` (operation `apply_setting`) changes one; `restore_settings` writes back a
          snapshot you read before. Restore what you changed when you finish.
        - `restart_accessibility_service` (physical iPhone): when the tree fails
          `accessibility_service_unresponsive`, kills the phone's axauditd so it restarts; ask the
          user first (`confirm: true`).

        ## Screen reader (VoiceOver, TalkBack)

        - A `screen` (snapshot, action, scroll, wait) carries `screenReader` (the reader) when it
          is on. Read it once when you start; turn it on or off once
          (`set_screen_reader` with `enabled`), never per step. Trail never toggles it by itself, and
          puts back what it turned on when its daemon stops.
        - With it on, gestures are the reader's, as for a person: a tap moves its cursor, a
          double tap activates the item under the cursor, a plain swipe is a reader gesture.
          `scroll` still scrolls.
        - Drive it like a user: `perform_screen_reader_action` (operation `do`) with `next`, `previous`, `first`,
          `last`, `activate`, `longPress`, `rotorNext`/`rotorPrevious` (pick what to move by),
          `rotorUp`/`rotorDown`, `scrollUp`/`Down`/`Left`/`Right`, `escape`, `magicTap`;
          `move` puts the cursor on an element (`elementId` from the tree, or `x`/`y`). Each
          returns the `cursor` (the tree element it sits on; on iOS also its `rotor` option)
          and the `utterances` it spoke.
        - `get_screen_reader` (operation `read`) with `speech` (what it said; phrases with the same
          `group` are one piece of feedback, such as an element's name and role, and its hint
          comes as another), `announcements` (what the app asked it to say) or `cursor`. Speech
          does not say why the reader spoke: tell a hint or an alert from the order and text.
          On iOS 27 VoiceOver itself keeps the speech of system UI (alerts, Settings, the Home
          Screen) cut at 64 characters; the element's full label, value and hint are in the tree.
          Pass the `next` you got as `since` to read only what is new.
        - `expectScreenReader: on|off` on the input tools and `scroll` fails with
          `screen_reader_state_mismatch` before anything reaches the device.
        - Judge what a user hears from `utterances` and `announcements`, not from the snapshot.

        ## Checking a screen

        For each control: has a label that says what it does, the right role, a value when it
        holds one, a hint only when needed, focus order that follows the screen, and a target
        big enough to touch. Check large text and contrast with the settings and with
        `take_screenshot` with `vision`. Report each finding with the element and the evidence
        (tree excerpt, image); do not claim conformance to a standard from a tool's output alone.
        """#

    /// The topics of `references/`, in reading order (`commands` is generated).
    static let staticReferences: [(topic: String, markdown: String)] = [
        ("workflow", workflow),
        ("recovery", recovery),
        ("evidence", evidence),
        ("accessibility", accessibility),
    ]
}
