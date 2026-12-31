# The plugin as djehuty prints it.
if [[ -z ${PLUGIN:-} ]]; then
  PLUGIN=$T/djehuty.zsh
  $DJ init zsh > $PLUGIN
fi

# A socket peer must not be able to run code in the shell.
cat > $T/inject.zsh <<'EOS'
source $1 2>/dev/null
whence _dj_on_data >/dev/null || { print NOT-LOADED; exit }
cd $2
zle() { : }
_DJ_SEQ=5; BUFFER=x; CURSOR=1
exec {fd}<<<$'s\tpsvar[$(touch pwned)]\tx'
_dj_on_data $fd
[[ -e pwned ]] && print PWNED || print safe
EOS
out=$(zsh -f -i $T/inject.zsh $PLUGIN $T 2>&1 </dev/null)
has "text from the socket is never run as code" "$out" "safe"

# How the plugin reads the daemon's answers. This doesn't need a daemon.
cat > $T/plug.zsh <<'EOS'
source $1 2>/dev/null
whence _dj_on_data >/dev/null || { print NOT-LOADED; exit }
cd $2
zle() { : }
LINES=40 COLUMNS=100
check() {
  local fd
  local -a rows
  # The length of the word comes from the socket too.
  _DJ_SEQ=5; BUFFER=x; CURSOR=1
  exec {fd}<<<$'s\t5\t\t\t\tpsvar[$(touch pwned2)]\tf\tx\t\t'
  _dj_on_data $fd
  [[ -e pwned2 ]] && print PWNED2 || print safe2
  # "é" is two bytes for the daemon and one letter for zsh.
  _DJ_SEQ=6; BUFFER='cat ré'; CURSOR=$#BUFFER
  exec {fd}<<<$'s\t6\t\t\t\t3\tf\trésumé.txt\t\tfile'
  _dj_on_data $fd; _dj_insert 1
  print -r -- "insert:[$BUFFER]"
  # An old answer and a new one in one read, with escapes.
  _DJ_SEQ=7; BUFFER='git st'; CURSOR=$#BUFFER; _DJ_GHOST=""
  exec {fd}<<<$'s\t6\told\thistory\t\ns\t7\tatus\thistory\t\t2\ts\tstatus\t\ta\\\\b\\tc'
  _dj_on_data $fd
  print -r -- "two:[$_DJ_GHOST][${_DJ_LIST[1]//$'\x02'/|}]"
  # The new format: one field per row.
  _DJ_SEQ=11; BUFFER='git st'; CURSOR=$#BUFFER; _DJ_GHOST=""
  exec {fd}<<<$'s\t11\tatus\thistory\tp\t2\ts\x02status\x02\x02a\\\\b\\tc\ts\x02stash\x02\x02'
  _dj_on_data $fd
  print -r -- "rows:[$_DJ_GHOST][$#_DJ_LIST][${_DJ_LIST[1]//$'\x02'/|}]"
  # After one more letter, the rows that don't fit go away right away.
  _dj_filter "stat"; print -r -- "kept:[$#_DJ_LIST][${${_DJ_LIST[1]#*$'\x02'}%%$'\x02'*}]"
  # A folder in another place matches anywhere in its name.
  _DJ_LIST=($'d\x02work-here/\x02\x02folder' $'j\x02~/far/Work-a/\x02Work-a/\x02~/far' $'j\x02~/x/other/\x02other/\x02~/work' $'F\x02wor\x02\x02file')
  _dj_filter "wor"; print -r -- "jump:[${(j:,:)${(@)${(@)_DJ_LIST#*$'\x02'}%%$'\x02'*}}]"
  # Pattern characters are just letters here.
  _DJ_LIST=($'F\x02a\\ b.txt\x02a b.txt\x02file' $'F\x02a*c\x02\x02file' $'F\x02abc\x02\x02file')
  _dj_filter 'a\ '; print -r -- "odd1:[$#_DJ_LIST]"
  _DJ_LIST=($'F\x02a[1].txt\x02\x02file' $'F\x02a*c\x02\x02file' $'F\x02abc\x02\x02file')
  _dj_filter 'a*'; print -r -- "odd2:[$#_DJ_LIST]"
  # What the plugin asks: the last two fields are the shell and the flags.
  functions[_dj_send_real]=$functions[_dj_send]
  _dj_send() { print -r -- "asks:[${1##*$'\t'}]" }
  _dj_clear_all; BUFFER='cd pro'; CURSOR=$#BUFFER
  # "start" means the first line of a command.
  CONTEXT=start
  _dj_on_init; _DJ_SEEN=""; _dj_redraw
  cdpath=(/tmp); _dj_on_init; _DJ_SEEN=""; _dj_redraw; cdpath=()
  # The second line of a command, then the text of "vared".
  CONTEXT=cont; _dj_on_init; _DJ_SEEN=""; _dj_redraw
  CONTEXT=vared; _dj_on_init; _DJ_SEEN=""; _dj_redraw; print -r -- "vared-done"
  CONTEXT=start
  _dj_on_init
  functions[_dj_send]=$functions[_dj_send_real]
  # A line in two parts must not make the shell wait.
  _dj_clear_all; _DJ_SEQ=8; BUFFER=ls; CURSOR=2
  # Send the second part only after the first one was read, so timing doesn't matter.
  exec {fd}< <(printf 's\t8\t -'; repeat 500 { [[ -e go ]] && break; sleep 0.02 }; printf 'la\thistory\t\n')
  _dj_on_data $fd; print -r -- "part1:[$_DJ_GHOST]"
  : > go
  _dj_on_data $fd; print -r -- "part2:[$_DJ_GHOST]"
  # After Ctrl-G put a command on the line, a late answer for the old text must not show.
  mkdir fakebin; print -r -- $'#!/bin/sh\necho "ls -la"' > fakebin/djehuty; chmod +x fakebin/djehuty
  _dj_clear_all; _DJ_SEQ=10; BUFFER='list all files'; CURSOR=$#BUFFER
  PATH=$PWD/fakebin:$PATH _dj_translate
  exec {fd}<<<$'a\t10\t in this folder'
  _dj_on_data $fd; print -r -- "late:[$BUFFER][$_DJ_GHOST]"
  # When Ctrl-G shows a message, a late suggestion would wipe it.
  print -r -- $'#!/bin/sh\necho "djehuty: a message" >&2\nexit 1' > fakebin/djehuty
  _dj_clear_all; _DJ_SEQ=10; BUFFER='what is git?'; CURSOR=$#BUFFER
  PATH=$PWD/fakebin:$PATH _dj_translate
  exec {fd}<<<$'a\t10\t -h'
  _dj_on_data $fd; print -r -- "late-message:[$BUFFER][$_DJ_GHOST]"
  # Wide letters: all rows of the box have the same width.
  _dj_clear_all; _DJ_SEQ=9; BUFFER='cat '; CURSOR=4
  exec {fd}<<<$'s\t9\t\t\t\t0\tf\t日本語のファイル.txt\t\tfile\tf\tplain.txt\t\tfile'
  _dj_on_data $fd
  rows=("${(@f)POSTDISPLAY}")
  (( $#rows == 3 && ${(m)#rows[2]} == ${(m)#rows[3]} )) && print box-even || print "box-uneven ${(m)#rows[2]} ${(m)#rows[3]}"
}
check
EOS
out=$(LC_ALL=en_US.UTF-8 zsh -f -i $T/plug.zsh $PLUGIN $T 2>&1 </dev/null)
has "the word length from the socket is never run as code" "$out" "safe2"
has "a row with non-ASCII letters replaces the right word" "$out" "insert:[cat résumé.txt ]"
has "two answers in one read: the new one wins" "$out" $'two:[atus][s|status||a\\b\tc]'
has "an answer with one field for each row is read" "$out" $'rows:[atus][2][s|status||a\\b\tc]'
has "typing on narrows the list at once" "$out" "kept:[1][status]"
has "a folder somewhere else stays in the list by its name" "$out" "jump:[work-here/,~/far/Work-a/]"
has "odd letters do not confuse the list" "$out" "odd1:[1]"$'\n'"odd2:[1]"
# On macOS the plugin adds "h" to the flags.
fl=pt; [[ $OSTYPE == darwin* ]] && fl=pth
has "the plugin asks for the list in the new format" "$out" "asks:[$fl]"
has "the plugin says when cd can go anywhere" "$out" "asks:[${fl}c]"
has "the plugin says when it is not the first line of a command" "$out" "asks:[${fl}n]"
has "the plugin sends nothing from vared" "$out" "asks:[${fl}n]"$'\n'"vared-done"
has "half an answer does not block the shell" "$out" "part1:[]"
has "the rest of the answer completes it" "$out" "part2:[ -la]"
has "a late answer does not show after Ctrl-G" "$out" "late:[ls -la][]"
has "a late answer does not wipe the message of Ctrl-G" "$out" "late-message:[what is git?][]"
has "wide letters keep the list box even" "$out" "box-even"

# The plugin and the binary must use the same socket path.
# There's no djehuty in PATH here, so sourcing the plugin starts nothing.
out=$(XDG_STATE_HOME=rel/st DJEHUTY_SOCKET=rel.sock PATH=/usr/bin:/bin zsh -f -i -c "source $PLUGIN 2>/dev/null; print -r -- \$_DJ_SOCK" 2>/dev/null </dev/null)
[[ $out == $HOME/.local/state/djehuty/daemon.sock ]] && ok "a socket path that is not a full path is ignored" || bad "a socket path that is not a full path is ignored" $out

