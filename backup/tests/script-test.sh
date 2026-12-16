#!/bin/zsh
# Script tests for the scheduler, restore checks, watchdog and notifications. Everything runs in a
# temporary home folder with stand-in programs; it never touches the real settings, logs, Keychain
# or launchd, and never posts a notification.
setopt err_exit pipe_fail
SRC=${0:A:h:h}
T=$(mktemp -d "${TMPDIR:-/tmp}/bm-script-test.XXXXXX")
trap 'rm -rf -- "$T"' EXIT
pass=0
ok() { print -r -- "ok    $*"; (( pass++ )) || true; }
fail() { print -r -- "FAIL  $*"; exit 1; }

export HOME=$T/home BACKUP_MONITOR_CONFIG_DIR=$T/home/.config/backup-monitor TMPDIR=$T
mkdir -p "$HOME/.local/bin" "$BACKUP_MONITOR_CONFIG_DIR" "$HOME/Library/Logs/restic-data"
export PATH="$HOME/.local/bin:$PATH"
# The test watchdog always sees an idle system. Never query live processes.
print -r -- '#!/bin/zsh
exit 1' > "$HOME/.local/bin/pgrep"
for f in restic-data-config restic-data-watchdog; do cp "$SRC/bin/$f" "$HOME/.local/bin/$f"; done
# A nonexistent executable also protects the fixture from using a real installation.
print -r -- 'RESTIC_REPOSITORY="/nonexistent/repo"
RESTIC_HOST="test"
RESTIC_BIN="/nonexistent/restic"
WATCHDOG_HOURS=3' > "$BACKUP_MONITOR_CONFIG_DIR/config"
CALLS=$T/notify-calls
print -r -- '#!/bin/zsh
print -r -- "$1|$2" >> '"$CALLS" > "$HOME/.local/bin/restic-data-notify"
chmod +x "$HOME/.local/bin/"*
source "$HOME/.local/bin/restic-data-config"
LOG=$LOGDIR
mkdir -p "$LOG"
watch() { : > "$CALLS"; "$HOME/.local/bin/restic-data-watchdog"; }
now=$(date +%s)

# Fresh install: no backup has ever succeeded. It must stay quiet and start counting.
watch
[[ ! -s $CALLS ]] || fail "alerted on a fresh install: $(<$CALLS)"
[[ -s $LOG/watchdog-first-seen ]] || fail "the watchdog did not record when it first looked"
ok "no alert before the first backup, and the watchdog starts counting"

# Still no backup after the limit: now it alerts, with a sensible age.
print $(( now - 5 * 3600 )) > "$LOG/watchdog-first-seen"
watch
[[ $(<$CALLS) == "No backup in 5 hours|Last good backup: never." ]] || fail "wrong alert for a first backup that never came: $(<$CALLS)"
ok "alerts after WATCHDOG_HOURS without a first backup, counted from the first look"

# An old last success alerts; a recent one does not.
rm -f "$LOG/watchdog-first-seen"; print $(( now - 5 * 3600 )) > "$LOG/last-success"
watch
[[ $(<$CALLS) == "No backup in 5 hours|Last good backup:"* ]] || fail "no alert for an old last success: $(<$CALLS)"
print $now > "$LOG/last-success"
watch
[[ ! -s $CALLS ]] || fail "alerted right after a successful backup: $(<$CALLS)"
ok "alerts for an old last success, stays quiet after a fresh one"

# A damaged first-seen file starts counting again; it never alerts with a nonsense age or stops the watchdog.
for bad in abc 12x '' 0 17914 $(( now - 400 * 86400 )) $(( now + 99999 )); do
  rm -f "$LOG/last-success"; print -r -- "$bad" > "$LOG/watchdog-first-seen"
  watch || fail "the watchdog failed on a first-seen file containing '$bad'"
  [[ ! -s $CALLS ]] || fail "alerted on a first-seen file containing '$bad': $(<$CALLS)"
  [[ $(<$LOG/watchdog-first-seen) == <-> ]] || fail "first-seen was not rewritten after '$bad'"
