#!/bin/zsh
# macOS Restic Pilot installer. Puts the restic-data scripts in ~/.local/bin and the two launchd jobs
# in ~/Library/LaunchAgents, and keeps them in step with this copy. Running it again changes only
# what differs, so install, update and repair are the same command.
#
#   install.sh [install|update]   install the scripts and jobs, or bring them up to date
#   install.sh status             show what is installed and whether it matches this copy
#   install.sh uninstall          unload the jobs and remove the scripts and plists
#
# Options:
#   --dry-run        say what would change and change nothing
#   --destdir DIR    stage every file under DIR instead of the home folder; launchd is left alone
#   --no-load        install the files but do not load or reload the jobs
#   --porcelain      status as tab-separated lines (kind, name, state, detail), read by the app
#   --purge          uninstall also removes the settings folder and the logs
#   --force          reload or unload the backup job even while a backup is running
#   --no-first-run   load the jobs without starting them: the first backup then runs one schedule
#                    interval later. The jobs still run at every login, because the plists on
#                    disk keep RunAtLoad; only the load done by this command skips it.
#
# Settings live in ~/.config/backup-monitor (config, backup-paths, excludes, mirror-rules) and
# are never overwritten. Secrets stay in Keychain. Files this replaces or removes that it did
# not install, or that were edited since, are kept in ~/Library/Application Support/Backup
# Monitor/replaced.
emulate -L zsh
setopt no_unset pipe_fail

SRC=${0:A:h}
# Tests point this at a stand-in so no real job is loaded.
LAUNCHCTL=${BACKUP_MONITOR_LAUNCHCTL:-/bin/launchctl}
LABELS=(com.simmeringc.restic-data-backup com.simmeringc.restic-data-watchdog)
BACKUP_LABEL=$LABELS[1]

command=install dry=0 destdir="" load=1 porcelain=0 purge=0 force=0 first_run=1
while (( $# )); do
  case $1 in
    install|update|status|uninstall) command=$1 ;;
    --dry-run) dry=1 ;;
    --destdir) shift; destdir=${1:?--destdir needs a folder}; destdir=${destdir:A} ;;
    --destdir=*) destdir=${${1#*=}:A} ;;
    --no-load) load=0 ;;
    --porcelain) porcelain=1 ;;
    --purge) purge=1 ;;
    --force) force=1 ;;
    --no-first-run) first_run=0 ;;
    -h|--help) sed -n '2,/^emulate/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 -r -- "install.sh: unknown argument $1 (see --help)"; exit 64 ;;
  esac
  shift
done
[[ $command == update ]] && command=install
[[ -n $destdir ]] && load=0
(( EUID == 0 )) && { print -u2 "install.sh: run it as yourself, not with sudo"; exit 64; }

CONFIG_DIR=${BACKUP_MONITOR_CONFIG_DIR:-$HOME/.config/backup-monitor}
BIN_DIR=$HOME/.local/bin
AGENTS=$HOME/Library/LaunchAgents
LOG_DIR=$HOME/Library/Logs/restic-data
STATE_DIR="$HOME/Library/Application Support/Backup Monitor"
MANIFEST=$STATE_DIR/install-manifest
OLD_CONFIG=$HOME/.config/restic-data
SETTINGS=(backup-paths excludes mirror-rules)
STAMP=$(date +%Y%m%d-%H%M%S)
UID_=$(id -u)

# Every path written goes through here, so --destdir stages the whole install somewhere else.
at() { print -r -- "$destdir$1"; }
tilde() { print -r -- "${1/#$HOME/~}"; }
say() { (( porcelain )) || print -r -- "$@"; }
warn() { print -u2 -r -- "  warning: $*"; }
die() { print -u2 -r -- "install.sh: $*"; exit 1; }
sha() { /usr/bin/shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }
# Commands that change something are skipped in a dry run; did reports them either way.
run() { (( dry )) || "$@"; }
did() {   # did <past> <present> <text>: "  updated  x", or "  would update  x" in a dry run
  local past=$1 now=$2; shift 2
  if (( dry )); then say "  would $now  $*"; else say "  $past  $*"; fi
}

