print "bash"
has "init bash prints the plugin" "$($DJ init bash)" "_dj_precmd"
[[ "$(<$XDG_STATE_HOME/djehuty/plugin.bash)" == "$($DJ init bash)" ]] && ok "daemon saves a copy of the bash plugin" || bad "daemon saves a copy of the bash plugin"
# On a Mac this is bash 3.2. It must still read the file.
bash -n =($DJ init bash) && ok "bash plugin has valid syntax" || bad "bash plugin has valid syntax"
out=$($DJ init fish 2>&1); (( $? == 1 )) && ok "a shell we do not know is refused" || bad "a shell we do not know is refused" $out

# bash has no sockets, so its plugin runs these two commands.
$DJ daemon start
$DJ record 0 $T/proj 4242 'bashtool --from-record'
sleep 0.2
has "record stores a command" "$(<$XDG_STATE_HOME/djehuty/history.tsv)" "$T/proj"$'\t'"bashtool --from-record"$'\t'"4242"
# The plugin pipes the text in, so "ps" doesn't show it. An older plugin uses the form above.
print -rn -- 'pipetool --from-pipe' | $DJ record 0 $T/proj 4242
sleep 0.2
has "record takes a piped command" "$(<$XDG_STATE_HOME/djehuty/history.tsv)" "$T/proj"$'\t'"pipetool --from-pipe"$'\t'"4242"
out=$(print -rn -- 'pipetool --fr' | $DJ fill 4242)
[[ $out == "om-pipe" ]] && ok "fill takes a piped line" || bad "fill takes a piped line" $out
out=$($DJ fill 4242 'bashtool --fr')
[[ $out == "om-record" ]] && ok "fill prints the rest of the line" || bad "fill prints the rest of the line" $out
out=$($DJ fill 4242 'qqqq-not-known' 2>&1); rc=$?
[[ -z $out && $rc == 0 ]] && ok "fill prints nothing when there is no idea" || bad "fill prints nothing when there is no idea" "rc=$rc $out"
out=$($DJ record 0 2>&1); (( $? == 1 )) && ok "record with parts missing fails" || bad "record with parts missing fails" $out
# A tab or a line break in a command must not break the message.
$DJ record 0 $T/proj 4242 $'bashtool two\tparts\nx\tinjected\t/tmp\tevil'
sleep 0.2
has "record keeps a command with tabs and line breaks as one field" "$(<$XDG_STATE_HOME/djehuty/history.tsv)" "$T/proj"$'\t''bashtool two\tparts\nx\tinjected\t/tmp\tevil'$'\t'"4242"
# "b" is what fill sends: the model must not be asked.
if zsocket $XDG_STATE_HOME/djehuty/daemon.sock; then
  fd=$REPLY
  print -r -u $fd -- $'s\t1\t/tmp\tqqtool asks-once\t\t4242\tb'
  IFS= read -r -t 2 -u $fd line
  sleep 1.5
  hasnt "a shell that reads one answer does not wake the model" "$(<$T/requests.log)" "qqtool asks-once"
  print -r -u $fd -- $'s\t2\t/tmp\tqqtool stays-open\t\t4242\t'
  for i in {1..30}; do [[ "$(<$T/requests.log)" == *"qqtool stays-open"* ]] && break; sleep 0.1; done
  has "a shell that stays does" "$(<$T/requests.log)" "qqtool stays-open"
  exec {fd}>&-
fi

# Only the plugins know where the history files are. The daemon must find them after a restart too.
print -r -- $'#1700000100\noldbash from-before' > $T/old_bash_hist
print -r -- ': 1700000100:0;oldzsh from-before' > $T/old_zsh_hist
DJEHUTY_BASH_HISTFILE=$T/old_bash_hist HISTFILE='' $DJ daemon start
HISTFILE=$T/old_zsh_hist $DJ daemon start
(unset HISTFILE; $DJ daemon restart >/dev/null)
for name in bash zsh; do
  out=$(print -rn -- "old$name fr" | $DJ fill 4242)
  [[ $out == "om-before" ]] && ok "a restart keeps the $name history" || bad "a restart keeps the $name history" $out
done
# Back to the history file of these tests.
$DJ daemon start
$DJ daemon restart >/dev/null

