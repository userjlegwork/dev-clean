# DevClean

A small menu-bar app that keeps an eye on RAM, swap and disk on a dev Mac and
(eventually) cleans up the things that pile up: stale dev servers, caches, old
worktrees.

## Build and run

```bash
swift test                     # core logic tests
./scripts/bundle.sh            # build/DevClean.app (ad-hoc signed)
./scripts/bundle.sh --install  # also copy to ~/Applications
open build/DevClean.app
```

`swift run DevClean` also works for quick iteration, but "Launch at login"
needs the bundled app.

## Layout

- `Sources/DevCleanCore`: system reading, no UI. `SystemMetrics` (memory via
  `host_statistics64`, swap, disk, boot time), `ProcessScanner` (per-process
  footprint via `proc_pid_rusage`, grouped by app bundle), `Insights` (rules
  that turn a snapshot into warnings).
  `DevServerScanner` reads argv and cwd for likely processes, classifies dev
  servers and groups them by git checkout (or Postgres data dir);
  `ProcessStopper` sends SIGTERM (SIGINT for Postgres), waits, then SIGKILLs,
  re-checking each PID's start time so a reused PID is never hit.
  `StopPlanner` decides what the ✕ on a "Top memory" row may stop: never macOS
  itself, DevClean, or servers in protected folders and their children.
  `ProjectGrouper` lists dev processes there by project (git checkout, or the
  folder a script runs in), so ✕ stops one project's processes. Projects in
  protected folders are locked, Postgres keeps its own row, and coding agents
  (Claude, Codex…) with what they start are kept out of the project's row. Apps
  are asked to quit normally (so they can offer to save) and other processes
  get their stop signal; nothing is killed unless you then click Force stop,
  offered for 2 minutes on a row that didn't exit.
- `Sources/DevClean`: SwiftUI `MenuBarExtra`, polling every 5 s while the
  dashboard is open and every 30 s otherwise. Protected
  folders and the stale cutoff are stored in `UserDefaults`.
- `Support/Info.plist`: bundle metadata (`LSUIElement`, so no Dock icon).
- Cleanup (`CleanupCatalog`, `CleanupRunner`): each target either empties a
  cache folder, removes old `name-<version>` folders, or runs the tool's own
  command (`uv cache clean`, `pnpm store prune`, `xcrun simctl …`). Deletes
  only real folders at least two levels inside home, refuses symlinks, and
  won't run while a blocking process (Xcode, Simulator, Playwright browsers,
  a running npm, pnpm, pip or brew install…) is alive. Caches are deleted
  outright since they rebuild; nothing here goes to the Trash because that wouldn't free space. Every run is appended to
  `~/Library/Logs/DevClean/cleanup.log` (JSON lines).
- Worktrees (`Worktrees`): finds the repositories behind Codex worktrees (plus
  any added by hand) and lists their linked worktrees. One is removable only
  if it has no uncommitted or untracked changes, no commits missing from every
  remote, no process running inside it, and isn't locked or protected.
  Removal is plain `git worktree remove` (no `--force`), so git refuses too if
  anything changed since the check. Worktrees whose files iCloud has offloaded
  are left alone: `git status` would download every file. Last activity is
  the latest of the last reflog entry (not the reflog's file date, which
  `git gc` rewrites), the index's date (editors and prompts refresh it) and the
  newest file outside `node_modules`. DevClean's own `git status` runs with
  `--no-optional-locks`, so it never counts as activity.
  Folders under `~/.codex/worktrees` that no repository lists any more
  ("leftover") show up too. Git can't check them, so one is deleted only if
  nothing runs inside, no file changed in the last day, and any
  full clone in it has no uncommitted or unpushed work; only direct, real
  (non-symlink) children of `~/.codex/worktrees` are ever deleted.
- Disk usage (`DiskUsage`, `UsageHistory`, `Growth`): sizes every folder in
  home, `~/Library` split by app (Application Support and Caches one level
  deeper), `~/.codex` by subfolder, `/Applications` and Homebrew, and labels
  each (rebuilds itself, your files, managed by an app). Other apps' sandboxes (`~/Library/Containers`,
  so Docker's disk), cloud mounts and photo libraries aren't opened, since macOS
  would ask for permission; they show as "Everything else". Scans in
  the background shortly after launch, every 6 hours if free space changed by
  1 GB (at least every 20 hours), and when it drops by 3 GB, at most hourly
  (`Growth.shouldScan`). They wait while the Mac is busy, hot or in Low Power
  Mode, and routine ones also on battery (`ScanConditions`). A switch in
  Settings turns them off, growth warnings included; snapshots are kept for 14 days in
  `~/Library/Application Support/DevClean/usage-history.json`. A folder that
  grew 3 GB or more since a scan 15 minutes to 24 hours earlier becomes a
  warning (and a notification).
