# Djehuty zsh integration.
# Load it with:  eval "$(djehuty init zsh)"
#
# It talks to the daemon over a unix socket, so a key press doesn't start a process.

[[ -o interactive ]] || return 0
if (( ${+_DJ_LOADED} )); then
  # Loaded again, for example by "source ~/.zshrc".
  # Other plugins just took the arrow keys back, so take the menu keys again.
  (( ${+functions[_dj_take_keys]} )) && _dj_take_keys
  return 0
fi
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
typeset -gi _DJ_HEAL_AT=0       # don't restart the daemon before this time
typeset -g _DJ_HEAL_DIR=""      # last folder the daemon could not open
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

# macOS gives the daemon the file permissions of the app that started it.
# So when it can't open a folder that this terminal can, start it again from here.
_dj_heal() {
  emulate -L zsh
  local dir=$1
  [[ $dir == /* && $dir != "$_DJ_HEAL_DIR" ]] || return 0
  # At most once a minute, or two terminals with different permissions keep restarting it.
  (( EPOCHSECONDS < _DJ_HEAL_AT )) && return 0
  _DJ_HEAL_DIR=$dir
  # If this shell can't list the folder either, a new daemon doesn't help.
  local -a hit
  hit=("$dir"/*(DNY1))
  (( $#hit )) || return 0
  _DJ_HEAL_AT=$(( EPOCHSECONDS + 60 ))
  HISTFILE=$HISTFILE command djehuty daemon restart >/dev/null 2>&1 &!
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