version() {
  if [[ -r $SRC/VERSION ]]; then print -r -- "$(<"$SRC/VERSION")"
  else git -C "$SRC" describe --always --dirty 2>/dev/null || print dev; fi
}

# The manifest lists each installed file with the hash it had when installed.
typeset -A installed_hash
if [[ -r $(at "$MANIFEST") ]]; then
  while IFS=$'\t' read -r hash file; do
    [[ $hash == \#* || -z $file ]] || installed_hash[$file]=$hash
  done < "$(at "$MANIFEST")"
fi

# A launchd plist for one job, with this Mac's paths filled in.
render_plist() {   # render_plist <label> <output>
  local text xml_bin xml_log
  text=$(<"$SRC/launchd/$1.plist") || return 1
  xml_bin=${${${BIN_DIR//&/&amp;}//</&lt;}//>/&gt;}
  xml_log=${${${LOG_DIR//&/&amp;}//</&lt;}//>/&gt;}
  text=${text//@BIN_DIR@/$xml_bin}
  text=${text//@LOG_DIR@/$xml_log}
  text=${text//@START_INTERVAL@/$(( ${CFG_BACKUP_INTERVAL_MINUTES:-60} * 60 ))}
  print -r -- "$text" > "$2"
}

loaded() { $LAUNCHCTL print "gui/$UID_/$1" >/dev/null 2>&1; }
backup_running() {
  # Includes the mirror, file checks and recovery test, even between restic commands.
  if $LAUNCHCTL print "gui/$UID_/$BACKUP_LABEL" 2>/dev/null | grep -E '^[[:space:]]*state = running$' >/dev/null; then
    return 0
  fi
  [[ -d $LOG_DIR/.running ]] && /usr/bin/pgrep -f "^${RESTIC_BIN:-/opt/homebrew/bin/restic} (backup|forget|prune|check|unlock)" >/dev/null
}

# Keep a copy of a file before it is replaced or removed, unless this installer put it there
# unchanged (then the repository has it).
keep_copy() {   # keep_copy <path>
  local target=$(at "$1")
  [[ -f $target ]] || return 0
  [[ -n ${installed_hash[$1]:-} && ${installed_hash[$1]} == $(sha "$target") ]] && return 0
  local dir=$(at "$STATE_DIR/replaced/$STAMP")
  run mkdir -p "$dir" && run cp -p "$target" "$dir/${1:t}" && did "kept the previous" "keep the previous" "$(tilde "$1") in $(tilde "$STATE_DIR")/replaced/$STAMP"
}

# Install one file atomically: a running script keeps reading the copy it started with.
typeset -a manifest_lines
changed=()
put() {   # put <source> <destination> <mode>
  local src=$1 dest=$2 mode=$3 target=$(at "$2")
  if [[ -f $target ]] && cmp -s "$src" "$target"; then
    if [[ $(stat -f %Lp "$target") != $mode ]]; then
      run chmod "$mode" "$target" || die "cannot fix permissions on $target"
      did "fixed permissions" "fix permissions" "$(tilde "$dest")"
    else
      say "  unchanged  $(tilde "$dest")"
    fi
  else
    local what=installed now=install; [[ -e $target ]] && what=updated now=update
    keep_copy "$dest" || die "cannot preserve $target"
    if (( ! dry )); then
      mkdir -p "${target:h}" || die "cannot create ${target:h}"
      local tmp; tmp=$(mktemp "${target:h}/.${target:t}.XXXXXX") || die "cannot write in ${target:h}"
      cp "$src" "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$target" || { rm -f "$tmp"; die "cannot install $target"; }
    fi
    did $what $now "$(tilde "$dest")"
    changed+=("$dest")
  fi
  manifest_lines+=("$(sha "$src")"$'\t'"$dest")
}

# ---- settings ------------------------------------------------------------------------------

# The config runs as shell code. Check the actual file even if reached via a symlink.
config_safe_to_source() {
  local file=$1 perms
  [[ -f $file && -r $file && -O $file ]] || return 1
  perms=$(stat -L -f %Lp "$file") || return 1
  (( (8#$perms & 8#022) == 0 ))
}

# Values from the config file, the way the scripts see them.
load_config() {
  local file=$(at "$CONFIG_DIR/config")
  config_safe_to_source "$file" || return 1
  local out
  out=$(BACKUP_MONITOR_CONFIG_DIR=$(at "$CONFIG_DIR") /bin/zsh -c '
    source "$1" >/dev/null || exit 1
    for k in RESTIC_REPOSITORY RESTIC_HOST RESTIC_BIN RESTIC_PASSWORD_FILE KEYCHAIN_REPO_PASSWORD KEYCHAIN_B2_KEY_ID KEYCHAIN_B2_KEY \
             RESTORE_TEST_DIR RESTORE_TEST_FILES MIRROR_DIR KEEP_HOURLY KEEP_DAILY PRUNE_INTERVAL_DAYS CHECK_SUBSET WATCHDOG_HOURS BACKUP_INTERVAL_MINUTES \
             DATABASE_DIR POSTGRES_BIN; do
      print -r -- "$k=${(P)k-}"
    done' _ "$SRC/bin/restic-data-config") || return 1
  local line
  for line in ${(f)out}; do typeset -g "CFG_${line%%=*}=${line#*=}"; done
  RESTIC_BIN=$CFG_RESTIC_BIN
  # The plist needs a whole number of minutes; check_config reports a bad value.
  CFG_INTERVAL_GIVEN=$CFG_BACKUP_INTERVAL_MINUTES
  [[ $CFG_BACKUP_INTERVAL_MINUTES == <5-1440> ]] || CFG_BACKUP_INTERVAL_MINUTES=60
}

# s3: and b2: repositories read a storage key from Keychain; local, sftp: and rest: ones do not.
needs_storage_key() { [[ $CFG_RESTIC_REPOSITORY == (s3|b2):* ]]; }

# Match BackupConfig.checkSubsetProblem. Compare decimal digits directly so
# rounding and integer overflow cannot turn an out-of-range input into a valid one.
valid_check_subset() {
  local value=$1
  [[ $value =~ '^0*(0\.[1-9][0-9]*|[1-9][0-9]?(\.[0-9]+)?|100(\.0+)?)%$' ]] && return 0
  [[ $value =~ '^[1-9][0-9]*[KMGT]?$' ]] && return 0
  [[ $value =~ '^0*([1-9][0-9]*)/0*([1-9][0-9]*)$' ]] || return 1
  local part=$match[1] total=$match[2]
  (( ${#part} < ${#total} )) || { (( ${#part} == ${#total} )) && [[ $part < $total || $part == $total ]]; }
}

check_config() {
  local file=$(at "$CONFIG_DIR/config") errors=0 n=0 line
  config_safe_to_source "$file" || {
    print -u2 "  error: $(tilde "$CONFIG_DIR")/config must be a readable file you own with no group or other write access"
    return 1
  }
  if cmp -s "$file" "$SRC/examples/config"; then
    print -u2 "  error: $(tilde "$CONFIG_DIR")/config is still the example; fill in your repository and host"
    return 1
  fi
  for line in "${(@f)$(<"$file")}"; do
    (( n++ ))
    [[ $line =~ '^[[:space:]]*(#.*)?$' ]] && continue
    [[ $line =~ '^[A-Z_][A-Z0-9_]*=("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:]"'"'"'#]*)[[:space:]]*(#.*)?$' ]] && continue
    warn "line $n of the config is not a plain KEY=\"value\" line; macOS Restic Pilot ignores it"
  done
  load_config || { print -u2 "  error: $(tilde "$CONFIG_DIR")/config does not load"; return 1; }
  [[ -n $CFG_RESTIC_REPOSITORY ]] || { print -u2 "  error: RESTIC_REPOSITORY is empty"; errors=1; }
  [[ $CFG_RESTIC_HOST =~ '^[A-Za-z0-9][A-Za-z0-9._-]*$' ]] || { print -u2 "  error: RESTIC_HOST \"$CFG_RESTIC_HOST\" may use only letters, digits, . _ -"; errors=1; }
  local name raw
  for name in KEEP_HOURLY KEEP_DAILY; do
    raw=${(P)${:-CFG_$name}}
    [[ $raw =~ '^([0-9]+[yYmMwWdDhH])+$' ]] || { print -u2 "  error: $name \"$raw\" is not a duration like 7d, 12w or 1y6m"; errors=1; }
  done
  [[ $CFG_PRUNE_INTERVAL_DAYS == <1-90> ]] || { print -u2 "  error: PRUNE_INTERVAL_DAYS \"$CFG_PRUNE_INTERVAL_DAYS\" must be a whole number from 1 to 90"; errors=1; }
  valid_check_subset "$CFG_CHECK_SUBSET" || { print -u2 "  error: CHECK_SUBSET \"$CFG_CHECK_SUBSET\" must be 0.1% to 100%, a positive fraction up to 1 (1/10), or a positive size (500M)"; errors=1; }
  [[ $CFG_RESTORE_TEST_FILES == <1-1000> ]] || { print -u2 "  error: RESTORE_TEST_FILES \"$CFG_RESTORE_TEST_FILES\" is not a number from 1 to 1000"; errors=1; }
  [[ $CFG_WATCHDOG_HOURS == <1-720> ]] || { print -u2 "  error: WATCHDOG_HOURS \"$CFG_WATCHDOG_HOURS\" is not a number of hours from 1 to 720"; errors=1; }
  [[ $CFG_INTERVAL_GIVEN == <5-1440> ]] || { print -u2 "  error: BACKUP_INTERVAL_MINUTES \"$CFG_INTERVAL_GIVEN\" is not a number of minutes from 5 to 1440"; errors=1; }
  [[ $CFG_WATCHDOG_HOURS == <-> ]] && (( CFG_WATCHDOG_HOURS * 60 <= CFG_BACKUP_INTERVAL_MINUTES )) \
    && warn "WATCHDOG_HOURS ($CFG_WATCHDOG_HOURS) is not longer than the time between backups; the watchdog will alert between runs"
  for name in $CFG_KEYCHAIN_REPO_PASSWORD $CFG_KEYCHAIN_B2_KEY_ID $CFG_KEYCHAIN_B2_KEY; do
    [[ $name =~ '^[A-Za-z0-9._-]+$' ]] || { print -u2 "  error: Keychain item name \"$name\" may use only letters, digits, . _ -"; errors=1; }
  done
  [[ -x $CFG_RESTIC_BIN ]] || warn "restic is not at $CFG_RESTIC_BIN (brew install restic, or set RESTIC_BIN)"
  [[ -d $CFG_RESTORE_TEST_DIR ]] || warn "RESTORE_TEST_DIR $(tilde "$CFG_RESTORE_TEST_DIR") does not exist"
  [[ -z $CFG_DATABASE_DIR || -x $CFG_POSTGRES_BIN/pg_dump ]] || warn "DATABASE_DIR is set but pg_dump is not in $CFG_POSTGRES_BIN (set POSTGRES_BIN)"
  if [[ -z $destdir ]]; then
    local missing=()
    [[ -n $CFG_RESTIC_PASSWORD_FILE ]] || /usr/bin/security find-generic-password -s "$CFG_KEYCHAIN_REPO_PASSWORD" >/dev/null 2>&1 || missing+=($CFG_KEYCHAIN_REPO_PASSWORD)
    if needs_storage_key; then
      for name in $CFG_KEYCHAIN_B2_KEY_ID $CFG_KEYCHAIN_B2_KEY; do
        /usr/bin/security find-generic-password -s "$name" >/dev/null 2>&1 || missing+=($name)
      done
    fi
    for name in $missing; do warn "Keychain item $name is missing: security add-generic-password -s $name -a \"\$USER\" -w"; done
  fi
  return $errors
}

setup_settings() {
  say "Settings in $(tilde "$CONFIG_DIR")"
  local dir=$(at "$CONFIG_DIR") name
  [[ -d $dir ]] || { run mkdir -p "$dir"; run chmod 700 "$dir"; }
  for name in $SETTINGS; do
    if [[ -e $dir/$name ]]; then
      say "  kept  $(tilde "$CONFIG_DIR/$name")"
    elif [[ $name != mirror-rules && -r $OLD_CONFIG/$name ]]; then
      # Settings from before the installer: read from the real home folder even when staging.
      run cp -p "$OLD_CONFIG/$name" "$dir/$name"
      did copied copy "$(tilde "$CONFIG_DIR/$name") from $(tilde "$OLD_CONFIG")"
    else
      run cp "$SRC/examples/$name" "$dir/$name"
      did created create "$(tilde "$CONFIG_DIR/$name") from the example"
    fi
  done
  if [[ ! -e $dir/config ]]; then
    run cp "$SRC/examples/config" "$dir/config"; run chmod 600 "$dir/config"
    did created create "$(tilde "$CONFIG_DIR/config") from the example"
    say ""
    say "Fill in $(tilde "$CONFIG_DIR/config") (at least RESTIC_REPOSITORY and RESTIC_HOST), then run"
    say "the installer again."
    exit 3
  fi
  say "  kept  $(tilde "$CONFIG_DIR/config")"
  check_config || die "fix the settings above, then run the installer again"
}

# ---- install -------------------------------------------------------------------------------

do_install() {
  [[ -d $SRC/bin && -d $SRC/launchd ]] || die "run this from the backup folder of macOS Restic Pilot"
  (( dry )) && say "Dry run: nothing is changed."
  [[ -n $destdir ]] && say "Staging under $destdir; launchd is left alone."
  setup_settings

  say "Scripts in $(tilde "$BIN_DIR")"
  local f
  for f in $SRC/bin/*(.); do put "$f" "$BIN_DIR/${f:t}" 700; done

  say "Jobs in $(tilde "$AGENTS")"
  local tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/backup-monitor-install.XXXXXX") label
  for label in $LABELS; do
    render_plist "$label" "$tmpdir/$label.plist" || die "cannot read $SRC/launchd/$label.plist"
    # Mark a changed live plist before replacing it. If loading fails or is skipped,
    # a matching file on disk is not enough to call the new schedule active.
    if [[ -z $destdir && -e "$AGENTS/$label.plist" ]] && ! cmp -s "$tmpdir/$label.plist" "$AGENTS/$label.plist"; then
      run mkdir -p "$STATE_DIR" && run touch "$STATE_DIR/reload-pending-$label" || die "cannot record a pending job change"
    fi
    put "$tmpdir/$label.plist" "$AGENTS/$label.plist" 644
  done
  rm -rf -- "$tmpdir"
  run mkdir -p "$(at "$LOG_DIR")"

  if (( ! dry )); then
    mkdir -p "$(at "$STATE_DIR")"
    { print -r -- "# macOS Restic Pilot install manifest: sha256, path. Written by install.sh."
      print -r -- "# version $(version)"
      print -r -- "# installed $(date '+%Y-%m-%d %H:%M:%S')"
      print -rl -- $manifest_lines
    } > "$(at "$MANIFEST")"
  fi

  if (( load )); then
    say "launchd"
    for label in $LABELS; do
      local plist=$AGENTS/$label.plist
      # A reload put off while a backup ran is still owed, though the plist on disk is current.
      local pending="$STATE_DIR/reload-pending-$label"
      if loaded "$label" && (( ! ${changed[(Ie)$plist]} )) && [[ ! -e $pending ]]; then
        say "  running  $label"
      elif loaded "$label" && [[ $label == $BACKUP_LABEL ]] && backup_running && (( ! force )); then
        run touch "$pending"
        say "  waiting  $label: a backup is running; run the installer again after it finishes to load the new plist"
      else
        if loaded "$label"; then
          run $LAUNCHCTL bootout "gui/$UID_/$label"
          (( dry )) || for i in {1..20}; do loaded "$label" || break; sleep 0.25; done
        fi
        run $LAUNCHCTL enable "gui/$UID_/$label"
        # RunAtLoad starts a job the moment it loads. To skip that once, load a copy of the plist
        # with RunAtLoad off; launchd keeps what it read, and the file on disk is unchanged.
        local boot=$plist skipdir=""
        if (( ! first_run && ! dry )); then
          skipdir=$(mktemp -d "${TMPDIR:-/tmp}/backup-monitor-load.XXXXXX")
          boot=$skipdir/${plist:t}
          sed 's|<key>RunAtLoad</key><true/>|<key>RunAtLoad</key><false/>|' "$plist" > "$boot"
        fi
        run $LAUNCHCTL bootstrap "gui/$UID_" "$boot" || { [[ -z $skipdir ]] || rm -rf -- "$skipdir"; die "launchctl could not load $label"; }
        [[ -z $skipdir ]] || rm -rf -- "$skipdir"
        run rm -f "$pending"
        did loaded load "$label"
      fi
    done
  fi

  say ""
  if [[ -d $OLD_CONFIG ]]; then
    say "The old settings folder $(tilde "$OLD_CONFIG") is no longer read; remove it once you have checked"
    say "$(tilde "$CONFIG_DIR")."
  fi
  if (( dry )); then say "Dry run finished; nothing was changed."; else say "Done."; fi
  say "restic needs Full Disk Access to read protected folders. If it does not have it yet, add"
  say "${CFG_RESTIC_BIN:A} in System Settings > Privacy & Security > Full Disk Access."
}

# ---- status --------------------------------------------------------------------------------

do_status() {
  local summary="" rows=() label f state target settings_missing=0
  row() { rows+=("$1"$'\t'"$2"$'\t'"$3"$'\t'"${4:-}"); }

  local cfg=$(at "$CONFIG_DIR/config")
  if [[ ! -e $cfg ]]; then row config config missing "$(tilde "$CONFIG_DIR/config")"; summary=needs-config
  elif ! config_safe_to_source "$cfg"; then row config config invalid "$(tilde "$CONFIG_DIR/config")"; summary=needs-config
  elif cmp -s "$cfg" "$SRC/examples/config"; then row config config example "$(tilde "$CONFIG_DIR/config")"; summary=needs-config
  elif ! load_config; then row config config invalid "$(tilde "$CONFIG_DIR/config")"; summary=needs-config
  else row config config ok "$(tilde "$CONFIG_DIR/config")"; fi
  for f in $SETTINGS; do
    [[ -e $(at "$CONFIG_DIR/$f") ]] && row config $f ok "$(tilde "$CONFIG_DIR/$f")" || { row config $f missing "$(tilde "$CONFIG_DIR/$f")"; settings_missing=1; }
  done

  local any=0 stale=0
  check_file() {   # check_file <kind> <source> <destination> <expected_mode>
    local mode detail=$(tilde "$3")
    target=$(at "$3")
    if [[ ! -e $target ]]; then state=missing
    elif cmp -s "$2" "$target"; then
      mode=$(stat -f %Lp "$target") || mode=unknown
      if [[ $mode == $4 ]]; then state=current
      else state=permissions; detail+=" (mode $mode, expected $4)"; fi
    elif [[ -n ${installed_hash[$3]:-} && ${installed_hash[$3]} != $(sha "$target") ]]; then state=edited
    else state=outdated; fi
    [[ $state == missing ]] || any=1
    [[ $state == current ]] || stale=1
    row $1 "${3:t}" $state "$detail"
  }
  for f in $SRC/bin/*(.); do check_file script "$f" "$BIN_DIR/${f:t}" 700; done
  local tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/backup-monitor-status.XXXXXX")
  for label in $LABELS; do
    render_plist "$label" "$tmpdir/$label.plist"
    check_file plist "$tmpdir/$label.plist" "$AGENTS/$label.plist" 644
    if [[ -z $destdir ]]; then
      if ! loaded "$label"; then
        row job $label not-loaded; stale=1
      elif [[ -e "$STATE_DIR/reload-pending-$label" ]]; then
        row job $label pending "Update the jobs after the current run finishes."; stale=1
      else
        row job $label loaded
      fi
    fi
  done
  rm -rf -- "$tmpdir"
  if [[ -z $destdir && -n ${CFG_RESTIC_BIN:-} ]]; then
    if [[ -f $CFG_RESTIC_BIN && -x $CFG_RESTIC_BIN ]]; then row tool restic present "$CFG_RESTIC_BIN"
    else row tool restic missing "$CFG_RESTIC_BIN"; stale=1; fi
    local name names=()
    needs_storage_key && names=($CFG_KEYCHAIN_B2_KEY_ID $CFG_KEYCHAIN_B2_KEY)
    if [[ -n $CFG_RESTIC_PASSWORD_FILE ]]; then
      [[ -r $CFG_RESTIC_PASSWORD_FILE ]] && row secret password-file present "$(tilde "$CFG_RESTIC_PASSWORD_FILE")" \
                                         || row secret password-file missing "$(tilde "$CFG_RESTIC_PASSWORD_FILE")"
    else
      names=($CFG_KEYCHAIN_REPO_PASSWORD $names)
    fi
    # Without -w, security reports whether an item exists but never its value.
    for name in $names; do
      /usr/bin/security find-generic-password -s "$name" >/dev/null 2>&1 && row keychain $name present || row keychain $name missing
    done
  fi
  # The settings come first; then whether anything is installed; then whether it all matches.
  if [[ -z $summary ]]; then
    if (( ! any )); then summary=not-installed
    elif (( stale || settings_missing )); then summary=outdated
    else summary=installed; fi
  fi
  local manifest_version=$(sed -n 's/^# version //p' "$(at "$MANIFEST")" 2>/dev/null)
  row version source "$(version)" "${manifest_version:-none}"
  row summary state $summary

  if (( porcelain )); then print -rl -- $rows
  else
    local r k n s d
    for r in $rows; do
      IFS=$'\t' read -r k n s d <<< "$r"
      case $k in
        version) printf '%-9s %s (installed: %s)\n' version "$s" "$d" ;;
        summary)
          case $s in
            installed) print "\nInstalled and current." ;;
            outdated) print "\nInstalled, but some files differ from this copy. Run the installer to update." ;;
            not-installed) print "\nNot installed. Run the installer." ;;
            needs-config) print "\nThe settings need attention: $(tilde "$CONFIG_DIR")/config." ;;
          esac ;;
        *) printf '%-9s %-40s %-11s %s\n' "$k" "$n" "$s" "$d" ;;
      esac
    done
  fi
  [[ $summary == installed ]]
}

# ---- uninstall -----------------------------------------------------------------------------

remove_installed_file() {
  local target=$(at "$1")
  [[ -e $target ]] || return 0
  keep_copy "$1" || die "cannot preserve $target"
  run rm -f "$target" || die "cannot remove $target"
  did removed remove "$(tilde "$1")"
}

do_uninstall() {
  (( dry )) && say "Dry run: nothing is changed."
  local label f
  if [[ -z $destdir ]]; then
    load_config 2>/dev/null
    for label in $LABELS; do
      loaded "$label" || continue
      if [[ $label == $BACKUP_LABEL ]] && backup_running && (( ! force )); then
        die "a backup is running; wait for it to finish, or pass --force to stop it"
      fi
      run $LAUNCHCTL bootout "gui/$UID_/$label" && did unloaded unload "$label"
    done
  fi
  for label in $LABELS; do
    f=$AGENTS/$label.plist
    run rm -f "$(at "$STATE_DIR/reload-pending-$label")"
    remove_installed_file "$f"
  done
  for f in $SRC/bin/*(.); do
    f=$BIN_DIR/${f:t}
    remove_installed_file "$f"
  done
  [[ -e $(at "$MANIFEST") ]] && run rm -f "$(at "$MANIFEST")"
  if (( purge )); then
    [[ -d $(at "$CONFIG_DIR") ]] && { run rm -rf "$(at "$CONFIG_DIR")"; did removed remove "$(tilde "$CONFIG_DIR")"; }
    [[ -d $(at "$LOG_DIR") ]] && { run rm -rf "$(at "$LOG_DIR")"; did removed remove "$(tilde "$LOG_DIR")"; }
  else
    say "Kept the settings in $(tilde "$CONFIG_DIR") and the logs in $(tilde "$LOG_DIR") (--purge removes them)."
  fi
  say "Keychain items and the backup repository are untouched. To remove the secrets too:"
  say "  security delete-generic-password -s <item>   for each KEYCHAIN_* item in the config"
}

case $command in
  install) do_install ;;
  status) do_status ;;
  uninstall) do_uninstall ;;
esac
