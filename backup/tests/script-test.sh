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
unset PHASE_LOG
mkdir -p "$HOME/.local/bin" "$BACKUP_MONITOR_CONFIG_DIR" "$HOME/Library/Logs/restic-data"
export PATH="$HOME/.local/bin:$PATH"
# Control the busy check without querying live processes.
print -r -- '#!/bin/zsh
[[ $MOCK_BUSY == yes ]]' > "$HOME/.local/bin/pgrep"
for f in restic-data-config restic-data-watchdog; do cp "$SRC/bin/$f" "$HOME/.local/bin/$f"; done
# A nonexistent executable also protects the fixture from using a real installation.
print -r -- 'RESTIC_REPOSITORY="/nonexistent/repo"
RESTIC_HOST="test"
RESTIC_BIN="/nonexistent/restic"
WATCHDOG_HOURS=3' > "$BACKUP_MONITOR_CONFIG_DIR/config"
export CALLS=$T/notify-calls
print -r -- '#!/bin/zsh
print -r -- "$1|$2${3:+|$3}" >> "$CALLS"' > "$HOME/.local/bin/restic-data-notify"
chmod +x "$HOME/.local/bin/"*
source "$HOME/.local/bin/restic-data-config"
LOG=$LOGDIR
mkdir -p "$LOG"
[[ $("$BIN_DIR/restic-data-config" show) == *"every 7 days"* ]] || fail "weekly default missing from config"
[[ $(PRUNE_INTERVAL_DAYS=1 "$BIN_DIR/restic-data-config" show) =~ 'Prune +daily' ]] || fail "daily compaction missing from config"
ok "config shows the default and daily compaction schedules"
watch() { : > "$CALLS"; "$HOME/.local/bin/restic-data-watchdog"; }
now=$(date +%s)

fallback="$HOME/Library/Logs/restic-data"
broken="$fallback/watchdog-config-broken-alert"
mv "$BM_CONFIG" "$T/valid-config"
watch 2>/dev/null && fail "missing settings accepted" || rc=$?
[[ $rc == 1 && $(<$broken) == $(date +%Y-%m-%d) ]] || fail "missing daily settings marker"
[[ $(<$CALLS) == "Backup settings broken|Settings could not be loaded. Check Schedule to repair.|schedule" ]] || fail "wrong settings alert"
watch 2>/dev/null && fail "missing settings accepted again" || rc=$?
[[ $rc == 1 && ! -s $CALLS && $(grep -c 'WARN backup settings could not be loaded' "$fallback/status.log") == 1 ]] || fail "settings alert repeated"
print 2000-01-01 > "$broken"
print -r -- 'RESTIC_HOST="unfinished' > "$BM_CONFIG"
watch 2>/dev/null && fail "invalid settings accepted" || rc=$?
[[ $rc == 1 && $(<$CALLS) == "Backup settings broken|"*"|schedule" ]] || fail "syntax error did not alert the next day"
mv "$T/valid-config" "$BM_CONFIG"

# Fresh install: no backup has ever succeeded. It must stay quiet and start counting.
watch
[[ ! -e $broken ]] || fail "settings alert marker survived recovery"
ok "missing or broken settings alert once per day until repaired"
[[ ! -s $CALLS ]] || fail "alerted on a fresh install: $(<$CALLS)"
[[ -s $LOG/watchdog-first-seen ]] || fail "the watchdog did not record when it first looked"
ok "no alert before the first backup, and the watchdog starts counting"

# Still no backup after the limit: now it alerts, with a sensible age.
print $(( now - 5 * 3600 )) > "$LOG/watchdog-first-seen"
watch
[[ $(<$CALLS) == "No backup in 5 hours|Last good backup: never.|activity" ]] || fail "wrong alert for a first backup that never came: $(<$CALLS)"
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
# After a successful backup the first-seen file is dropped, so a later loss of last-success starts fresh.
print $now > "$LOG/watchdog-first-seen"; print $now > "$LOG/last-success"
watch
[[ ! -e $LOG/watchdog-first-seen ]] || fail "first-seen survived a successful backup"
ok "a damaged first-seen or last-success file never causes a false alert, and first-seen is dropped after a success"

