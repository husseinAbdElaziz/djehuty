# Djehuty zsh integration.
# Load it with:  eval "$(djehuty init zsh)"
#
# It talks to the daemon over a unix socket, so a key press doesn't start a process.

[[ -o interactive ]] || return 0
(( ${+_DJ_LOADED} )) && return 0
zmodload zsh/net/socket 2>/dev/null || return 0
zmodload zsh/datetime 2>/dev/null || return 0
zmodload zsh/zselect 2>/dev/null || return 0
zmodload zsh/system 2>/dev/null || return 0
autoload -Uz add-zsh-hook add-zle-hook-widget 2>/dev/null || return 0

typeset -g _DJ_LOADED=1
# Keep this the same as Paths.init in src/paths.zig.
# Relative paths are ignored.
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
typeset -g _DJ_NEXT=""          # what Tab adds: the rest of the word, from the daemon
typeset -g _DJ_SRC=""           # where that text came from: history, next, ai, ...
typeset -gA _DJ_SHOWN=()        # for this line: the sources that showed grey text
typeset -gA _DJ_TOOK=()         # for this line: letters taken, per source
typeset -g _DJ_SEEN=""          # last buffer we asked about
typeset -gi _DJ_ASKED=-1        # id of the request that has no answer yet
typeset -gi _DJ_RETRY_AT=0      # don't try to connect before this time
typeset -g _DJ_CMD=""           # command that is running now
typeset -g _DJ_CMD_PWD=""       # folder it was typed in
typeset -g _DJ_LAST_CMD=""      # last finished command
typeset -gi _DJ_LAST_EXIT=0
typeset -g _DJ_AUTOSUGGEST_OFF="" # 1 when we turned zsh-autosuggestions off
typeset -g _DJ_INT_FN=""        # someone else's Ctrl-C function that has our part in it
typeset -g _DJ_STYLE="${DJEHUTY_GHOST_STYLE:-fg=8}"

# The menu under the cursor.
# Each row is one string: kind, text to insert, text to show and description, with _DJ_SEP between.
# One array is fast to filter, and we only split the rows on screen.
typeset -ga _DJ_LIST=()
typeset -g _DJ_SEP=$'\x02'
typeset -gi _DJ_TOK=0           # length of the word that an item replaces
typeset -gi _DJ_SEL=0           # picked row, 0 means none
typeset -gi _DJ_TOP=1           # first row on screen
typeset -gi _DJ_HIDE=0          # 1 after Esc, until the next command line
typeset -gi _DJ_NAV=0           # 1 right after a move in the shell history
typeset -gi _DJ_BUSY=0          # 1 while the shell's own Tab completion runs
typeset -gi _DJ_PROMPT_W=0      # width of the prompt, to put the menu under the cursor
typeset -gi _DJ_PW_FRESH=0      # 1 when the width was measured for this command line
typeset -gA _DJ_ORIG=()         # what our keys did before we took them
typeset -gi _DJ_ROWS=${DJEHUTY_MENU_ROWS:-8}
typeset -g _DJ_MENU_ON="${DJEHUTY_MENU:-1}"
typeset -g _DJ_TAB=word         # suggest.tab in the config, comes with each answer
typeset -g _DJ_HEAD=""          # the line before the word being typed
# Letters that tell the daemon about this shell:
#   p: send each menu row as one field
#   t: we know the setting for Tab
#   c: "cd name" can go to a folder that isn't here (cdpath, or zoxide in place of "cd")
#   k: the line is one word, and it's an alias, a function or a builtin
typeset -g _DJ_FLAGS=pt
typeset -gi _DJ_MIN_NAME=0      # the box doesn't get narrower while you type a word
typeset -gi _DJ_MIN_DESC=0
# Colors (numbers from the 256 color table).
typeset -g _DJ_C_BG="${DJEHUTY_MENU_BG:-236}"            # box
typeset -g _DJ_C_FG="${DJEHUTY_MENU_FG:-252}"            # names
typeset -g _DJ_C_DIM="${DJEHUTY_MENU_DIM:-245}"          # descriptions
typeset -g _DJ_C_MATCH="${DJEHUTY_MENU_MATCH:-222}"      # the part you typed
typeset -g _DJ_C_SEL_BG="${DJEHUTY_MENU_SELECTED_BG:-61}" # picked row
typeset -g _DJ_C_SEL_FG="${DJEHUTY_MENU_SELECTED_FG:-255}"
# Icon and its color for each kind of row.
# h is a whole line from your history, w a word from it, j a folder in another place.
typeset -gA _DJ_ICON=(c '$' s '›' f '-' F '·' d '▸' b '*' B '●' r '@' x '▶' o '@' h '↺' w '↺' j '↗')
typeset -gA _DJ_ICON_C=(c 81 s 141 f 179 F 250 d 75 b 114 B 114 r 209 x 150 o 209 h 245 w 245 j 75)

