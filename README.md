<p align="center"><img src="docs/icon.png" width="128" alt="Slop Cleaner icon"></p>

<h1 align="center">Slop Cleaner</h1>

<p align="center">A little broom in your Mac's menu bar that keeps CPU and RAM clean.<br>
It notices what's been left running (idle emulators, old dev servers, forgotten AI agent sessions, stuck processes) and helps you clear it, without ever touching what you're using.</p>

<p align="center">
  <img src="docs/screenshot-now.png" width="380" alt="The Now tab">
  &nbsp;
  <img src="docs/screenshot-automate.png" width="380" alt="The Automate tab">
</p>

## Why

When you work with AI coding agents, a lot gets left behind: an Android emulator idling at 11 cores, a dev server from last week, dozens of agent sessions each holding a gigabyte. Your fans spin up and you don't know why. Slop Cleaner watches quietly (about 1% of one CPU core) and tells you, in plain words, what's worth shutting down.

## What it does

- **Shows what's using your Mac**: CPU, memory, swap and heat at a glance, with every app, emulator, simulator, dev server and agent session grouped into things you recognize. Search by name, port or pid.
- **Tells you when something is worth stopping**, with a Mac notification and a button that does it:
  - an Android emulator or iOS simulator burning CPU that nothing is driving,
  - a dev server (Expo, Metro, Vite, Next, Uvicorn…) nothing has connected to in a long time,
  - a process stuck at 100% of a core,
  - idle Claude Code sessions holding memory,
  - leftover agent tools (headless browsers, MCP servers) whose session already ended,
  - real memory pressure (not just swap, which is normal on a Mac).
- **Last used, for everything**: last in front for apps, last client for servers, last driven for emulators, last activity for Claude sessions. When it hasn't seen something used, it says "since Slop Cleaner started", never more than it knows.
- **Sweep**: one button cleans everything on the list that's safe right now. It never includes your apps.
- **Automate**: optionally close things after they've gone *unused* (not just open) for a while, with a 5-minute heads-up and a "Keep it running" button.
- **Smart timing**: instead of one fixed number, it learns how you use each item (your usual breaks with it) and gives more time to anything you brought back after it was closed. For a headless Android emulator using at least four cores for most of the last five minutes, Smart warns after ten unused minutes and shuts it down five minutes later if it is still busy and safe to close. Reservations, active clients, Keep and fixed timers still take precedence. What it learns stays on your Mac.
- **Lower search priority when busy** is optional in Automate. After 20 seconds at 90% CPU, Slop Cleaner lowers the macOS scheduling priority of busy grep, rg, git log and git grep commands from the Claude and Codex desktop apps. It restores priority below 75% CPU, when switched off or on normal quit. These searches can take longer. Builds, tests and parent sessions keep their priority.
- **Answers "why are my fans loud?"**: when your Mac is warm or busy, it shows where the load comes from (work in progress like builds and agent sessions, devices and servers left running that nothing is using, macOS's own background jobs like Spotlight and Photos analysis, your apps), even when nothing is safe to clean.
- **Flags apps that don't close**: if an app is asked to quit and stays open (usually it's asking about unsaved work), it shows up on the list with a "Show it" button.
- **Clears leftover files** (see below): test recordings, build caches and finished git worktrees that agents leave behind, with a "Disk free" reading in the header and a card when space runs low.
- **Fixes a fight over your clipboard**: when two copies of Xcode's DeviceHub run, each syncs the clipboard with your simulators, so what you copy gets replaced and pasting can hang. A card offers to quit the newer copy.

## Leftover files

Agents and dev tools leave files behind that nothing reads again. Slop Cleaner normally checks caches every 30 minutes and Git worktrees every six hours. When space is low, it checks caches every ten minutes and worktrees hourly. Scheduled checks wait if the CPU is busy. Automate → Leftover files has two switches.

- **Clear caches and build leftovers** has a checkbox for each kind. By default, Slop Cleaner clears up to 10 GB of eligible Android and Xcode intermediates, temporary simulator builds and Gradle build cache entries per check when physical free space falls below 80 GB. It checks for active builds, open files and shared QA locks before clearing. Release artifacts are kept. Test recordings, simulator temp files and app-update downloads are opt-in.
- **Remove finished git worktrees** (off until you turn it on): a worktree is announced first ("Removing 3 finished worktrees in 30 minutes", with **Keep them**), every one listed has a **Keep** button (kept for 30 days), at most 10 go per check, and **Bring back** re-creates any removed in the last week, on its branch.