- Scan cost (`FileTree`, `LowPriority`): folders are walked with `fts`, one at a
  time at background priority when nobody asked for the scan, two at a time when
  someone did. The walks run on a dispatch queue because a `Task` awaited by the
  UI is raised to the UI's priority. After a cleanup only what was cleaned is
  measured again.
- Free up space (`FreeUpPlan`): the button under the Disk bar cleans, after one
  confirm, the caches ticked by default that nothing is using, and removes
  worktrees that pass the same strict checks as automatic removal. It lists
  what goes first and re-checks each item right before it goes. Sizes are
  measured once a day in the background, only while the Mac is idle and the
  dashboard is closed; Storage sections opened with older sizes measure again.
- Large files (`LargeFileFinder`): Spotlight for home plus a walk of
  dot-folders (which Spotlight skips), ignoring phone/iCloud mounts. Files go
  to the Trash; anything under `~/Library` or open in a process (`lsof`) can
  only be revealed.

- Automation (`NotificationPolicy`, `AutoCleanPolicy`): warnings and critical
  insights become notifications (a warning at most once a day, a critical one
  every 6 hours, a worse one right away; growth counts per folder). Each alert
  has a button for what to do about it and an ✕ that hides it on the same
  schedule (`InsightDismissals`). Opt-in automatic cleanup, when free
  space is low, every 2 days or weekly (at most daily; schedules wait while the
  Mac is busy), runs only caches that rebuild themselves (uv, npm, pnpm unused,
  Bun, pip, Homebrew), skipping anything in use; uv also waits until no `uv`
  process runs. A separate switch, off by default, also removes worktrees
  (`Worktrees.reasonsToKeep`): on top of the manual checks they need 7 days
  without activity and no ignored file that exists nowhere else (a `.env` that
  differs from the main checkout's keeps the worktree). Leftover folders stay
  manual. Settings live in the gear tab.

Read-only checks against this machine (they stop and delete nothing):

```bash
DEVCLEAN_LIVE=1 swift test --filter LiveDevServerScan
DEVCLEAN_LIVE=1 swift test --filter LiveCleanupPreview
DEVCLEAN_LIVE=1 swift test --filter LiveWorktreePreview
DEVCLEAN_LIVE=1 swift test --filter LiveDiskUsage
```

## Releasing

`scripts/release.sh` builds a universal (Apple silicon + Intel) app, signs it
with Developer ID and the hardened runtime, notarizes and staples it, and
packages `build/DevClean-<version>.dmg` that opens on any Mac without
Gatekeeper warnings. Bump `CFBundleShortVersionString` and `CFBundleVersion`
in `Support/Info.plist` first.

One-time setup (needs the paid Apple Developer Program):

1. developer.apple.com → Certificates → **+** → *Developer ID Application*;
   download it and double-click to add it to the login keychain.
2. Create an app-specific password at account.apple.com, then store the
   notary credentials in the keychain (prompts for that password):

   ```bash
   xcrun notarytool store-credentials devclean --apple-id <apple id> --team-id <team id>
   ```

Then:

```bash
scripts/release.sh --check          # is the certificate and profile set up?
scripts/release.sh --skip-notarize  # sign and package only (ad-hoc without a certificate)
scripts/release.sh                  # full release
```

Local builds (`bundle.sh`) also use the hardened runtime, so anything it
would break shows up before a release.

## Roadmap

| # | Scope | Status |
|---|---|---|
| M0 | Menu-bar scaffold, bundling, launch at login | done |
| M1 | Read-only dashboard: RAM, swap, disk, uptime, top apps/processes, insights | done |
| M2 | Dev-server finder (runserver, vite, esbuild, celery, postgres) with protected folders; stop gracefully | done |
| M3 | Storage tab: cache cleanup (uv, npm, pnpm, Bun, pip, Homebrew, DerivedData, simulators, old Playwright browsers) with preview, blockers, log | done |
| M4 | Worktree cleanup with safety checks (dirty, unpushed, in use, iCloud) and large-file finder | done |
| M5 | Notifications and scheduled safe cleanup | done |
| M6 | Developer ID signing and notarization | scripted; first signed release needs a Developer ID |
| M7 | Quit or force stop apps and processes from Top memory | done |
| M8 | Top memory by project; alerts with a direct action and dismiss | done |
| M9 | One "Free up space" button for preselected caches and idle worktrees | done |
| M10 | Lighter background scans; automatic cleanup every 2 days and of idle worktrees | done |

Space freed should be reported from free-space before/after, not file sizes:
APFS clones mean deleting a cache can free much less than its size (clearing
34.5 GB of uv cache freed about 10 GB).
