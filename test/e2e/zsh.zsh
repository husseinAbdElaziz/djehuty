print "interactive zsh"
PTY_OUT=""
send() { zpty -w -n sh "$1" }
# wait_for <needle> <seconds>: read the terminal until the text shows up.
wait_for() {
  local chunk deadline=$(( EPOCHREALTIME + $2 ))
  while (( EPOCHREALTIME < deadline )); do
    while zpty -r -t sh chunk 2>/dev/null; do PTY_OUT+=$chunk; done
    [[ $PTY_OUT == *$1* ]] && return 0
    sleep 0.05
  done
  return 1
}

$DJ daemon start
zpty -b sh "TERM=xterm-256color zsh -f -i"
send $'PS1="P> "; eval "$(djehuty init zsh)"; print loaded-$((1+1))\n'
wait_for "loaded-2" 5 && ok "plugin loads" || bad "plugin loads" $PTY_OUT

PTY_OUT=""
send 'echo $((4'
wait_for "0+2))-from-history" 3 && ok "ghost text from history appears" || bad "ghost text from history appears" $PTY_OUT
PTY_OUT=""
send $'\x05\n'
wait_for "42-from-history" 3 && ok "Ctrl-E accepts the ghost, Enter runs it" || bad "Ctrl-E accepts the ghost, Enter runs it" $PTY_OUT

PTY_OUT=""
send 'git st'
wait_for "Show the working tree status" 3 && ok "the list shows under the prompt" || bad "the list shows under the prompt" $PTY_OUT
send $'\x15'

# A prompt can show text that someone else wrote, like a git branch name.
# Measuring the prompt must not run that text as a command.
send "setopt promptsubst; DJ_BR='\$(print x > $T/pwned)'; PS1='\${DJ_BR} P> '"$'\n'
PTY_OUT=""
send 'git st'
wait_for "Show the working tree status" 3
sleep 0.3
[[ ! -e $T/pwned ]] && ok "text in the prompt is not run as a command" || bad "text in the prompt is not run as a command"
send $'\x15'
send $'unsetopt promptsubst; PS1="P> "\n'

# Text typed into "vared" can be a password, so it isn't sent.
send $'vared -p "pw> " -c DJ_VAR\n'
wait_for "pw> " 3
PTY_OUT=""
send 'git st'
wait_for "Show the working tree status" 1 && bad "text typed into vared is not sent" $PTY_OUT || ok "text typed into vared is not sent"
send $'\n'

# Down picks the second row (stash after status), Tab puts it on the line.
PTY_OUT=""
send 'git st'
wait_for "Stash changes" 3
send $'\e[B\e[B\t'
sleep 0.3
send $'\x01print -r -- picked: \x05\n'
wait_for "picked: git stash" 3 && ok "arrow keys and Tab pick a row" || bad "arrow keys and Tab pick a row" $PTY_OUT

# "source ~/.zshrc" lets other plugins take the arrow keys back, then loads us again.
send $'bindkey "^[[B" down-line-or-history; eval "$(djehuty init zsh)"; print again-$((2+2))\n'
wait_for "again-4" 3
PTY_OUT=""
send 'git st'
wait_for "Stash changes" 3
send $'\e[B\e[B\t'
sleep 0.3
send $'\x01print -r -- picked2: \x05\n'
wait_for "picked2: git stash" 3 && ok "the menu keys work after the plugin is loaded again" || bad "the menu keys work after the plugin is loaded again" $PTY_OUT

# Aliases work: "gst" is "git st" here.
PTY_OUT=""
send $'alias gg=git\n'
sleep 0.3
PTY_OUT=""
send 'gg st'
wait_for "Show the working tree status" 3 && ok "an alias gets the list of the real command" || bad "an alias gets the list of the real command" $PTY_OUT
send $'\x15'
# An alias that uses another alias.
send $'alias ggg=gg\n'
sleep 0.3
PTY_OUT=""
send 'ggg st'
wait_for "Show the working tree status" 3 && ok "an alias of an alias is followed" || bad "an alias of an alias is followed" $PTY_OUT
send $'\x15'