# Setup when the login shell is bash.
BASH_RC=.bash_profile
(( LINUX )) && BASH_RC=.bashrc
mkdir -p $T/bhome $T/oldbash $T/newbash
# init checks the bash version, and the one on a Mac is too old. These two only print one.
print -r -- $'#!/bin/sh\necho 3 2' > $T/oldbash/bash
print -r -- $'#!/bin/sh\necho 5 2' > $T/newbash/bash
chmod +x $T/oldbash/bash $T/newbash/bash
has "a zsh that is set up stays the shell to set up" "$(SHELL=/bin/bash $DJ init 2>&1 </dev/null)" "djehuty init zsh"
has "a bash that is too old is refused" "$(SHELL=$T/oldbash/bash ZDOTDIR=$T/bhome $DJ init 2>&1 </dev/null)" "your bash is 3.2"
has "a bash login gets the bash setup" "$(SHELL=$T/newbash/bash ZDOTDIR=$T/bhome $DJ init 2>&1 </dev/null)" "djehuty init bash"
zpty -d sh 2>/dev/null
PTY_OUT=""
zpty -b sh "TERM=xterm-256color SHELL=$T/newbash/bash HOME=$T/bhome ZDOTDIR=$T/bhome $DJ init"
wait_for "Choice [1]" 5
send $'4\n'
wait_for "Server URL" 3; send "http://127.0.0.1:$PORT/v1"$'\n'
wait_for "Model name" 3; send $'wizard-model\n'
wait_for "Add djehuty to $T/bhome/$BASH_RC" 5 && ok "wizard picks the start file of bash" || bad "wizard picks the start file of bash" $PTY_OUT
send $'y\n'
wait_for "exec bash" 5 && ok "wizard finishes for bash" || bad "wizard finishes for bash" $PTY_OUT
zpty -d sh
has "the start file of bash loads djehuty" "$(<$T/bhome/$BASH_RC)" "djehuty init bash"
has "doctor finds the bash setup" "$(HOME=$T/bhome ZDOTDIR=$T/bhome $DJ doctor 2>&1)" "loaded from $T/bhome/$BASH_RC"
has "doctor says when bash is too old" "$(SHELL=$T/oldbash/bash HOME=$T/bhome ZDOTDIR=$T/bhome $DJ doctor 2>&1)" "NOT WORKING. Your bash is 3.2"