future=$(( now + 86400 ))
anomaly="$LOG/watchdog-clock-anomaly"
print "$future" > "$LOG/last-success"
watch
[[ ! -s $CALLS && $(<$anomaly) == "${future}:"<-> ]] || fail "future success did not start a grace period"
print "${future}:$(( now - 3600 ))" > "$anomaly"
watch
[[ ! -s $CALLS && $(<$anomaly) == "${future}:$(( now - 3600 ))" ]] || fail "grace period restarted"
print "${future}:$(( now - 3 * 3600 ))" > "$anomaly"
MOCK_BUSY=yes watch
[[ ! -s $CALLS ]] || fail "clock anomaly alerted while restic was busy"
watch
[[ $(<$CALLS) == "No backup in 3 hours|"*"clock anomaly"*"|activity" ]] || fail "clock anomaly suppressed the missed backup"
[[ $(grep -c 'WARN last-success timestamp is in the future' "$LOG/status.log") == 1 ]] || fail "expected one clock warning"
ok "a future success starts one grace period and still alerts at the watchdog limit"

for bad in malformed "${future}:bad" "1:$(( now - 20000 ))" "${future}:$future" "${future}:$(( now - 367 * 86400 ))"; do
  print -r -- "$bad" > "$anomaly"
  watch
  [[ ! -s $CALLS && $(<$anomaly) == "${future}:"<-> && $(<$anomaly) != "$bad" ]] || fail "bad clock marker retained: $bad"
done
chmod 000 "$anomaly"
watch
[[ -r $anomaly && $(<$anomaly) == "${future}:"<-> ]] || fail "unreadable clock marker not replaced"
print "$now" > "$LOG/last-success"
watch
[[ ! -s $CALLS && ! -e $anomaly ]] || fail "clock anomaly survived a valid success"
ok "damaged or stale clock markers reset, and a valid success clears the anomaly"