# Ctrl-C clears the menu, and the shell goes on.
PTY_OUT=""
send 'git st'
wait_for "Stash changes" 3
PTY_OUT=""
send $'\x03'
sleep 0.4
send $'print -r -- after-$((3*3))-ctrl-c\n'
wait_for "after-9-ctrl-c" 3 && [[ $PTY_OUT != *"Stash changes"* ]] && ok "Ctrl-C closes the list" || bad "Ctrl-C closes the list" $PTY_OUT

# Enter without a picked row runs the line as typed.
PTY_OUT=""
send 'print typed-$((5*5))-ok || git st'
wait_for "Stash changes" 3
send $'\n'
wait_for "typed-25-ok" 3 && ok "Enter runs the line when no row is picked" || bad "Enter runs the line when no row is picked" $PTY_OUT

# Tab still completes the normal way when there's no menu.
PTY_OUT=""
send $'print -r -- tab-$((6*7))-works; : zzzz-none\t\n'
wait_for "tab-42-works" 3 && ok "Tab falls back when there is no list" || bad "Tab falls back when there is no list" $PTY_OUT

# Tab completes the current word, and doesn't open the list of zsh.
PTY_OUT=""
send 'print -r -- got; git() { print -r -- "git[$1]" }'
send $'\n'
wait_for "got" 3
send 'git sta'
wait_for "tus" 3
send $'\t\n'
wait_for "git[status]" 3 && ok "Tab completes the current word" || bad "Tab completes the current word" ${(V)PTY_OUT}
send $'unfunction git\n'
# Never used here, so there are rows but no grey text.
# 236 is the color of the box, 61 the color of the picked row.
PTY_OUT=""
send 'cargo '
wait_for "48;5;236m" 3
PTY_OUT=""
send $'\t'
wait_for "48;5;61m" 3 && ok "Tab with no word goes to the first row" || bad "Tab with no word goes to the first row" ${(V)PTY_OUT}
send $'\x15'

# With "suggest.tab: shell", Tab opens the list of zsh.
# When our menu comes back, that list must go away first.
$DJ config set suggest.tab shell >/dev/null
$DJ daemon stop >/dev/null 2>&1
$DJ daemon start >/dev/null
send $'autoload -Uz compinit; compinit -u -D; _dj_two() { compadd aaa-shell bbb-shell }; compdef _dj_two git; print comp-$((4+4))\n'
wait_for "comp-8" 30
PTY_OUT=""
send 'git '
wait_for "Show the working tree status" 3
PTY_OUT=""
send $'\t'
wait_for "bbb-shell" 3 && ok "Tab with no picked row opens the list of zsh" || bad "Tab with no picked row opens the list of zsh" $PTY_OUT
send $'\x7f'
sleep 0.4
PTY_OUT=""
send ' '
wait_for "Show the working tree status" 3
# ESC[J clears everything below the line.
[[ $PTY_OUT == *$'\e[J'*"Show the working tree status"* ]] && ok "the list of zsh is cleared before our menu" || bad "the list of zsh is cleared before our menu" ${(V)PTY_OUT}
send $'\x15'
$DJ config set suggest.tab word >/dev/null
$DJ daemon stop >/dev/null 2>&1
$DJ daemon start >/dev/null

PTY_OUT=""
send 'zzcmd arg'
wait_for "--from-mock" 5 && ok "model suggestion appears after a pause" || bad "model suggestion appears after a pause" $PTY_OUT
has "a model on this Mac is told what is in the folder" "$(grep 'zzcmd arg' $T/requests.log | tail -1)" "Files here: "
send $'\x15'

