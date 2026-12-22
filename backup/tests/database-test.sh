#!/bin/zsh
# Exercise the database export in a temporary home: failure cases against stand-in PostgreSQL
# tools, then a real export and restore on a throwaway server when PostgreSQL is installed. It never
# connects to the Mac's own server.
setopt err_exit pipe_fail
SRC=${0:A:h:h}
T=$(mktemp -d "${TMPDIR:-/tmp}/bm-db.XXXXXX"); T=${T:A}
server_bin=
cleanup() {
  [[ -z "$server_bin" ]] || "$server_bin/pg_ctl" -D "$T/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf -- "${T:?}"
}
trap cleanup EXIT
export HOME="$T/home" BACKUP_MONITOR_CONFIG_DIR="$T/settings"
unset BM_EXPECTED_SCOPE POSTGRES_BIN DATABASE_DIR ${(k)parameters[(I)PG*]}
export PGHOST="$T"   # the throwaway server's socket folder; nothing else listens there
mkdir -p "$HOME/data" "$HOME/other" "$BACKUP_MONITOR_CONFIG_DIR" "$T/bin" "$T/server"
settings() {
  print -r -- 'RESTIC_REPOSITORY="/unused"
RESTIC_HOST="test"
DATABASE_DIR="'"$1"'"
POSTGRES_BIN="'"${2:-$T/bin}"'"' > "$BACKUP_MONITOR_CONFIG_DIR/config"
}
settings '$HOME/data/database-backups'
print . > "$BACKUP_MONITOR_CONFIG_DIR/backup-paths"
pass=0
ok() { print -r -- "ok    $*"; (( ++pass )); }
fail() { print -u2 -r -- "FAIL  $*"; exit 1; }
export_all() { out=$("$SRC/bin/restic-data-databases" 2>&1); }
refused() {   # refused <text the reason must contain> <what>
  export_all && fail "$2 was accepted" || true
  [[ $out == *"$1"* ]] || fail "wrong reason for $2: $out"
}
dir="$HOME/data/database-backups/postgresql"