# Exercise both handoff paths without opening an app or posting any notifications.
export BACKUP_MONITOR_OPEN="$T/mock-open" BACKUP_MONITOR_OSASCRIPT="$T/mock-osascript"
cat > "$BACKUP_MONITOR_OPEN" <<'MOCK'
#!/bin/zsh
[[ $1 == -g && $# == 2 ]] || exit 9
print -r -- "$2" > "$HOME/url"
exit ${OPEN_RESULT:-0}
MOCK
cat > "$BACKUP_MONITOR_OSASCRIPT" <<'MOCK'
#!/bin/zsh
[[ $1 == - && $# == 3 ]] || exit 9
print -r -- "$2|$3" > "$HOME/fallback"
cat > "$HOME/applescript"
exit ${SCRIPT_RESULT:-0}
MOCK
chmod +x "$BACKUP_MONITOR_OPEN" "$BACKUP_MONITOR_OSASCRIPT"
notify="$SRC/bin/restic-data-notify"
"$notify" "Backup failed" "a & b?" coverage
[[ $(<$HOME/url) == 'backup-monitor://notify?subtitle=Backup%20failed&message=a%20%26%20b%3F&section=coverage' ]] || fail "wrong notification URL"
grep -Fq 'ALERT Backup failed: a & b?' "$LOG/status.log" || fail "missing alert record"
for title in "Backup check failed" "Restore test failed" "Restore test incomplete"; do
  "$notify" "$title" message
  [[ $(<$HOME/url) == *'&section=security' ]] || fail "wrong route for $title"
done
"$notify" "Backup settings broken" message
[[ $(<$HOME/url) == *'&section=schedule' ]] || fail "wrong settings route"
"$notify" "Backup failed" message
[[ $(<$HOME/url) == *'&section=activity' ]] || fail "wrong backup route"
"$notify" "Backup check failed" message 'schedule&section=restore'
[[ $(<$HOME/url) == *'&section=activity' && ! -e $HOME/fallback ]] || fail "invalid section accepted or unnecessary fallback"
ok "notifications encode text and route explicit, inferred and invalid sections"

# The notify fallback passes text as AppleScript arguments, so quotes and backslashes are just text.
! grep -q 'osascript -e' "$SRC/bin/restic-data-notify" || fail "notify still builds AppleScript from the message"
payload='\" & (2+2) -- "quoted" \\'
OPEN_RESULT=1 "$notify" "Backup failed" "$payload"
[[ $(<$HOME/fallback) == "Backup failed|$payload" && $(<$HOME/applescript) == *'display notification (item 2 of argv)'* ]] || fail "wrong AppleScript fallback"
if grep -q 'notification delivery failed' "$LOG/status.log"; then fail "successful fallback flagged as failed"; fi
ok "notify passes the alert text as arguments, never as script source"
OPEN_RESULT=1 SCRIPT_RESULT=1 "$notify" "Cleanup failed" message && fail "double failure reported success" || rc=$?
[[ $rc == 1 ]] && grep -Fq 'WARN notification delivery failed for "Cleanup failed"' "$LOG/status.log" || fail "missing delivery failure"
ok "both notification paths failing records a warning and returns failure"

# Exercise the real wrapper against a stand-in executable. Keep the whole fixture
# beneath the temporary home, and bypass caffeinate so tests never affect sleep.
cp "$SRC/bin/restic-data-restore-test" "$BIN_DIR/"
sed 's|/usr/bin/security|"$HOME/.local/bin/security"|g' "$SRC/bin/restic-data" > "$BIN_DIR/restic-data"
if grep -q '/usr/bin/security' "$BIN_DIR/restic-data"; then fail "real security command left in fixture"; fi
cat > "$BIN_DIR/security" <<'MOCK'
#!/bin/zsh
[[ $1 == find-generic-password && $2 == -s && $4 == -w ]] || exit 9
if [[ $3 == "$FAIL_ITEM" ]]; then
  [[ $LOOKUP == empty ]] && exit 0
  print -r -- "partial output"
  exit 1
fi
print -r -- "mock-$3"
MOCK
sed 's|/usr/bin/caffeinate -i ||g; s|/usr/bin/security|"$HOME/.local/bin/security"|g' "$SRC/bin/restic-data-backup" > "$BIN_DIR/restic-data-backup"
cat > "$BIN_DIR/mock-restic" <<'MOCK'
#!/bin/zsh
print -r -- "$RESTIC_REPOSITORY $*" >> "$HOME/commands"
if [[ -n $PHASE_LOG ]]; then
  case $1 in
    backup|forget|prune|stats|check) "$HOME/.local/bin/capture-phase" "$1" ;;
    unlock) [[ ! -e "$HOME/stale-lock" ]] || rm -f "$PHASE_LOG/current-phase" ;; # require a fresh marker on retry
  esac
fi
case $1 in
  credentials)
    case $RESTIC_REPOSITORY in
      s3:*) [[ $AWS_ACCESS_KEY_ID == mock-id && $AWS_SECRET_ACCESS_KEY == mock-key ]] ;;
      b2:*) [[ $B2_ACCOUNT_ID == mock-id && $B2_ACCOUNT_KEY == mock-key ]] ;;
    esac ;;
  backup)
    zmodload zsh/system || exit 9
    if zsystem flock -t 0 -f other "$HOME/Library/Logs/restic-data/.settings-lock" 2>/dev/null; then
      print -r -- "settings lock missing" >> "$HOME/commands"
      exit 9
    fi
    if [[ $MODE == stale-lock && -e "$HOME/stale-lock" ]]; then
      print -r -- '{"message_type":"status","current_files":["skip-progress"]}'
      print -r -- '{"message_type":"exit_error","message":"attempt-one"}'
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
      vanished|mixed-out|mixed-err)
        print -u2 -r -- '{"message_type":"error","error":{"message":"no such file or directory"}}'
        print -r -- '  '
        [[ $MODE == mixed-out ]] && print -r -- "warning: selected root does not exist"
        [[ $MODE == mixed-err ]] && print -u2 -r -- "error: selected root does not exist"
        exit 3 ;;
      moved) print -r -- 'RESTIC_REPOSITORY="/nonexistent/other"' >> "$BACKUP_MONITOR_CONFIG_DIR/config" ;;
    esac ;;
  unlock)
    for arg in "$@"; do [[ $arg != --remove-all ]] || exit 9; done
    if [[ -e "$HOME/stale-lock" ]]; then
      rm -f "$HOME/stale-lock"
      print -r -- "successfully removed ${LOCK_COUNT:-1} locks"
    else
      print -r -- "repository mock opened"
    fi ;;
  forget)
    [[ "$*" == "forget --retry-lock=15m --host test --group-by host --keep-within-hourly 7d --keep-within-daily 90d" ]] || exit 7
    [[ ! -e "$HOME/stale-lock" ]] || exit 11
    if [[ $MODE == forget-locked ]]; then
      print -u2 -r -- "repo already locked, waiting up to 15m0s for the lock"
      print -u2 -r -- "unable to create lock in backend: repository is already locked by PID 555 on other-mac"
      print -u2 -r -- "the \`unlock\` command can be used to remove stale locks"
      exit 11
    fi
    print -r -- "remove 2 snapshots" ;;
  prune)
    [[ "$*" == "prune --retry-lock=15m" ]] || exit 7
    if [[ $MODE == prune-fail ]]; then
      print -u2 -r -- "Fatal: compaction failed"
      exit 1
    fi
    print -r -- "done" ;;
  stats)
    [[ "$*" == "stats --mode raw-data --json --no-lock" ]] || exit 7
    case $MODE in
      empty-stats) print -r -- '{}' ;;
      zero-stats) print -r -- '{"total_size":0}' ;;
      broken-stats) print -r -- '{"total_size":' ;;
      wrong-stats) print -r -- '{"total_size":99,"snapshots_count":"four"}' ;;
      negative-stats) print -r -- '{"total_size":99,"total_blob_count":-1}' ;;
      failed-stats) print -r -- '{"total_size":99}'; exit 1 ;;
      *) print -r -- '{"total_size":4096,"total_uncompressed_size":8192,"compression_space_saving":50.5,"total_blob_count":20,"snapshots_count":4}' ;;
    esac ;;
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
cp "$BM_CONFIG" "$T/local-config"
for scheme in s3 b2; do
  print -r -- "RESTIC_REPOSITORY=\"$scheme:fixture\"" >> "$BM_CONFIG"
  print -r -- 'KEYCHAIN_B2_KEY_ID="id"
