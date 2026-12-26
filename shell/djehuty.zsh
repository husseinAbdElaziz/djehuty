# Djehuty zsh integration.
# Load it with:  eval "$(djehuty init zsh)"
#
# It talks to the daemon over a unix socket.
# No process is started per key press.

[[ -o interactive ]] || return 0
(( ${+_DJ_LOADED} )) && return 0
zmodload zsh/net/socket 2>/dev/null || return 0
zmodload zsh/datetime 2>/dev/null || return 0
zmodload zsh/zselect 2>/dev/null || return 0
zmodload zsh/system 2>/dev/null || return 0
autoload -Uz add-zsh-hook add-zle-hook-widget 2>/dev/null || return 0

typeset -g _DJ_LOADED=1
# Keep this the same as Paths.init in src/paths.zig.
# A path that does not start with "/" is ignored.
typeset -g _DJ_SOCK=$DJEHUTY_SOCKET
if [[ $_DJ_SOCK != /* ]]; then
  _DJ_SOCK=$HOME/.local/state
  [[ $XDG_STATE_HOME == /* ]] && _DJ_SOCK=$XDG_STATE_HOME
  _DJ_SOCK+=/djehuty/daemon.sock
fi
typeset -g _DJ_FD=""            # socket to the daemon, empty when not connected
typeset -g _DJ_RBUF=""          # start of an answer, until the rest of its line comes
typeset -gi _DJ_SEQ=0           # id of the newest request
typeset -g _DJ_GHOST=""         # text shown after the cursor
typeset -g _DJ_SRC=""           # where that text came from: history, next, ai, ...
typeset -gA _DJ_SHOWN=()        # for this line: the sources that showed grey text
typeset -gA _DJ_TOOK=()         # for this line: letters taken, per source
typeset -g _DJ_SEEN=""          # last buffer we asked about
typeset -gi _DJ_RETRY_AT=0      # do not try to connect before this time
typeset -g _DJ_CMD=""           # command that is running now
typeset -g _DJ_CMD_PWD=""       # folder it was typed in
typeset -g _DJ_LAST_CMD=""      # last finished command
typeset -gi _DJ_LAST_EXIT=0
typeset -g _DJ_STYLE="${DJEHUTY_GHOST_STYLE:-fg=8}"

# The drop-down list under the cursor.
# One string per row: kind, text to insert, text to show and description, with _DJ_SEP between.
# One array is fast to filter. The parts are taken out only for the rows on screen.
typeset -ga _DJ_LIST=()
typeset -g _DJ_SEP=$'\x02'
typeset -gi _DJ_TOK=0           # length of the word that an item replaces
typeset -gi _DJ_SEL=0           # picked row, 0 means none
typeset -gi _DJ_TOP=1           # first row on screen
typeset -gi _DJ_HIDE=0          # 1 after Esc, until the next command line
typeset -gi _DJ_NAV=0           # 1 right after a move in the shell history
typeset -gi _DJ_PROMPT_W=0      # width of the prompt, to put the list under the cursor
typeset -gi _DJ_PW_FRESH=0      # 1 when the width was measured for this command line
typeset -gA _DJ_ORIG=()         # what our keys did before we took them
typeset -gi _DJ_ROWS=${DJEHUTY_MENU_ROWS:-8}
typeset -g _DJ_MENU_ON="${DJEHUTY_MENU:-1}"
typeset -g _DJ_HEAD=""          # the line before the word being typed
# Letters that tell the daemon about this shell:
#   p: send each row of the list as one field,
#   c: "cd name" can go to a folder that is not here (a cdpath, or zoxide in place of "cd").
typeset -g _DJ_FLAGS=p
typeset -gi _DJ_MIN_NAME=0      # the box does not get narrower while you type a word
typeset -gi _DJ_MIN_DESC=0
# Colors (numbers from the 256 color table).
typeset -g _DJ_C_BG="${DJEHUTY_MENU_BG:-236}"            # box
typeset -g _DJ_C_FG="${DJEHUTY_MENU_FG:-252}"            # names
typeset -g _DJ_C_DIM="${DJEHUTY_MENU_DIM:-245}"          # descriptions
typeset -g _DJ_C_MATCH="${DJEHUTY_MENU_MATCH:-222}"      # the part you typed
typeset -g _DJ_C_SEL_BG="${DJEHUTY_MENU_SELECTED_BG:-61}" # picked row
typeset -g _DJ_C_SEL_FG="${DJEHUTY_MENU_SELECTED_FG:-255}"
# Icon and its color for each kind of row.
# h is a whole line from your history, w a word from it, j a folder somewhere else.
typeset -gA _DJ_ICON=(c '$' s '›' f '-' F '·' d '▸' b '*' B '●' r '@' x '▶' o '@' h '↺' w '↺' j '↗')
typeset -gA _DJ_ICON_C=(c 81 s 141 f 179 F 250 d 75 b 114 B 114 r 209 x 150 o 209 h 245 w 245 j 75)

# Escape tabs, newlines and backslashes, so one message is one line.
_dj_esc() {
  REPLY=${1//\\/\\\\}
  REPLY=${REPLY//$'\t'/\\t}
  REPLY=${REPLY//$'\n'/\\n}
}

# Start the daemon in the background. It does nothing when one is running.
_dj_start_daemon() {
  HISTFILE=$HISTFILE command djehuty daemon start >/dev/null 2>&1 &!
}

_dj_disconnect() {
  if [[ -n $_DJ_FD ]]; then
    zle -F $_DJ_FD 2>/dev/null
    # The braces matter. Without them, exec sends the shell's
    # own errors to /dev/null for good.
    { exec {_DJ_FD}>&- } 2>/dev/null
  fi
  _DJ_FD=""
  _DJ_RBUF=""
}

_dj_connect() {
  [[ -n $_DJ_FD ]] && return 0
  # -O: the socket must be ours. Never talk to one made by another user.
  if [[ -S $_DJ_SOCK && -O $_DJ_SOCK ]] && zsocket "$_DJ_SOCK" 2>/dev/null; then
    _DJ_FD=$REPLY
    zle -F -w $_DJ_FD _dj_on_data
    return 0
  fi
  # Daemon is not running. Start it, but not on every key press.
  (( EPOCHSECONDS < _DJ_RETRY_AT )) && return 1
  _DJ_RETRY_AT=$(( EPOCHSECONDS + 2 ))
  _dj_start_daemon
  return 1
}

# Send one line. Never let a dead daemon hurt the shell.
_dj_send() {
  setopt localoptions localtraps
  trap '' PIPE
  _dj_connect || return 1
  # A daemon that stopped reading must not freeze the prompt.
  zselect -t 0 -w $_DJ_FD 2>/dev/null || { _dj_disconnect; return 1 }
  print -r -u $_DJ_FD -- "$1" 2>/dev/null || { _dj_disconnect; return 1 }
}

_dj_set_ghost() {
  _DJ_GHOST=$1
  _dj_render
}

_dj_clear_menu() {
  _DJ_LIST=()
  _DJ_SEL=0 _DJ_TOP=1
}

# Take the grey text and the list off the screen.
_dj_clear_all() {
  _dj_clear_menu
  _dj_set_ghost ""
}

# Keep only the rows that still fit what was typed. No wait for the daemon.
_dj_filter() {
  emulate -L zsh
  setopt extendedglob
  local typed=$1 s=$_DJ_SEP
  # A row stays when its text starts with what was typed and has more to add.
  # A folder somewhere else (kind j) stays when the typed letters are anywhere in its name.
  _DJ_LIST=("${(@M)_DJ_LIST:#(?$s${typed}[^$s]*|j$s*$s(#i)*${typed}*$s*)}")
  _DJ_SEL=0 _DJ_TOP=1
}

# Cut $1 to at most $2 screen cells, with "…" at its end.
# Some letters take two cells.
_dj_cut() {
  local -i w=$2
  # A width of 0 would mean "no limit" to zsh.
  if (( w < 2 )); then REPLY=…; return; fi
  REPLY=${(mr:w-1:)1}
  # A wide letter on the edge sticks out by one cell.
  (( ${(m)#REPLY} > w - 1 )) && REPLY=${REPLY[1,-2]}
  REPLY+=…
}

# Draw the ghost text and the list. Both live after the cursor, in POSTDISPLAY.
#
# One row looks like this:   ▌▸ src/        folder ▐
#                            | |  |           |     +- scroll bar
#                            | |  name        description
#                            | icon
#                            mark of the picked row
_dj_render() {
  emulate -L zsh
  local -i base=$#BUFFER
  # Text and colors are collected first and set once.
  # zsh does a lot of work on every change of POSTDISPLAY and region_highlight.
  local post=$_DJ_GHOST
  local -a hl
  [[ -n $_DJ_GHOST ]] && hl=("$base $(( base + $#_DJ_GHOST )) $_DJ_STYLE memo=djehuty")
  (( $#_DJ_LIST )) && _dj_render_list
  POSTDISPLAY=$post
  region_highlight=("${(@)region_highlight:#*memo=djehuty}" "${(@)hl}")
}

# The list part of _dj_render. It adds to "post" and "hl" of its caller.
_dj_render_list() {
  local -i n=$#_DJ_LIST

  # Which rows are on screen.
  local -i rows=$_DJ_ROWS
  (( rows > LINES - 3 )) && rows=$(( LINES - 3 ))
  (( rows < 1 )) && return 0
  (( rows > n )) && rows=$n
  (( _DJ_SEL && _DJ_SEL < _DJ_TOP )) && _DJ_TOP=$_DJ_SEL
  (( _DJ_SEL >= _DJ_TOP + rows )) && _DJ_TOP=$(( _DJ_SEL - rows + 1 ))
  (( _DJ_TOP + rows - 1 > n )) && _DJ_TOP=$(( n - rows + 1 ))
  local -i last=$(( _DJ_TOP + rows - 1 ))

  # Take the rows on screen apart. Column sizes are in screen cells.
  # They only grow while one word is typed, so the box does not jump.
  local -a kinds labels descs part
  local -i i w name_w=$_DJ_MIN_NAME desc_w=$_DJ_MIN_DESC
  for (( i = _DJ_TOP; i <= last; i++ )); do
    part=("${(@ps:\x02:)_DJ_LIST[i]}")
    kinds+=("$part[1]") labels+=("${part[3]:-$part[2]}") descs+=("$part[4]")
    w=${(m)#labels[-1]}; (( w > name_w )) && name_w=$w
    w=${(m)#descs[-1]}; (( w > desc_w )) && desc_w=$w
  done
  local -i max_w=$(( COLUMNS - 2 ))
  (( max_w < 16 )) && return 0
  (( name_w > 44 )) && name_w=44
  (( name_w > max_w - 5 )) && name_w=$(( max_w - 5 ))
  local -i gap=0
  (( desc_w )) && gap=2
  # 3 cells in front of the name (mark, icon, space), 1 after the row (scroll bar).
  (( 3 + name_w + gap + desc_w + 1 > max_w )) && desc_w=$(( max_w - name_w - gap - 4 ))
  (( desc_w < 4 )) && desc_w=0 gap=0
  _DJ_MIN_NAME=$name_w _DJ_MIN_DESC=$desc_w
  local -i box_w=$(( 3 + name_w + gap + desc_w + 1 ))

  # Under the word being typed, when the line is simple enough to know where that is.
  local -i indent=0
  if [[ $BUFFER != *$'\n'* ]]; then
    local head=${BUFFER[1,base-_DJ_TOK]}
    indent=$(( (_DJ_PROMPT_W + ${(m)#head}) % COLUMNS - 3 ))
    (( indent + box_w > COLUMNS - 1 )) && indent=$(( COLUMNS - 1 - box_w ))
    (( indent < 0 )) && indent=0
  fi
  local pad=${(l:indent:: :)}

  # The scroll bar: where are we in the whole list?
  local -i bar_from=0 bar_to=-1
  if (( n > rows )); then
    local -i size=$(( rows * rows / n ))
    (( size < 1 )) && size=1
    bar_from=$(( (_DJ_TOP - 1) * (rows - size) / (n - rows) ))
    bar_to=$(( bar_from + size - 1 ))
  fi

  # The part of a name that is already typed gets its own color.
  local typed="" tail=""
  (( _DJ_TOK > 0 && _DJ_TOK <= base )) && typed=${BUFFER[base-_DJ_TOK+1,base]}
  tail=${typed##*/}

  local label desc kind bg fg row
  local -i at end m r=0
  for (( i = _DJ_TOP; i <= last; i++ )); do
    (( r++ ))
    # Each column gets its exact width in cells. Most texts fit and need no cut.
    label=$labels[r]
    if (( ${(m)#label} > name_w )); then _dj_cut "$label" $name_w; label=$REPLY; fi
    label=${(mr:name_w:)label}
    desc=""
    if (( desc_w )); then
      desc=$descs[r]
      if (( ${(m)#desc} > desc_w )); then _dj_cut "$desc" $desc_w; desc=$REPLY; fi
      desc=${(mr:desc_w:)desc}
    fi
    kind=$kinds[r]

    if (( i == _DJ_SEL )); then
      bg=$_DJ_C_SEL_BG fg=$_DJ_C_SEL_FG
      row="▌"
    else
      bg=$_DJ_C_BG fg=$_DJ_C_FG
      row=" "
    fi
    row+="${_DJ_ICON[$kind]:- } $label${(l:gap:: :)}$desc"
    if (( r - 1 >= bar_from && r - 1 <= bar_to )); then row+="▐"; else row+=" "; fi
    post+=$'\n'$pad$row
    # Colors are placed by letters, not by cells.
    end=$(( base + $#post ))
    at=$(( end - $#row ))

    # Later entries win over earlier ones.
    hl+=("$at $end bg=$bg,fg=$fg memo=djehuty")
    hl+=("$(( at + 1 )) $(( at + 2 )) bg=$bg,fg=${_DJ_ICON_C[$kind]:-$fg} memo=djehuty")
    if (( desc_w )); then
      hl+=("$(( at + 3 + $#label )) $end bg=$bg,fg=$(( i == _DJ_SEL ? _DJ_C_SEL_FG : _DJ_C_DIM )) memo=djehuty")
    fi
    m=0
    if [[ -n $typed && ${label[1,$#typed]} == "$typed" ]]; then
      m=$#typed
    elif [[ -n $tail && ${(L)label[1,$#tail]} == "${(L)tail}" ]]; then
      m=$#tail
    elif [[ $kind == h && ${label[1,base]} == "$BUFFER" ]]; then
      m=$base
    fi
    (( m > $#label )) && m=$#label
    (( m )) && hl+=("$(( at + 3 )) $(( at + 3 + m )) bg=$bg,fg=$_DJ_C_MATCH,bold memo=djehuty")
    (( i == _DJ_SEL )) && hl+=("$at $(( at + 1 )) bg=$bg,fg=$_DJ_C_MATCH memo=djehuty")
  done
  return 0
}

# Put the picked item on the command line.
_dj_insert() {
  local -a part
  part=("${(@ps:\x02:)_DJ_LIST[$1]}")
  local text=$part[2]
  [[ -z $text ]] && return 1
  BUFFER=${BUFFER[1,$#BUFFER-_DJ_TOK]}$text
  (( $#text > _DJ_TOK )) && _dj_count list $(( $#text - _DJ_TOK ))
  # A folder or "--flag=" wants more text right after it.
  [[ $text == */ || $text == *= ]] || BUFFER+=" "
  CURSOR=$#BUFFER
  _dj_clear_all
}

# Call what the key did before djehuty took it.
_dj_orig() {
  local w=${_DJ_ORIG[$1]:-$2}
  [[ -n $w && $w != undefined-key ]] && zle $w
}

_dj_menu_down() {
  if (( $#_DJ_LIST )); then
    _DJ_SEL=$(( _DJ_SEL % $#_DJ_LIST + 1 ))
    _dj_render
  else
    _DJ_NAV=1
    _dj_orig down down-line-or-history
  fi
}

_dj_menu_up() {
  # Up from the first row goes back to typing. Up again is the shell history.
  if (( $#_DJ_LIST && _DJ_SEL > 0 )); then
    (( _DJ_SEL-- ))
    _dj_render
  else
    # Take our text off the screen first: the history widget must see a clean line.
    _dj_clear_all
    _DJ_NAV=1
    _dj_orig up up-line-or-history
  fi
}

_dj_menu_tab() {
  if (( $#_DJ_LIST )); then
    _dj_insert $(( _DJ_SEL ? _DJ_SEL : 1 ))
  else
    _dj_orig tab expand-or-complete
  fi
}

_dj_menu_enter() {
  # Enter picks a row only after the user moved to one. Else it runs the line.
  if (( $#_DJ_LIST && _DJ_SEL > 0 )); then
    _dj_insert $_DJ_SEL
  else
    _dj_orig enter accept-line
  fi
}

_dj_menu_escape() {
  if (( $#_DJ_LIST )); then
    _DJ_HIDE=1
    _dj_clear_menu
    _dj_render
  else
    _dj_orig escape ""
  fi
}

# How wide is the prompt? The list is drawn under the cursor.
_dj_prompt_width() {
  # Themes often put $(commands) in the prompt. Run them like the shell does.
  local p=$PS1
  [[ -o promptsubst ]] && p=${(e)p}
  emulate -L zsh
  # The $(commands) ran above, once. Their output is plain text now.
  # It must not run again: a git branch can be named "$(some command)".
  setopt extendedglob promptpercent nopromptsubst
  p=${(%%)p}
  p=${p##*$'\n'}
  # Colors take no room on screen.
  p=${p//$'\e'\[[0-9;:?]#[a-zA-Z]/}
  p=${p//$'\e'\][^$'\a']#$'\a'/}
  _DJ_PROMPT_W=${(m)#p}
}

# An empty line: ask what usually comes after the last command.
# The answer shows as grey text, like any other.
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
  # Worked out once per line. It can not change while a line is typed.
  _DJ_FLAGS=p
  if (( $#cdpath )) || [[ -o cdablevars || $functions[cd] == *zoxide* ]]; then _DJ_FLAGS+=c; fi
  # "n": not the first line of a command. The lines before it are not sent,
  # so the daemon can not tell if this line is inside a quote. No AI text then.
  [[ $CONTEXT == start ]] || _DJ_FLAGS+=n
  [[ -n $BUFFER ]] || _dj_ask_empty
  # Always "ok": a hook that fails stops the hooks of other plugins.
  return 0
}

# The daemon sent something.
_dj_on_data() {
  local fd=$1 chunk line head tab=$'\t' nl=$'\n' mark=$'\x01'
  # One read takes all that is waiting.
  # "read" would ask the system once per letter.
  if [[ -n $2 ]] || ! sysread -i $fd -s 65536 chunk 2>/dev/null; then
    _dj_disconnect
    return
  fi
  _DJ_RBUF+=$chunk
  if [[ $_DJ_RBUF != *$nl* ]]; then
    # The rest of the line is still on its way.
    # A line this long is not from our daemon.
    (( $#_DJ_RBUF > 1000000 )) && _dj_disconnect
    return
  fi
  local -a lines f
  lines=("${(@f)${_DJ_RBUF%$nl*}}")
  _DJ_RBUF=${_DJ_RBUF##*$nl}
  local -i i
  for line in "${(@)lines}"; do
    # Drop old answers. Compare as text: never do math on what the socket sent.
    [[ $line == [sa]$tab"$_DJ_SEQ"$tab* ]] || continue
    (( CURSOR == $#BUFFER )) || continue
    f=("${(@ps:\t:)line}")
    # Undo the escapes, in all fields at once.
    if [[ $line == *\\* ]]; then
      f=("${(@)f//\\\\/$mark}")
      f=("${(@)f//\\t/$tab}")
      f=("${(@)f//\\n/$nl}")
      f=("${(@)f//$mark/\\}")
    fi
    # An AI answer must not replace a ghost that is already there.
    [[ $f[1] == a && -n $_DJ_GHOST ]] && continue
    # No new ghost: keep the one the user is typing along with.
    if [[ $f[1] == a || -n $f[3] || -z $_DJ_GHOST ]]; then
      _DJ_GHOST=$f[3]
      if [[ -n $f[3] ]]; then
        # For "djehuty stats": which part of djehuty showed this text.
        [[ $f[1] == a ]] && _DJ_SRC=ai || _DJ_SRC=$f[4]
        _DJ_SHOWN[$_DJ_SRC]=1
      fi
    fi
    if [[ $f[1] == s ]]; then
      _dj_clear_menu
      # Field 6 is the length of the word. Then come the rows.
      if [[ $_DJ_MENU_ON == 1 && $_DJ_HIDE == 0 && $f[6] == <0-99999> ]]; then
        _DJ_TOK=0
        if (( f[6] > 0 )); then
          # The daemon counts bytes, zsh counts letters. "é" is two bytes and one letter.
          () { setopt localoptions nomultibyte; REPLY=${BUFFER[-$1,-1]} } $f[6]
          _DJ_TOK=$#REPLY
        fi
        if [[ $f[5] == p ]]; then
          # One field per row, ready to use.
          _DJ_LIST=("${(@)f[7,-1]}")
        else
          # An older daemon sends kind, text, label and description as four fields.
          for (( i = 7; i + 3 <= $#f; i += 4 )); do
            _DJ_LIST+=("${f[i][1]}$_DJ_SEP$f[i+1]$_DJ_SEP$f[i+2]$_DJ_SEP$f[i+3]")
          done
        fi
        # A new word: the box may get a new size.
        head=${BUFFER[1,$#BUFFER-_DJ_TOK]}
        if [[ $head != "$_DJ_HEAD" ]]; then
          _DJ_HEAD=$head
          _DJ_MIN_NAME=0 _DJ_MIN_DESC=0
        fi
        # Measured late, once per line: some themes fill the prompt in after it is shown.
        if (( $#_DJ_LIST && ! _DJ_PW_FRESH )); then
          _dj_prompt_width
          _DJ_PW_FRESH=1
        fi
      fi
    fi
    _dj_render
    zle -R
  done
}

# Runs before each redraw. Asks the daemon when the line changed.
# Always "ok": a hook that fails stops the hooks of other plugins.
_dj_on_redraw() {
  _dj_redraw
  return 0
}

_dj_redraw() {
  # Only a command line. Not the text of "vared" or "read", that can be a password.
  [[ $CONTEXT == (start|cont) ]] || return
  [[ $BUFFER == "$_DJ_SEEN" ]] && (( CURSOR == $#BUFFER )) && return
  # Walking through the shell history: a line from the past needs no list.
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
      # The line is empty again: the letters that were taken are gone too.
      _DJ_TOOK=()
      _dj_ask_empty
    fi
    return
  fi
  # The list reacts at once, with what we already have. The daemon's answer replaces it.
  if (( $#_DJ_LIST )); then
    local -i grew=$(( $#BUFFER - $#_DJ_SEEN ))
    if [[ -z $_DJ_SEEN ]]; then
      _dj_clear_menu
    elif (( grew > 0 )) && [[ ${BUFFER[1,$#_DJ_SEEN]} == "$_DJ_SEEN" && ${BUFFER[$#_DJ_SEEN+1,-1]} != *[[:space:]]* ]]; then
      # More letters of the same word: drop the rows that do not fit any more.
      (( _DJ_TOK += grew ))
      _dj_filter "${BUFFER[$#BUFFER-_DJ_TOK+1,-1]}"
    elif (( grew < 0 && _DJ_TOK + grew >= 0 )) && [[ ${_DJ_SEEN[1,$#BUFFER]} == "$BUFFER" ]]; then
      # Letters deleted: the rows we have still fit. More come with the answer.
      (( _DJ_TOK += grew ))
      _DJ_SEL=0
    else
      _dj_clear_menu
    fi
  fi
  # Keep the ghost when the user types what it says. No flicker.
  local old=$_DJ_SEEN$_DJ_GHOST
  if [[ -n $_DJ_GHOST && $old == $BUFFER* && $#BUFFER -gt $#_DJ_SEEN ]]; then
    _dj_set_ghost "${old#$BUFFER}"
  else
    _dj_set_ghost ""
  fi
  _DJ_SEEN=$BUFFER
  (( _DJ_SEQ++ ))
  # Very long lines are not worth a request.
  (( $#BUFFER > 2000 )) && return
  local cwd buf exp=""
  _dj_esc "$PWD"; cwd=$REPLY
  _dj_esc "$BUFFER"; buf=$REPLY
  # "gco " is "git checkout " for you. Tell the daemon, so it knows what comes next.
  # An alias can use another alias.
  # One that uses itself ends the walk, like in the shell.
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
  # Then the name of this shell: the daemon knows what each shell ran last.
  _dj_send "s"$'\t'"$_DJ_SEQ"$'\t'"$cwd"$'\t'"$buf"$'\t'"$exp"$'\t'"$$"$'\t'"$_DJ_FLAGS"
}

_dj_on_finish() {
  _dj_clear_menu
  [[ -n $POSTDISPLAY ]] && _dj_set_ghost ""
  _DJ_SEEN=""
  # A late answer for this line must not show on the next prompt.
  (( _DJ_SEQ++ ))
}

# The user took $2 letters from the source $1, so did not type them.
# Only numbers are kept. "djehuty stats" shows them.
_dj_count() {
  [[ $1 == (history|reuse|next|spec|smart|menu|list|ai) ]] || return 0
  _DJ_TOOK[$1]=$(( ${_DJ_TOOK[$1]:-0} + $2 ))
}

# Take the whole ghost.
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

# Take one word of the ghost.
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

# Ctrl-G: plain English in, command out. Never runs it.
_dj_translate() {
  if [[ -z ${BUFFER// /} ]]; then
    zle -M "djehuty: type what you want, then press Ctrl-G"
    return
  fi
  _dj_clear_all
  zle -M "djehuty: thinking..."
  zle -R
  local out
  # The text goes through a pipe, so other users do not see it in `ps`.
  if out=$(print -rn -- "$BUFFER" | command djehuty cmd 2>&1); then
    zle -M ""
    # Keys typed while the model was thinking are thrown away.
    # An Enter among them would run a command that nobody has read yet.
    while (( PENDING + KEYS_QUEUED_COUNT > 0 )); do zle read-command; done
    BUFFER=$out
    CURSOR=$#BUFFER
    _DJ_SEEN=$BUFFER
    # An answer for the old text can still come. It must not show after the new command.
    (( _DJ_SEQ++ ))
  else
    zle -M -- "${out:-djehuty: no answer}"
  fi
}

_dj_preexec() {
  _DJ_CMD=$1
  # "cd" changes the folder. We want the one the command was typed in.
  _DJ_CMD_PWD=$PWD
  # The counts of this line: its length, then per source if it showed text and the letters taken.
  # They go out now, so the daemon stores them while the command runs.
  # No socket open: the daemon gave nothing for this line, so there is nothing to count.
  if [[ -n $_DJ_FD ]]; then
    local name list=""
    for name in history reuse next spec smart menu list ai; do
      (( ${_DJ_SHOWN[$name]:-0} + ${_DJ_TOOK[$name]:-0} )) || continue
      list+=${list:+,}$name:${_DJ_SHOWN[$name]:-0}:${_DJ_TOOK[$name]:-0}
    done
    _dj_send "k"$'\t'"$#1"$'\t'"$list"
  fi
  _DJ_SHOWN=() _DJ_TOOK=()
  # Close the socket, so the command that runs now does not inherit it.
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
  _dj_send "x"$'\t'"$code"$'\t'"$cwd"$'\t'"$cmd"$'\t'"$$"
}

# Give the last command to "djehuty explain".
djehuty() {
  DJEHUTY_LAST_CMD=$_DJ_LAST_CMD DJEHUTY_LAST_EXIT=$_DJ_LAST_EXIT command djehuty "$@"
}

# Ctrl-C leaves the line without telling the hooks. Take our text off the screen first.
_dj_abort() {
  _DJ_SEEN=""
  _DJ_SHOWN=() _DJ_TOOK=()
  (( _DJ_SEQ++ ))
  _dj_clear_all
  zle -R
}
zle -N _dj_abort
# Keep a Ctrl-C handler that was there before us.
(( ${+functions[TRAPINT]} )) && functions[_dj_user_trapint]=$functions[TRAPINT]
TRAPINT() {
  zle && zle _dj_abort
  if (( ${+functions[_dj_user_trapint]} )); then
    _dj_user_trapint "$@"
    return
  fi
  # Go on with what Ctrl-C normally does.
  return $(( 128 + $1 ))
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
add-zsh-hook preexec _dj_preexec
add-zsh-hook precmd _dj_precmd

bindkey "${DJEHUTY_TRANSLATE_KEY:-^G}" _dj_translate

# Keys for the list. Each one falls back to what it did before.
# All bindings are read in one go: starting a process per key would slow the shell start.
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
    # Esc closes the list. In vi mode Esc already has a job, so we leave it.
    [[ $_dj_binds[keymap] == emacs ]] && _dj_take_key escape _dj_menu_escape '^['
  }
fi

# Wake the daemon now, so it is ready before the first key press.
[[ -S $_DJ_SOCK ]] || _dj_start_daemon
