#!/bin/zsh
# Installer test: installs into a staging folder, checks what landed, runs it again to prove
# nothing changes, edits a script by hand, updates, and uninstalls. Never touches the real home
# folder or launchd.
setopt err_exit pipe_fail
SRC=${0:A:h:h}
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/bm-install-test.XXXXXX")
trap 'rm -rf -- "$STAGE"' EXIT
export HOME="$STAGE/home" TMPDIR="$STAGE"
mkdir -p "$HOME/.config"
CONF="$STAGE$HOME/.config/backup-monitor"
pass=0
ok() { print -r -- "ok    $*"; (( pass++ )) || true; }
fail() { print -r -- "FAIL  $*"; exit 1; }
inst() { BACKUP_MONITOR_CONFIG_DIR= "$SRC/install.sh" "$@" --destdir "$STAGE"; }

# First run: creates the settings from the examples and stops for the config to be filled in.
set +e; out=$(inst install 2>&1); rc=$?; set -e
(( rc == 3 )) && [[ $out == *"Fill in"* ]] || fail "first run should stop for the config (exit $rc): $out"
[[ -f $CONF/config && -f $CONF/excludes && -f $CONF/backup-paths && -f $CONF/mirror-rules ]] || fail "settings not created"
[[ $(stat -f %Lp "$CONF/config") == 600 ]] || fail "config should be 600"
[[ ! -e $STAGE$HOME/.local/bin/restic-data ]] || fail "scripts installed before the config was filled in"
ok "first run creates the settings and stops"

# An unchanged example is refused.
set +e; out=$(inst install 2>&1); rc=$?; set -e
(( rc != 0 )) && [[ $out == *"still the example"* ]] || fail "the example config was accepted"
ok "the unedited example is refused"