KEYCHAIN_B2_KEY="key"' >> "$BM_CONFIG"
  : > "$HOME/commands"
  for item in id key; do
    for lookup in failed empty; do
      FAIL_ITEM=$item LOOKUP=$lookup "$BIN_DIR/restic-data" credentials && fail "$scheme accepted $lookup $item" || rc=$?
      [[ $rc == 1 && ! -s "$HOME/commands" ]] || fail "$scheme ran restic with $lookup $item"
    done
  done
  "$BIN_DIR/restic-data" credentials || fail "valid $scheme credentials were not passed"
done
cp "$T/local-config" "$BM_CONFIG"
: > "$HOME/commands"
ok "both storage backends reject failed or empty lookups before launching restic"

mkdir -p "$HOME/Projects" "$HOME/Other Folder"
printf '# Selected folders\nProjects\nOther Folder' > "$PATHS_FILE"
print 1234 > "$LOG/last-success"
for condition in missing unreadable; do
  if [[ $condition == unreadable ]]; then : > "$EXCLUDES"; chmod 000 "$EXCLUDES"; fi
  : > "$CALLS"; : > "$LOG/status.log"
  "$BIN_DIR/restic-data-backup" && fail "$condition excludes accepted" || rc=$?
  [[ $rc == 2 && ! -s "$HOME/commands" && $(<$LOG/last-success) == 1234 ]] || fail "$condition excludes reached restic"
  grep -Fq 'FAIL exit 2  no snapshot  "excludes file missing or unreadable: ~/.config/backup-monitor/excludes"' "$LOG/status.log" || fail "missing excludes reason"
  grep -Fq 'Backup failed|The excludes file at ~/.config/backup-monitor/excludes is missing or unreadable.' "$CALLS" || fail "missing excludes alert"
done
chmod 600 "$EXCLUDES"
ok "missing and unreadable excludes block backup before restic runs"

for mode in mixed-out mixed-err; do
  : > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
  MODE=$mode "$BIN_DIR/restic-data-backup" && fail "plain-text warning was ignored" || rc=$?
  [[ $rc == 3 && $(<$LOG/last-success) == 1234 && $(wc -l < "$HOME/commands") -eq 1 ]] || fail "mixed errors advanced backup or maintenance"
  grep -q 'WARN snapshot 12345678.*selected root does not exist' "$LOG/status.log" || fail "missing $mode warning"
  grep -q 'Backup incomplete|.*selected root does not exist' "$CALLS" || fail "missing $mode alert"
