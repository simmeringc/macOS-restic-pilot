# Working on Restic Pilot

**Native macOS backup and recovery built on `restic` and Backblaze B2 (or any restic repository).** Follow [the reliability and recovery goal](docs/goals/restic-pilot-reliability-and-recovery-goal.md) and resume from the verified checkpoint in [docs/plans/README.md](docs/plans/README.md#current-work). Documentation and command examples never authorize live repository writes, Keychain secret extraction, deployment, or release.

## Start here

1. Check the Git root, branch, worktrees, staging, working tree, and scoped instructions. Keep one writer per checkout and preserve other sessions' work.
2. Read [README.md](README.md), [docs/plans/README.md](docs/plans/README.md), [architecture.md](docs/engineering/architecture.md), and [interface.md](docs/design/interface.md) before editing. Treat `docs/plans/archive/` as historical reference only; exclude it from routine context gathering unless investigating prior decisions or regressions.
3. Use [agent-plan.md](docs/plans/agent-plan.md) when delegating. Master (Gemini 4 Neon) owns scope, architecture, frozen contracts, serial integration, independent reviews, verification, and Git; scoped worktree executors (GPT-6.3 Astra) implement bounded vertical slices.

## Engineering boundaries

- **Native app + independent scheduled jobs:** `Sources/BackupMonitor/` is a Swift 6 macOS 15+ app (`SwiftUI` + `AppKit`). `backup/bin/restic-data*` and `backup/launchd/*.plist` run independently under `launchd` so backups continue even when the app is closed.
- **Shared configuration & scoped evidence:** Settings live in `~/.config/backup-monitor/` (`config`, `backup-paths`, `excludes`, `mirror-rules`). Operational logs and state live under `~/Library/Logs/restic-data/<sha256(repo\0host)>/` so switching destinations never mixes histories.
- **Repository & secret safety:** Never run destructive backup commands (`restic forget`, `restic prune`, `restic key`, `restic unlock --remove-all`) or extract secrets from Login Keychain (`security find-generic-password -w`) against live repositories during development or tests. Never probe live cloud storage during automated checks.
- **Test hygiene:** All automated tests (`make test`: `swift test`, `backup/tests/install-test.sh`, `backup/tests/script-test.sh`, and any additional shell test suites) must run in isolated temporary directories (`mktemp -d`) with synthetic fixtures, stand-in `launchctl`/restic binaries, or throwaway local restic repositories. Never write to real `~/.config/backup-monitor/`, `~/Library/Logs/restic-data/`, `~/Library/LaunchAgents/`, or `~/Applications/Restic Pilot.app` during tests.
- **Privacy in Git:** Keep personal names, private local paths, real bucket names, Keychain items, credentials, and live logs out of commits, docs, fixtures, and commit messages. Use neutral role terms (`the owner`, `operator`) and placeholder names (`my-backup-bucket`, `my-mac`).
- **Live rollout boundaries:** Installing scripts (`make install`) and rebuilding/replacing `~/Applications/Restic Pilot.app` (`scripts/build-app.sh`) require explicit authorization from the owner.

## Project skills

Use shared skills by ID when relevant: `ui-ux-congruence-audit` alongside [interface.md](docs/design/interface.md) for UI work, `clear-eyes` for scoped reviews, and `app-autopilot` for cross-provider execution loops. This repository ships no project-local skills.

## Coordinate work

Index runnable goals in [docs/goals/README.md](docs/goals/README.md). Keep each goal in `docs/goals/<project>-<outcome>-goal.md` and link it bidirectionally with `docs/plans/`.

Follow the [plan lifecycle](docs/plans/README.md#plan-lifecycle) for multi-step work. Record durable technical decisions once in [architecture.md](docs/engineering/architecture.md#change-control) and link to them elsewhere. Keep [docs/plans/README.md](docs/plans/README.md) as the single living milestone tracker (Master-only edits during autopilot).

### Isolated worktrees

Use separate branches and worktrees for parallel writers with strictly disjoint file ownership. Never seed worktrees from live config or logs. Clean up temporary directories and verify zero stray test processes remain before handoff.

## Verify and publish

- Run `make test` (`swift test`, `backup/tests/install-test.sh`, `backup/tests/script-test.sh`, and any added test scripts) and verify `zsh -n` syntax on modified shell scripts.
- Verify every modified surface and reverse state (offline/reconnect, empty repo, missing config, cancelled command, rollback).
- Check Markdown links, anchors, whitespace, and privacy (zero secrets, personal names, or private paths) before committing.
- Use atomic Conventional Commits (`type(scope): summary`, lowercase type and scope, imperative verb, <= 72 chars, no trailing period, no co-author attribution). Report verified checks, limitations, commit SHAs, and push status.