done
# A damaged last-success counts as no backup yet.
print -r -- 12x > "$LOG/last-success"; rm -f "$LOG/watchdog-first-seen"
watch || fail "the watchdog failed on a damaged last-success"
[[ ! -s $CALLS ]] || fail "alerted on a damaged last-success: $(<$CALLS)"
# A last-success from the future (a clock that was wrong) counts as now: fresh, so quiet.
print $(( now + 30 * 86400 )) > "$LOG/last-success"
watch || fail "the watchdog failed on a last-success from the future"
[[ ! -s $CALLS ]] || fail "alerted on a last-success from the future: $(<$CALLS)"
# After a successful backup the first-seen file is dropped, so a later loss of last-success starts fresh.
print $now > "$LOG/watchdog-first-seen"; print $now > "$LOG/last-success"
watch
[[ ! -e $LOG/watchdog-first-seen ]] || fail "first-seen survived a successful backup"
ok "a damaged first-seen or last-success file never causes a false alert, and first-seen is dropped after a success"

# The notify fallback passes text as AppleScript arguments, so quotes and backslashes are just text.
! grep -q 'osascript -e' "$SRC/bin/restic-data-notify" || fail "notify still builds AppleScript from the message"
payload='\" & (2+2) -- "quoted" \\'
out=$(/usr/bin/osascript - "$payload" x <<'APPLESCRIPT'
on run argv
  return item 1 of argv
end run
APPLESCRIPT
)
[[ $out == $payload ]] || fail "AppleScript arguments were not passed through as plain text: $out"
ok "notify passes the alert text as arguments, never as script source"

# Exercise the real wrapper against a stand-in executable. Keep the whole fixture
# beneath the temporary home, and bypass caffeinate so tests never affect sleep.
cp "$SRC/bin/restic-data" "$SRC/bin/restic-data-restore-test" "$BIN_DIR/"
sed 's|/usr/bin/caffeinate -i ||g' "$SRC/bin/restic-data-backup" > "$BIN_DIR/restic-data-backup"
cat > "$BIN_DIR/mock-restic" <<'MOCK'
#!/bin/zsh
print -r -- "$RESTIC_REPOSITORY $*" >> "$HOME/commands"
case $1 in
  backup)
    zmodload zsh/system || exit 9
    if zsystem flock -t 0 -f other "$HOME/Library/Logs/restic-data/.settings-lock" 2>/dev/null; then
      print -r -- "settings lock missing" >> "$HOME/commands"
      exit 9
    fi
    if [[ $MODE == stale-lock && -e "$HOME/stale-lock" ]]; then
      print -u2 -r -- "unable to create lock in backend: repository is already locked by PID 999 on test"
      exit 11
    fi
    if [[ $MODE == live-lock ]]; then
      print -u2 -r -- "unable to create lock in backend: repository is already locked by PID 555 on other-mac"
      exit 11
    fi
    print -r -- '{"message_type":"summary","snapshot_id":"12345678","files_new":1,"files_changed":0,"data_added_packed":120}'
    case $MODE in
      partial) print -u2 -r -- '{"message_type":"error","error":{"message":"permission denied"}}'; exit 3 ;;
      moved) print -r -- 'RESTIC_REPOSITORY="/nonexistent/other"' >> "$BACKUP_MONITOR_CONFIG_DIR/config" ;;
    esac ;;
  unlock)
    for arg in "$@"; do [[ $arg != --remove-all ]] || exit 9; done
    if [[ -e "$HOME/stale-lock" ]]; then
      rm -f "$HOME/stale-lock"
      print -r -- "successfully removed 1 locks"
    else
      print -r -- "repository mock opened"
    fi ;;
  forget)
    [[ " $* " == *" --retry-lock=15m "* ]] || exit 7
    [[ ! -e "$HOME/stale-lock" ]] || exit 11
    if [[ $MODE == forget-locked ]]; then
      print -u2 -r -- "repo already locked, waiting up to 15m0s for the lock"
      print -u2 -r -- "unable to create lock in backend: repository is already locked by PID 555 on other-mac"
      print -u2 -r -- "the \`unlock\` command can be used to remove stale locks"
      exit 11
    fi
    print -r -- "remove 2 snapshots" ;;
  stats)
    print -r -- '{"total_size":4096}' ;;
  check)
    [[ " $* " == *" --retry-lock=60m "* ]] || exit 7
    [[ ! -e "$HOME/stale-lock" ]] || exit 11
    if [[ $MODE == check-fail ]]; then
      print -u2 -r -- "Load(<data/abcd>, 1024, 0) returned error, retrying after 1s: unexpected EOF"
      print -u2 -r -- "Fatal: repository contains errors"
      exit 1
    fi
    print -r -- "no errors were found" ;;
  snapshots)
    /usr/bin/jq -cn --arg root "$HOME/Projects" '[{id:"12345678",time:"2020-01-01T12:00:00.000Z",paths:[$root]}]' ;;
  ls)
    [[ $3 == --recursive ]] || exit 7
    for file in "$HOME/Projects/"*(.); do
      print -r -- "{\"type\":\"file\",\"size\":1024,\"path\":\"$file\"}"
    done ;;
  restore)
    [[ $3 == --target && $5 == --include && $4 == "$TMPDIR"/restic-restore-test.* ]] || exit 7
    cp "$HOME/Projects/${6:t}" "$4/" ;;
  *) exit 8 ;;
