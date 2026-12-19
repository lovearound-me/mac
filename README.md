# Mac app

Menu bar only (`LSUIElement`), macOS 13+, universal (Apple Silicon + Intel).
SwiftPM, no Xcode project. The bundle is `Love Around.app`, id
`me.lovearound.mac`; "Needed" is the codename kept by the executable. Links
are `lovearound://`; the codename's `needed://` still works for old pages.
Up to 0.1.48 the id was `app.needed.mac`: `Migration.swift` copies its
settings and moves the session over on the first launch.

## What it does

- A heart in the menu bar opens a popover: "О ком ты сейчас думаешь?", the
  sparkles circle for "Кому-нибудь на свете", the people "рядом" as
  circles (dragged to reorder), then all other contacts, most recently sent to
  first. The order stays put until the next opening. Long lists and search
  results scroll above Love ID. A click sends a bare
  signal. Each opening starts on this screen. A right click on the heart:
  pause, settings, "Проверить обновления…", quit. No global hotkeys, on purpose: they clash with other
  apps, and a signal should be a deliberate tap.
- What takes longer than a glance is a window: the book (on the left "Рядом"
  in circle order, then "Остальные"; a drag moves people between the two
  and reorders the circles; name, color and removal on the right; adding by
  link lives here and behind the "+" circle) and the settings (Сигнал / Когда /
  Устройства / Аккаунт, ⌘,). The app still has no Dock icon. In the code and
  the API "рядом" is still `close`.
- An incoming signal lights the edges of every screen in the receiver's own
  color, with a mix of hearts, hugs, cats, flowers and more floating up. The
  receiver never learns who sent it.
- The popover and the windows follow the system's light or dark appearance (`Palette.swift`).
- The app is a device `macos` of the account (made at the first connect,
  remembered per account in `UserDefaults` "device", removed at sign-out): its
  socket is `?device=<id>`, and «Получать сердечки» and «от кого угодно» live on
  the server, sent with `PATCH /v1/devices/{id}` and read back at every sync, so
  they change from any app. Sound, hearts, the calm mode and the pause stay on
  this Mac. Without a device (making it failed) it is a plain socket, as before.
