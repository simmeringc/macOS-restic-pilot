# macOS Restic Pilot plans and progress

The outcome is in the [reliability and recovery goal](../goals/restic-pilot-reliability-and-recovery-goal.md).

## Now

**Version 1.1 released · December 23, 2026.** This is the final planned version. The planned upgrades to speed, safety, recovery and design are done, along with full menus and shortcuts. It is installed on the owner's Mac. No work is active.

## Next

Nothing is scheduled. Small, optional improvements are listed at the end of [Evidence and risks](archive/build-log.md#evidence-and-risks) in the build log.

## Open decisions

None.

## How plans work

1. **Start.** Work with several steps gets a `<topic>-plan.md` here with the outcome, scope, steps, checks and how to undo it. A small change needs no plan.
2. **During.** Keep progress in that plan. Record lasting technical decisions in [architecture.md](../engineering/architecture.md#change-control).
3. **Finish.** Move what stays true into the file that owns it, move the plan to the [archive](archive/README.md), fix the links and update **Now**. Replace the text here instead of adding to it.

A plan never gives permission to touch live backups, install or release.