esac
MOCK
chmod +x "$BIN_DIR/"*
print -r -- 'RESTIC_BIN="$HOME/.local/bin/mock-restic"
RESTIC_PASSWORD_FILE="$HOME/mock-password"
MIRROR_DIR=""' >> "$BM_CONFIG"
mkdir -p "$HOME/Projects" "$HOME/Other Folder"
printf '# Selected folders\nProjects\nOther Folder' > "$PATHS_FILE"
: > "$EXCLUDES"
print 1234 > "$LOG/last-success"
MODE=partial "$BIN_DIR/restic-data-backup" && fail "partial backup returned success" || rc=$?
[[ $rc == 3 && $(<$LOG/last-success) == 1234 ]] || fail "partial backup replaced last success"
grep -q 'WARN snapshot 12345678.*1 file unreadable' "$LOG/status.log" || fail "partial snapshot was not reported"
[[ $(wc -l < "$HOME/commands") -eq 1 ]] || fail "partial backup ran maintenance"
grep -Fq "backup $HOME/Projects $HOME/Other Folder " "$HOME/commands" || fail "missing unterminated final folder"
ok "a partial backup holds the settings lock, preserves last success and skips maintenance"
ok "backup includes the final selected folder without a trailing newline"

MODE=moved "$BIN_DIR/restic-data-backup" && fail "repository change was ignored" || rc=$?
[[ $rc == 1 && $(wc -l < "$HOME/commands") -eq 2 ]] || fail "maintenance ran after a settings change"
BM_EXPECTED_SCOPE="${BM_SCOPE%% *}" "$BIN_DIR/restic-data" snapshots 2>/dev/null && fail "wrapper accepted changed repository"
print -r -- 'RESTIC_REPOSITORY="/nonexistent/repo"
RESTIC_HOST="other"' >> "$BM_CONFIG"
BM_EXPECTED_SCOPE="${BM_SCOPE%% *}" "$BIN_DIR/restic-data" snapshots 2>/dev/null && fail "wrapper accepted changed host"
[[ $(wc -l < "$HOME/commands") -eq 2 ]] || fail "scope mismatch reached the stand-in"
ok "the wrapper and maintenance stop when the repository or host changes"

print -r -- 'RESTIC_HOST="test"
RESTORE_TEST_FILES=2' >> "$BM_CONFIG"
dd if=/dev/zero of="$HOME/Projects/file 1" bs=1024 count=1 2>/dev/null
touch -t 201901010000 "$HOME/Projects/file 1"
"$BIN_DIR/restic-data-restore-test" && fail "short restore sample passed" || rc=$?
[[ $rc == 4 ]] && grep -q 'WARN restore test  1024 bytes.*Matched 1 of 2 files' "$LOG/status.log" || fail "missing incomplete sample count"
cp -p "$HOME/Projects/file 1" "$HOME/Projects/file 2"
"$BIN_DIR/restic-data-restore-test" || fail "restore test did not sample the backed-up folders"
grep -q 'OK   restore test  2 files matched  2048 bytes' "$LOG/status.log" || fail "wrong restored file count"
ok "selected folders provide the sample when ~/.config is absent, and every requested match is required"

