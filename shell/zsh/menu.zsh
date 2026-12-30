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