sed -i '' -e 's/my-backup-bucket/test-bucket/' -e 's/^RESTIC_HOST=.*/RESTIC_HOST="test-host"/' "$CONF/config"
out=$(inst install 2>&1) || fail "install failed: $out"
for f in $SRC/bin/*(.); do
  cmp -s "$f" "$STAGE$HOME/.local/bin/${f:t}" || fail "${f:t} not installed"
  [[ $(stat -f %Lp "$STAGE$HOME/.local/bin/${f:t}") == 700 ]] || fail "${f:t} should be 700"
done
for job in backup watchdog; do
  plist=$STAGE$HOME/Library/LaunchAgents/com.simmeringc.restic-data-$job.plist
  [[ $job == backup ]] && backup_plist=$plist
  plutil -lint -s "$plist" || fail "$job plist does not lint"
  [[ $(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$plist") == $HOME/.local/bin/restic-data-$job ]] || fail "$job plist path"
  [[ $(/usr/libexec/PlistBuddy -c 'Print :StandardOutPath' "$plist") == $HOME/Library/Logs/restic-data/launchd-$job.log ]] || fail "$job log path"
done
[[ -f "$STAGE$HOME/Library/Application Support/Backup Monitor/install-manifest" ]] || fail "no manifest"
ok "install puts every script and plist in place"

out=$(inst install 2>&1)
[[ $out != *"installed  "* && $out != *"updated  "* ]] || fail "a second run changed something: $out"
inst status >/dev/null || fail "status should report current"
ok "a second run changes nothing and status is current"

script="$STAGE$HOME/.local/bin/restic-data"
chmod 644 "$script"
chmod 600 "$plist"
if report=$(inst status --porcelain); then fail "wrong permissions reported current"; fi
[[ $report == *$'script\trestic-data\tpermissions\t'*"mode 644, expected 700"* &&
   $report == *$'plist\t'${plist:t}$'\tpermissions\t'*"mode 600, expected 644"* &&
   $report == *$'summary\tstate\toutdated'* ]] || fail "wrong mode detail: $report"
mkdir "$STAGE/stubs"
print -r -- '#!/bin/zsh
exit 1' > "$STAGE/stubs/chmod"
chmod +x "$STAGE/stubs/chmod"
if out=$(PATH="$STAGE/stubs:$PATH" inst install 2>&1); then fail "failed chmod reported success"; fi
[[ $out == *"cannot fix permissions"* ]] || fail "wrong chmod failure: $out"
inst install >/dev/null
[[ $(stat -f %Lp "$script") == 700 && $(stat -f %Lp "$plist") == 644 ]] || fail "modes not repaired"
inst status >/dev/null || fail "repaired install still stale"
ok "wrong script and plist permissions are reported and repaired, and chmod failures stop installation"

cp "$CONF/config" "$STAGE/config.good"
print -r -- "touch '$STAGE/sourced'" >> "$CONF/config"
for mode in 664 666; do
  chmod "$mode" "$CONF/config"
  if report=$(inst status --porcelain); then fail "status accepted mode $mode"; fi
  [[ $report == *$'config\tconfig\tinvalid'* && $report == *$'summary\tstate\tneeds-config'* ]] || fail "unsafe config status: $report"
  if inst install >/dev/null 2>&1; then fail "install accepted mode $mode"; fi
  [[ ! -e "$STAGE/sourced" ]] || fail "unsafe config ran at mode $mode"
done
cp "$STAGE/config.good" "$CONF/config"
chmod 644 "$CONF/config"
inst status >/dev/null || fail "owner-writable config rejected"
ok "unsafe config permissions prevent sourcing during status and install"

print "# edited" >> "$STAGE$HOME/.local/bin/restic-data-status"
report=$(inst status --porcelain || true)
[[ $report == *$'script\trestic-data-status\tedited'* ]] || fail "a hand edit is not reported: $report"
replaced="$STAGE$HOME/Library/Application Support/Backup Monitor/replaced"
: > "$replaced"  # A file here makes creating the preservation directory fail.
cp "$STAGE$HOME/.local/bin/restic-data-status" "$STAGE/edited"
if out=$(inst update 2>&1); then fail "update ignored preservation failure"; fi
[[ $out == *"cannot preserve"* ]] && cmp -s "$STAGE/edited" "$STAGE$HOME/.local/bin/restic-data-status" || fail "edit lost: $out"
cp "$backup_plist" "$STAGE/original.plist"
print '<!-- edited -->' >> "$backup_plist"
if out=$(inst uninstall 2>&1); then fail "uninstall ignored preservation failure"; fi
[[ $out == *"cannot preserve"* ]] && grep -q '<!-- edited -->' "$backup_plist" || fail "edited plist lost: $out"
cp "$STAGE/original.plist" "$backup_plist"
rm "$replaced"
ok "failed preservation blocks both replacement and removal of edited files"
out=$(inst update 2>&1)
[[ $out == *"updated  ~/.local/bin/restic-data-status"* && $out == *"kept the previous"* ]] || fail "update did not restore and keep the edit: $out"
cmp -s "$SRC/bin/restic-data-status" "$STAGE$HOME/.local/bin/restic-data-status" || fail "update did not restore the script"
ok "update replaces a hand-edited script and keeps a copy"

rm "$STAGE$HOME/.local/bin/restic-data-watchdog"
out=$(inst install --dry-run 2>&1)
[[ ! -e $STAGE$HOME/.local/bin/restic-data-watchdog ]] || fail "dry run wrote a file"
inst status >/dev/null && fail "status should report the missing script" || true
ok "dry run changes nothing; status reports a missing script"

inst install >/dev/null
BPLIST=$STAGE$HOME/Library/LaunchAgents/com.simmeringc.restic-data-backup.plist
[[ $(/usr/libexec/PlistBuddy -c 'Print :StartInterval' "$BPLIST") == 3600 ]] || fail "the backup should run hourly by default"
print 'BACKUP_INTERVAL_MINUTES="30"' >> "$CONF/config"
report=$(inst status --porcelain || true)
[[ $report == *$'plist	com.simmeringc.restic-data-backup.plist	outdated'* ]] || fail "a new schedule should leave the plist outdated: $report"
inst install >/dev/null
[[ $(/usr/libexec/PlistBuddy -c 'Print :StartInterval' "$BPLIST") == 1800 ]] || fail "the plist did not take the new schedule"
ok "the schedule in the settings goes into the backup job"

for bad in 'BACKUP_INTERVAL_MINUTES="2"' 'KEEP_DAILY="ninety"' 'WATCHDOG_HOURS="0"' 'RESTIC_HOST="my mac"'; do
  cp "$CONF/config" "$STAGE/config.good"
  print -r -- "$bad" >> "$CONF/config"
  set +e; out=$(inst install 2>&1); rc=$?; set -e
  cp "$STAGE/config.good" "$CONF/config"
  (( rc != 0 )) && [[ $out == *"error: ${bad%%=*}"* ]] || fail "$bad was accepted: $out"
done
ok "bad settings are refused with the key that is wrong"

cp "$CONF/config" "$STAGE/config.good"
for key in PRUNE_INTERVAL_DAYS CHECK_SUBSET; do
  if [[ $key == PRUNE_INTERVAL_DAYS ]]; then
    invalid=(0 91 abc +2 1.5)
    valid=(1 7 90)
  else
    invalid=(0% 0.05% 100.1% 150% -1% 1.% 0/5 6/5 10/9 1/0 1/2/3 0 0M 01M 1.5G 1GB 1m)
    valid=(0.1% 0.5% 5% 99.99% 100% 100.0% 1/10 5/5 1 2K 500M 3G 1T)
  fi
  for value in $invalid; do
    cp "$STAGE/config.good" "$CONF/config"
    print -r -- "$key=\"$value\"" >> "$CONF/config"
    if out=$(inst install --dry-run 2>&1); then fail "$key accepted $value"; fi
    [[ $out == *"error: $key "* ]] || fail "wrong failure for $key=$value: $out"
  done
  for value in $valid; do
    cp "$STAGE/config.good" "$CONF/config"
    print -r -- "$key=\"$value\"" >> "$CONF/config"
    out=$(inst install --dry-run 2>&1) || fail "$key rejected $value: $out"
  done
  ok "$key accepts valid values and rejects invalid formats and bounds"
done
cp "$STAGE/config.good" "$CONF/config"

sed -i '' -e 's|^RESTIC_REPOSITORY=.*|RESTIC_REPOSITORY="/Volumes/Backup/restic"|' "$CONF/config"
out=$(inst install 2>&1) || fail "a local repository was refused: $out"
[[ $(BACKUP_MONITOR_CONFIG_DIR=$CONF "$STAGE$HOME/.local/bin/restic-data-config") != *"Storage key"* ]] || fail "a local repository should need no storage key"
ok "a local repository installs without a storage key"

inst uninstall >/dev/null
[[ -z $(ls "$STAGE$HOME/.local/bin" 2>/dev/null) && ! -e $STAGE$HOME/Library/LaunchAgents/com.simmeringc.restic-data-backup.plist ]] || fail "uninstall left files"
[[ -f $CONF/config ]] || fail "uninstall removed the settings"
inst uninstall --purge >/dev/null
[[ ! -e $CONF ]] || fail "--purge kept the settings"
ok "uninstall removes the scripts and jobs; --purge removes the settings"

# Loading: a stand-in launchctl records what is bootstrapped, so nothing real is loaded.
for mode in now later; do
  H=$(mktemp -d "${TMPDIR:-/tmp}/bm-load-test.XXXXXX")
  mkdir -p "$H/state" "$H/.config/backup-monitor"
  cat > "$H/launchctl" <<'STUB'
#!/bin/zsh
# usage: launchctl print|enable|bootstrap|bootout ...; state lives next to this script
D=${0:A:h}/state
case $1 in
  print)
    [[ -e $D/loaded-${2:t} ]] || exit 1
    if [[ -e $D/running ]]; then print "    state = running"; fi
    ;;
  bootstrap) cp "$3" "$D/booted-${3:t}"; : > "$D/loaded-${${3:t}%.plist}" ;;
  bootout) rm -f "$D/loaded-${2:t}" ;;
esac
STUB
  chmod +x "$H/launchctl"
  cp "$SRC/examples/config" "$H/.config/backup-monitor/config"
  print -r -- 'RESTIC_REPOSITORY="$HOME/repository"
RESTIC_HOST="test-host"
RESTIC_BIN="$HOME/mock-restic"
RESTIC_PASSWORD_FILE="$HOME/fixture"' >> "$H/.config/backup-monitor/config"
  touch "$H/fixture" "$H/mock-restic"
  chmod 700 "$H/mock-restic"
  flag=(); [[ $mode == later ]] && flag=(--no-first-run)
  out=$(HOME=$H BACKUP_MONITOR_CONFIG_DIR= BACKUP_MONITOR_LAUNCHCTL=$H/launchctl "$SRC/install.sh" install $flag 2>&1) || fail "install ($mode) failed: $out"
  for job in backup watchdog; do
    label=com.simmeringc.restic-data-$job
    [[ -e $H/state/loaded-$label ]] || fail "$job was not loaded ($mode)"
    booted=$(/usr/libexec/PlistBuddy -c 'Print :RunAtLoad' "$H/state/booted-$label.plist")
    disk=$(/usr/libexec/PlistBuddy -c 'Print :RunAtLoad' "$H/Library/LaunchAgents/$label.plist")
    [[ $disk == true ]] || fail "the plist on disk must keep RunAtLoad (login catch-up): $disk"
    if [[ $mode == now ]]; then [[ $booted == true ]] || fail "the first backup should start at load: $booted"
    else [[ $booted == false ]] || fail "--no-first-run should load with RunAtLoad off: $booted"; fi
  done
  if [[ $mode == later ]]; then
    label=com.simmeringc.restic-data-backup
    print 'BACKUP_INTERVAL_MINUTES="30"' >> "$H/.config/backup-monitor/config"
    touch "$H/state/running"
    mock_inst() { HOME=$H BACKUP_MONITOR_CONFIG_DIR= BACKUP_MONITOR_LAUNCHCTL=$H/launchctl "$SRC/install.sh" "$@"; }
    mock_inst install >/dev/null || fail "could not save deferred schedule"
    report=$(mock_inst status --porcelain || true)
    [[ $report == *$'job\t'$label$'\tpending'* && $report == *$'summary\tstate\toutdated'* ]] || fail "pending reload not reported: $report"
    [[ $(/usr/libexec/PlistBuddy -c 'Print :StartInterval' "$H/state/booted-$label.plist") == 3600 ]] || fail "interrupted active job"
    rm "$H/state/running"
    mock_inst install --no-first-run >/dev/null || fail "could not retry schedule change"
    mock_inst status >/dev/null || fail "pending marker not cleared"
    [[ $(/usr/libexec/PlistBuddy -c 'Print :StartInterval' "$H/state/booted-$label.plist") == 1800 ]] || fail "retry left old schedule active"
    ok "a deferred schedule stays pending until the new interval is loaded"
    chmod 600 "$H/mock-restic"
    for condition in nonexecutable missing; do
      if report=$(mock_inst status --porcelain); then fail "$condition restic reported installed"; fi
      [[ $report == *$'tool\trestic\tmissing'* && $report == *$'summary\tstate\toutdated'* ]] || fail "missing tool status: $report"
      rm -f "$H/mock-restic"
    done
    ok "a missing or nonexecutable restic makes status fail"
  fi
  leftovers=("${TMPDIR:-/tmp}"/backup-monitor-load.*(N))
  (( ! $#leftovers )) || fail "a temporary plist was left behind ($mode)"
  rm -rf -- "$H"
done
ok "the jobs load with RunAtLoad by default, and --no-first-run skips only the load-time run"

print "$pass installer checks passed"