Below 80 GB free, **Unused Gradle build cache** also enables Gradle's own cache maintenance. It expires generated caches after three idle days and runs at most once every six hours. Slop Cleaner checks for active builds, shared QA locks, open cache files and Gradle daemon status before launching the cached Gradle distribution offline. The Gradle section reports the last pass and its measured change in free space.

The "Clean up files" button in Now leaves Git worktrees alone. Review those in Automate. After cleanup, Now and Automate show the size of the files removed and the measured change in physical free space. The same view shows local Time Machine snapshots, macOS's reclaimable estimate for the volume and the latest automatic purge reported by macOS.

| Kind | Where, exactly | Left alone until |
|---|---|---|
| Test recordings inside simulators | `…/CoreSimulator/Devices/<UDID>/data/Containers/Data/InternalDaemon/<id>/tmp/Attachments/*`, only in Apple's test manager's container | 6 hours old |
| Simulator clipboard temp files | `…/Devices/<UDID>/data/tmp/CoordinatedZipFile*` | 1 hour old |
| Unused Gradle build cache | `~/.gradle/caches/build-cache-1/<32 hex>` | a day without use, while the cache lock is available |
| Old Android build intermediates | Git-ignored compiler output under `android-native/<module>/build` in idle linked worktrees | three days without checkout or build activity |
| Old Xcode build data | Compiler intermediates and caches within a project's `DerivedData` | three days without project or build activity |
| Temporary simulator build output | Recognized Xcode cache folders, static libraries and ad-hoc signed simulator debug apps in Claude scratch sessions | two days without activity, with no open references to the session |
| Leftover app-update downloads | `~/Library/Caches/*.ShipIt`, 50 MB or more, excluding Chrome and Chromium | untouched for 2 days |
| Finished git worktrees | linked worktrees of repositories something on your Mac works in | see below |

In **Automate → Leftover files**, expand the finished worktrees list to review the full batch. Its removal button applies only to the reviewed worktrees. Worktree scans run separately from cache checks and wait for lower CPU usage when scheduled automatically. If you opt in to automatic worktree cleanup, it runs below 80 GB free after a 30-minute heads-up.

Slop Cleaner removes linked worktrees with ordinary `git worktree remove`. It checks for running processes, open files and recent Claude sessions. It preserves locked or Codex-managed worktrees, potential shared-device use, Git activity in the last day, local changes, unique ignored files and packaged builds. It verifies the commit using live remote refs or the exact head of a finished pull request. Each removal is logged with the command that re-creates the checkout.

Everything is checked again right before it's deleted, on the file as it is at that moment: a plain path inside your home folder, not a link, yours, the exact shape above, and still unused. Time Machine snapshots holding space while the backup drive is away get their own card; those are only ever deleted from its button.

## Your apps are yours

Apps you open yourself (Spotify, your browser, your editor, Slack…) are never closed for you. Slop Cleaner tells them apart by where they live: anything inside an app bundle (like `/Applications/Spotify.app`) is that app, and the things it cleans up are recognized by what they are (an Android emulator process, a simulator, a dev server like Vite or Expo, a Claude Code session). Automate has no setting for apps at all, Sweep skips them, and an app that's open but idle is never even suggested. The one exception: if an app's main process is stuck at a full CPU core for 15+ minutes while you're not using it, or an app you haven't used in 6+ hours keeps half a core busy in the background (an editor re-scanning a repo that agents keep changing, say), you'll see a card, and only if you click its Quit button does it get a polite ⌘Q (it can still ask you about unsaved work).

## It never breaks what you're using

Every stop goes through one final check, made at that moment, that nothing can get around (not a button, not Sweep, not Automate). It refuses to stop:

