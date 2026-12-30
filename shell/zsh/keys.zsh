_dj_accept() {
  if [[ -n $_DJ_GHOST ]] && (( CURSOR == $#BUFFER )); then
    BUFFER+=$_DJ_GHOST
    CURSOR=$#BUFFER
    _dj_count "$_DJ_SRC" $#_DJ_GHOST
    _dj_set_ghost ""
    return 0
  fi
  return 1
}

_dj_accept_word() {
  if [[ -n $_DJ_GHOST ]] && (( CURSOR == $#BUFFER )); then
    setopt localoptions extendedglob
    local rest=$_DJ_GHOST word
    word=${(M)rest##[[:space:]]#[^[:space:]]##}
    [[ -z $word ]] && word=$rest
    BUFFER+=$word
    CURSOR=$#BUFFER
    _dj_count "$_DJ_SRC" $#word
    return 0
  fi
  return 1
}

_dj_forward_char()  { _dj_accept || zle .forward-char }
_dj_end_of_line()   { _dj_accept || zle .end-of-line }
_dj_vi_forward()    { _dj_accept || zle .vi-forward-char }
_dj_vi_eol()        { _dj_accept || zle .vi-end-of-line }
_dj_forward_word()  { _dj_accept_word || zle .forward-word }

# Ctrl-G: turns plain English into a command, but never runs it.
_dj_translate() {
  if [[ -z ${BUFFER// /} ]]; then
    zle -M "djehuty: type what you want, then press Ctrl-G"
    return
  fi
  _dj_clear_all
  zle -M "djehuty: thinking..."
  zle -R
  local out
  # The text goes through a pipe, so other users don't see it in `ps`.
  if out=$(print -rn -- "$BUFFER" | command djehuty cmd 2>&1); then
    zle -M ""
    # Drop the keys typed while the model was thinking.
    # An Enter would run a command you didn't read.
    while (( PENDING + KEYS_QUEUED_COUNT > 0 )); do zle read-command; done
    BUFFER=$out
    CURSOR=$#BUFFER
  else
    zle -M -- "${out:-djehuty: no answer}"
  fi
  # A suggestion for the old text can still come. It must not show after the new command,
  # and it would wipe the message.
  _DJ_SEEN=$BUFFER
  (( _DJ_SEQ++ ))
}

_dj_preexec() {
  _DJ_CMD=$1
  # "cd" changes the folder, and we want the one the command was typed in.
  _DJ_CMD_PWD=$PWD
  # The counts of this line: its length, then per source if it was shown and the letters taken.
  # Sent now, so the daemon stores them while the command runs.
  if [[ -n $_DJ_FD ]]; then
    local name list=""
    for name in history reuse next spec smart menu list ai; do
      (( ${_DJ_SHOWN[$name]:-0} + ${_DJ_TOOK[$name]:-0} )) || continue
      list+=${list:+,}$name:${_DJ_SHOWN[$name]:-0}:${_DJ_TOOK[$name]:-0}
    done
    _dj_send "k"$'\t'"$#1"$'\t'"$list"
  fi
  _DJ_SHOWN=() _DJ_TOOK=()
  # Close the socket, so the command doesn't inherit it.
  _dj_disconnect
}

_dj_precmd() {
  local code=$?
  [[ -z $_DJ_CMD ]] && return
  _DJ_LAST_CMD=$_DJ_CMD
  _DJ_LAST_EXIT=$code
  _DJ_CMD=""
  local cwd cmd
  _dj_esc "$_DJ_CMD_PWD"; cwd=$REPLY
  _dj_esc "$_DJ_LAST_CMD"; cmd=$REPLY
  # After a help command, tell the daemon which program it was, so it can read the flags.
  # Not for an alias or a function, they run something else.
  # A row from the menu leaves a space at the end, so trim the line first.
  local prog="" line=${_DJ_LAST_CMD%"${_DJ_LAST_CMD##*[^[:space:]]}"}
  line=${line#"${line%%[^[:space:]]*}"}
  local word=${line%% *}
  # Only "--help", because "du -h" and "tee help" do something else.
  if [[ ${line##* } == --help ]]; then
    (( ${+aliases[$word]} + ${+functions[$word]} + ${+builtins[$word]} )) || prog=${commands[$word]:-}
  fi
  _dj_esc "$prog"; prog=$REPLY
  _dj_send "x"$'\t'"$code"$'\t'"$cwd"$'\t'"$cmd"$'\t'"$$"$'\t'"$prog"
}

# Give the last command to "djehuty explain", and tell "djehuty doctor" about zsh-autosuggestions.
djehuty() {
  DJEHUTY_LAST_CMD=$_DJ_LAST_CMD DJEHUTY_LAST_EXIT=$_DJ_LAST_EXIT \
    DJEHUTY_AUTOSUGGEST_OFF=$_DJ_AUTOSUGGEST_OFF command djehuty "$@"
}

# Ctrl-C leaves the line without calling the hooks, so clear our text first.
_dj_abort() {
  _DJ_SEEN=""
  _DJ_SHOWN=() _DJ_TOOK=()
  (( _DJ_SEQ++ ))
  _dj_clear_all
  zle -R
}
zle -N _dj_abort
_dj_set_trapint() {
  TRAPINT() {
    zle && zle _dj_abort
    if (( ${+functions[_dj_user_trapint]} )); then
      _dj_user_trapint "$@"
      return
    fi
    # Then do what Ctrl-C normally does.
    return $(( 128 + $1 ))
  }
}
# Keep a Ctrl-C handler that was there before us.
(( ${+functions[TRAPINT]} )) && functions[_dj_user_trapint]=$functions[TRAPINT]
_dj_set_trapint

# "trap ... INT" deletes our TRAPINT, and some prompt themes run it on every prompt.
# So we add our part to the function it calls. If it calls none, we put our TRAPINT back.
_dj_keep_trapint() {
  (( ${+functions[TRAPINT]} )) && return
  [[ -n $_DJ_INT_FN && $functions[$_DJ_INT_FN] == *_dj_abort* ]] && return
  local out code fn
  # A pipe, because $(trap) is always empty.
  trap | IFS= read -rd '' out
  # Each one looks like this: trap -- 'code' INT
  local -a words=("${(@Q)${(@z)out}}")
  local -i at=${words[(I)INT]}
  if (( at )); then
    code=$words[at-1]
    # Empty means Ctrl-C is turned off, so the line stays.
    [[ -n $code ]] || return
    fn=${code%%[[:space:]]*}
    if (( ${+functions[$fn]} )); then
      functions[$fn]="zle && zle _dj_abort"$'\n'"$functions[$fn]"
      _DJ_INT_FN=$fn
      return
    fi
    functions[_dj_user_trapint]=$code
  fi
  _dj_set_trapint
}

zle -N _dj_on_data
zle -N _dj_translate
zle -N forward-char _dj_forward_char
zle -N end-of-line _dj_end_of_line
zle -N vi-forward-char _dj_vi_forward
zle -N vi-end-of-line _dj_vi_eol
zle -N forward-word _dj_forward_word

add-zle-hook-widget line-init _dj_on_init
add-zle-hook-widget line-pre-redraw _dj_on_redraw
add-zle-hook-widget line-finish _dj_on_finish
add-zle-hook-widget isearch-update _dj_on_search
add-zsh-hook preexec _dj_preexec
add-zsh-hook precmd _dj_precmd

bindkey "${DJEHUTY_TRANSLATE_KEY:-^G}" _dj_translate
# In a search (Ctrl-R), Ctrl-G only cancels it, like it always did.
bindkey -M isearch '^G' send-break

# The keys for the menu. Each one falls back to what it did before.
# Read all bindings at once, because one process per key would slow down the shell start.
_dj_take_key() {
  local name=$1 widget=$2 key cur
  shift 2
  zle -N $widget
  for key in "$@"; do
    cur=${_dj_binds[$key]}
    [[ $cur == _dj_* ]] && continue
    [[ -z ${_DJ_ORIG[$name]} && -n $cur ]] && _DJ_ORIG[$name]=$cur
    bindkey -- $key $widget
  done
}
if [[ $_DJ_MENU_ON == 1 ]]; then
  () {
    local -A _dj_binds
    local line
    local -a w
    for line in "${(@f)$(bindkey -lL main; bindkey)}"; do
      w=("${(@z)line}")
      if [[ $w[1] == bindkey ]]; then
        _dj_binds[keymap]=$w[3]
      elif (( $#w == 2 )); then
        _dj_binds[${(Q)w[1]}]=$w[2]
      fi
    done
    _dj_take_key down   _dj_menu_down   '^[[B' '^[OB'
    _dj_take_key up     _dj_menu_up     '^[[A' '^[OA'
    _dj_take_key tab    _dj_menu_tab    '^I'
    _dj_take_key enter  _dj_menu_enter  '^M'
    # Esc closes the menu. In vi mode Esc already has a job, so we leave it.
    [[ $_dj_binds[keymap] == emacs ]] && _dj_take_key escape _dj_menu_escape '^['
  }
fi

(( ${+functions[_zsh_autosuggest_start]} )) && _dj_stop_autosuggest

# Wake the daemon now, so it's ready before the first key press.
[[ -S $_DJ_SOCK ]] || _dj_start_daemon
