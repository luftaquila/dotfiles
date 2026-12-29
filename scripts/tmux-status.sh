#!/usr/bin/env bash
# refresh status line commands in the background so redraws never fork

# find the server when TMUX is unset
if [ -z "$TMUX" ]; then
  TMUX=$(tmux display-message -p '#{socket_path},#{pid},0') || exit 1
  export TMUX
fi
socket=${TMUX%%,*}
server=${TMUX#*,}
server=${server%%,*}
case $server in ''|*[!0-9]*) exit 1 ;; esac

umask 077
state="${XDG_STATE_HOME:-$HOME/.local/state}/tmux-status"
mkdir -p "$state" || exit 1
base="$state/${socket//\//_}.$server"
OPT_PREFIX="@_status_seg"
CMD_PREFIX="@_status_cmd"

# one supervisor per server; perl because macOS has no flock(1)
if [ "$1" != --worker ]; then
  [ "$1" = --ensure ] || : >"$base.reload"
  exec 9>>"$base.lock" || exit 1
  perl -MFcntl=:flock -e '
    open my $lock, ">&=9" or die "status lock: $!";
    flock($lock, LOCK_EX | LOCK_NB) or exit($!{EWOULDBLOCK} ? 75 : 1);
  ' || { [ "$?" = 75 ] && exit 0; exit 1; }
  trap 'rm -f "$base.pid" "$base.reload"' EXIT
  while kill -0 "$server" 2>/dev/null; do
    rm -f "$base.reload"
    "$0" --worker "$$" 9>&- &
    worker=$!
    echo "$worker" >"$base.pid"
    wait "$worker" 2>/dev/null
    result=$?
    kill -0 "$server" 2>/dev/null || break
    [ ! -f "$base.reload" ] || continue
    [ "$result" -ne 0 ] || break
    sleep 2
  done
  kill -0 "$server" 2>/dev/null || rm -f "$base.lock"
  exit 0
fi

supervisor=$2
# limit each command to 5s where timeout is available
limit=()
if timeout_cmd=$(command -v timeout || command -v gtimeout); then
  limit=("$timeout_cmd" -k 1 5)
fi

# check separately: kill -0 succeeds if any one pid is alive
running() {
  [ ! -f "$base.reload" ] && kill -0 "$server" 2>/dev/null && kill -0 "$supervisor" 2>/dev/null
}

# retry until tmux accepts it; idempotent commands only
tmux_retry() {
  local delay=1
  while running; do
    "${limit[@]}" tmux "$@" 2>/dev/null && return 0
    running || break
    sleep "$delay"
    if [ "$delay" -lt 8 ]; then delay=$((delay * 2)); fi
  done
  return 1
}

############################################################################
# refresh policy
############################################################################
# "<command substring>=<seconds>", 0 = once, first match wins
default_interval=1
overrides=()
refresh=$(tmux_retry show-option -gqv @status-refresh-overrides) || exit 1
IFS=' ' read -r -a overrides <<<"$refresh"

interval_for() {
  local cmd=$1 rule pattern seconds
  for rule in ${overrides[@]+"${overrides[@]}"}; do
    pattern=${rule%=*}
    seconds=${rule##*=}
    [ -n "$pattern" ] || continue
    case $cmd in *"$pattern"*) ;; *) continue ;; esac
    case $seconds in
      "" | *[!0-9]*) continue ;;
      *) echo "$seconds"; return ;;
    esac
  done
  echo "$default_interval"
}

############################################################################
# segment discovery
############################################################################
cmds=()

