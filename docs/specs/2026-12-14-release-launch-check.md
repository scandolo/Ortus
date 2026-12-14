# Spec: a release that can't start is never published, and a crash-looping Ortus can still update itself

Status: proposal for the maintainer (written by the weekly research routine, not triaged).
Source: "Our PRs doubled every 45 days. Here's how code review kept up." (claude.dev, 8 Dec 2026),
https://claude.dev/blog/our-prs-doubled-every-45-days/

## What changes and why

Every push to `main` that touches the app publishes a release, and users install it from Settings. Nothing in CI ever
*launches* the bundle it publishes: `release.yml` builds, signs, notarizes and uploads; `checks.yml` runs `swift build`
and `OrtusCoreChecks`. A build that compiles but crashes or hangs on launch (a bad preference migration, a keychain
read, a font registration, a `@StateObject` initialiser, a SwiftUI scene that traps) ships to everyone.

That case is the worst one for Ortus, for the same reason the post singles out the Claude Code CLI startup path:
*the cost of recovering from a crash on startup, before auto-update kicks in, is much higher than recovering from a
bug later on.* Ortus's only way to fix itself is the updater, and the updater only runs once the app is up:

- `OrtusApp.init` (`Ortus/OrtusApp.swift:120-131`) registers fonts, migrates keychain credentials and preferences;
- then every `@StateObject` is created (`FocusManager`, `SlackService`, `ClaudeCodeService`, …, lines 111-117);
- only when the menu bar label appears does `updateService.startBackgroundChecks` run (line 184);
- and installing needs the user to open Settings and click (`UpdateService.downloadAndInstall`).

So a launch crash leaves every user stuck on the broken version, with launch-at-login on by default making it crash at
every login, until they find and re-download a fixed build by hand. The updater refuses older versions, so a fix has
to be a *newer* release, which the broken one can't fetch.

Two changes, cheapest first:

1. **Launch check in CI (the inner loop).** Before publishing, launch the exact bundle CI built and fail the release
   if it exits, crashes or doesn't reach "ready" within 30 seconds. Run the same check on PRs with a preview build.
2. **Recovery update (isolate the risk).** Shrink what must work for Ortus to fix itself: if the last two launches never
   became ready, check the feed first, before the rest of the app is built, and offer (or install) a newer verified
   release. This one changes behaviour and needs the maintainer's decision (see "Decisions for the maintainer").

## Source principle

- Isolate risk by design: keep the path that has to work for recovery as small as possible, and handle failures
  normally after it (the CLI startup example).
- Judge safety by outcomes (crashes, reverts, fix-forwards), and put a guard on every part so the whole system moves the
  right way. A release pipeline where merging is shipping needs an automatic guard on the one failure it can't undo.

## Evidence in the current code

- `.github/workflows/release.yml:107-112` builds with `./build.sh release`; the next steps notarize and publish. No step
  runs the app.
- `.github/workflows/checks.yml:36-40`: `swift build -c release` and `swift run OrtusCoreChecks` only.
- `Ortus/OrtusApp.swift:120-131` and `111-117`: everything above runs before `startBackgroundChecks` (line 184).
- `Ortus/Services/UpdateService.swift:72-100`: a failed check goes back to `.idle` silently; install is user-initiated.
- Recent history has several fix-forward releases (`#51` fixed the release build, `#52` a chat freeze, `#77` 27
  fresh-install fixes, `#78` a broken update swap): the pipeline relies on fixing forward, which only works while the
  app can start and update.
- Analytics is off until the user consents (`Ortus/Services/Analytics.swift:36-37`), so a CI launch sends nothing.

## The concrete change

### 1. `scripts/launch-check.sh <app> [seconds]`

A new script, used by both workflows and runnable on a Mac:

```bash
#!/bin/bash
# Launch a built Ortus bundle with throwaway settings and fail unless it reaches "ready".
set -euo pipefail
APP="$1"; WAIT="${2:-30}"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")
EXEC=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$APP/Contents/Info.plist")
READY="$(mktemp -d)/ready"
CRASHES=~/Library/Logs/DiagnosticReports
before=$(ls "$CRASHES" 2>/dev/null | grep -c "^$EXEC" || true)
trap 'pkill -x "$EXEC" || true; defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true' EXIT
ORTUS_READY_FILE="$READY" "$APP/Contents/MacOS/$EXEC" &
PID=$!
for _ in $(seq "$WAIT"); do
  sleep 1
  kill -0 "$PID" 2>/dev/null || { echo "Ortus exited during launch" >&2; exit 1; }
  [ -f "$READY" ] && break
done
[ -f "$READY" ] || { echo "Ortus didn't become ready in ${WAIT}s" >&2; exit 1; }
sleep 5   # still alive a few seconds after ready
kill -0 "$PID" 2>/dev/null || { echo "Ortus exited after launch" >&2; exit 1; }
after=$(ls "$CRASHES" 2>/dev/null | grep -c "^$EXEC" || true)
[ "$after" -eq "$before" ] || { echo "Ortus wrote a crash report" >&2; exit 1; }
echo "Ortus launched and stayed up"
```

