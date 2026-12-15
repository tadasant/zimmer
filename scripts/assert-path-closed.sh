#!/bin/sh
# Fail if a uid other than root or the app could add or replace a command the app runs.
#
# WHY: the app starts `git`, `gh`, `docker`, `setpriv` and others by bare name, so whoever
# can write to a directory on its PATH decides what those names mean. Agent sessions can
# run as uids of their own in the same container (ZIMMER_SESSION_UID, see
# app/services/session_uid.rb), and that boundary is only worth something if none of them
# can do so. A PATH entry that does not exist counts too: whoever can create it owns it.
#
# Dockerfile runs this against the published image's own filesystem and PATH during the
# BUILD, so an image that breaks the rule is never pushed.
#
# What it checks, for every entry of PATH:
#   * the entry is absolute and not empty (an empty one means the current directory);
#   * the directory, and every ancestor of it, belongs to root or the app and is writable
#     by nobody else. A sticky ancestor (/tmp) passes, because its existing children
#     cannot be replaced; a sticky directory that is itself the entry does not;
#   * the files in it belong to root or the app and are writable by nobody else;
#   * for an entry that does not exist, the nearest ancestor that does is held to the same
#     rule as an entry, because that is where it would be created.
# `--tree DIR` holds everything below DIR to the rule as well.
set -eu

usage() {
  cat <<'USAGE'
Usage: assert-path-closed.sh [--path PATH] [--app-uid UID] [--tree DIR]...

Exit 0 if only root and the app can change what PATH resolves to, 1 if anyone else can,
2 on a usage error. PATH defaults to the environment's, UID to 1000.
USAGE
}

check_path="${PATH:-}"
app_uid=1000
trees=""
newline='
'

while [ $# -gt 0 ]; do
  case "$1" in
    --path | --app-uid | --tree)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      case "$1" in
        --path) check_path="$2" ;;
        --app-uid) app_uid="$2" ;;
        --tree) trees="${trees}$2${newline}" ;;
      esac
      shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

[ -n "$check_path" ] || { echo "assert-path-closed: PATH is empty" >&2; exit 2; }

failures=0
fail() {
  echo "assert-path-closed: $1" >&2
  failures=$((failures + 1))
}

# closed PATH entry|ancestor -- owned by root or the app, writable by no one else.
closed() {
  # shellcheck disable=SC2046 # three words, none of which can contain a space
  set -- "$1" "$2" $(stat -L -c '%u %g %a' "$1")
  if [ "$3" != 0 ] && [ "$3" != "$app_uid" ]; then
    fail "$1 belongs to uid $3"
  fi
  # The last three octal digits are user, group, other; what precedes them is special bits.
  perms=$(printf '%04d' "$5")
  special=${perms%???}
  other=${perms#"${perms%?}"}
  group=${perms#"${perms%??}"}
  group=${group%?}
  sticky=$((special % 2))
  if [ "$2" = ancestor ] && [ "$sticky" = 1 ]; then
    return 0
  fi
  case "$other" in 2 | 3 | 6 | 7) fail "$1 is writable by every uid (mode $5)" ;; esac
  case "$group" in
    2 | 3 | 6 | 7) [ "$4" = 0 ] || fail "$1 is writable by group $4 (mode $5)" ;;
  esac
}

ancestors_closed() {
  dir=$(dirname "$1")
  while :; do
    closed "$dir" ancestor
    [ "$dir" != / ] || break
    dir=$(dirname "$dir")
  done
}

# someone_else PATH... -- print the ones, following symlinks, that another uid owns or can
# write to. Exported as text because find has to run it.
someone_else='find -L "$@" -maxdepth 0 \( -perm -0002 -o \( -perm -0020 ! -group 0 \) -o \( ! -uid 0 ! -uid '"$app_uid"' \) \) -print'

# open_files DIR FIND_EXPRESSION... -- hold what the expression selects to the rule.
open_files() {
  where="$1"
  open=$(find "$@" -exec sh -c "$someone_else" sh {} +) || { fail "could not scan $where"; return 0; }
  [ -z "$open" ] || fail "under $where, owned by or writable by another uid:${newline}${open}"
}

check_entry() {
  entry="$1"
  case "$entry" in
    /*) ;;
    *) fail "'$entry' is not an absolute path"; return 0 ;;
  esac

  if [ -d "$entry" ]; then
    # Both the path as written and where it leads: a symlink can be replaced at one end
    # and its target at the other.
    real=$(readlink -f "$entry")
    closed "$real" entry
    ancestors_closed "$real"
    ancestors_closed "$entry"
    # -xtype looks through a symlink, so a command that is one is judged by its target.
    open_files "$real" -maxdepth 1 -xtype f
    return 0
  fi

  if [ -e "$entry" ] || [ -L "$entry" ]; then
    fail "$entry is on PATH and is not a directory"
    return 0
  fi

  existing=$(dirname "$entry")
  while [ ! -e "$existing" ]; do existing=$(dirname "$existing"); done
  closed "$existing" entry
  ancestors_closed "$existing"
}

rest="$check_path:"
while [ -n "$rest" ]; do
  check_entry "${rest%%:*}"
  rest="${rest#*:}"
done

while IFS= read -r tree; do
  [ -n "$tree" ] || continue
  if [ -d "$tree" ]; then
    open_files "$tree" ! -type l
  else
    fail "$tree is not a directory"
  fi
done <<TREES
$trees
TREES

if [ "$failures" -gt 0 ]; then
  echo "assert-path-closed: $failures problem(s) with PATH=$check_path" >&2
  exit 1
fi
echo "assert-path-closed: only root and uid $app_uid can change what PATH resolves to"