- **anything that's part of macOS** (WindowServer, Finder, Dock, launchd…), anything owned by the system or another user, or signed by Apple as part of the OS,
- **anything in use right now**: the app in front (and its tabs and helpers), anything with a connection open to it, an emulator or simulator being driven by tests, a Claude session used in the last 30 minutes and anything it started,
- **parts of an app** (browser tabs, helpers, extensions, an app's own background work). It only ever quits a whole app politely (like ⌘Q) so the app can ask about unsaved work. It never force-quits an app,
- **your shells and terminals, databases** (Postgres, Redis, MySQL…), **Docker**, the Claude app, and itself.

Background plumbing doesn't count as use: adb's server stays connected to every emulator, a simulator panel or log viewer only watches, and an idle `idb_companion` often outlives its last command. Driving means an `adb` command, Maestro, a test run, `xcodebuild` or `simctl` acting on the device.

Emulators are shut down with `adb emu kill` (their snapshot is saved) and simulators with `simctl shutdown` (apps and data stay). Claude Code sessions in the Claude desktop app keep all their history and start again when you open them. Sessions you run in a terminal are shown but never stopped.

## Install

You build it on your own Mac (it takes about a minute). You need:

- macOS 15 or later
- Xcode, from the App Store (open it once after installing so it can finish setting up)
- [Homebrew](https://brew.sh)

Then, in Terminal:

```bash
brew install xcodegen
git clone https://github.com/Jaiashar/slop-cleaner.git
cd slop-cleaner
./scripts/build.sh
```

That builds the app, puts it in `~/Applications/Slop Cleaner.app` and opens it. Look for the broom in your menu bar and click it. When macOS asks, allow notifications.

If you'd like it to start with your Mac: click the broom, then the gear icon, and turn on **Open at login**.

**Update** to the latest version:

```bash
cd slop-cleaner && git pull && ./scripts/build.sh
```

**Uninstall**: quit it from its menu (Quit), then:

```bash
rm -rf ~/Applications/"Slop Cleaner.app" ~/Library/Application\ Support/"Slop Cleaner"
defaults delete io.github.jaiashar.slopcleaner
```

## Using it

- **Click the broom** to see what's running and what's worth a look. The menu bar broom gets little dust specks as your CPU gets busier, and an orange or red dot when there's something to clean.
- **Click a row** to see when it was last used, why it is or isn't safe to stop, and what stopping it does.
- **Cards** have a button (Shut down, Quit, Stop…) and a ⋯ menu to snooze or never suggest that again.
- **Automate** tab: turn on the kinds of things you'd like closed automatically. Apps and system processes are never closed automatically.
- **Settings** (gear icon): how quick it is to speak up (Relaxed / Normal / Eager), notifications, quiet hours, open at login, and the list of things you said not to suggest again.

## Privacy

Slop Cleaner stores its history on your Mac. Worktree checks can use the GitHub CLI to look up pull requests and Git to verify commits against the configured origin before removal. It reads process information from macOS, and, if you use the Claude desktop app, that app's local session records (read-only) to show session names and when they were last used. Its own data (an action log, recent history and learned habits) lives in `~/Library/Application Support/Slop Cleaner/`.

## Notes

- Signing: `build.sh` uses your Apple Development certificate if you have one, otherwise it signs the app for your Mac only. Both work.
- If notifications don't appear, check System Settings → Notifications → Slop Cleaner.
- Built and tested on macOS 27 with Xcode 27 on Apple silicon. The app is built for both Apple silicon and Intel.
- Optional, for teams sharing test devices: if a device is "reserved" by a lock folder, Slop Cleaner won't stop it. See `Sources/Grouping/DeviceInfo.swift`.

## For developers

```bash
./scripts/build.sh test        # run all tests, including read-only process and disk audits
./scripts/snapshot.sh out.png  # render the running app's popover to a PNG ("demo" renders made-up data)
./scripts/make-icon.sh         # regenerate the app icon
```

The code is SwiftUI + AppKit with no dependencies. `project.yml` (XcodeGen) generates the Xcode project.

- `Sources/Sampling`: reads processes, sockets and system stats (libproc, sysctl)
- `Sources/Grouping`: turns ~2,000 processes into things you recognize
- `Sources/Rules`: what's worth suggesting, safety, Smart timing
- `Sources/Actions/Guard.swift`: the final check before anything is stopped
- `Sources/UI`: the popover, cards, Automate and settings

## License

MIT. See [LICENSE](LICENSE).