Running the binary directly (not `open`) keeps the process ours to watch and kill. The trap deletes the throwaway
settings, as `CLAUDE.md` asks.

### 2. A "ready" signal in the app

In `OrtusApp`, where the menu bar label appears (`Ortus/OrtusApp.swift:181-185`), after `startBackgroundChecks`:

```swift
// Launch check (scripts/launch-check.sh): the app is up once its menu bar label shows.
if let path = ProcessInfo.processInfo.environment["ORTUS_READY_FILE"] {
    FileManager.default.createFile(atPath: path, contents: nil)
}
```

Nothing happens without the environment variable, so users see no change.

### 3. Workflows

`release.yml`, a step between "Build release" and "Notarize and package the dmg":

```yaml
      - name: Launch the release before publishing it
        run: scripts/launch-check.sh Ortus.app 30
```

(Use the path `build.sh release` writes; on the runner, `Ortus.app` with the release identity is fine: the runner is
thrown away, and the maintainer's Mac is never involved.)

`checks.yml`, after "Core checks":

```yaml
      - name: Launch a preview build
        run: ./build.sh preview && scripts/launch-check.sh "Ortus Preview.app" 30
```

A preview never registers a login item and never checks for updates, so this check only proves it starts. The
release step proves the signed, universal bundle starts.

### 4. (Needs a decision) Recovery update after failed launches

Sketch, in `OrtusCore` so `OrtusCoreChecks` can test it:

```swift
public enum LaunchHealth {
    /// Counts launches that never became ready. Call first thing in OrtusApp.init.
    public static func launchStarted(_ d: UserDefaults = .standard) -> Int {
        let n = d.integer(forKey: "launchesNotReady") + 1
        d.set(n, forKey: "launchesNotReady"); return n
    }
    /// Call when the menu bar label appears (same place as the ready file).
    public static func launchReady(_ d: UserDefaults = .standard) { d.set(0, forKey: "launchesNotReady") }
    public static func needsRecovery(_ failed: Int) -> Bool { failed >= 3 }  // this launch + 2 that never got ready
}
```

When `needsRecovery` is true, `OrtusApp.init` starts the feed check right away (before the rest of the app is built)
and, if a newer verified release exists, either posts a notification that opens the download page or installs it
without asking. Which one is the maintainer's call. A launch that crashes before `init` (dyld, a missing framework)
can't be helped this way. That is what part 1 is for.

## How to verify

- `scripts/launch-check.sh` on a Mac against `./build.sh preview`: passes; with a deliberate
  `fatalError()` in `FocusManager.init` on a scratch branch: fails with "Ortus exited during launch"; with an
  infinite loop before the label appears: fails with "didn't become ready".
- CI: the new `checks.yml` step is green on the PR that adds it; the release step is green on the first release after merge.
- Part 4: `OrtusCoreChecks` cases for `LaunchHealth` (counts up, resets on ready, needs recovery at 3).
- `swift build`, `swift run OrtusCoreChecks`.

## Risks and what it touches

- Touches CI (`release.yml`, `checks.yml`), a new script, one guarded line in `OrtusApp.swift`. Parts 1-3 change
  nothing for users.
- macOS runners can show a menu bar app (they have a GUI session); if a runner can't, the check fails loudly, not
  silently. Try it on the PR first.
- The first-launch welcome page opens a browser on the runner. Harmless there; `ORTUS_READY_FILE` could also skip it.
- Adds about a minute to each release and PR build.
- Part 4 changes how and when Ortus updates itself; it must not install during a focus session it can't see, so the
  safest default is "notify, don't install".

## Decisions for the maintainer

- Parts 1-3 (CI launch check): agent's proposal; no user-visible change.
- Part 4: whether to build it at all, the threshold (3 launches), and notify vs. install automatically.

## User experience impact

None for parts 1-3: they only stop a release that can't start from being published. Part 4, if chosen, changes what a
user stuck on a crashing build sees: a notification or an automatic update instead of nothing.