done
: > "$HOME/commands"
ok "plain-text warnings on either stream prevent vanished-only success and skip maintenance"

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
MODE=vanished "$BIN_DIR/restic-data-backup" || fail "vanished-only run was not successful"
grep -q 'OK   snapshot 12345678.*1 file vanished' "$LOG/status.log" || fail "missing vanished count"
[[ $(<$LOG/last-success) != 1234 && ! -s $CALLS && ! -s $EXCLUDES ]] || fail "vanished run did not advance cleanly"
grep -Fq -- "--exclude-file $EXCLUDES" "$HOME/commands" || fail "empty excludes was not passed to restic"
ok "empty excludes and vanished-only errors still allow a successful snapshot"
[[ $(wc -l < "$HOME/commands") -eq 1 ]] || fail "upgrade repeated today's combined cleanup"
ok "today's legacy last-prune suppresses duplicate retention, compaction and stats"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
: > "$HOME/stale-lock"
MODE=stale-lock "$BIN_DIR/restic-data-backup" || fail "backup did not recover from a stale exclusive lock"
[[ ! -e "$HOME/stale-lock" ]] || fail "stale lock was not removed during backup retry"
[[ $(grep -c ' backup ' "$HOME/commands") -eq 2 && $(grep -c ' unlock$' "$HOME/commands") -eq 1 ]] || fail "unexpected commands on stale-lock retry: $(<"$HOME/commands")"
grep -q 'OK   snapshot 12345678' "$LOG/status.log" || fail "recovered backup did not record OK"
grep -Fq 'INFO unlock  removed 1 stale lock(s)' "$LOG/status.log" || fail "missing unlock event"
full="$LOG/restic-$month.log"
grep -q 'attempt-one' "$full" && grep -q 'PID 999 on test' "$full" || fail "lost first attempt output"
if grep -q 'skip-progress' "$full"; then fail "progress leaked into full log"; fi
ok "backup clears a stale exclusive lock and retries once"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
MODE=live-lock "$BIN_DIR/restic-data-backup" && fail "live lock was ignored" || rc=$?
[[ $rc == 11 && $(grep -c ' backup ' "$HOME/commands") -eq 1 && $(grep -c ' unlock$' "$HOME/commands") -eq 1 ]] || fail "unexpected commands on live lock (rc=$rc): $(<"$HOME/commands")"
grep -q 'FAIL exit 11  no snapshot  "unable to create lock in backend: repository is already locked by PID 555 on other-mac"' "$LOG/status.log" || fail "live lock failure reason missing: $(<"$LOG/status.log")"
grep -q '^Backup failed|unable to create lock in backend: repository is already locked by PID 555 on other-mac' "$CALLS" || fail "live lock alert missing: $(<"$CALLS")"
if grep -q 'INFO unlock' "$LOG/status.log"; then fail "live lock reported cleared"; fi
ok "backup does not retry a live lock and surfaces the lock error"

reset_day() {
  : > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
  rm -f "$LOG/last-forget" "$LOG/last-prune"
}
cache="$LOG/stats-cache.json"
yesterday=$(date -v-1d +%Y-%m-%d)
week_ago=$(date -v-7d +%Y-%m-%d)
expect_cleanup() {
  local expected=$1 pruned=$2 commands
  commands=$(awk '{print $2}' "$HOME/commands" | paste -sd ' ' -)
  [[ $commands == "$expected" ]] || fail "expected $expected, got $commands"
  [[ $(<$LOG/last-forget) == "$today" && $(<$LOG/last-prune) == "$pruned" ]] || fail "incorrect cleanup dates"
  [[ ! -e "$LOG/last-cleanup-attempt" && ! -s $CALLS ]] || fail "unexpected cleanup failure"
  [[ -s $cache && $(grep -c 'OK   repository size 4096 bytes' "$LOG/status.log") -eq 1 ]] || fail "expected one size event and cache"
}
reset_day
: > "$HOME/stale-lock"
LOCK_COUNT=12 "$BIN_DIR/restic-data-backup" || fail "day 1 failed with stale lock"
expect_cleanup "backup unlock forget unlock prune stats" "$today"
grep -Fq 'INFO unlock  removed 12 stale lock(s)' "$LOG/status.log" || fail "wrong unlock count"
[[ ! -e "$HOME/stale-lock" ]] || fail "stale lock was not removed before forget"
grep -Eq 'OK   forget  removed 2 snapshots  [0-9]+s$' "$LOG/status.log" || fail "missing retention event"
grep -Eq 'OK   prune  [0-9]+s$' "$LOG/status.log" || fail "missing compaction event"
ok "day 1 clears stale locks and runs separate retention and compaction with lock retries"

[[ $(grep -c ' stats ' "$HOME/commands") -eq 1 ]] || fail "expected one stats measurement"
/usr/bin/jq -e '
  (.measuredAt | fromdateiso8601 > 0) and
  (del(.measuredAt) == {source:"scheduled",totalSize:4096,totalUncompressedSize:8192,
    compressionSpaceSaving:50.5,totalBlobCount:20,snapshotsCount:4})