# A commit message: a local model reads the staged changes and writes it.
git init -q -b main $T/repo
print 'first line' > $T/repo/notes.txt
git -C $T/repo add . && git -C $T/repo -c user.name=e2e -c user.email=e2e@example.com commit -q -m 'first'
print 'second-line-is-staged' >> $T/repo/notes.txt
git -C $T/repo add .
send "cd $T/repo"$'\n'
PTY_OUT=""
send 'git commit -m "'
wait_for 'Subject from the mock"' 5 && ok "a commit message is written from the staged changes" || bad "a commit message is written from the staged changes" $PTY_OUT
has "the model is given the staged changes" "$(grep 'subject line of a git commit' $T/requests.log | tail -1)" "+second-line-is-staged"
send $'\x15'
PTY_OUT=""
send "git commit -m 'Sub"
wait_for "ject from the mock'" 5 && ok "the message goes on from what is typed" || bad "the message goes on from what is typed" $PTY_OUT
send $'\x15'
# The subject is cached, so a new prompt shows it again without asking the model.
commit_asks() { grep -c 'subject line of a git commit' $T/requests.log }
asked=$(commit_asks)
send $'true\n'
PTY_OUT=""
send 'git commit -m "'
wait_for 'Subject from the mock"' 5 && [[ $(commit_asks) == $asked ]] \
  && ok "the same changes are not sent to the model twice" || bad "the same changes are not sent to the model twice" "asked $(commit_asks), before $asked"
send $'\x15'
# The grey text leads to a commit message, so the subject is written ahead.
PTY_OUT=""
send $'git commit -m "old words" --dry-run\n'
wait_for 'Changes to be committed' 5
print 'third-line-is-staged' >> $T/repo/notes.txt
git -C $T/repo add .
PTY_OUT=""
send 'git comm'
wait_for 'it -m "' 3 || bad "grey text from the history stops at the quote" $PTY_OUT
repeat 40; do grep -q 'third-line-is-staged' $T/requests.log && break; sleep 0.1; done
has "the message is written ahead, while the line is still 'git comm'" "$(grep 'subject line of a git commit' $T/requests.log | tail -1)" "+third-line-is-staged"
asked=$(commit_asks)
PTY_OUT=""
send 'it -m "'
wait_for 'Subject from the mock"' 5 && [[ $(commit_asks) == $asked ]] \
  && ok "the message written ahead is shown, with no second request" || bad "the message written ahead is shown, with no second request" "asked $(commit_asks), before $asked"
send $'\x15'
# On the second line of a command the daemon can't see the open quote.
# Text from a model could close it, so there's none here.
send $'print "open\n'
wait_for "dquote>" 3
PTY_OUT=""
send 'git commit -m "'
wait_for 'Subject from the mock' 1.5 && bad "no model text on the second line of a command" $PTY_OUT || ok "no model text on the second line of a command"
send $'\x03'
# Nothing is staged, so the model isn't asked.
git -C $T/repo reset -q
asked=$(grep -c 'subject line of a git commit' $T/requests.log)
PTY_OUT=""
send 'git commit -m "'
wait_for "no-such-text" 1.5
[[ $(grep -c 'subject line of a git commit' $T/requests.log) == $asked ]] && ok "nothing staged: the model is not asked" || bad "nothing staged: the model is not asked"
send $'\x15'
send "cd $PWD"$'\n'

PTY_OUT=""
send 'show me the files'
send $'\x07'
wait_for "ls -la" 5 && ok "Ctrl-G turns English into a command" || bad "Ctrl-G turns English into a command" $PTY_OUT
send $'\x15'
# Enter while the model is thinking must not run a command you didn't read.
PTY_OUT=""
send 'SLOW show me the files'
send $'\x07'
sleep 0.5
send $'\n'
wait_for "ls -la" 5
# "total" is the first word that "ls -la" prints. The other text shows that Enter was taken.
wait_for "total " 1
[[ $PTY_OUT == *"ls -la"* && $PTY_OUT != *"total "* && $PTY_OUT != *"ls -la"*$'\e[?2004l'* ]] && ok "Ctrl-G: an early Enter does not run the answer" || bad "Ctrl-G: an early Enter does not run the answer" $PTY_OUT
send $'\x15'
PTY_OUT=""
send 'FAIL now'
send $'\x07'
wait_for "model crashed" 5 && [[ $PTY_OUT != *"djehuty: djehuty:"* ]] && ok "Ctrl-G shows an error once" || bad "Ctrl-G shows an error once" $PTY_OUT
send $'\x15'