# Some terminals have only 8 colors, like TERM=xterm or screen.
# zsh shows no color at all for a bigger number, so change those to small ones.
zmodload zsh/terminfo 2>/dev/null
() {
  local -i n=${terminfo[colors]:-0}
  (( n >= 8 && n < 256 )) || return 0
  local big="<$n->" name small
  [[ $_DJ_STYLE == *=${~big}* ]] && _DJ_STYLE=fg=6
  for name small in BG 4 FG 7 DIM 6 MATCH 3 SEL_BG 5 SEL_FG 7; do
    name=_DJ_C_$name
    [[ ${(P)name} == ${~big} ]] && typeset -g $name=$small
  done
  # The icons get the color of the text.
  _DJ_ICON_C=()
}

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
    # Keep the braces. Without them, exec sends the shell's own errors
    # to /dev/null for good.
    { exec {_DJ_FD}>&- } 2>/dev/null
  fi
  _DJ_FD=""
  _DJ_RBUF=""
}

_dj_connect() {
  [[ -n $_DJ_FD ]] && return 0
  # -O: don't talk to a socket made by another user.
  if [[ -S $_DJ_SOCK && -O $_DJ_SOCK ]] && zsocket "$_DJ_SOCK" 2>/dev/null; then
    _DJ_FD=$REPLY
    zle -F -w $_DJ_FD _dj_on_data
    return 0
  fi
  # The daemon isn't running. Start it, but not on every key press.
  (( EPOCHSECONDS < _DJ_RETRY_AT )) && return 1
  _DJ_RETRY_AT=$(( EPOCHSECONDS + 2 ))
  _dj_start_daemon
  return 1
}

# A dead daemon must not break the shell.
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
  _DJ_NEXT=$2
  _dj_render
}

_dj_clear_menu() {
  _DJ_LIST=()
  _DJ_SEL=0 _DJ_TOP=1
}

# Clears the grey text and the menu.
_dj_clear_all() {
  _dj_clear_menu
  _dj_set_ghost ""
}

# Keeps the rows that still fit, without waiting for the daemon.
_dj_filter() {
  emulate -L zsh
  setopt extendedglob
  local typed=$1 s=$_DJ_SEP
  # A row stays when it starts with what you typed and has more to add.
  # A folder in another place (kind j) matches anywhere in its name.
  _DJ_LIST=("${(@M)_DJ_LIST:#(?$s${typed}[^$s]*|j$s*$s(#i)*${typed}*$s*)}")
  _DJ_SEL=0 _DJ_TOP=1
}

