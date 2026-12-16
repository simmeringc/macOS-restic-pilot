#!/bin/zsh -f
# All restic commands use a throwaway repository and a synthetic home.
setopt err_exit pipe_fail
umask 077
tool=${0:A:h:h}/bin/restic-data-secondary
T=$(mktemp -d "${TMPDIR:-/tmp}/bm-secondary.XXXXXX")
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/home" TMPDIR="$T" BACKUP_MONITOR_CONFIG_DIR="$T/settings"
unset BM_EXPECTED_SECONDARY_SCOPE RESTIC_PASSWORD RESTIC_PASSWORD_FILE RESTIC_PASSWORD_COMMAND RESTIC_REPOSITORY RESTIC_REPOSITORY_FILE
export RESTIC_CACHE_DIR="$T/cache"
dir=$BACKUP_MONITOR_CONFIG_DIR
config="$dir/secondary-config"
repo="$HOME/drive/local archive"
state="$HOME/Library/Logs/restic-data"
scope() { printf '%s\0%s' "$1" my-mac | shasum -a 256 | cut -d' ' -f1; }
log="$state/secondary-$(scope "$repo")"
primary="$state/$(scope "$HOME/primary")"
mkdir -p "$dir" "$HOME/primary" "$HOME/files" "$primary" "$state/.running"
print sample > "$HOME/files/document"
print unchanged > "$primary/status.log"
print unchanged > "$state/.running/marker"
cp -R "$primary" "$T/before"
uuidgen > "$HOME/password"
print . > "$dir/backup-paths"
: > "$dir/excludes"
cat > "$dir/config" <<CONFIG
RESTIC_HOST="my-mac"
RESTIC_REPOSITORY="\$HOME/primary"
RESTIC_BIN="$(command -v restic)"
KEYCHAIN_REPO_PASSWORD="test-primary"
CONFIG
cp "$dir/config" "$T/original"
cat > "$T/good" <<'CONFIG'
SECONDARY_ENABLED="yes"
SECONDARY_REPOSITORY="$HOME/drive/local archive"
SECONDARY_PASSWORD_FILE="~/password"
CONFIG
cp "$T/good" "$config"
pass=0
ok() { print -r -- "ok    $*"; (( ++pass )); }
fail() { print -ru2 -- "FAIL  $*"; exit 1; }
reject() {
  local reason=$1
  shift
  if "$tool" "$@" > "$T/output" 2>&1; then fail "accepted $reason"; fi
  [[ $(<"$T/output") == *"$reason"* ]] || fail "expected $reason, got $(<"$T/output")"
}

"$tool" --help > /dev/null
"$tool" backup > "$T/output"
grep -q 'SKIP secondary destination not mounted' "$log/status.log"
[[ $("$tool" status) == *unmounted* && ! -e $HOME/drive ]] || fail "missing drive"
reject 'not mounted' init
reject 'not mounted' snapshots
ok "disconnected backup skips and never creates the missing drive"
mkdir "$HOME/drive"
print 'SECONDARY_MOUNT_PATH="$HOME/offline"' >> "$config"
"$tool" > "$T/output"
[[ $("$tool" status) == *unmounted* ]] || fail "explicit mount ignored"
cp "$T/good" "$config"
reject 'Initialize' backup
"$tool" init
reject 'already initialized' init
[[ $("$tool" status) == Ready* ]] || fail "not ready"
ok "explicit mount respected and initialization works after reconnect"

"$tool" --dry-run
[[ $("$tool" snapshots) == '[]' && ! -e $log/last-success ]] || fail "dry run wrote a snapshot"
grep -q 'INFO dry-run complete' "$log/status.log"
ok "dry run saves no snapshot or success marker"
"$tool" backup
"$tool" snapshots | /usr/bin/jq -e 'length == 1 and .[0].hostname == "my-mac"' > /dev/null
grep -q 'START secondary backup' "$log/status.log"
grep -q 'OK snapshot ' "$log/status.log"
[[ -s $log/last-success && -s $log/last-start && -s $log/last-finish && -s $log/restic-$(date +%Y-%m).log ]] || fail "missing scoped evidence"
restic --repo "$repo" --password-file "$HOME/password" ls latest > "$T/list"
grep -q '/files/document$' "$T/list"
if grep -Eq '/drive/local archive|/password$' "$T/list"; then fail "archive included itself or credentials"; fi
ok "real encrypted snapshot contains source data and excludes the local archive and password"
print 123 > "$log/last-success"
"$tool" backup --dry-run
[[ $(<"$log/last-success") == 123 ]] || fail "dry run advanced last success"
ok "later dry runs preserve the previous success"