' "$cache" >/dev/null || fail "wrong stats cache schema"
ok "one daily stats call produces the scoped scheduled cache with all fields"

reset_day
rm -f "$cache"
print "$yesterday" > "$LOG/last-forget"
print "$yesterday" > "$LOG/last-prune"
PRUNE_INTERVAL_DAYS=7 "$BIN_DIR/restic-data-backup"
expect_cleanup "backup unlock forget stats" "$yesterday"
"$BIN_DIR/restic-data-backup"
expect_cleanup "backup unlock forget stats backup" "$yesterday"
ok "day 2 records retention and storage once without compaction"

PRUNE_INTERVAL_DAYS=1 "$BIN_DIR/restic-data-backup"
expect_cleanup "backup unlock forget stats backup backup unlock prune" "$today"
ok "shortening the interval after retention runs only the newly due compaction"

reset_day
print "$yesterday" > "$LOG/last-forget"
print "$week_ago" > "$LOG/last-prune"
"$BIN_DIR/restic-data-backup"
expect_cleanup "backup unlock forget unlock prune stats" "$today"
ok "day 8 compacts again at the default weekly boundary"

reset_day
print "$yesterday" > "$LOG/last-forget"
print "$yesterday" > "$LOG/last-prune"
PRUNE_INTERVAL_DAYS=1 "$BIN_DIR/restic-data-backup"
expect_cleanup "backup unlock forget unlock prune stats" "$today"
ok "a one-day interval runs retention and compaction on consecutive days"

for marker in "$yesterday" "$(date -v+1d +%Y-%m-%d)"; do
  reset_day
  print "$marker" > "$LOG/last-prune"
  PRUNE_INTERVAL_DAYS=invalid "$BIN_DIR/restic-data-backup"
  expect_cleanup "backup unlock forget stats" "$marker"
done
for marker in bad-date 2099-02-30; do
  reset_day
  print "$marker" > "$LOG/last-prune"
  "$BIN_DIR/restic-data-backup"
  expect_cleanup "backup unlock forget unlock prune stats" "$today"
done
ok "invalid intervals fall back to weekly, future dates wait and invalid dates trigger compaction"

reset_day
print "$yesterday" > "$LOG/last-prune"
# The marker is writable but cannot be read.
chmod 200 "$LOG/last-prune"
"$BIN_DIR/restic-data-backup"
chmod 600 "$LOG/last-prune"
expect_cleanup "backup unlock forget unlock prune stats" "$today"
ok "an unreadable compaction date triggers a fresh compaction"

# Force a seven-day span with only 167 local hours across spring forward.
reset_day
print 2026-03-07 > "$LOG/last-prune"
cat > "$BIN_DIR/date" <<'MOCK'
#!/bin/zsh
case $1 in
  +%Y-%m-%d) print 2026-03-14 ;;
  +%Y-%m) print "$TEST_MONTH" ;;
  *) exec /bin/date "$@" ;;
esac
MOCK
chmod +x "$BIN_DIR/date"
TEST_MONTH=$month TZ=America/New_York "$BIN_DIR/restic-data-backup"
rm "$BIN_DIR/date"
today=2026-03-14 expect_cleanup "backup unlock forget unlock prune stats" 2026-03-14
ok "seven calendar days count as a week across daylight saving time"

reset_day
print "$week_ago" > "$LOG/last-prune"
MODE=prune-fail "$BIN_DIR/restic-data-backup"
[[ $(<$LOG/last-forget) == "$today" && $(<$LOG/last-prune) == "$week_ago" &&
   $(<$LOG/last-cleanup-attempt) == "$today" ]] || fail "wrong markers after prune failed"
grep -Fq 'FAIL prune  "Fatal: compaction failed"' "$LOG/status.log" || fail "missing prune error"
"$BIN_DIR/restic-data-backup"
[[ $(awk '{print $2}' "$HOME/commands" | paste -sd ' ' -) == "backup unlock forget unlock prune backup" &&
   $(grep -c '^Cleanup failed|Fatal: compaction failed' "$CALLS") -eq 1 ]] || fail "prune failure retried, measured or alerted incorrectly"