# set SEG_IDX to the index of $1 in cmds, adding it when new
seg_index() {
  local cmd=$1 i
  for i in ${cmds[@]+"${!cmds[@]}"}; do
    if [ "${cmds[i]}" = "$cmd" ]; then SEG_IDX=$i; return; fi
  done
  cmds[${#cmds[@]}]=$cmd
  SEG_IDX=$((${#cmds[@]} - 1))
}

# set CONVERTED to $1 with each #(cmd) replaced by its option
convert() {
  local in=$1 out='' i=0 n=${#1} j depth cmd ch
  while [ "$i" -lt "$n" ]; do
    if [ "${in:i:2}" = '#(' ]; then
      j=$((i + 2)); depth=1; cmd=
      while [ "$j" -lt "$n" ]; do
        ch=${in:j:1}
        if [ "$ch" = '(' ]; then
          depth=$((depth + 1))
        elif [ "$ch" = ')' ]; then
          depth=$((depth - 1))
          [ "$depth" -eq 0 ] && break
        fi
        cmd=$cmd$ch
        j=$((j + 1))
      done
      if [ "$depth" -ne 0 ]; then   # unbalanced -- leave the remainder alone
        out=$out${in:i}
        break
      fi
      seg_index "$cmd"
      out=$out"#{${OPT_PREFIX}${SEG_IDX}}"
      i=$((j + 1))
    else
      out=$out${in:i:1}
      i=$((i + 1))
    fi
  done
  CONVERTED=$out
}

left=$(tmux_retry show-option -gqv status-left) || exit 1
right=$(tmux_retry show-option -gqv status-right) || exit 1
convert "$left"; new_left=$CONVERTED
convert "$right"; new_right=$CONVERTED
converted=${#cmds[@]}

if [ "$converted" -eq 0 ]; then
  # already converted by an earlier run: read the commands back
  i=0
  while :; do
    cmd=$(tmux_retry show-option -gqv "${CMD_PREFIX}${i}") || exit 1
    [ -n "$cmd" ] || break
    cmds[i]=$cmd
    i=$((i + 1))
  done
fi

[ "${#cmds[@]}" -gt 0 ] || exit 0

############################################################################
# prime every segment, then swap the status line over in one atomic command
############################################################################
read_segment() {
  local index=$1
  failed[index]=1
  value=$("${limit[@]}" bash -c "${cmds[index]}" 2>/dev/null) || return 1
  value=${value##*$'\n'}  # tmux only shows a job's last line
  # The Dracula wrapper echoes the label even if rainbarf itself failed.
  if [[ ${cmds[index]} == */rainbarf.sh && ! $value =~ [^[:space:]] ]]; then
    return 1
  fi
  failed[index]=''
}

intervals=()
values=()
failed=()
apply=()
for i in "${!cmds[@]}"; do
  intervals[i]=$(interval_for "${cmds[i]}")
  if ! read_segment "$i"; then
    value=$(tmux_retry show-option -gqv "${OPT_PREFIX}${i}") || exit 1
  fi
  values[i]=$value
  [ "${#apply[@]}" -gt 0 ] && apply[${#apply[@]}]=';'
  apply[${#apply[@]}]='set'; apply[${#apply[@]}]=-g
  apply[${#apply[@]}]="${OPT_PREFIX}${i}"; apply[${#apply[@]}]="${values[i]}"
  if [ "$converted" -gt 0 ]; then
    apply[${#apply[@]}]=';'
    apply[${#apply[@]}]='set'; apply[${#apply[@]}]=-g
    apply[${#apply[@]}]="${CMD_PREFIX}${i}"; apply[${#apply[@]}]="${cmds[i]}"
  fi
done

if [ "$converted" -gt 0 ]; then
  apply[${#apply[@]}]=';'
  apply[${#apply[@]}]='set'; apply[${#apply[@]}]=-g
  apply[${#apply[@]}]=status-left; apply[${#apply[@]}]="$new_left"
  apply[${#apply[@]}]=';'
  apply[${#apply[@]}]='set'; apply[${#apply[@]}]=-g
  apply[${#apply[@]}]=status-right; apply[${#apply[@]}]="$new_right"
fi
tmux_retry "${apply[@]}" || exit 1

# drop options left over from segments that no longer exist
if [ "$converted" -gt 0 ]; then
  i=${#cmds[@]}
  while :; do
    stale=$(tmux_retry show-option -gqv "${CMD_PREFIX}${i}") || exit 1
    [ -n "$stale" ] || break
    tmux_retry set -gu "${CMD_PREFIX}${i}" ';' set -gu "${OPT_PREFIX}${i}" || exit 1
    i=$((i + 1))
  done
fi

############################################################################
# update loop
############################################################################
tick=1
while running; do
  sleep 1
  running || break
  batch=()
  for i in "${!cmds[@]}"; do
    if [ -z "${failed[i]}" ]; then
      [ "${intervals[i]}" -eq 0 ] && continue
      [ $((tick % intervals[i])) -eq 0 ] || continue
    fi

    read_segment "$i" || continue
    if [ "$value" != "${values[i]}" ]; then
      values[i]=$value
      [ "${#batch[@]}" -gt 0 ] && batch[${#batch[@]}]=';'
      batch[${#batch[@]}]='set'; batch[${#batch[@]}]=-g
      batch[${#batch[@]}]="${OPT_PREFIX}${i}"; batch[${#batch[@]}]="$value"
    fi
  done

  if [ "${#batch[@]}" -gt 0 ]; then
    tmux_retry "${batch[@]}" || break
  fi

  tick=$((tick + 1))
done
