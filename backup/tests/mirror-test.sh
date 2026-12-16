#!/bin/zsh
# Exercise the real two-pass mirror against a temporary home and a stand-in for Homebrew.
setopt err_exit pipe_fail
SRC=${0:A:h:h}
T=$(mktemp -d "${TMPDIR:-/tmp}/bm-mirror-test.XXXXXX")
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/source" TMPDIR="$T" BACKUP_MONITOR_CONFIG_DIR="$T/settings"
unset BM_EXPECTED_SCOPE BREW_PREFIX HOMEBREW_NO_AUTO_UPDATE HOMEBREW_NO_ENV_HINTS
prefix="$T/brewprefix"
export BREW_BIN="$prefix/bin/brew"
mkdir -p "$HOME/.tool" "$BACKUP_MONITOR_CONFIG_DIR" "$prefix/bin" "$prefix/Cellar" "$prefix/Caskroom/app"
cat > "$BACKUP_MONITOR_CONFIG_DIR/config" <<'CONFIG'
RESTIC_REPOSITORY="/unused"
RESTIC_HOST="test"
MIRROR_DIR="$HOME/new folder/mirror"
MIRROR_KEEP="saved shared"
BREWFILE="yes"
CONFIG
source "$SRC/bin/restic-data-config"
DEST=$MIRROR_DIR
marker=.restic-pilot-mirror
brewfile="$DEST/Brewfile"
stamp="$LOGDIR/last-brewfile-check"
cat > "$BREW_BIN" <<'BREW'
#!/bin/zsh
prefix=${0:A:h:h}
print -r -- "$*" >> "$prefix/calls"
[[ "$HOMEBREW_NO_AUTO_UPDATE" == 1 && "$HOMEBREW_NO_ENV_HINTS" == 1 ]] || exit 2
[[ "$1 $2" == 'bundle dump' && "$3" == --file=* ]] || exit 3
cat "$prefix/packages" > "${3#--file=}" || exit 4
[[ ! -e "$prefix/fail" ]]
BREW
chmod 755 "$BREW_BIN"
print 'brew "sample"' > "$prefix/packages"
print 'shell' > "$HOME/.zshrc"
print 'nested' > "$HOME/.tool/.hidden"
print literal > "$HOME/.tool/a*b"
print old > "$HOME/.tool/axb"
ln -s old "$HOME/.tool/link"
touch "$HOME/.tool/test.sock" "$HOME/.tool/.DS_Store"
print -r -- '+ /.zshrc
+ /.tool/***
+ /.LiBrArY
+ /.ShArEd' > "$MIRROR_RULES"

pass=0
ok() { print -r -- "ok    $*"; (( ++pass )); }
fail() { print -u2 -r -- "FAIL  $*"; exit 1; }
mirror() { "$SRC/bin/restic-data-configs" "$@"; }
calls() { [[ $(wc -l < "$prefix/calls") -eq $1 ]] || fail "expected $1 brew calls"; }
reject() {
  local reason=$1 rc=0
  shift
  mirror "$@" 2>"$T/error" || rc=$?
  [[ $rc == 1 && $(<"$T/error") == *"$reason"* ]] || fail "expected '$reason', got exit $rc: $(<"$T/error")"
}
check_marker() {
  [[ -f "$1/$marker" && ! -L "$1/$marker" && $(stat -f %Lp "$1/$marker") == 600 ]] || fail "invalid marker"
}

mirror
check_marker "$DEST"
cmp -s "$DEST/home/zshrc" "$HOME/.zshrc" || fail "missing top-level dotfile"
cmp -s "$DEST/home/tool/.hidden" "$HOME/.tool/.hidden" || fail "nested name changed"
[[ ! -e "$DEST/home/tool/test.sock" && ! -e "$DEST/home/tool/.DS_Store" ]] || fail "excluded file copied"
cmp -s "$brewfile" "$prefix/packages" || fail "initial export missing"
calls 1
ok "first run creates a private marker, strips only top-level dots and exports once"

original=$(stat -f '%l %c' "$HOME/.zshrc")
copy=$(stat -f '%l %c' "$DEST/home/zshrc")
literal=$(stat -f '%i %m %c' "$DEST/home/tool/a*b")
[[ "$original" == '1 '* && "$copy" == '1 '* ]] || fail "files are hard-linked"
sleep 1  # BSD stat reports whole seconds. Make a transient link visible through ctime.
mirror
[[ $(stat -f '%l %c' "$HOME/.zshrc") == "$original" ]] || fail "source metadata changed"
[[ $(stat -f '%l %c' "$DEST/home/zshrc") == "$copy" ]] || fail "mirror metadata changed"
calls 1
ok "unchanged run preserves both link counts and change times and skips brew"

print 'new contents' > "$HOME/.tool/axb"
chmod 700 "$HOME/.tool/.hidden"
ln -sf new "$HOME/.tool/link"
mirror
[[ $(stat -f '%i %m %c' "$DEST/home/tool/a*b") == "$literal" ]] || fail "literal wildcard file changed"
[[ $(<"$DEST/home/tool/axb") == 'new contents' ]] || fail "wildcard hid an edited sibling"
[[ $(stat -f %Lp "$DEST/home/tool/.hidden") == 700 ]] || fail "mode change skipped"
[[ $(readlink "$DEST/home/tool/link") == new ]] || fail "link change skipped"
calls 1
ok "unchanged names are matched literally while content, mode and link changes propagate"

before=$(stat -f '%i %m %c' "$brewfile")
touch "$prefix/Cellar"
mirror
calls 2
[[ $(stat -f '%i %m %c' "$brewfile") == "$before" ]] || fail "identical export replaced Brewfile"
mirror
calls 2
ok "Cellar change triggers one check and leaves an identical Brewfile untouched"

sleep 1
print 'cask "app"' >> "$prefix/packages"
touch "$prefix/Caskroom/app"
BREW_PREFIX="$prefix" mirror
calls 3
cmp -s "$brewfile" "$prefix/packages" || fail "package upgrade did not update Brewfile"
ok "a changed package directory triggers export and publishes changed content"

rm "$brewfile"
mirror
calls 4
cmp -s "$brewfile" "$prefix/packages" || fail "missing Brewfile was not recreated"
touch -t 202001010000 "$brewfile"
before=$(stat -f '%i %m %c' "$brewfile")
mirror
calls 5
[[ $(stat -f '%i %m %c' "$brewfile") == "$before" ]] || fail "backdated Brewfile changed"
read -r saved checked < "$stamp"
[[ "$saved" == $(stat -f %m "$brewfile") && "$checked" == <-> ]] || fail "invalid check stamp"
mirror
calls 5
ok "missing and stale files trigger exports and an identical stale file waits another day"

print -r -- "$saved $(( $(date +%s) + 3600 ))" > "$stamp"
mirror
calls 6
print -r -- "$saved $(( $(date +%s) - 86400 ))" > "$stamp"
touch "$prefix/fail"
print 'brew "new"' >> "$prefix/packages"
previous=$(<"$stamp")
mirror && fail "failed export was accepted"
calls 7
[[ $(<"$stamp") == "$previous" && $(stat -f '%i %m %c' "$brewfile") == "$before" ]] || fail "failed export published"
rm "$prefix/fail"
mirror
calls 8
cmp -s "$brewfile" "$prefix/packages" || fail "failed export was not retried"
ok "future and expired stamps trigger checks and failed exports preserve both files"

intel="$T/intel-brew"
mkdir -p "$intel/bin" "$intel/Homebrew/bin" "$intel/Cellar"
cat > "$intel/Homebrew/bin/brew" <<'BREW'
#!/bin/zsh
root=${0:A:h:h:h}
print -r -- "$*" >> "$root/calls"
[[ "$HOMEBREW_NO_AUTO_UPDATE" == 1 && "$HOMEBREW_NO_ENV_HINTS" == 1 ]] || exit 2
cat "$root/packages" > "${3#--file=}" || exit 4
BREW
chmod 755 "$intel/Homebrew/bin/brew"
ln -s ../Homebrew/bin/brew "$intel/bin/brew"
print 'brew "intel-one"' > "$intel/packages"
sleep 1
touch "$intel/Cellar"
BREW_BIN="$intel/bin/brew" mirror
[[ $(wc -l < "$intel/calls") -eq 1 ]] || fail "symlinked brew did not export on Cellar change"
cmp -s "$brewfile" "$intel/packages" || fail "symlinked brew did not publish Brewfile"
BREW_BIN="$intel/bin/brew" mirror
[[ $(wc -l < "$intel/calls") -eq 1 ]] || fail "symlinked brew reran without Cellar change"
sleep 1
print 'brew "intel-two"' > "$intel/packages"
touch "$intel/Cellar"
BREW_BIN="$intel/bin/brew" mirror
[[ $(wc -l < "$intel/calls") -eq 2 ]] || fail "symlinked brew missed Cellar update"
cmp -s "$brewfile" "$intel/packages" || fail "symlinked brew did not update Brewfile"
rm -f "$brewfile"
BREW_BIN="$T/nonexistent-brew" mirror
[[ ! -e "$brewfile" ]] || fail "non-executable BREW_BIN fell back to another brew"
ok "symlinked Homebrew prefix detects Cellar changes and explicit missing BREW_BIN skips fallback"

print 'BREWFILE="no"' >> "$BACKUP_MONITOR_CONFIG_DIR/config"
mkdir -p "$DEST/home/saved" "$DEST/home/shared"
print keep > "$DEST/home/saved/data"
print keep > "$DEST/home/shared/data"
kept=$(stat -f '%i %m %c' "$DEST/home/"{saved,shared}/data)
rm "$HOME/.zshrc"
mirror
[[ ! -e "$DEST/home/zshrc" ]] || fail "removed file still mirrored"
[[ $(stat -f '%i %m %c' "$DEST/home/"{saved,shared}/data) == "$kept" ]] || fail "protected files changed"
ok "removed sources disappear and all MIRROR_KEEP folders survive"

print sentinel > "$DEST/home/sentinel"
for name in .LiBrArY .ShArEd; do
  touch "$HOME/$name"
  reject 'which is taken'
  reject 'which is taken' "$T/uncreated"
  [[ $(<"$DEST/home/sentinel") == sentinel && ! -e "$T/uncreated" ]] || fail "collision modified mirror"
  rm "$HOME/$name"
done
ok "case-insensitive reserved names abort before creation or deletion"

mkdir -p "$T/legacy/home" "$T/empty"
touch "$T/legacy/Brewfile" "$T/legacy/.DS_Store"
for target in "$T/legacy" "$T/empty"; do
  mirror "$target"
  check_marker "$target"
  [[ -f "$target/home/tool/.hidden" ]] || fail "missing adopted mirror contents"
done
touch "$T/legacy/extra"
mirror "$T/legacy"
[[ -f "$T/legacy/extra" ]] || fail "marked destination lost unrelated file"
ok "legacy and empty destinations are adopted and marked destinations are recognized"

mkdir "$T/unknown"
print sentinel > "$T/unknown/unrelated.txt"
reject 'unrecognized' "$T/unknown"
[[ ! -e "$T/unknown/home" && ! -e "$T/unknown/$marker" && $(<"$T/unknown/unrelated.txt") == sentinel ]] || fail "unrecognized directory modified"
reject 'not a directory' "$T/unknown/unrelated.txt"
mkdir "$T/unknown/home"
mv "$T/unknown/unrelated.txt" "$T/unknown/.hidden"
reject 'unrecognized' "$T/unknown"
ln -s "$T/unknown/.hidden" "$T/unknown/$marker"
reject 'invalid mirror marker' "$T/unknown"
[[ $(<"$T/unknown/.hidden") == sentinel ]] || fail "marker symlink followed"
ok "unrecognized contents, hidden files, non-directories and marker symlinks are refused"

ln -s "$HOME" "$T/alias"
ln -s "$HOME/.tool" "$T/child"
mkdir "$T/escape"
ln -s "$T/unknown" "$T/escape/home"
touch "$T/escape/$marker"
reject 'unsafe destination home' "$T/escape"
[[ $(<"$T/unknown/.hidden") == sentinel ]] || fail "wrote through home symlink"
# Keep the rules empty for the root probe so a regression cannot reach rsync.
: > "$MIRROR_RULES"
for target in / "$HOME" "$T" "$T/alias" "$T/child/.."; do
  reject 'destination cannot be' "$target"
done
reject 'MIRROR_DIR is not set' ''
ok "root, HOME, parent, aliases, empty paths and escaping home symlinks are refused"

reject 'no rules'
print '+ /.absent' > "$MIRROR_RULES"
reject 'nothing staged'
reject 'nothing staged' "$T/uncreated"
[[ $(<"$DEST/home/sentinel") == sentinel && ! -e "$T/uncreated" ]] || fail "failed staging modified destination"
leftovers=("$T"/restic-data-configs.*(N) "$DEST"/.Brewfile.*(N) "$LOGDIR"/.last-brewfile-check.*(N))
(( ! ${#leftovers} )) || fail "temporary files left behind"
calls 8
ok "invalid rules and empty staging leave mirrors untouched and remove temporary files"

print "$pass mirror checks passed"