# Cuts $1 to at most $2 screen cells, with "…" at the end. Some letters take two cells.
_dj_cut() {
  local -i w=$2
  # A width of 0 would mean "no limit" to zsh.
  if (( w < 2 )); then REPLY=…; return; fi
  REPLY=${(mr:w-1:)1}
  # A wide letter on the edge sticks out by one cell.
  (( ${(m)#REPLY} > w - 1 )) && REPLY=${REPLY[1,-2]}
  REPLY+=…
}

# Draws the grey text and the menu. Both live after the cursor, in POSTDISPLAY.
#
# One row looks like this:   ▌▸ src/        folder ▐
#                            | |  |           |     +- scroll bar
#                            | |  name        description
#                            | icon
#                            mark of the picked row
_dj_render() {
  emulate -L zsh
  local -i base=$#BUFFER
  # Collect text and colors first and set them once, because zsh does a lot of work
  # on every change of POSTDISPLAY and region_highlight.
  local post=$_DJ_GHOST
  local -a hl
  [[ -n $_DJ_GHOST ]] && hl=("$base $(( base + $#_DJ_GHOST )) $_DJ_STYLE memo=djehuty")
  (( $#_DJ_LIST )) && _dj_render_list
  POSTDISPLAY=$post
  region_highlight=("${(@)region_highlight:#*memo=djehuty}" "${(@)hl}")
}

# The menu part of _dj_render. It adds to "post" and "hl" of its caller.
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

  # Split the rows on screen. Column sizes are in screen cells, and only grow
  # while you type a word, so the box doesn't jump.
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

  # Under the word being typed, when the line is simple enough to find it.
  local -i indent=0
  if [[ $BUFFER != *$'\n'* ]]; then
    local head=${BUFFER[1,base-_DJ_TOK]}
    indent=$(( (_DJ_PROMPT_W + ${(m)#head}) % COLUMNS - 3 ))
    (( indent + box_w > COLUMNS - 1 )) && indent=$(( COLUMNS - 1 - box_w ))
    (( indent < 0 )) && indent=0
  fi
  local pad=${(l:indent:: :)}

  # The scroll bar shows where we are in the whole list.
  local -i bar_from=0 bar_to=-1
  if (( n > rows )); then
    local -i size=$(( rows * rows / n ))
    (( size < 1 )) && size=1
    bar_from=$(( (_DJ_TOP - 1) * (rows - size) / (n - rows) ))
    bar_to=$(( bar_from + size - 1 ))
  fi

  # The part you typed has its own color.
  local typed="" tail=""
  (( _DJ_TOK > 0 && _DJ_TOK <= base )) && typed=${BUFFER[base-_DJ_TOK+1,base]}
  tail=${typed##*/}

  local label desc kind bg fg row
  local -i at end m r=0
  for (( i = _DJ_TOP; i <= last; i++ )); do
    (( r++ ))
    # Each column gets its exact width. Most texts fit and need no cut.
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
  # No space after a folder or "--flag=", because more text comes right after it.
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
    # Clear our text first, the history widget needs a clean line.
    _dj_clear_all
    _DJ_NAV=1
    _dj_orig up up-line-or-history
  fi
}

# You can press Tab before the answer is there. Wait for it, but not long.
_dj_wait() {
  [[ $BUFFER == "$_DJ_SEEN" ]] || _dj_redraw
  local -F until=$(( EPOCHREALTIME + 0.15 ))
  local -a reply
  while (( _DJ_ASKED == _DJ_SEQ && EPOCHREALTIME < until )) && [[ -n $_DJ_FD ]]; do
    zselect -t 15 -r $_DJ_FD 2>/dev/null || break
    _dj_on_data $_DJ_FD
  done
}

# Completes the current word. Fails when djehuty has nothing for it.
_dj_tab_word() {
  if [[ -n $_DJ_NEXT ]]; then
    local src=list
    [[ -n $_DJ_GHOST ]] && src=$_DJ_SRC
    _dj_count $src ${#_DJ_NEXT%[[:space:]]}
    BUFFER+=$_DJ_NEXT
    CURSOR=$#BUFFER
  elif [[ -n $_DJ_GHOST ]]; then
    _dj_accept_word
  elif (( $#_DJ_LIST )); then
    # No word yet, so go to the first row. The next Tab takes it.
    _DJ_SEL=1
    _dj_render
  else
    return 1
  fi
}

_dj_menu_tab() {
  if (( ! _DJ_SEL && ! _DJ_HIDE && CURSOR == $#BUFFER )) && [[ $_DJ_TAB != shell ]]; then
    _dj_wait
    [[ $_DJ_TAB == word ]] && _dj_tab_word && return
  fi
  if (( _DJ_SEL )); then
    _dj_insert $_DJ_SEL
  elif [[ $_DJ_TAB == suggest && -n $_DJ_GHOST ]] && (( ! _DJ_HIDE && CURSOR == $#BUFFER )); then
    # Take the grey text.
    # When a row says the same, take the row: it also adds the space.
    local word="" s=$_DJ_SEP
    local -i i
    (( _DJ_TOK )) && word=${BUFFER[-_DJ_TOK,-1]}
    for (( i = 1; i <= $#_DJ_LIST; i++ )); do
      [[ $_DJ_LIST[i] == ?"$s$word$_DJ_GHOST$s"* ]] && { _dj_insert $i; return }
    done
    _dj_accept
  elif [[ $_DJ_TAB == suggest ]] && (( $#_DJ_LIST )); then
    _dj_insert 1
  else
    # The shell can show its own list now, so ours must stay away.
    # The new id drops an answer that is still on its way.
    _dj_clear_all
    (( _DJ_SEQ++ ))
    _DJ_BUSY=1
    { _dj_orig tab expand-or-complete } always { _DJ_BUSY=0 }
    # More than one match: that list is still open. Wait for the next key.
    (( ${_lastcomp[nmatches]:-0} > 1 )) && _DJ_SEEN=$BUFFER
    return 0
  fi
}

_dj_menu_enter() {
  # Enter only picks a row after you moved to one. Otherwise it runs the line.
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
  if (( $#cdpath )) || [[ -o cdablevars || $functions[cd] == *zoxide* ]]; then _DJ_FLAGS+=c; fi
  # "n": not the first line of a command. We don't send the lines before it, so the
  # daemon can't tell if this line is inside a quote. No AI text then.
  [[ $CONTEXT == start ]] || _DJ_FLAGS+=n
  _dj_keep_trapint
  [[ -n $BUFFER ]] || _dj_ask_empty
  # Always return 0. A hook that fails stops the hooks of other plugins.
  return 0
}

# The daemon sent something.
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

# Accept all of the grey text.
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

# Accept one word of it.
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
    _DJ_SEEN=$BUFFER
    # An answer for the old text can still come. It must not show after the new command.
    (( _DJ_SEQ++ ))
  else
    zle -M -- "${out:-djehuty: no answer}"
  fi
}

_dj_preexec() {
  _DJ_CMD=$1
  # "cd" changes the folder, and we want the one the command was typed in.
  _DJ_CMD_PWD=$PWD
  # The counts of this line: its length, then per source if it was shown and the letters taken.
  # Sent now, so the daemon stores them while the command runs.
  # Without a socket the daemon gave us nothing, so there's nothing to count.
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
  # After a help command, tell the daemon which program it was, so it can run the same line
  # once more and read the flags. Not for an alias or a function, they run something else.
  # A row taken from the menu leaves a space at the end, so cut the spaces around the line first.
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
# We read all bindings at once, because one process per key would slow down the shell start.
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