- A contact's color is kept on the server with the contact, so every device
  and the Telegram bot show the same one; the user's own signal color lives in
  `UserDefaults` on this Mac only (see the API docs at [lovearound.me/docs](https://lovearound.me/docs)).

## Layout

| File | Contains |
|---|---|
| `Config.swift` | API base URL, Firebase web API key, site URL, URL scheme |
| `Auth.swift` | Firebase Auth over REST: email+password, reset, token refresh, Google via the site |
| `API.swift` | `/v1` client; retries once on 401 with a fresh token; a 429 says how long to wait (`retry_after`) |
| `Stream.swift` | `WS /v1/stream`, ping every 30 s, reconnect with 1→60 s backoff |
| `Presenting.swift` | full screen or a mirrored display: incoming signals stay quiet |
| `Overlay.swift` | one click-through window per screen, Core Animation glow + emoji |
| `AppModel.swift` | state, local settings, `lovearound://` link handling |
| `AnyoneWait.swift` | the hour between signals to anyone, whichever device sent the last one: from the socket (`limits`) and the answers to a send |
| `App.swift` | entry point, status item, popover and its right-click menu |
| `Windows.swift` | the book and settings windows |
| `Migration.swift` | settings and session from the old `app.needed.mac` |
| `Updates.swift` | Sparkle: a check 15 s after the start and hourly, background download, relaunch when the app isn't in use; after an early end, update first |
| `Devices.swift`, `DeviceKinds.swift` | Settings → Устройства: every device in two groups, a card per kind (`PATCH /v1/devices/{id}`). Debug builds render it from a fixture: `LOVEAROUND_DEVICES_FIXTURE=… LOVEAROUND_SHOT=out.png` (`LOVEAROUND_DEVICES_OWN=<id>` marks this Mac) |
| (debug only) | a live check with a test account, in a scratch session: `LOVEAROUND_TEST_ID_TOKEN=… LOVEAROUND_TEST_UID=… LOVEAROUND_TEST_STEPS=toggle,signout` |
| `Views.swift`, `Palette.swift` | SwiftUI screens and the warm palette |
| `Log.swift` | the log file (below) and `Paths` |
| `Crash.swift`, `Sources/CrashGuard/` | the crash handlers, the watchdog, `--crashed`, the loop guard, MetricKit |
| `Report.swift`, `SupportViews.swift` | the report for support, the crash window, «Сообщить о проблеме…» |
| (debug only) | a crash on purpose: `LOVEAROUND_TEST_CRASH=panic\|signal\|exception` (in a scratch folder, `LOVEAROUND_TEST_DIR=…` to pick it); screenshots of the new windows: `LOVEAROUND_SHOT_VIEW=crash\|crash-loop\|crash-earlier\|report\|signin\|footer LOVEAROUND_SHOT=out.png` |

## Logs, crashes and the report for support

- **Log:** `~/Library/Logs/Love Around/log.txt` (the app isn't sandboxed;
  Console.app lists the folder under Log Reports). One line per event, written
  with one `write(2)` as it happens, so a crash keeps the tail: local time
  with its UTC offset, pid, thread, area, text. At 512 KB `log.txt` becomes
  `log.1.txt` (one older file, ~1 MB in all); at start, log files not written
  for 14 days are deleted, and the log says so. What is logged: start (version,
  macOS, arch, args), the exit and why, start at login, sign-in steps and
  sign-out, token refreshes, every API call (method, path, status, code, ms),
  the stream (connect, ready, disconnect and why, reconnect delay), signals
  sent and received (shown, or why not), contacts and devices by id, the
  pause, every setting, updates, links and how they came, windows. Never:
  tokens, Authorization headers, bodies, invite codes past 3 characters,
  contact names (their length only). Email and uid are there: support needs them.
  The app had no os_log before, so there is no Logger mirror.
- **Crashes:** signal handlers in C (`Sources/CrashGuard`, async-signal-safe
  only: `write(2)` the reason and raw backtrace to the log and to a crash
  marker opened at start, `rename` the marker into place, die of the same
  signal so macOS still writes its crash report) for SIGABRT, SIGSEGV, SIGBUS,
  SIGILL, SIGTRAP (Swift's fatalError, force unwrap) and SIGFPE;
  `NSSetUncaughtExceptionHandler`, plus `NSApplicationCrashOnExceptions` and
  `LoveAroundApplication.reportException`, so an exception in AppKit's run loop
  is logged and ends the app instead of being swallowed. The window is not
  opened from the handler (fork/exec in a crashed process can hang on a lock):
  a watchdog started at launch, `/bin/sh` blocked on a pipe from the app,
  notices the app is gone and, only if the marker is there, runs
  `open -n "Love Around.app" --args --crashed`. A clean quit, an update or a
  force quit leave no marker. `--crashed` shows only the crash window: no
  menu bar item, no network, no updater, no login item. Without the watchdog
  the next launch finds the marker and shows «…неожиданно закрылся в прошлый
  раз». After 3 crashes in 10 minutes the window has no «Запустить снова».
  MetricKit's crash diagnostics, when macOS delivers them, go into the log.
- **Report:** «Скопировать отчёт» (crash window, «Сообщить о проблеме…», the
  menu, the settings footer, the sign-in failure block) writes
  `LoveAround-YYYY-MM-DD-HHMM.txt` to the temporary folder: version, macOS,
  arch, locale, time, account email and uid, the person's text, the crash,
  `log.1.txt`, `log.txt`, and for a crash macOS's own report from
  `~/Library/Logs/DiagnosticReports`. It goes on the clipboard as a file
  (`NSPasteboard.writeObjects([url])`), so ⌘V in Telegram attaches it;
  «Написать в поддержку» also opens https://t.me/LoveAroundHelpBot. Reports
  older than a day are deleted at start.

## Sign-in

- **Email:** `signInWithPassword`, falling back to `signUp` for a new address.
- **Google:** the app opens `https://lovearound.me/signin?state=<uuid>&key=<a
  one-time P-256 public key>`.
  The page signs in with the Firebase JS SDK (in-memory, nothing kept in the
  browser), seals uid, email and the refresh token to that key and redirects
  to `lovearound://signin?state=…&epk=…&box=…`, then signs out. Only this app
  can open the box (`SignInBox.swift`); it accepts only the state it
  generated.
- The session (uid, email, refresh token) is stored in
  `~/Library/Application Support/Love Around/session.json`, mode 0600.

## Links

- `https://lovearound.me/i/<uid>` → "Открыть приложение" →
  `lovearound://add/<uid>` → the add-contact form with name and color.

## Build

```sh
xcode-select --install   # Command Line Tools, Swift 5.9+
./build.sh               # → dist/Love Around.app, dist/LoveAround.dmg
./publish.sh             # → the GitHub release v0.2.<N> + appcast (the key: only in CI)
```

`swift test` checks `AnyoneWait.swift` (`Tests/NeededTests`; it needs Xcode, not
only the Command Line Tools). The file is Foundation only, so on Linux it and
its test also run as a package of their own, named `Needed`, in `swift:5.10`.

With a "Developer ID Application" identity in the login keychain, `build.sh`
signs the app with it (hardened runtime, Sparkle's helpers inside out), then
signs, notarizes and staples the .dmg via the notarytool keychain profile
`lovearound` (`xcrun notarytool store-credentials lovearound …`). The first
signing asks "codesign wants to sign using key…": "Always Allow" adds
codesign to that key's access list, and later builds sign without a prompt
(until then the build waits on the dialog). Without the identity the build is
ad-hoc signed (`codesign -s -`), not notarized: on first launch macOS asks to
confirm in Privacy & Security (steps are on the site).
`publish.sh` releases `dist/LoveAround.dmg`; `https://lovearound.me/download/LoveAround.dmg`
redirects to the latest release.

Releases normally come from GitHub Actions: **Actions → Release → Run
workflow** (or `gh workflow run release -R lovearound-me/mac`) builds, signs
and notarizes on a macOS runner and publishes from Linux, with the same two
scripts. The secrets it needs are listed in `.github/workflows/release.yml`.

The release page says what changed: `publish.sh` lists every
`Release-note: …` line in the messages of the commits since the last release,
oldest first. So a commit people would notice carries one line per change,
written for them (e.g. `Release-note: A contact's color is the same on every
device.`), and one they wouldn't (keys, CI, refactoring) carries none; a
squash-merged PR keeps its line when it is in the merge message. A release
with no such line says "Small fixes under the hood." and warns in the run.

## Updates

[Sparkle](https://sparkle-project.org) 2, a SwiftPM dependency; `build.sh`
copies `Sparkle.framework` into `Contents/Frameworks`. The app reads
`https://lovearound.me/download/appcast.xml` every hour (`SUFeedURL`,
`SUScheduledCheckInterval` in `Resources/Info.plist`), downloads a newer
`CFBundleVersion` (100 + the commit count of this repository; the version is
`0.2.<count>`, and the 0.1.x builds, up to build 92, came from the old shared
repository) in the background and installs it as
soon as the app isn't the active one, then relaunches. The first check is
15 seconds after the start. After a start that ended early (a crash, or a
kill no handler sees, within its first two minutes: `Crash.noteIfEndedEarly`
reads the crash marker's creation and modification times, and `markLived()`
moves the latter on at two minutes) the next start looks for an update before
the network (`Updates.firstAfterCrash`, before `model.start()`) and installs a
build it finds at once, so a build that crashes is replaced without a download
by hand. It holds the start for 8 seconds at most when there is nothing new.

`build.sh` writes `dist/LoveAround.version` (build number, version and
`notarized` / `signed` / `adhoc`) next to the dmg. Test builds go with
`NOTARIZE=0` (signed, no wait on Apple); `publish.sh` refuses anything
but `notarized` unless `ALLOW_UNNOTARIZED=1`, makes the GitHub release
`v<version>` of this repository with the dmg and an appcast that points at it,
and signs the dmg
with the EdDSA key from the environment (`SPARKLE_KEY`). The private key is
only in the GitHub secret `SPARKLE_KEY` and in the owner's password manager,
never in a file on a dev machine, so releases go through the workflow. The
public half is `SUPublicEDKey`. Lose the key and the installed apps can't be
updated any more.
lovearound.me/download/appcast.xml and /download/LoveAround.dmg redirect to
the latest release (firebase.json in the site repo).