chmod 666 "$config"
reject 'Unsafe' backup
chmod 600 "$config"
chmod 644 "$HOME/password"
reject '0600' backup
reject '0600' status
chmod 600 "$HOME/password"
print 'SECONDARY_PASSWORD_FILE="$HOME/drive/local archive/secret"' >> "$config"
reject 'outside the archive' init
cp "$T/good" "$config"
ok "unsafe configuration and password file permissions fail closed"
mv "$dir/excludes" "$T/rules"
reject 'excludes file' --dry-run
print 'SECONDARY_EXCLUDES="$HOME/../rules"' >> "$config"
print '# no roots' > "$dir/backup-paths"
reject 'No folders' backup
print files > "$T/roots"
print 'SECONDARY_PATHS_FILE="$HOME/../roots"' >> "$config"
"$tool" --dry-run
ok "missing excludes and empty paths fail closed, explicit overrides work"

for invalid in '' s3:example b2:example sftp:example rest:example relative; do
  cp "$T/good" "$config"
  print -r -- "SECONDARY_REPOSITORY=\"$invalid\"" >> "$config"
  reject 'local repository' backup
done
ok "empty, relative and remote repository names are rejected"
ln -s "$HOME/primary" "$HOME/alias"
for invalid in "$HOME/primary" "$HOME/alias" "$HOME/drive/../primary"; do
  cp "$T/good" "$config"
  print -r -- "SECONDARY_REPOSITORY=\"$invalid\"" >> "$config"
  reject 'different repository' init
done
ok "primary repository aliases are rejected"
cp "$T/good" "$config"
print 'SECONDARY_PASSWORD_FILE=""
SECONDARY_KEYCHAIN_REPO_PASSWORD="test-primary"' >> "$config"
reject 'separate Keychain' status
ok "primary Keychain item rejected before any lookup"
cp "$T/good" "$config"
print 'SECONDARY_ENABLED="no"' >> "$config"
reject 'Enable' backup
cp "$T/good" "$config"
BM_EXPECTED_SECONDARY_SCOPE=wrong reject 'settings changed' init
zmodload zsh/system
zsystem flock -t 0 -f fd "$state/.running-secondary"
reject 'already running' backup
zsystem flock -u $fd
ok "disabled, redirected and concurrent runs are blocked"
cat > "$T/mock" <<'MOCK'
#!/bin/zsh -f
[[ $1 == backup ]] || exit 1
print '{"message_type":"summary","snapshot_id":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}'
exit 3
MOCK
chmod 700 "$T/mock"
print -r -- "SECONDARY_RESTIC_BIN=\"$T/mock\"" >> "$config"
mv "$T/rules" "$dir/excludes"
print files > "$dir/backup-paths"
reject 'incomplete' backup
grep -q 'WARN snapshot 01234567 incomplete' "$log/status.log"
[[ $(<"$log/last-success") == 123 ]] || fail "partial backup advanced last success"
ok "partial snapshots warn without advancing the last clean backup"
mv "$log/status.log" "$log/previous"
ln -s "$primary/status.log" "$log/status.log"
reject 'Unsafe secondary state path' backup
ok "a redirected secondary log cannot append to primary evidence"
cmp "$dir/config" "$T/original"
diff -r "$T/before" "$primary"
[[ $(<"$state/.running/marker") == unchanged ]] || fail "primary lock changed"
ok "primary settings, history and running lock are unchanged"
print "$pass secondary archive checks passed"
