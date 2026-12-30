print "setup wizard"
zpty -d sh
print -r -- ". $T/zsh-autosuggestions.zsh" >> $ZDOTDIR/.zshrc
PTY_OUT=""
zpty -b sh "TERM=xterm-256color $DJ init"
wait_for "Choice [1]" 5 && ok "wizard asks for the model" || bad "wizard asks for the model" $PTY_OUT
send $'4\n'
wait_for "Server URL" 3; send "http://127.0.0.1:$PORT/v1"$'\n'
wait_for "Model name" 3; send $'wizard-model\n'
wait_for "Add djehuty to" 5 && ok "wizard asks before it edits .zshrc" || bad "wizard asks before it edits .zshrc" $PTY_OUT
send $'y\n'
wait_for "Done." 5 && ok "wizard finishes" || bad "wizard finishes" $PTY_OUT
has "wizard warns about zsh-autosuggestions" $PTY_OUT "loads zsh-autosuggestions too"
zpty -d sh
has "wizard saved the provider" "$($DJ config get provider)" "local"
has "wizard saved the model" "$($DJ config get providers.local.model)" "wizard-model"
has ".zshrc loads djehuty" "$(<$ZDOTDIR/.zshrc)" "djehuty init zsh"
(( $(grep -c djehuty $ZDOTDIR/.zshrc) == 2 )) && ok ".zshrc got exactly one entry" || bad ".zshrc got exactly one entry" "$(<$ZDOTDIR/.zshrc)"
has "ask works with the wizard config" "$($DJ ask hello 2>&1 </dev/null)" "mock answer: hello"
out=$($DJ doctor 2>&1); rc=$?
has "doctor is happy after the wizard" $out "All good."
has "doctor says nothing leaves the Mac for a local server" $out "Nothing, as long as"

# A normal interactive shell that reads the new .zshrc.
PTY_OUT=""
zpty -b sh "TERM=xterm-256color zsh -i"
send $'print ready-$((5+5))\n'
wait_for "ready-10" 5
# The setup stopped the daemon, and the plugin starts it again with the shell.
for i in {1..30}; do $DJ daemon status >/dev/null 2>&1 && break; sleep 0.1; done
has "a new shell wakes the daemon" "$($DJ daemon status 2>&1)" "Running"
PTY_OUT=""
send $'djehuty doctor\n'
wait_for "All good." 5
has "doctor warns about zsh-autosuggestions" $PTY_OUT "zsh-autosuggestions is loaded too"
PTY_OUT=""
send 'git st'
wait_for "Show the working tree status" 4 && ok "a new shell loads djehuty from .zshrc" || bad "a new shell loads djehuty from .zshrc" $PTY_OUT
send $'\x15exit\n'
zpty -d sh

# After a help command, the daemon runs it once more and reads the flags. Not for an alias.
mkdir -p $T/tools
print -r -- '#!/bin/sh
echo run >> '$T'/boxtool.runs
printf "%s\n" "Commands:" "  add    Add a box" "" "Flags:" "      --dry-run   Change nothing"' > $T/tools/boxtool
print -r -- '#!/bin/sh
echo run >> '$T'/shadow.runs' > $T/tools/shadow
chmod +x $T/tools/boxtool $T/tools/shadow
PTY_OUT=""
zpty -b sh "TERM=xterm-256color zsh -f -i"
send "path=($T/tools \$path); "$'PS1="P> "; eval "$(djehuty init zsh)"; alias shadow=true; print loaded-$((2+2))\n'
wait_for "loaded-4" 5
send $'shadow --help\n'
send $'boxtool --help\n'
# A row taken from the menu leaves a space at the end.
send $'boxtool add --help \n'
send $'print learn-$((3+3))\n'
wait_for "learn-6" 5
for i in {1..40}; do grep -q $'^f\tadd\t' $XDG_STATE_HOME/djehuty/specs/boxtool 2>/dev/null && break; sleep 0.1; done
has "the help of a tool is read once more" "$(wc -l < $T/boxtool.runs | tr -d ' ')" "4"
has "a help command with a space at the end counts too" "$($DJ suggest 'boxtool add --d')" "menu: --dry-run  |  Change nothing"
# We know this help already, and "-h" and "help" don't count, so only the user's own runs are there.
send $'boxtool --help\n'
send $'boxtool -h\n'
send $'boxtool help\n'
send $'print again-$((4+4))\n'
wait_for "again-8" 5
sleep 0.5
has "a help we know, -h and help are not run again" "$(wc -l < $T/boxtool.runs | tr -d ' ')" "7"
has "its sub-commands are in the menu" "$($DJ suggest 'boxtool ')" "menu: add  |  Add a box"
has "its flags are in the menu" "$($DJ suggest 'boxtool --d')" "menu: --dry-run  |  Change nothing"
[[ ! -e $T/shadow.runs ]] && ok "the program behind an alias is not run" || bad "the program behind an alias is not run"
send $'\x15exit\n'
zpty -d sh

# A man page gives the flags too. `man` reads it, so the tool itself never runs.
if [[ -x /usr/bin/man ]]; then
  mkdir -p $T/man/man1
  print -r -- '#!/bin/sh
echo run >> '$T'/boxman.runs' > $T/tools/boxman
  chmod +x $T/tools/boxman
  print -r -- '.TH BOXMAN 1
.SH NAME
boxman \- keeps boxes
.SH OPTIONS
.TP
.BR \-k ", " \-\-keep
Keep the old box.
.TP
.BI \-\-size " number"
How big the box is.' > $T/man/man1/boxman.1
  $DJ daemon stop >/dev/null 2>&1
  PATH=$T/tools:$PATH MANPATH=$T/man $DJ daemon start >/dev/null
  $DJ suggest 'boxman ' >/dev/null
  for i in {1..40}; do [[ -s $XDG_STATE_HOME/djehuty/specs/boxman ]] && break; sleep 0.1; done
  has "the man page of a tool gives its flags" "$($DJ suggest 'boxman --k')" "menu: --keep  |  Keep the old box."
  [[ ! -e $T/boxman.runs ]] && ok "the tool is not run for its man page" || bad "the tool is not run for its man page"
  $DJ daemon stop >/dev/null 2>&1
  $DJ daemon start >/dev/null
fi

