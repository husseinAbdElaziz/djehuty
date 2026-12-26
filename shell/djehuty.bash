# Djehuty bash integration.
# Load it with:  eval "$(djehuty init bash)"
#
# bash can not draw grey text or a list, and it has no sockets.
# So this plugin is small. It tells the daemon what you run, and adds two keys:
#   Ctrl-G  turn the line you typed into a command
#   Alt-G   put the best suggestion on the line
#
# Everything sits in one "if". A "return" would also end your own start file
# when the plugin is loaded with eval.
# It needs bash 4.4. An older bash reads the file and does nothing.
if [[ $- == *i* && -z ${_DJ_LOADED-} ]] && (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then

_DJ_LOADED=1
_DJ_EMPTY=''        # always empty. PS0 takes no letters from it.
_DJ_RAN=0           # 1 when a command ran since the last prompt
_DJ_BASE=0          # 1 when the two below were read once
_DJ_NUM=''          # number of the newest line in the bash history
_DJ_TEXT=''         # and its text
_DJ_PWD=$PWD        # folder the next command is typed in
_DJ_LAST_CMD=''     # last finished command
_DJ_LAST_EXIT=0
_DJ_SURE=1          # 0 when _DJ_LAST_CMD is a guess

# Read the newest line of the bash history: its number and its text.
_dj_newest() {
  local line
  # No time in front of the text, also when the user shows one.
  line=$(HISTTIMEFORMAT='' builtin history 1)
  # The form is: blanks, the number, "*" or a blank, one more blank, the text.
  line=${line#"${line%%[![:space:]]*}"}
  _DJ_NEW_NUM=${line%%[!0-9]*}
  line=${line#"$_DJ_NEW_NUM"}
  _DJ_NEW_TEXT=${line:2}
}

# Runs before each prompt. Tells the daemon about the command that just ended.
_dj_precmd() {
  local code=$?
  if (( _DJ_RAN )); then
    _DJ_RAN=0
    _DJ_LAST_EXIT=$code
    _dj_newest
    if [[ $_DJ_NEW_NUM != "$_DJ_NUM" || $_DJ_NEW_TEXT != "$_DJ_TEXT" ]]; then
      _DJ_NUM=$_DJ_NEW_NUM _DJ_TEXT=$_DJ_NEW_TEXT
      _DJ_LAST_CMD=$_DJ_NEW_TEXT _DJ_SURE=1
      # In the background: the prompt does not wait for it.
      # The round brackets keep bash from printing a job number.
      # HISTFILE is taken away: a daemon that starts here would read it as a zsh file.
      ( DJEHUTY_BASH_HISTFILE=${HISTFILE-} HISTFILE='' command djehuty record "$code" "$_DJ_PWD" "$$" "$_DJ_NEW_TEXT" >/dev/null 2>&1 & )
    else
      # bash kept the line out of its history: it starts with a blank, or it is a repeat,
      # or HISTIGNORE names it. bash does not say which. So the daemon is not told,
      # and the last command is a guess: the newest line that bash did keep.
      _DJ_LAST_CMD=$_DJ_TEXT _DJ_SURE=0
    fi
  elif (( ! _DJ_BASE )); then
    # The first prompt. bash has read its history file by now.
    _DJ_BASE=1
    _dj_newest
    _DJ_NUM=$_DJ_NEW_NUM _DJ_TEXT=$_DJ_NEW_TEXT
  fi
  _DJ_PWD=$PWD
  # Hand the exit code on: a prompt that shows it runs after us.
  return "$code"
}

# Ctrl-G: turn the line into a command.
_dj_translate() {
  if [[ -z ${READLINE_LINE// /} ]]; then
    printf 'djehuty: type what you want, then press Ctrl-G\n' >&2
    return
  fi
  printf 'djehuty: thinking...' >&2
  local out key ok=0
  out=$(DJEHUTY_SHELL=bash command djehuty cmd -- "$READLINE_LINE" 2>&1 </dev/null) && ok=1
  # Keys typed while the model was thinking are thrown away.
  # An Enter among them would run a command that nobody has read yet.
  while IFS= read -r -s -n 1 -t 0.01 key; do :; done
  # Wipe "thinking...".
  printf '\r\033[K' >&2
  if (( ok )); then
    READLINE_LINE=$out
    # Past the end. bash moves it to the end of the line.
    READLINE_POINT=0x7fffffff
  else
    printf '%s\n' "${out:-djehuty: no answer}" >&2
  fi
}

# Alt-G: put the best suggestion on the line.
_dj_fill() {
  # Only at the end of the line: the suggestion is how the whole line goes on.
  [[ -z ${READLINE_LINE:READLINE_POINT} ]] || return 0
  local rest
  rest=$(command djehuty fill "$$" "$READLINE_LINE" 2>/dev/null </dev/null)
  [[ -n $rest ]] || return 0
  READLINE_LINE+=$rest
  READLINE_POINT=0x7fffffff
}

# Give the shell name and the last command to djehuty.
djehuty() {
  if (( ! _DJ_SURE )) && [[ ${1-} == explain && ${2-} == --rerun && -n $_DJ_LAST_CMD ]]; then
    # The last command is a guess. Show it before it runs again.
    local answer=''
    [[ -t 0 ]] && read -r -p "djehuty: run this again?  $_DJ_LAST_CMD  [y/N] " answer
    [[ $answer == [yY]* ]] || return 1
  fi
  DJEHUTY_SHELL=bash DJEHUTY_LAST_CMD=$_DJ_LAST_CMD DJEHUTY_LAST_EXIT=$_DJ_LAST_EXIT command djehuty "$@"
}

# _dj_bind <key> <default key> <function>
# A key is named the way "bind" reads it: \C-g is Ctrl-G, \eg is Alt-G.
# "^G", as zsh writes it, works too. Any other form is not used.
_dj_bind() {
  local key=${1:-$2}
  [[ $key == '^'? ]] && key="\\C-${key:1}"
  [[ $key == \\* ]] || key=$2
  bind -m emacs-standard -x "\"$key\": $3"
  # In vi mode a key that starts with Esc would make Esc itself slow.
  [[ $key == \\e* || $key == \\M-* ]] || bind -m vi-insert -x "\"$key\": $3"
}

# No keys without the line editor: "bind" would print a warning.
if [[ :$SHELLOPTS: == *:emacs:* || :$SHELLOPTS: == *:vi:* ]]; then
  _dj_bind "${DJEHUTY_TRANSLATE_KEY-}" '\C-g' _dj_translate
  _dj_bind "${DJEHUTY_SUGGEST_KEY-}" '\eg' _dj_fill
fi

# bash has no hook that runs before a command. PS0 is printed there, and what it
# prints can do sums. This sum sets _DJ_RAN to 1 and prints nothing.
# Without "promptvars" bash would print the text of the sum, so no hooks then.
if shopt -q promptvars; then
  PS0='${_DJ_EMPTY:$((_DJ_RAN=1,0)):0}'"${PS0-}"
  PROMPT_COMMAND="_dj_precmd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
fi

# Start the daemon in the background. It does nothing when one is running.
( DJEHUTY_BASH_HISTFILE=${HISTFILE-} HISTFILE='' command djehuty daemon start >/dev/null 2>&1 & )

fi
