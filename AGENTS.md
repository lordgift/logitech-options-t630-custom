# Architecture & Technical Reference (`AGENTS.md`)

This document describes the internal architecture, hardware protocol details, and development workflows of **LogiSwipe** for AI agents and developers.

## Background: Why Logi Options Stopped Working on macOS 27

- **Logi Options 10.26.49 (`LogiMgrDaemon`)** posts synthetic dock-swipe events (`CGEvent` type `30`, gesture `23`).
- Starting in **macOS 27**, the WindowServer ignores synthetic dock-swipe gestures that do not originate from genuine Apple trackpad hardware.
- Patching `CGEvent` fields to match Apple trackpad events or re-posting them at the HID level does not bypass this check.
- **Logi Options** is discontinued, and **Logi Options+** does not support the Logitech T630 (`VendorID: 0x046D`, `ProductID: 0xB00D`).
- When Logi Options is running, the mouse firmware converts a 2-finger swipe into button 4/5 presses, which Logi's HID filter driver intercepts.
- **Without Logi Options** (app, daemon, and `Logitech Options HID Driver Extension` disabled/removed), the T630 reports raw capacitive finger coordinates via **HID Input Report 2**, which LogiSwipe reads directly.

---

## Codebase Structure

- [`Package.swift`](Package.swift) — Swift Package Manager manifest (`macOS 14+`, executable target `LogiSwipe`).
- [`Support/Info.plist`](Support/Info.plist) — App bundle metadata (`LSUIElement = true` for menu-bar-only app, version & build numbers).
- [`build.sh`](build.sh) — Builds release binary, packages `build/LogiSwipe.app`, signs it (`SIGN_IDENTITY`, defaulting to the "LogiSwipe Self-Signed" keychain identity when present, else ad-hoc `-`), and installs to `/Applications/LogiSwipe.app`.
- [`Sources/LogiSwipe/`](Sources/LogiSwipe/):
  - [`App.swift`](Sources/LogiSwipe/App.swift) — SwiftUI `MenuBarExtra` entry point (`LogiSwipeApp`), the menu bar icon (`MenuBarIcon`: a mouse outline that fills with the battery level, faded while it is unknown and red at 10% or lower: not a template image then, so the outline takes `labelColor`), `AppDelegate`, and `SettingsView` UI.
  - [`T630.swift`](Sources/LogiSwipe/T630.swift) — Opens the T630 via `IOHIDManager`, parses HID Input Report 2 for finger positions/swipes, tracks sender IDs, and applies per-device tracking speed.
  - [`EventTap.swift`](Sources/LogiSwipe/EventTap.swift) — `CGEvent.tapCreate` session event tap that intercepts and remaps clicks and scroll wheel events coming specifically from the T630's `senderIDs`.
  - [`HIDService.swift`](Sources/LogiSwipe/HIDService.swift) — Private `IOKit` symbol bindings (`IOHIDEventSystemClient*` / `IOHIDServiceClient*`) to query the T630's event service `registryID` (matching `CGEventField(87)`) and set `kIOHIDMouseAccelerationType`.
  - [`Actions.swift`](Sources/LogiSwipe/Actions.swift) — Synthesizes keyboard shortcuts (`Ctrl+Fn+Left/Right` for desktop switching, `Cmd+[/]` for Back/Forward, `Cmd+Shift+3/4/5` for Capture screen (entire screen, area, screenshot tools), `Ctrl+Fn+Down` for App Exposé, `Cmd+X/C/V` for Cut / Copy / Paste), posts magnify gestures for pinch to zoom, and launches `Mission Control.app`, Launchpad (`Apps.app` on macOS 26+, else `Launchpad.app`) and the app chosen for Open app.
  - [`DesktopHUD.swift`](Sources/LogiSwipe/DesktopHUD.swift) — Shows the screen's desktops in a Liquid Glass HUD (a blurred HUD before macOS 26) when a desktop swipe can't go any further, reading the desktops from the private SkyLight `CGSCopyManagedDisplaySpaces`. Its `HUD` enum makes the floating panel both HUDs show in (borderless, non-activating, above other windows on every desktop and full-screen app, ignoring the mouse) and the glass background.
  - [`EditHUD.swift`](Sources/LogiSwipe/EditHUD.swift) — After `Actions.perform` presses ⌘X / ⌘C / ⌘V for a click or gesture, shows "Cut" / "Copied" / "Pasted" with an icon by the pointer for 0.9 s (`editHUD` setting, "Show Copy / Paste HUD", on by default). It shows on the next main run loop pass, so the event tap or HID callback returns first and the key events are already posted. On macOS 26 and later the toast draws its own SwiftUI Liquid Glass capsule so it can scale in; before that it sits on `HUD.background`'s blur and only fades. It goes below and right of the pointer, flips left or above near the screen's edge, and stays on the screen's visible frame; a new one replaces the one showing and restarts the timer.
  - [`Settings.swift`](Sources/LogiSwipe/Settings.swift) — `ObservableObject` backed by `UserDefaults` for all user preferences. Click and gesture actions (`ClickAction`, `GestureAction`) conform to `MenuAction`, so `SettingsView.actionPicker` shows them as a `Menu` with an Edit submenu (Cut / Copy / Paste) and Open app…; the app for each setting is kept in `apps`, keyed by that setting's UserDefaults key (`ClickKind.key`, `Gesture.rawValue`).
  - [`Permissions.swift`](Sources/LogiSwipe/Permissions.swift) — Polls and requests `Input Monitoring` (`IOHIDCheckAccess` / `IOHIDRequestAccess`) and `Accessibility` (`AXIsProcessTrusted`).
  - [`Log.swift`](Sources/LogiSwipe/Log.swift) — `log` (`AppLog`) sends each line to the unified log (subsystem `th.in.lordgift.LogiSwipe`, which keeps info lines only briefly) and appends it, with a millisecond timestamp, to `~/Library/Logs/LogiSwipe/LogiSwipe-<yyyy-MM-dd>.log` (`LogFile`: one file a day, files more than 14 days old deleted when a day's file opens, formatted and written on a background utility queue so the event tap and HID callbacks never wait on the disk). Event lines carry finger count, X/Y, durations/gaps and the action fired, to look into mis-presses days later.

---

## Hardware & Event Pipeline Details

### 1. HID Input Report 2 Layout (`T630.swift`)
The T630 (`0x046D:0xB00D`) sends touch data on report ID `2`:
- `report[0]` = `2` (Report ID)
- `report[1]` = Button bitmask (`bit 0` = left, `bit 1` = right; the mouse firmware chooses left/right based on finger position when pressing the physical click switch)
- `report[8]` = Finger presence bitmask (`bit 0` = slot 0, `bit 1` = slot 1, etc.; `0` when no fingers touch)
- `report[9...]` = 4 bytes per active finger slot in bit order: `X, Y, ?, ?` where `X` ranges roughly `0...76` across the surface width.

Report ID `3` is Battery Strength (Generic Device Controls usage `0x20`): `report[1]` = percent `0...100`. macOS doesn't surface it, so `T630.readBattery()` requests it with `IOHIDDeviceGetReport` on connect (again 0.5 s and 2 s later while it is unknown: right after a Bluetooth reconnect the request can fail), every 5 minutes, and whenever the menu's window becomes key (the window is kept, so `onAppear` fires only once), and `handle` picks up any report 3 the mouse sends on its own.

macOS has been seen to stop handing over the mouse's reports for some minutes while it stays connected: clicks arrive with no fingers (`click: left at -1,-1, 0 fingers`), so no gesture works, and the battery request fails with `kIOReturnNotPermitted` (`0xE00002E2`), in another process too. Input Monitoring was still allowed, no app held Secure Input, and it ended by itself without a reconnect. The reload button in the menu's T630 row (`T630.reload()`) lets go of the mouse and opens it again with a new `IOHIDManager` (reopening the old one doesn't match the mouse again); whether that ends this state is not known yet.

### 2. Click Classification (`T630.swift` & `EventTap.swift`)
- **Two-finger click**: A physical click (`leftMouseDown` or `rightMouseDown`) while the last two fingers landed within `T630.twoFingerClickWindow` (0.15 s) of each other, and the press came within `twoFingerClickWait` (0.20 s) of the second landing (`fingersLandedTogether`). Measured two-finger clicks land 0.01–0.08 s apart and press 0.03 s after. A finger that has been resting on the mouse while another clicks doesn't count, so that is a one-finger click; so are two fingers set down together and left resting (seen pressing 0.25–0.88 s later, which with the old 1 s wait fired the two-finger action, and 0.236–0.248 s later, which a 0.25 s wait still let through). The T630 has no tap-to-click: a touch without pressing the switch never sends a button.
- **Middle click**: The T630 has no physical middle button. A single-finger click in the center strip, top to bottom (the clicking finger's X in `T630.middleZoneX` `36...52`), is a middle click. Measured middle clicks land at X 34–48, Y 39–52; left clicks at X 6–43, so a left click pressed between X 36 and 43 is a middle click now. It was `30...55`, which took left clicks at X 30–35 and overlapped the right side (`rightSideX` 53); [`Support/make-click-zones.swift`](Support/make-click-zones.swift) draws the zones into `docs/click-zones.png`.
- **Hold middle click**: With `middleClickHold` (a `GestureAction`, default Capture area, ⌘⇧4) set, `EventTap` holds a middle click back in `holding`. Held for `holdTime` (0.5 s) without moving more than `holdSlop` (6 pt), it performs that action and drops the click's drags and release. Let go or dragged sooner, it posts the press and that event itself as the middle click action. Do nothing makes middle clicks go through without waiting.
- **Left / Right click**: Decided from the clicking finger's position (`T630.zone`), not the hardware button bit: X `>= T630.rightSideX` (`53`) is right, otherwise left. `T630.touching` holds the fingers in the order they landed. With several on the mouse, the clicking one is the latest to land that isn't on the side opposite the hardware button (left button: not in the right zone; right button: not in the left zone), else the latest. Picking just the latest made left clicks right ones when a finger resting on the right landed after the clicking one (seen: left button, fingers at X 23 and 59/67); the hardware button had the side right every time. Measured left clicks land at X 6–43, right clicks at 62–76; the firmware sometimes reports a left (X 43) or middle press as right. Falls back to the hardware button when no finger position is known.
- `heldAction` remembers the resolved `ClickAction` on `mouseDown` so subsequent `mouseDragged` and `mouseUp` events are remapped consistently.
- The second finger of a two-finger click often arrives in the same HID report as the press, and that report can reach LogiSwipe just after the `mouseDown` event. So a `mouseDown` that comes before `T630.pressReported` is held in `EventTap.waiting`, along with any drags and release, until the press report arrives or `fingerWait` (0.05 s) passes. Then it is classified and reposted, marked with `eventSourceUserData` `0x7630` so the tap lets it through.

### 3. Swipe Detection (`T630.swift`)
- Finger deltas (`dx`, `dy`) are averaged across all fingers present in both the previous and current report while no button is held down (`!buttonsDown`).
- Once `!swiped`, `abs(travelX) >= 15.0` (`swipeDistance`), and `abs(travelX) > abs(travelY) * 1.5` (`swipeRatio`; 1-finger swipes drift upwards), a swipe triggers immediately without waiting for finger lift.
- A touch that has had 3 or more fingers (`touchMaxFingers >= 3`) and travels `abs(travelY) >= 15.0` with `abs(travelY) > abs(travelX) * 1.5` is a swipe up or down instead, firing `threeFingerSwipeUp` / `threeFingerSwipeDown` (`GestureAction`, defaulting to Mission Control / Do nothing). Y grows towards the front of the mouse, away from the palm, so up is positive (checked by swiping up: `travelY` +15). Measured three-finger swipes travel 37–51 Y units. `EventTap.scroll` then drops the vertical scroll delta too.
- The mouse fits at most 3 fingers in a report. With 4 or 5 it alternates a report of 3 (with `report[7]` bit 7 set, meaning more follow) and a report of the rest; `T630.partial` holds the first until the rest arrive, then they are handled as one. With 4 or more fingers it also sends a stray empty report now and then (`report[7]` `0x40`, mask `0`) between two with fingers, so an empty report then ends the touch only if the next is empty too (`strayEmpty`).
- **Four-finger spread & pinch**: A touch that has had 4 or more fingers whose average distance from their center grows by `spreadDistance` (6 units) from its least fires `fourFingerSpread` (default Show Desktop, F11); shrinking it by as much from its most fires `fourFingerPinch` (default Launchpad). The fingers land one by one, the thumb last, and lift one by one, thumb first, and they move all the while: all four are down for only 0.07–0.14 s. So `spreadTravel` adds up the change across the whole touch, on every report with at least 3 fingers in both it and the one before, comparing only those fingers so one landing or lifting doesn't jump. Measured spreads and pinches add up to 7.5–15 units this way, against 0–11 while all four are down. After a spread or pinch, the opposite one can follow in the same touch. While Show Desktop is on (`Actions.showingDesktop`: the Dock's `WindowManager` covers each screen with a `ShowDesktopOverlay` window on layer 18 meanwhile), pinching them together presses F11 again to bring the windows back instead, as on a trackpad. Touches with 4 or more fingers don't swipe: the thumb moves a lot as they spread, which looked like a 3-finger swipe down. Like other dock gestures, macOS 27 ignores a posted Show Desktop gesture, so it can't follow the fingers.
- The second finger of a 2-finger swipe lands up to ~0.1 s after the first, so a touch only counts as a 1-finger swipe once it is `oneFingerDelay` (0.15 s) old. A 1-finger swipe set to "Scroll sideways" doesn't end the touch's swipe check, so a late second finger still triggers the 2-finger action.
- Only one swipe fires per touch (`swiped = true` until `fingers == 0`).
- Sideways swipes use `oneFingerSwipe`, `twoFingerSwipe` or `threeFingerSwipe` (3 or more fingers) by `touchMaxFingers` (`Settings.swipeAction(fingers:)`). By default, like a Mac trackpad, 2 fingers scroll and 3 switch desktops.
- With smooth scrolling on, `SmoothScroller` gets the fingers' average movement each report (fingers present in both reports, as for swipes). One finger scrolls along one axis, locked when it starts moving; two fingers (with `twoFingerSwipe == .scroll`) scroll freely in any direction, starting once the touch is `oneFingerDelay` old in case a third finger is landing. When a finger lands and changes the kind of scroll, the scroll ends and a new one begins. Scrolling starts once the fingers move `SmoothScroller.deadZone` (3 units) within `deadZoneTime` (0.3 s): fingers resting while the mouse moves jitter ±0.5 units back and forth, which added up over a whole touch passed the old 2-unit dead zone and scrolled a little, but stay within 2.1 units in 0.3 s.
- A 2-finger touch whose finger distance changes by `pinchDistance` (6) units, more than the fingers move together, is a pinch (`pinchToZoom`). It posts a trackpad magnify gesture (`Actions.magnify`: event type 29, field 110 = 8, magnification in field 113, phase in field 132, wrapped in begin/end gesture events 61/62) on every report, `pinchScale` (40) units of spreading per 1.0 of magnification. Unlike dock swipes, macOS 27 still delivers posted magnify gestures, so apps zoom smoothly with the fingers.
- macOS 27 also ignores posted dock swipes tagged with the built-in trackpad's sender ID, so desktop swipes can't follow the fingers; they press Ctrl+Fn+Left/Right. Ctrl+Left/Right switches the desktops of the screen under the pointer. Before pressing, `DesktopHUD` finds that screen's desktops (full-screen apps included) and, at the first or last one, shows them with a rubber-band nudge. The window server reports the new desktop only after the switch animation (> 0.75 s), so a swipe within `switchTime` (1.5 s) of the last one goes on from where that one went. The shortcut is pressed anyway, so a wrong guess only shows the HUD.
- When a swipe action (`desktops`, `backForward`, `none`) is configured for the active finger count (`touchMaxFingers`), `EventTap.scroll` zeroes out the horizontal scroll delta (`Axis2`) so the gesture does not also scroll the window underneath.

### 3b. Double Tap Detection (`T630.swift`)
- The T630 has no tap-to-click, so taps are detected from the finger reports alone, when the touch ends (`touchEnded`).
- A tap is a touch with no button press (`touchPressed`) and no swipe that lasts at most `tapDuration` (0.4 s) and travels at most `tapTravel` (4 units) on each axis. Measured taps last 0.06–0.35 s and travel ≤ 1 unit.
- A double tap is a second tap with the same finger count (1, or 2 for 2 or more) that lands within `doubleTapGap` (0.35 s) of the first one lifting. Measured gaps are 0.06–0.29 s; separate single taps were ≥ 0.7 s apart. A one-finger tap landing less than `minDoubleTapGap` (0.07 s) after the last one lifted is the finger bouncing (seen 0.055–0.066 s, firing App Exposé), so it counts as the same tap, now ending when it lifts. It fires `oneFingerDoubleTap` / `twoFingerDoubleTap` (`GestureAction`) when the second tap lifts, then starts over, so a triple tap doesn't fire twice.

### 4. Device Isolation & Pointer Speed (`HIDService.swift`)
- Every pointer/scroll `CGEvent` carries the originating `IOHIDServiceClient` registry ID in `CGEventField(rawValue: 87)`.
- `EventTap` checks `t630.isT630(sender:)` before modifying any event, guaranteeing zero impact on built-in trackpads or other mice. The registry ID changes on every Bluetooth reconnect and the new service can appear after `deviceConnected` looks, so a sender seen for the first time triggers a fresh lookup (`HIDService.all` makes a new client each call; a long-lived one can miss new services). If the lookup misses, the mouse's own scroll events leak through next to `SmoothScroller`'s.
- `SmoothScroller` posts its own scroll events, which macOS does not flip for Natural scrolling (`com.apple.swipescrolldirection`) the way it flips the mouse's own, so it applies Natural scrolling itself before Reverse.
- Pointer speed is set per-service on the T630's `IOHIDServiceClient` via `kIOHIDMouseAccelerationType` in 16.16 fixed-point format (`Int(speed * 65536)`), matching macOS's `com.apple.mouse.scaling` scale (`0.0...6.0`, where System Settings "Fast" is `3.0`).

---

## Building, Signing & Releasing

- **Local build & install**:
  ```sh
  ./build.sh
  ```
  Signing uses the self-signed "LogiSwipe Self-Signed" identity in the login keychain when present. Its designated requirement pins that certificate (`certificate leaf = H"31d139e5…"`), so TCC permissions survive rebuilds and updates, for users too. It is not trusted by Gatekeeper, so downloads still need "Open Anyway" or `xattr -dr com.apple.quarantine`. Losing the key means everyone re-grants permissions once. Without it, signing falls back to ad-hoc, and macOS treats every build as a new app. Never sign with the company team `D82BAQ85JN`. To use another identity:
  ```sh
  SIGN_IDENTITY="Developer ID Application: ..." ./build.sh
  ```
- **Creating a release**:
  Use the `release` skill ([`.agents/skills/release/SKILL.md`](.agents/skills/release/SKILL.md)), which builds, tags, writes release notes, pushes, and publishes the GitHub release with `gh`. To only build the zip, run:
  ```sh
  ./.agents/skills/release/scripts/release.sh <VERSION> [BUILD_NUMBER]
  ```
