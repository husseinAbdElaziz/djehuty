# The width of the prompt, to put the menu under the cursor.
_dj_prompt_width() {
  # Themes often put $(commands) in the prompt. Run them like the shell does.
  local p=$PS1
  [[ -o promptsubst ]] && p=${(e)p}
  emulate -L zsh
  # The $(commands) already ran above, so their output is plain text now.
  # Don't run it again: a git branch can be named "$(some command)".
  setopt extendedglob promptpercent nopromptsubst
  p=${(%%)p}
  p=${p##*$'\n'}
  # Colors take no room on screen.
  p=${p//$'\e'\[[0-9;:?]#[a-zA-Z]/}
  p=${p//$'\e'\][^$'\a']#$'\a'/}
  _DJ_PROMPT_W=${(m)#p}
}

# On an empty line, ask what usually comes after the last command.
# The answer is grey text like any other.
_dj_ask_empty() {
  # Not on the second line of a command that is still open.
  [[ $CONTEXT == start ]] || return 0
  local cwd
  _dj_esc "$PWD"; cwd=$REPLY
  _dj_send "s"$'\t'"$_DJ_SEQ"$'\t'"$cwd"$'\t\t\t'"$$"$'\t'"$_DJ_FLAGS"
}

_dj_on_init() {
  _DJ_HEAD=""
  _DJ_MIN_NAME=0 _DJ_MIN_DESC=0
  _DJ_HIDE=0
  _DJ_NAV=0
  _DJ_PW_FRESH=0
  # Once per line is enough, it can't change while you type.
  _DJ_FLAGS=pt
  # Only macOS has folders that one terminal can open and another can't.
  [[ $OSTYPE == darwin* ]] && _DJ_FLAGS+=h
  if (( $#cdpath )) || [[ -o cdablevars || $functions[cd] == *zoxide* ]]; then _DJ_FLAGS+=c; fi
  # "n": not the first line of a command. A quote from the lines before can still be
  # open, and the daemon doesn't see them, so it sends no AI text.
  [[ $CONTEXT == start ]] || _DJ_FLAGS+=n
  _dj_keep_trapint
  [[ -n $BUFFER ]] || _dj_ask_empty
  # Always return 0. A hook that fails stops the hooks of other plugins.
  return 0
}

_dj_on_data() {
  local fd=$1 chunk line head tab=$'\t' nl=$'\n' mark=$'\x01'
  # Read everything at once. "read" would ask the system for every letter.
  if [[ -n $2 ]] || ! sysread -i $fd -s 65536 chunk 2>/dev/null; then
    _dj_disconnect
    return
  fi
  _DJ_RBUF+=$chunk
  if [[ $_DJ_RBUF != *$nl* ]]; then
    # The rest of the line is still on its way.
    # But don't wait forever, our daemon never sends a line this long.
    (( $#_DJ_RBUF > 1000000 )) && _dj_disconnect
    return
  fi
  local -a lines f
  lines=("${(@f)${_DJ_RBUF%$nl*}}")
  _DJ_RBUF=${_DJ_RBUF##*$nl}
  local -i i
  for line in "${(@)lines}"; do
    if [[ $line == x$tab* ]]; then
      _dj_heal "${line#x$tab}"
      continue
    fi
    # Drop old answers. Compare as text: never do math on what the socket sent.
    [[ $line == [sa]$tab"$_DJ_SEQ"$tab* ]] || continue
    (( CURSOR == $#BUFFER )) || continue
    f=("${(@ps:\t:)line}")
    # Undo the escapes in all fields at once.
    if [[ $line == *\\* ]]; then
      f=("${(@)f//\\\\/$mark}")
      f=("${(@)f//\\t/$tab}")
      f=("${(@)f//\\n/$nl}")
      f=("${(@)f//$mark/\\}")
    fi
    # A late AI answer must not replace grey text that's already there.
    [[ $f[1] == a && -n $_DJ_GHOST ]] && continue
    # No new grey text, so keep the one you're typing along with.
    if [[ $f[1] == a || -n $f[3] || -z $_DJ_GHOST ]]; then
      _DJ_GHOST=$f[3]
      if [[ $f[1] == a ]]; then _DJ_NEXT=$f[4]; else _DJ_NEXT=${${(M)f[5]:#pw*}#pw}; fi
      if [[ -n $f[3] ]]; then
        # For "djehuty stats": which part of djehuty showed this text.
        [[ $f[1] == a ]] && _DJ_SRC=ai || _DJ_SRC=$f[4]
        _DJ_SHOWN[$_DJ_SRC]=1
      fi
    fi
    if [[ $f[1] == s ]]; then
      _dj_clear_menu
      _DJ_ASKED=-1
      case $f[5] in
        pw*) _DJ_TAB=word ;;
        pt) _DJ_TAB=suggest ;;
        *) _DJ_TAB=shell ;;
      esac
      # Field 6 is the length of the word. Then come the rows.
      if [[ $_DJ_MENU_ON == 1 && $_DJ_HIDE == 0 && $f[6] == <0-99999> ]]; then
        _DJ_TOK=0
        if (( f[6] > 0 )); then
          # The daemon counts bytes, zsh counts letters. "é" is two bytes and one letter.
          () { setopt localoptions nomultibyte; REPLY=${BUFFER[-$1,-1]} } $f[6]
          _DJ_TOK=$#REPLY
        fi
        if [[ $f[5] == p* ]]; then
          # One field per row, ready to use.
          _DJ_LIST=("${(@)f[7,-1]}")
        else
          # An older daemon sends four fields per row: kind, text, label and description.
          for (( i = 7; i + 3 <= $#f; i += 4 )); do
            _DJ_LIST+=("${f[i][1]}$_DJ_SEP$f[i+1]$_DJ_SEP$f[i+2]$_DJ_SEP$f[i+3]")
          done
        fi
        # A new word, so the box can change its size.
        head=${BUFFER[1,$#BUFFER-_DJ_TOK]}
        if [[ $head != "$_DJ_HEAD" ]]; then
          _DJ_HEAD=$head
          _DJ_MIN_NAME=0 _DJ_MIN_DESC=0
        fi
        # Measured late, once per line, because some themes fill in the prompt after it's shown.
        if (( $#_DJ_LIST && ! _DJ_PW_FRESH )); then
          _dj_prompt_width
          _DJ_PW_FRESH=1
        fi
      fi
    fi
    _dj_render
    # -c: the list of the last Tab can still be there. Clear it, so ours isn't drawn over it.
    zle -Rc
  done
}

# zsh-autosuggestions uses the place after the cursor too, and some systems turn it on by default.
# Its Right arrow puts our whole menu on the line, and then Enter runs it. So we turn it off.
_dj_stop_autosuggest() {
  add-zsh-hook -d precmd _zsh_autosuggest_start
  unfunction _zsh_autosuggest_start
  _DJ_AUTOSUGGEST_OFF=1
  # It may have the keys already. Now each key does what it did before.
  local name
  for name in clear modify accept partial_accept execute fetch enable disable toggle; do
    functions[_zsh_autosuggest_widget_$name]='_zsh_autosuggest_invoke_original_widget "$@"'
  done
  functions[_zsh_autosuggest_widget_suggest]=:
}

# Runs before each redraw. Asks the daemon when the line changed.
# Always returns 0. A hook that fails stops the hooks of other plugins.
_dj_on_redraw() {
  # It can load after us, so look each time.
  (( ${+functions[_zsh_autosuggest_start]} )) && _dj_stop_autosuggest
  _dj_redraw
  return 0
}

_dj_redraw() {
  # Only for a command line. The text of "vared" or "read" can be a password.
  [[ $CONTEXT == (start|cont) ]] || return
  (( _DJ_BUSY )) && return
  # Ctrl-R is open, see _dj_on_search.
  [[ $LASTWIDGET == zle-isearch-update ]] && return
  if [[ $BUFFER == "$_DJ_SEEN" ]] && (( CURSOR == $#BUFFER )); then
    # Some widgets write the same line again, and then zsh loses our colors. So draw again.
    [[ -n $_DJ_GHOST ]] || (( $#_DJ_LIST )) && _dj_render
    return
  fi
  # No menu while you walk through the shell history.
  if (( _DJ_NAV )); then
    _DJ_NAV=0
    _DJ_SEEN=$BUFFER
    (( _DJ_SEQ++ ))
    _dj_clear_all
    return
  fi
  if (( CURSOR != $#BUFFER )) || [[ -z $BUFFER ]]; then
    # Not "seen": ask again when the cursor is back at the end.
    _DJ_SEEN=""
    (( _DJ_SEQ++ ))
    [[ -n $_DJ_GHOST ]] || (( $#_DJ_LIST )) && _dj_clear_all
    if [[ -z $BUFFER ]]; then
      # The line is empty again, so the letters we added are gone too.
      _DJ_TOOK=()
      _dj_ask_empty
    fi
    return
  fi
  # Show what still fits right away. The daemon's answer replaces it.
  if (( $#_DJ_LIST )); then
    local -i grew=$(( $#BUFFER - $#_DJ_SEEN ))
    if [[ -z $_DJ_SEEN ]]; then
      _dj_clear_menu
    elif (( grew > 0 )) && [[ ${BUFFER[1,$#_DJ_SEEN]} == "$_DJ_SEEN" && ${BUFFER[$#_DJ_SEEN+1,-1]} != *[[:space:]]* ]]; then
      # More letters of the same word, so drop the rows that don't fit any more.
      (( _DJ_TOK += grew ))
      _dj_filter "${BUFFER[$#BUFFER-_DJ_TOK+1,-1]}"
    elif (( grew < 0 && _DJ_TOK + grew >= 0 )) && [[ ${_DJ_SEEN[1,$#BUFFER]} == "$BUFFER" ]]; then
      # Letters were deleted, so the rows still fit. More come with the answer.
      (( _DJ_TOK += grew ))
      _DJ_SEL=0
    else
      _dj_clear_menu
    fi
  fi
  # Keep the grey text while you type what it says, so it doesn't flicker.
  local old=$_DJ_SEEN$_DJ_GHOST
  if [[ -n $_DJ_GHOST && $old == $BUFFER* && $#BUFFER -gt $#_DJ_SEEN ]]; then
    local more=${BUFFER[$#_DJ_SEEN+1,-1]}
    _dj_set_ghost "${old#$BUFFER}" "${${(M)_DJ_NEXT:#$more*}#$more}"
  else
    _dj_set_ghost ""
  fi
  _DJ_SEEN=$BUFFER
  (( _DJ_SEQ++ ))
  # Very long lines aren't worth a request.
  (( $#BUFFER > 2000 )) && return
  local cwd buf exp=""
  _dj_esc "$PWD"; cwd=$REPLY
  _dj_esc "$BUFFER"; buf=$REPLY
  # Replace aliases, so the daemon sees "git checkout " for "gco ".
  # An alias can use another alias. Stop at one that uses itself, like the shell.
  local full=$BUFFER first seen=" "
  while true; do
    first=${full%%[[:space:]]*}
    [[ $first != "$full" && -n $first && -n ${aliases[$first]} && $seen != *" $first "* ]] || break
    seen+="$first "
    full=${aliases[$first]}${full[$#first+1,-1]}
  done
  if [[ $full != "$BUFFER" ]]; then
    _dj_esc "$full"; exp=$REPLY
  fi
  # $$ is the name of this shell. The daemon knows what each shell ran last.
  local flags=$_DJ_FLAGS
  (( ${+aliases[$BUFFER]} || ${+functions[$BUFFER]} || ${+builtins[$BUFFER]} )) && flags+=k
  _dj_send "s"$'\t'"$_DJ_SEQ"$'\t'"$cwd"$'\t'"$buf"$'\t'"$exp"$'\t'"$$"$'\t'"$flags" && _DJ_ASKED=$_DJ_SEQ
}

# Runs on each step of a search in the history (Ctrl-R).
# Nothing of ours is on screen until it's over. Then the empty _DJ_SEEN makes us ask again.
_dj_on_search() {
  [[ -n $_DJ_GHOST ]] || (( $#_DJ_LIST )) && _dj_clear_all
  _DJ_SEEN=""
  (( _DJ_SEQ++ ))
  return 0
}

_dj_on_finish() {
  _dj_clear_menu
  [[ -n $POSTDISPLAY ]] && _dj_set_ghost ""
  _DJ_SEEN=""
  # A late answer for this line must not show on the next prompt.
  (( _DJ_SEQ++ ))
}

# Counts $2 letters from source $1 that you didn't have to type.
# We only keep numbers, for "djehuty stats".
_dj_count() {
  [[ $1 == (history|reuse|next|spec|smart|menu|list|ai) ]] || return 0
  _DJ_TOOK[$1]=$(( ${_DJ_TOOK[$1]:-0} + $2 ))
}