PTY_OUT=""
send $'echo e2e-marker-$((100+23))\n'
wait_for "e2e-marker-123" 3 && ok "commands still run" || bad "commands still run" $PTY_OUT
send $'export API_TOKEN=abcdef1234567890\n'
send $' echo private-line\n'
send $'print sync-$((2+2))\n'
wait_for "sync-4" 3
sleep 0.2
has "executed command is learned" "$($DJ suggest 'echo e2e-mar')" 'ghost: ker-$((100+23))'
has "command with a secret is not learned" "$($DJ suggest 'export API_T')" $'ghost: \n'
has "command with a leading space is not learned" "$($DJ suggest 'echo priv')" $'ghost: \n'
hasnt "history file has no secret" "$(<$XDG_STATE_HOME/djehuty/history.tsv)" "abcdef1234567890"
[[ $(perm $XDG_STATE_HOME/djehuty/history.tsv) == 600 ]] && ok "history file is private (600)" || bad "history file is private (600)"

# An empty line shows what usually comes after the last command. Right arrow takes it.
for i in 1 2 3; do
  send $'print step-one\n'
  send $'print step-$((6*7))-two\n'
done
send $'print sync-$((3+3))\n'
wait_for "sync-6" 3
PTY_OUT=""
send $'print step-one\n'
wait_for 'print step-$((6*7))-two' 3 && ok "an empty line shows the usual next command" || bad "an empty line shows the usual next command" $PTY_OUT
PTY_OUT=""
send $'\e[C\n'
wait_for "step-42-two" 3 && ok "Right arrow takes the next command" || bad "Right arrow takes the next command" $PTY_OUT
# That line had 23 letters, and all of them came from the guess.
send $'print sync-$((5+5))\n'
wait_for "sync-10" 3
sleep 0.2
counts=$(<$T/st/djehuty/stats.tsv)
[[ $counts == *$'\t'next:<1->:<1->:<23->$'\t'* ]] && ok "a taken suggestion is counted" || bad "a taken suggestion is counted" $counts
hasnt "the counts hold numbers, not commands" "$counts" "step"
has "stats shows what was typed for the user" "$($DJ stats 1 2>&1)" "next command"
has "stats says no when asked for too many days" "$($DJ stats 1000 2>&1)" "isn't a number of days"
# The last line with one word changed ends the same way.
send $'print reuse-one --with $((40+2))\n'
wait_for "reuse-one --with 42" 3
PTY_OUT=""
send 'print reuse-two '
wait_for '--with $((40+2))' 3 && ok "a line with one new word ends like the last one" || bad "a line with one new word ends like the last one" $PTY_OUT
send $'\e[C\n'
wait_for "reuse-two --with 42" 3 && ok "Right arrow takes the reused end" || bad "Right arrow takes the reused end" $PTY_OUT
send $'print sync-$((6+6))\n'
wait_for "sync-12" 3
sleep 0.2
counts=$(<$T/st/djehuty/stats.tsv)
[[ $counts == *$'\t'reuse:<1->:<1->:<16->$'\t'* ]] && ok "a reused end is counted" || bad "a reused end is counted" $counts
# A command is stored with the folder it was typed in, not the one it ended in.
send "cd $T/proj"$'\n'
send $'print sync-$((4+4))\n'
wait_for "sync-8" 3
sleep 0.2
has "a command is stored with the folder it was typed in" "$(<$XDG_STATE_HOME/djehuty/history.tsv)" "$PWD"$'\t'"cd $T/proj"$'\t'
send $'cd -\n'