# Stand-ins: each file in $T/server is a database, and its text is the database's content.
cat > "$T/bin/psql" <<'MOCK'
#!/bin/zsh
[[ ! -e ${0:A:h:h}/down ]] || { print -u2 "connection refused"; exit 2; }
print -rl -- ${0:A:h:h}/server/*(N:t)
MOCK
cat > "$T/bin/pg_dump" <<'MOCK'
#!/bin/zsh
root=${0:A:h:h}
file=${${(M)@:#--file=*}#--file=}
print partial > "$file"
if [[ $PGDATABASE == "$VANISH" ]]; then rm -f "$root/server/${VANISH:?}"; print -u2 "does not exist"; exit 1; fi
[[ $PGDATABASE != "$BREAK" ]] || { print -u2 "dump failed"; exit 1; }
cp "$root/server/$PGDATABASE" "$file"
MOCK
cat > "$T/bin/pg_restore" <<'MOCK'
#!/bin/zsh
[[ $1 == --file=/dev/null ]] && ! grep -q unreadable "$2"
MOCK
cat > "$T/bin/pg_dumpall" <<'MOCK'
#!/bin/zsh
[[ -z $NO_ROLES ]] || exit 1
print roles > ${${(M)@:#--file=*}#--file=}
MOCK
chmod +x "$T/bin/"*
print one > "$T/server/app"
print two > "$T/server/a=b c"

export_all || fail "export failed: $out"
[[ $out == "2 databases  "<->" bytes" ]] || fail "wrong result line: $out"
[[ $(<$dir/app.dump) == one && $(<$dir/a%3Db%20c.dump) == two && $(<$dir/roles.sql) == roles ]] || fail "wrong exports"
[[ $(stat -f %Lp "$dir" "$dir/app.dump" "$dir/roles.sql" | paste -sd ' ' -) == "700 600 600" ]] || fail "exports are readable by others"
ok "every database and the roles are exported, privately, whatever the name"

print one-new > "$T/server/app"; rm "$T/server/a=b c"; print three > "$T/server/new"
export_all || fail "second export failed: $out"
[[ $(<$dir/app.dump) == one-new && -e $dir/new.dump && ! -e $dir/a%3Db%20c.dump ]] || fail "the set was not replaced"
ok "a new export replaces the whole set"

print one-newer > "$T/server/app"; print three-new > "$T/server/new"
export BREAK=app; refused "could not export app" "a failed dump"; unset BREAK
[[ $(<$dir/app.dump) == one-new && $(<$dir/new.dump) == three-new ]] || fail "wrong files after one failure"
print unreadable > "$T/server/app"
refused "could not export app" "an unreadable dump"
[[ $(<$dir/app.dump) == one-new ]] || fail "an unreadable dump replaced a good one"
print one-newer > "$T/server/app"
export NO_ROLES=1; refused "could not export the roles" "a failed role export"; unset NO_ROLES
[[ $(<$dir/roles.sql) == roles && $(<$dir/app.dump) == one-newer ]] || fail "the previous roles were lost"
ok "a failed or unreadable export keeps the previous one and still updates the rest"

touch "$T/down"; refused "PostgreSQL is not answering" "a stopped server"; rm "$T/down"
[[ $(<$dir/app.dump) == one-newer ]] || fail "a stopped server cost the previous export"
ok "a stopped server fails and leaves the previous export alone"

print temporary > "$T/server/scratch"
VANISH=scratch export_all || fail "a dropped database failed the export: $out"
[[ $out == *"skipped scratch"*$'\n2 databases  '* && ! -e $dir/scratch.dump ]] || fail "wrong result for a dropped database: $out"
ok "a database dropped during the export is skipped"

root=${dir:h}
mv "$dir" "$root/.postgresql-old"; mkdir "$root/.postgresql-new"; print partial > "$root/.postgresql-new/app.dump"
export BREAK=app; refused "could not export app" "a failed dump"; unset BREAK
[[ $(<$dir/app.dump) == one-newer && -z $(print -rl -- "$root"/.postgresql-*(N)) ]] || fail "an interrupted run was not recovered"
ok "a run interrupted while swapping is recovered"

print keep > "$dir/notes.txt"
refused "something other than exports: notes.txt" "a folder with other files"
[[ $(<$dir/notes.txt) == keep ]] || fail "a file that is not an export was removed"
rm "$dir/notes.txt"
settings ''; refused "DATABASE_DIR is not set" "an empty setting"
settings "$T/outside"; refused "inside the home folder" "a folder outside home"
settings '$HOME'; refused "inside the home folder" "the home folder itself"
settings '$HOME/data/database-backups' "$T/nowhere"; refused "set POSTGRES_BIN" "a missing pg_dump"
settings '$HOME/data/database-backups'
print other > "$BACKUP_MONITOR_CONFIG_DIR/backup-paths"
refused "not inside a folder listed in backup-paths" "a folder the backup skips"
print data > "$BACKUP_MONITOR_CONFIG_DIR/backup-paths"
export_all || fail "a folder under a listed root was refused: $out"
[[ ! -e "$T/outside" ]] || fail "a refused folder was created"
ok "unsafe, unbacked and shared folders are refused before anything changes"

# A real server, reachable only through its socket in the temporary folder.
real=${POSTGRES_TEST_BIN:-${${:-/opt/homebrew/bin/pg_dump}:A:h}}
if [[ -x "$real/initdb" ]]; then
  server_bin=$real
  "$real/initdb" -D "$T/data" -U tester --auth=trust --no-sync -E UTF8 --locale=C >/dev/null
  "$real/pg_ctl" -D "$T/data" -w -l "$T/server.log" -o "-c listen_addresses='' -k '$T' -c fsync=off" start >/dev/null
  export PGUSER=tester
  sql() { "$real/psql" -XAtq -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
  sql postgres 'CREATE ROLE owner_role LOGIN'
  sql postgres 'CREATE DATABASE "shop=1 x" OWNER owner_role'
  "$real/psql" -Xq -v ON_ERROR_STOP=1 -d "dbname='shop=1 x'" -c 'SET ROLE owner_role' \
    -c "CREATE SCHEMA s; CREATE TABLE s.items AS SELECT n AS id, 'é' || n AS name FROM generate_series(1, 5000) n"
  print . > "$BACKUP_MONITOR_CONFIG_DIR/backup-paths"
  settings '$HOME/other/exports' "$real"
  dir="$HOME/other/exports/postgresql"
  export_all || fail "real export failed: $out"
  [[ $out == "2 databases  "* ]] || fail "wrong real result: $out"
  digest="SELECT count(*), md5(string_agg(id || name, ',' ORDER BY id)) FROM s.items"
  before=$(sql "dbname='shop=1 x'" "$digest")
  "$real/pg_ctl" -D "$T/data" -m immediate stop >/dev/null
  rm -rf -- "${T:?}/data"

  # Lose the server, then rebuild it from the exports alone, the way the README describes.
  "$real/initdb" -D "$T/data" -U tester --auth=trust --no-sync -E UTF8 --locale=C >/dev/null
  "$real/pg_ctl" -D "$T/data" -w -l "$T/server.log" -o "-c listen_addresses='' -k '$T' -c fsync=off" start >/dev/null
  "$real/psql" -Xq -d postgres -f "$dir/roles.sql" >/dev/null 2>&1
  "$real/pg_restore" --create --exit-on-error -d postgres "$dir/shop%3D1%20x.dump"
  [[ $(sql "dbname='shop=1 x'" "$digest") == "$before" && $before == 5000\|* ]] || fail "restored data differs"
  [[ $(sql "dbname='shop=1 x'" "SELECT tableowner FROM pg_tables WHERE tablename = 'items'") == owner_role ]] || fail "ownership was lost"
  ok "a lost server is rebuilt from the exports: same rows, same owner"
else
  print "skip  no PostgreSQL server tools at $real; the real export and restore was not run"
fi
print "$pass database export checks passed"
