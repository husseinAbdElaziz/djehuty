# Djehuty for bash. Load it with:  eval "$(djehuty init bash)"
#
#   Grey text and a menu while you type, from a small library that bash loads.
#   Ctrl-G  turn what you typed into a command
#   Alt-G   put the best suggestion on the line. Also works without the library.
#
# Everything is inside one "if", because a "return" here would also stop your start file.
# Needs bash 4.4. On an older bash it does nothing.
if [[ $- == *i* && -z ${_DJ_LOADED-} ]] && (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then

_DJ_LOADED=1
_DJ_EMPTY=''        # always empty, PS0 needs it
_DJ_RAN=0           # 1 = a command ran since the last prompt
_DJ_BASE=0          # 1 = the history was read once
_DJ_NUM=''          # newest history line: its number
_DJ_TEXT=''         # and its text
_DJ_PWD=$PWD        # folder the next command runs in
_DJ_LAST_CMD=''
_DJ_LAST_EXIT=0
_DJ_SURE=1          # 0 = _DJ_LAST_CMD is a guess
_DJ_LIVE=0          # 1 = the library is loaded

# Newest line of the bash history: its number and its text.
_dj_newest() {
  local line
  # HISTTIMEFORMAT='' so bash prints no time before the text.
  line=$(HISTTIMEFORMAT='' builtin history 1)
  # It looks like "  123  the text" or "  123* the text".
  line=${line#"${line%%[![:space:]]*}"}
  _DJ_NEW_NUM=${line%%[!0-9]*}
  line=${line#"$_DJ_NEW_NUM"}
  _DJ_NEW_TEXT=${line:2}
}

# Runs before each prompt. Sends the last command to the daemon.
_dj_precmd() {
  local code=$?
  if (( _DJ_RAN )); then
    _DJ_RAN=0
    _DJ_LAST_EXIT=$code
    _dj_newest
    if [[ $_DJ_NEW_NUM != "$_DJ_NUM" || $_DJ_NEW_TEXT != "$_DJ_TEXT" ]]; then
      _DJ_NUM=$_DJ_NEW_NUM _DJ_TEXT=$_DJ_NEW_TEXT
      _DJ_LAST_CMD=$_DJ_NEW_TEXT _DJ_SURE=1
      if (( ! _DJ_LIVE )) || ! _dj_live record "$code" "$_DJ_PWD" "$_DJ_NEW_TEXT"; then
        # In the background, so the prompt doesn't wait. The ( ) hides the job number.
        # Piped, because other users can see the arguments of a program.
        # This can start the daemon, so tell it where the history is, like at the end of this file.
        # HISTFILE='' so it doesn't read the bash file as a zsh file.
        ( builtin printf '%s' "$_DJ_NEW_TEXT" | DJEHUTY_BASH_HISTFILE=${HISTFILE-} HISTFILE='' command djehuty record "$code" "$_DJ_PWD" "$$" >/dev/null 2>&1 & )
      fi
    else
      # bash didn't keep this line (leading space, a repeat, or HISTIGNORE),
      # so we don't learn it, and the last command is only a guess.
      _DJ_LAST_CMD=$_DJ_TEXT _DJ_SURE=0
    fi
  elif (( ! _DJ_BASE )); then
    # First prompt, so bash has loaded its history by now.
    _DJ_BASE=1
    _dj_newest
    _DJ_NUM=$_DJ_NEW_NUM _DJ_TEXT=$_DJ_NEW_TEXT
  fi
  _DJ_PWD=$PWD
  if (( _DJ_LIVE )); then
    # "c": "cd name" can go to a folder that isn't here (CDPATH, or zoxide in place of "cd").
    local letters=''
    if [[ -n ${CDPATH-} ]] || shopt -q cdable_vars || declare -F cd >/dev/null; then letters=c; fi
    _dj_live prompt "$PWD" "$letters" || _DJ_LIVE=0
  fi
  # Keep $? for the user's own prompt code.
  return "$code"
}

# Ctrl-G
_dj_translate() {
  if [[ -z ${READLINE_LINE// /} ]]; then
    printf 'djehuty: type what you want, then press Ctrl-G\n' >&2
    return
  fi
  printf 'djehuty: thinking...' >&2
  local out key ok=0
  out=$(builtin printf '%s' "$READLINE_LINE" | DJEHUTY_SHELL=bash command djehuty cmd 2>&1) && ok=1
  # Drop the keys typed while waiting. An Enter would run a command you didn't read.
  while IFS= read -r -s -n 1 -t 0.01 key; do :; done
  # Wipe "thinking...".
  printf '\r\033[K' >&2
  if (( ok )); then
    READLINE_LINE=$out
    # A huge number puts the cursor at the end.
    READLINE_POINT=0x7fffffff
  else
    printf '%s\n' "${out:-djehuty: no answer}" >&2
  fi
}

# Alt-G
_dj_fill() {
  # Only when the cursor is at the end of the line.
  [[ -z ${READLINE_LINE:READLINE_POINT} ]] || return 0
  local rest
  rest=$(builtin printf '%s' "$READLINE_LINE" | command djehuty fill "$$" 2>/dev/null)
  [[ -n $rest ]] || return 0
  READLINE_LINE+=$rest
  READLINE_POINT=0x7fffffff
}

# Tells djehuty the shell and the last command.
djehuty() {
  if (( ! _DJ_SURE )) && [[ ${1-} == explain && ${2-} == --rerun && -n $_DJ_LAST_CMD ]]; then
    # The last command is a guess, so ask first.
    local answer=''
    [[ -t 0 ]] && read -r -p "djehuty: run this again?  $_DJ_LAST_CMD  [y/N] " answer
    [[ $answer == [yY]* ]] || return 1
  fi
  DJEHUTY_SHELL=bash DJEHUTY_LAST_CMD=$_DJ_LAST_CMD DJEHUTY_LAST_EXIT=$_DJ_LAST_EXIT command djehuty "$@"
}

# _dj_bind <key> <default key> <function>
# Write a key like "bind" does: \C-g is Ctrl-G, \eg is Alt-G. The zsh form "^G" works too.
_dj_bind() {
  local key=${1:-$2}
  [[ $key == '^'? ]] && key="\\C-${key:1}"
  [[ $key == \\* ]] || key=$2
  bind -m emacs-standard -x "\"$key\": $3"
  # Not in vi mode for Esc keys: it would make Esc slow.
  [[ $key == \\e* || $key == \\M-* ]] || bind -m vi-insert -x "\"$key\": $3"
}

# Grey text and the menu. Without the library the rest still works.
_dj_live_start() {
  # Keep the paths the same as in src/paths.zig.
  local dir=$HOME/.local/state sock
  [[ ${XDG_STATE_HOME-} == /* ]] && dir=$XDG_STATE_HOME
  dir+=/djehuty
  sock=$dir/daemon.sock
  [[ ${DJEHUTY_SOCKET-} == /* ]] && sock=$DJEHUTY_SOCKET
  # We can't check the terminal here, because the start file uses "2>/dev/null". The library does it at each prompt.
  [[ ${DJEHUTY_LIVE:-1} == 1 && -t 0 && ${TERM:-dumb} != dumb ]] || return 0
  # Not with ble.sh, it has its own editor. And never load a file of another user.
  [[ -z ${BLE_VERSION-} && -s $dir/live.so && -O $dir/live.so ]] || return 0
  # A broken file can stop bash right here, and then you can't open a terminal any more.
  # So count the tries. After 2 that never came back, wait for a new file.
  local tries='' pid='' then='' now note=$dir/live.tries
  printf -v now '%(%s)T' -1
  [[ -s $note && ! $dir/live.so -nt $note ]] && read -r tries pid then < "$note"
  [[ $tries == [0-9] && -n $pid && -n $then && $pid$then != *[!0-9]* ]] || tries=0
  # Another shell can be loading it right now, which takes far less than 5 seconds.
  (( tries && now - then < 5 )) && kill -0 "$pid" 2>/dev/null && tries=0
  (( tries < 2 )) || return 0
  { echo "$((tries + 1)) $$ $now" >| "$note"; } 2>/dev/null || return 0
  enable -f "$dir/live.so" _dj_live 2>/dev/null
  local failed=$?
  : >| "$note"
  (( failed )) && return 0
  _dj_live setup "$sock" "${DJEHUTY_MENU:-1}" "${DJEHUTY_MENU_ROWS:-8}" "${DJEHUTY_GHOST_STYLE:-fg=8}" \
    "${DJEHUTY_MENU_BG:-236}" "${DJEHUTY_MENU_FG:-252}" "${DJEHUTY_MENU_DIM:-245}" "${DJEHUTY_MENU_MATCH:-222}" \
    "${DJEHUTY_MENU_SELECTED_BG:-61}" "${DJEHUTY_MENU_SELECTED_FG:-255}" && _DJ_LIVE=1
  return 0
}

# Without a line editor "bind" prints a warning.
if [[ :$SHELLOPTS: == *:emacs:* || :$SHELLOPTS: == *:vi:* ]]; then
  _dj_bind "${DJEHUTY_TRANSLATE_KEY-}" '\C-g' _dj_translate
  _dj_bind "${DJEHUTY_SUGGEST_KEY-}" '\eg' _dj_fill
  _dj_live_start
fi

# bash has no "before a command" hook, but it prints PS0 there.
# The sum inside sets _DJ_RAN=1 and prints nothing.
# Without "promptvars" bash would print the sum as text, so we skip it then.
if shopt -q promptvars; then
  PS0='${_DJ_EMPTY:$((_DJ_RAN=1,0)):0}'"${PS0-}"
  PROMPT_COMMAND="_dj_precmd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
fi

# Start the daemon, and tell it where the bash history is.
# When one is running, this only saves the path.
( DJEHUTY_BASH_HISTFILE=${HISTFILE-} HISTFILE='' command djehuty daemon start >/dev/null 2>&1 & )

fi