# The former sample size of 40 made a request for 41 impossible. Use a short
# sample of two above, then force this case to exercise the dynamic reservoir.
for n in {3..41}; do ln "$HOME/Projects/file 1" "$HOME/Projects/file $n"; done
print -r -- 'RESTORE_TEST_FILES=41' >> "$BM_CONFIG"
"$BIN_DIR/restic-data-restore-test" || fail "restore sample was capped below 41"
grep -q 'OK   restore test  41 files matched' "$LOG/status.log" || fail "requested sample was not checked"
ok "restore tests can check more than 40 files"

# Stale lock recovery and clearer maintenance failure reasons.
today=$(date +%Y-%m-%d)
month=$(date +%Y-%m)
print -r -- "$today" > "$LOG/last-prune"
print -r -- "$month" > "$LOG/last-check"
print -r -- "$month" > "$LOG/last-restore-test"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
: > "$HOME/stale-lock"
MODE=stale-lock "$BIN_DIR/restic-data-backup" || fail "backup did not recover from a stale exclusive lock"
[[ ! -e "$HOME/stale-lock" ]] || fail "stale lock was not removed during backup retry"
[[ $(grep -c ' backup ' "$HOME/commands") -eq 2 && $(grep -c ' unlock$' "$HOME/commands") -eq 1 ]] || fail "unexpected commands on stale-lock retry: $(<"$HOME/commands")"
grep -q 'OK   snapshot 12345678' "$LOG/status.log" || fail "recovered backup did not record OK"
ok "backup clears a stale exclusive lock and retries once"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
MODE=live-lock "$BIN_DIR/restic-data-backup" && fail "live lock was ignored" || rc=$?
[[ $rc == 11 && $(grep -c ' backup ' "$HOME/commands") -eq 1 && $(grep -c ' unlock$' "$HOME/commands") -eq 1 ]] || fail "unexpected commands on live lock (rc=$rc): $(<"$HOME/commands")"
grep -q 'FAIL exit 11  no snapshot  "unable to create lock in backend: repository is already locked by PID 555 on other-mac"' "$LOG/status.log" || fail "live lock failure reason missing: $(<"$LOG/status.log")"
grep -q '^Backup failed|unable to create lock in backend: repository is already locked by PID 555 on other-mac' "$CALLS" || fail "live lock alert missing: $(<"$CALLS")"
ok "backup does not retry a live lock and surfaces the lock error"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
rm -f "$LOG/last-prune"
: > "$HOME/stale-lock"
"$BIN_DIR/restic-data-backup" || fail "daily forget+prune failed with a stale lock present"
[[ ! -e "$HOME/stale-lock" ]] || fail "stale lock was not removed before forget+prune"
grep -q 'OK   forget+prune  removed 2 snapshots' "$LOG/status.log" || fail "forget+prune did not succeed: $(<"$LOG/status.log")"
grep -q 'OK   repository size 4096 bytes' "$LOG/status.log" || fail "repository size not recorded after forget+prune"
ok "daily cleanup clears stale locks before forget+prune and passes --retry-lock"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
rm -f "$LOG/last-prune"
MODE=forget-locked "$BIN_DIR/restic-data-backup" || fail "backup run failed when forget+prune failed"
grep -q 'FAIL forget+prune  "unable to create lock in backend: repository is already locked by PID 555 on other-mac"' "$LOG/status.log" || fail "cleanup failure reason missing: $(<"$LOG/status.log")"
grep -q '^Cleanup failed|unable to create lock in backend: repository is already locked by PID 555 on other-mac\. Details in restic-' "$CALLS" || fail "cleanup alert reason missing: $(<"$CALLS")"
ok "failed cleanup logs and alerts the real error reason"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
print -r -- "$today" > "$LOG/last-prune"
rm -f "$LOG/last-check" "$LOG/check-attempt"
: > "$HOME/stale-lock"
MODE=check-fail "$BIN_DIR/restic-data-backup" || fail "backup run failed when check failed"
[[ ! -e "$HOME/stale-lock" ]] || fail "stale lock was not removed before check"
grep -q 'FAIL check 5%  "Fatal: repository contains errors"' "$LOG/status.log" || fail "check failure reason missing or picked retry noise: $(<"$LOG/status.log")"
grep -q '^Backup check failed|Fatal: repository contains errors\. Details in restic-' "$CALLS" || fail "check alert reason missing: $(<"$CALLS")"
ok "monthly check clears stale locks and surfaces the real error without retry noise"

print "$pass script checks passed"