typeset -i BASH_NEW=0
bash -c '(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) ))' 2>/dev/null && BASH_NEW=1
if (( ! BASH_NEW )); then
  # With an old bash, like on a Mac, the plugin does nothing and prints nothing.
  out=$(bash --noprofile --norc -i -c 'eval "$(djehuty init bash)"; echo "end[${_DJ_LOADED-}][${PROMPT_COMMAND-}][${PS0-}]"' 2>&1 </dev/null)
  [[ ${out//bash: no job control in this shell$'\n'/} == "end[][][]" ]] && ok "an old bash loads nothing and stays quiet" || bad "an old bash loads nothing and stays quiet" $out
  print -r -- "  skip  interactive bash: it needs bash 4.4, this is $(bash -c 'echo $BASH_VERSION')"
else
  print "interactive bash"
  # No daemon: the new shell must start one and pass its history file.
  $DJ daemon stop >/dev/null
  print -r -- $'#1700000100\nmybashtool alpha\n#1700000101\nmybashtool beta' > $T/bash_hist
  PTY_OUT=""
  # -e turns echo on. Without it bash draws no line.
  zpty -e -b sh "TERM=xterm-256color HOME=$T/bhome HISTFILE=$T/bash_hist bash --noprofile --rcfile $T/bhome/$BASH_RC -i"
  send $'PS1=\'[$?]B> \'; HISTCONTROL=ignoreboth; echo loaded-${_DJ_LOADED-no}\n'
  wait_for "loaded-1" 5 && ok "bash loads the plugin from its start file" || bad "bash loads the plugin from its start file" $PTY_OUT
  for i in {1..30}; do $DJ daemon status >/dev/null 2>&1 && break; sleep 0.1; done
  has "a new bash wakes the daemon" "$($DJ daemon status 2>&1)" "Running"
  has "the daemon reads the bash history" "$($DJ suggest 'mybasht')" $'ghost: ool beta\n'
  hasnt "a time in the bash history is not a command" "$($DJ suggest '#17')" "ghost: 0"
  # A fast command can start the daemon before the plugin does, so before the path is saved.
  $DJ daemon stop >/dev/null
  rm -f $XDG_STATE_HOME/djehuty/bash.histfile
  send $'echo bash-wakes-$((1+1))\n'
  wait_for "bash-wakes-2" 3
  for i in {1..30}; do $DJ daemon status >/dev/null 2>&1 && break; sleep 0.1; done
  has "a daemon that a command starts reads the bash history" "$($DJ suggest 'mybasht')" $'ghost: ool beta\n'

  send "cd $T/bhome"$'\n'
  send $'echo bash-ran-$((1+1))\n'
  wait_for "bash-ran-2" 3
  send $' echo bash-hidden\n'
  send $'echo bash-twice\n'
  send $'echo bash-twice\n'
  PTY_OUT=""
  send $'false\n'
  wait_for "[1]B> " 3 && ok "bash: the prompt still gets the exit code" || bad "bash: the prompt still gets the exit code" $PTY_OUT
  sleep 0.4
  hist=$(<$XDG_STATE_HOME/djehuty/history.tsv)
  has "bash: a command is stored with the folder it was typed in" $hist "$PWD"$'\t'"cd $T/bhome"$'\t'
  has "bash: the next one is stored with the new folder" $hist "$T/bhome"$'\t''echo bash-ran-$((1+1))'$'\t'
  hasnt "bash: a line that starts with a blank is not stored" $hist "bash-hidden"
  (( $(grep -c bash-twice $XDG_STATE_HOME/djehuty/history.tsv) == 1 )) && ok "bash: a repeat that bash did not keep is stored once" || bad "bash: a repeat that bash did not keep is stored once" $hist

  PTY_OUT=""
  send $'djehuty explain\n'
  wait_for "mock answer: Command: false" 5 && ok "bash: explain knows the last command" || bad "bash: explain knows the last command" $PTY_OUT
  has "the model is told that the shell is bash" "$(tail -1 $T/requests.log)" "with bash"
  # bash doesn't keep the second "false", so the last command is a guess.
  send $'false\n'
  send $'false\n'
  PTY_OUT=""
  send $'djehuty explain --rerun\n'
  wait_for "run this again?  false" 3 && ok "bash: a guess is shown before it runs again" || bad "bash: a guess is shown before it runs again" $PTY_OUT
  PTY_OUT=""
  send $'y\n'
  wait_for "mock answer: Command: false" 5 && ok "bash: and it runs after a yes" || bad "bash: and it runs after a yes" $PTY_OUT

  PTY_OUT=""
  send 'echo bash-r'
  send $'\eg'
  wait_for 'an-$((1+1))' 3 && ok "bash: Alt-G puts the suggestion on the line" || bad "bash: Alt-G puts the suggestion on the line" $PTY_OUT
  PTY_OUT=""
  send $'\n'
  wait_for "bash-ran-2" 3 && ok "bash: Enter runs the filled line" || bad "bash: Enter runs the filled line" $PTY_OUT

  PTY_OUT=""
  send 'show me the files'
  send $'\x07'
  wait_for "ls -la" 5 && ok "bash: Ctrl-G turns English into a command" || bad "bash: Ctrl-G turns English into a command" $PTY_OUT
  # Not just the last line of the log: a suggestion in the background can come after it.
  has "the model is asked for a bash command" "$(grep 'Request: show me the files' $T/requests.log | tail -1)" "one shell command for bash"
  send $'\x15'
  # Enter while the model is thinking must not run a command you didn't read.
  PTY_OUT=""
  send 'SLOW show me the files'
  send $'\x07'
  sleep 0.5
  send $'\n'
  wait_for "ls -la" 5
  wait_for "total " 1
  [[ $PTY_OUT == *"ls -la"* && $PTY_OUT != *"total "* ]] && ok "bash: Ctrl-G: an early Enter does not run the answer" || bad "bash: Ctrl-G: an early Enter does not run the answer" $PTY_OUT
  send $'\x15'
  PTY_OUT=""
  send 'FAIL now'
  send $'\x07'
  wait_for "model crashed" 5 && [[ $PTY_OUT != *"djehuty: djehuty:"* ]] && ok "bash: Ctrl-G shows an error once" || bad "bash: Ctrl-G shows an error once" $PTY_OUT
  send $'\x15'

  [[ $(perm $XDG_STATE_HOME/djehuty/live.so) == 600 ]] && ok "bash: the library is private to the user" || bad "bash: the library is private to the user"
  PTY_OUT=""
  send 'echo bash-r'
  wait_for 'an-$((1+1))' 3 && ok "bash: grey text while typing" || bad "bash: grey text while typing" $PTY_OUT
  PTY_OUT=""
  send $'\n'
  wait_for $'\rbash-r\r' 3 && ok "bash: Enter runs the line as typed" || bad "bash: Enter runs the line as typed" $PTY_OUT
  PTY_OUT=""
  send 'echo bash-r'
  wait_for 'an-$((1+1))' 3
  send $'\e[C'
  send $'\n'
  wait_for "bash-ran-2" 3 && ok "bash: Right arrow takes the grey text" || bad "bash: Right arrow takes the grey text" $PTY_OUT
  PTY_OUT=""
  send 'git statu'
  wait_for "Show the working tree status" 3 && ok "bash: the list shows while typing" || bad "bash: the list shows while typing" $PTY_OUT
  send $'\e[B\t'
  send $'--short\n'
  wait_for "not a git repository" 3 && ok "bash: Down and Tab take the first row" || bad "bash: Down and Tab take the first row" $PTY_OUT
  PTY_OUT=""
  send 'git statu'
  wait_for "Show the working tree status" 3
  send $'\t'
  send $'--long\n'
  wait_for "not a git repository" 3 && ok "bash: Tab completes the current word" || bad "bash: Tab completes the current word" $PTY_OUT
  PTY_OUT=""
  send 'mybash-never-typed'
  wait_for " --from-mock" 5 && ok "bash: a late answer of the model shows up" || bad "bash: a late answer of the model shows up" $PTY_OUT
  has "bash: the model is told which shell it is" "$(grep 'You complete a' $T/requests.log | tail -1)" "complete a bash command line"
  send $'\x15'
  print 'line-staged-for-bash' >> $T/repo/notes.txt
  git -C $T/repo add .
  send "cd $T/repo"$'\n'
  PTY_OUT=""
  send 'git commit -m "'
  wait_for 'Subject from the mock"' 5 && ok "bash: a commit message is written" || bad "bash: a commit message is written" $PTY_OUT
  send $'\x03'
  send "cd $T/bhome"$'\n'

  # The daemon dies while the shell is open. The next command brings it back.
  $DJ daemon stop >/dev/null
  PTY_OUT=""
  send $'echo alive-$((3+3))\n'
  wait_for "alive-6" 3 && ok "bash survives a dead daemon" || bad "bash survives a dead daemon" $PTY_OUT
  for i in {1..40}; do $DJ daemon status >/dev/null 2>&1 && break; sleep 0.1; done
  has "bash restarts the daemon after a command" "$($DJ daemon status 2>&1)" "Running"
  sleep 0.3
  has "and that command is stored" "$(<$XDG_STATE_HOME/djehuty/history.tsv)" 'echo alive-$((3+3))'
  send $'exit\n'
  zpty -d sh

  PTY_OUT=""
  zpty -e -b sh "TERM=xterm-256color HOME=$T/bhome DJEHUTY_LIVE=0 HISTFILE=$T/bash_hist bash --noprofile --rcfile $T/bhome/$BASH_RC -i"
  send $'PS1="B> "; echo loaded-${_DJ_LOADED-no}\n'
  wait_for "loaded-1" 5
  PTY_OUT=""
  send 'echo bash-r'
  wait_for 'an-$((1+1))' 1 && bad "bash: DJEHUTY_LIVE=0 turns the grey text off" $PTY_OUT || ok "bash: DJEHUTY_LIVE=0 turns the grey text off"
  send $'\eg'
  wait_for 'an-$((1+1))' 3 && ok "bash: and Alt-G still works" || bad "bash: and Alt-G still works" $PTY_OUT
  zpty -d sh
fi
# The next part needs a daemon.
$DJ daemon start

