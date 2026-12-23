# macOS Restic Pilot reliability, performance, and recovery upgrade

## Outcome

Upgrade macOS Restic Pilot from its `d03e0ce` baseline into a fast, zero-churn, trustworthy macOS personal backup and recovery application that cleanly replaces Dropbox and Google Drive — implementing all engineering, performance (DSC), UI/UX, and recovery recommendations in [2026-12-16-audit-upgrades-plan.md](../plans/archive/2026-12-16-audit-upgrades-plan.md), rolling out the verified build locally on this Mac, confirming live backups remain healthy, and delivering a plain-English summary of all changes.

## Scope

Follow [2026-12-16-audit-upgrades-plan.md](../plans/archive/2026-12-16-audit-upgrades-plan.md) through six sequential autopilot seams (`M1` → `M2` → `M3` → `M4` → `M5` → `M6`):

- **`M1` — Performance core & shell safety:** Eliminate background `restic stats` loops (`IDL`), remove hourly config-mirror `ctime` churn and redundant Homebrew API exports (`TTF`), and patch high-priority shell/config/classifier safety defects.
- **`M2` — Decoupled pruning, onboarding/Keychain safety & watchdog/restore reliability:** Decouple daily `forget` from configurable weekly `prune` (`AMP`), add protected read-only replacement-Mac recovery onboarding and transactional destination-scoped Keychain updates, and harden watchdog, notifications, and origin-pinned restore validation.
- **`M3` — UI/UX polish, real running phases & honest reporting:** Expose exact running job phases, tighten menu bar icons and bounded error panels, separate Verified vs. Self-reported Security claims, fix Storage calculations/caps/forecasting, and streamline Activity incident remediation.
- **`M4` — Dropbox/Drive recovery UX, trustworthy Coverage & upload attribution:** Add Snapshot-to-Restore actions, batched multi-snapshot search with real cancellation (`RTR`), four-state verified Coverage with nested roots and on-demand exclusion counting, and **"What drove storage growth?"** upload attribution.
- **`M5` — Recovery accelerators & secondary archive:** Add private incremental SQLite metadata index + Finder **"Show Backup History"**, resumable checkpointed large restores + repeatable disaster-recovery drills, and an optional independently managed secondary encrypted local archive destination.
- **`M6` — Final qualification, local rollout & summary:** Pass the full test and hygiene suite, install updated scripts (`make install`) and signed `~/Applications/macOS Restic Pilot.app` (`scripts/build-app.sh`), verify live backup health read-only (`restic-data-status`, `install.sh status`, running app, zero stale locks), and present a clear non-jargon summary of all UI/UX and engineering changes.

## Constraints

- Follow [AGENTS.md](../../AGENTS.md), [architecture.md](../engineering/architecture.md), and [interface.md](../design/interface.md).
- Keep all automated tests strictly isolated in temporary folders (`mktemp -d`) with synthetic fixtures or throwaway local restic repositories — never mutate live B2 repositories, extract Keychain secrets, or modify real settings/launchd during tests.
- Never use `restic unlock --remove-all`, never run live `restic forget`/`prune`/`key` during development, and never commit personal names, private paths, real bucket names, or secrets.
- Owner authorization for local rollout (`make install`, `scripts/build-app.sh`) applies **only at `M6`** after all `M1`–`M5` slices pass tests and independent review; do not deploy partial seams mid-chain.

## Acceptance criteria

- Every slice `1A`–`5C` merges cleanly to `main` after passing `make test` (`swift test` + all shell test suites), `zsh -n`, secrets/privacy scan, and fresh-context independent review (`0` Blocker / `0` Major).
- Idle app refreshes launch zero automatic `restic stats --mode raw-data` calls; unchanged config-mirror runs avoid hard-link `ctime` churn and redundant `brew bundle dump` calls; daily `forget` runs independently of weekly `prune` (`PRUNE_INTERVAL_DAYS=7` default).
- Every frozen UI/UX contract in [interface.md](../design/interface.md) is verified by unit/model tests and builds cleanly in release mode (`swift build -c release`).
- At `M6`, `make install` and `scripts/build-app.sh` succeed (signed with local certificate when present), both repo and bundled `install.sh status` report `Installed and current`, `macOS Restic Pilot.app` is running, live read-only `restic-data-status` confirms healthy backups with zero stale locks, and [docs/plans/README.md](../plans/README.md) records full verified evidence.

This goal was met on December 16, 2026. The results are in the [build log](../plans/archive/build-log.md).