print "$yesterday" > "$LOG/last-cleanup-attempt"
print "$yesterday" > "$LOG/last-forget"
: > "$HOME/commands"; : > "$CALLS"
"$BIN_DIR/restic-data-backup"
expect_cleanup "backup unlock forget unlock prune stats" "$today"
ok "a prune failure preserves retention, suppresses hourly retries and recovers the next day"

for mode in empty-stats zero-stats; do
  reset_day
  MODE=$mode "$BIN_DIR/restic-data-backup" || fail "$mode backup failed"
  /usr/bin/jq -e 'del(.measuredAt) == {source:"scheduled",totalSize:0,totalUncompressedSize:0,
    compressionSpaceSaving:0,totalBlobCount:0,snapshotsCount:0}' "$cache" >/dev/null || fail "$mode defaults"
  if [[ $mode == zero-stats ]]; then
    grep -q 'OK   repository size 0 bytes' "$LOG/status.log" || fail "explicit zero size omitted"
  elif grep -q 'repository size' "$LOG/status.log"; then fail "invented size for omitted total"; fi
done
ok "empty stats default to zero and only an explicit total produces a size event"

cp "$cache" "$T/last-stats"
for mode in broken-stats wrong-stats negative-stats failed-stats; do
  reset_day
  MODE=$mode "$BIN_DIR/restic-data-backup" || fail "$mode failed the backup"
  cmp -s "$cache" "$T/last-stats" || fail "$mode overwrote cached evidence"
  if grep -q 'repository size' "$LOG/status.log"; then fail "$mode logged an invalid measurement"; fi
  leftovers=("$LOG"/.stats-cache.*(N))
  (( ! $#leftovers )) || fail "temporary stats file left behind"
done
ok "invalid and failed measurements leave the last cache intact"

reset_day
MODE=forget-locked "$BIN_DIR/restic-data-backup" || fail "backup run failed when forget failed"
grep -q 'FAIL forget  "unable to create lock in backend: repository is already locked by PID 555 on other-mac"' "$LOG/status.log" || fail "cleanup failure reason missing: $(<"$LOG/status.log")"
grep -q '^Cleanup failed|unable to create lock in backend: repository is already locked by PID 555 on other-mac\. Details in restic-' "$CALLS" || fail "cleanup alert reason missing: $(<"$CALLS")"
ok "failed cleanup logs and alerts the real error reason"

[[ $(<$LOG/last-cleanup-attempt) == "$today" && ! -e "$LOG/last-forget" && ! -e "$LOG/last-prune" ]] || fail "wrong cleanup failure markers"
MODE=forget-locked "$BIN_DIR/restic-data-backup" || fail "second hourly run failed"
[[ $(grep -c ' forget ' "$HOME/commands") -eq 1 && $(grep -c '^Cleanup failed' "$CALLS") -eq 1 ]] || fail "same-day cleanup retried"
if grep -Eq ' (stats|prune) ' "$HOME/commands"; then fail "stats or prune ran after failed retention"; fi
print "2000-01-01" > "$LOG/last-cleanup-attempt"
"$BIN_DIR/restic-data-backup" || fail "next-day cleanup failed"
[[ $(grep -c ' forget ' "$HOME/commands") -eq 2 && ! -e "$LOG/last-cleanup-attempt" && $(<$LOG/last-prune) == "$today" ]] || fail "cleanup backoff did not reset"
ok "failed daily cleanup waits until the next day and success clears backoff"

: > "$HOME/commands"; : > "$CALLS"; : > "$LOG/status.log"
print -r -- "$today" > "$LOG/last-prune"
rm -f "$LOG/last-check" "$LOG/check-attempt"
: > "$HOME/stale-lock"
MODE=check-fail "$BIN_DIR/restic-data-backup" || fail "backup run failed when check failed"
[[ ! -e "$HOME/stale-lock" ]] || fail "stale lock was not removed before check"
grep -q 'FAIL check 5%  "Fatal: repository contains errors"' "$LOG/status.log" || fail "check failure reason missing or picked retry noise: $(<"$LOG/status.log")"
grep -q '^Backup check failed|Fatal: repository contains errors\. Details in restic-' "$CALLS" || fail "check alert reason missing: $(<"$CALLS")"
ok "monthly check clears stale locks and surfaces the real error without retry noise"

# Inspect the exact marker visible to each child, including a second backup attempt.
reset_day
rm -f "$LOG/last-check" "$LOG/check-attempt" "$LOG/last-restore-test" "$LOG/restore-test-attempt"
export PHASE_LOG="$LOG"
cat > "$BIN_DIR/capture-phase" <<'MOCK'
#!/bin/zsh
file="$PHASE_LOG/current-phase"
if [[ -f "$file" && $(wc -l < "$file") -eq 1 ]] &&
   /usr/bin/jq -se --arg step "$1" --argjson start "$(<"$PHASE_LOG/last-start")" --argjson end "$(date +%s)" '
     length == 1 and .[0].phase == $step and
     (.[0].startedAt | type == "number" and floor == . and . >= $start and . <= $end)
   ' "$file" >/dev/null; then
  print -r -- "$1" >> "$HOME/phases"
else
  print -r -- "invalid-$1" >> "$HOME/phases"
fi
MOCK
for step in configs databases restore-test; do
  print -r -- '#!/bin/zsh' > "$BIN_DIR/restic-data-$step"
  print -r -- '"$HOME/.local/bin/capture-phase" '"${step/configs/mirror}" >> "$BIN_DIR/restic-data-$step"
done
print -r -- '[[ $MODE != database-fail ]] || { print -u2 "details"; print -u2 "cannot read \"$HOME/x\""; exit 1; }
mkdir -p "$HOME/databases/postgresql"
print "2 databases  4096 bytes"' >> "$BIN_DIR/restic-data-databases"
chmod +x "$BIN_DIR"/{capture-phase,restic-data-configs,restic-data-databases,restic-data-restore-test}
mkdir "$HOME/mirror"
print -r -- 'MIRROR_DIR="$HOME/mirror"
DATABASE_DIR="$HOME/databases"' >> "$BM_CONFIG"
: > "$HOME/stale-lock"
MODE=stale-lock "$BIN_DIR/restic-data-backup"
[[ $(paste -sd ' ' "$HOME/phases") == "mirror databases backup backup forget prune stats check restore-test" ]] ||
  fail "wrong phases: $(<"$HOME/phases")"
[[ ! -e "$LOG/current-phase" ]] || fail "phase survived successful exit"
ok "all eight phases and a retry publish a timestamped marker, cleared on success"

MODE=live-lock "$BIN_DIR/restic-data-backup" && fail "expected backup failure" || rc=$?
[[ $rc == 11 && ! -e "$LOG/current-phase" ]] || fail "phase survived failed exit"
ok "a failed backup removes its phase"

# The export runs once a day. A failure retries every run, is reported once, and never stops a backup.
grep -q 'OK   database export  2 databases  4096 bytes  [0-9]*s$' "$LOG/status.log" || fail "export not recorded"
exports() { grep -c '^databases$' "$HOME/phases" || true; }
[[ $(exports) == 1 && $(<$LOG/last-database-export) == "$today" ]] || fail "the export ran again the same day"
print "$yesterday" > "$LOG/last-database-export"
: > "$CALLS"
for run in 1 2; do MODE=database-fail "$BIN_DIR/restic-data-backup" || fail "a failed export stopped the backup"; done
[[ $(exports) == 3 && $(<$LOG/last-database-export) == "$yesterday" ]] || fail "a failed export was not retried"
[[ $(grep -c "FAIL database export  \"cannot read '~/x'\"" "$LOG/status.log") == 1 &&
   $(grep -c '^Database export failed|' "$CALLS") == 1 ]] || fail "a failed export was not reported once: $(<$CALLS)"
"$BIN_DIR/restic-data-backup"
[[ $(<$LOG/last-database-export) == "$today" && ! -e "$LOG/database-export-alert" ]] || fail "the export did not recover"
mv "$HOME/databases/postgresql" "$HOME/databases/moved"
"$BIN_DIR/restic-data-backup"
[[ $(exports) == 5 && -d "$HOME/databases/postgresql" ]] || fail "missing exports were not replaced the same day"
ok "databases are exported once a day, and a failure retries, alerts once and lets the backup finish"

mkdir "$HOME/Library/Logs/restic-data/.running"
marker='{"phase":"check","startedAt":1234567890}'
print -r -- "$marker" > "$LOG/current-phase"
MOCK_BUSY=yes "$BIN_DIR/restic-data-backup"
[[ $(tail -1 "$LOG/status.log") == *"SKIP previous run still going" && $(<"$LOG/current-phase") == "$marker" ]] ||
  fail "skipped invocation disturbed the lock owner's phase"
ok "a concurrent skip preserves the active phase"

print "$pass script checks passed"
