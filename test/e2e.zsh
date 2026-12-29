#!/bin/zsh
# End-to-end tests: a real daemon, a real interactive zsh and bash, a fake cloud server.
# Usage: zsh test/e2e.zsh <path-to-djehuty>
# Nothing here touches your real config, history or Keychain.

emulate -L zsh
setopt pipe_fail
zmodload zsh/zpty zsh/net/socket zsh/datetime

DJ=${1:A}
ROOT=${0:A:h:h}
[[ -x $DJ ]] || { print "usage: zsh test/e2e.zsh <path-to-djehuty>"; exit 2 }

# A short path, because unix socket paths have a small size limit.
T=$(mktemp -d /tmp/dj-e2e.XXXXXX)
export HOME=$T/home XDG_CONFIG_HOME=$T/cfg XDG_STATE_HOME=$T/st HISTFILE=$T/hist ZDOTDIR=$T/home
export PATH=${DJ:h}:$PATH
unset DJEHUTY_SOCKET ANTHROPIC_API_KEY OPENAI_API_KEY DJEHUTY_LAST_CMD DJEHUTY_LAST_EXIT DJEHUTY_SHELL
# Else "explain" would read the real screen of who runs this.
unset TMUX REX_BLOCK
# The test user logs in with zsh. The login shell on CI is bash, and init would set that up.
export SHELL=${commands[zsh]}
mkdir -p $HOME

typeset -i PASSED=0 FAILED=0
ok()   { (( PASSED++ )); print -r -- "  ok    $1" }
bad()  { (( FAILED++ )); print -r -- "  FAIL  $1"; [[ -n ${2:-} ]] && print -r -- "        got: ${2[1,300]}" }
# has <name> <text> <needle>
has()  { [[ $2 == *$3* ]] && ok $1 || bad $1 $2 }
hasnt() { [[ $2 != *$3* ]] && ok $1 || bad $1 $2 }
# perm <path>: the mode of a file, like 600. stat has other flags on Linux.
zmodload -F zsh/stat b:zstat
perm() { local -a m; zstat -A m -o +mode $1 && print -r -- ${m[1][-3,-1]} }

# Linux has no Apple model and no Keychain, so a few answers differ there.
# It starts without a model, so its first tests also check djehuty without AI.
typeset -i LINUX=0
DEFAULT_PROVIDER=apple
if [[ $OSTYPE == linux* ]]; then
  LINUX=1 DEFAULT_PROVIDER=none
fi

MOCK_PID=""
zmodload zsh/system
# Saved here: inside a zpty fork on Linux, $$ is the pid of the fork.
SCRIPT_PID=$$
cleanup() {
  # zpty forks this shell. Only the real script may clean up.
  (( sysparams[pid] == SCRIPT_PID )) || return
  $DJ daemon stop >/dev/null 2>&1
  [[ -n $MOCK_PID ]] && kill $MOCK_PID 2>/dev/null
  zpty -d sh 2>/dev/null
}
trap cleanup EXIT

print -r -- ': 1700000000:0;git status
: 1700000001:0;docker compose up -d
: 1700000002:0;echo $((40+2))-from-history
: 1700000003:0;curl -s https://api.example.com/v1/users/42' > $HISTFILE

# ---------------------------------------------------------------- fake cloud
PORT=$(( 20000 + RANDOM % 20000 ))
python3 $ROOT/test/mock_server.py $PORT $T/requests.log &
MOCK_PID=$!
for i in {1..50}; do
  (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break
  sleep 0.1
done

# ---------------------------------------------------------------- basics
print "basics"
has "version" "$($DJ version)" "djehuty "
has "help lists commands" "$($DJ help)" "djehuty doctor"
out=$($DJ nope 2>&1); (( $? == 1 )) && ok "unknown command fails" || bad "unknown command fails" $out
has "init zsh prints the plugin" "$($DJ init zsh)" "_dj_on_redraw"
$DJ version >&- 2>$T/closed.err; rc=$?
[[ $rc == 1 && "$(<$T/closed.err)" == *"can't write the output"* ]] && ok "output that can not be written is an error" || bad "output that can not be written is an error" "rc=$rc $(<$T/closed.err)"
zsh -n =($DJ init zsh) && ok "plugin has valid zsh syntax" || bad "plugin has valid zsh syntax"

# ---------------------------------------------------------------- config
print "config"
has "config show gives defaults" "$($DJ config show)" "provider: $DEFAULT_PROVIDER"
$DJ config set suggest.debounce_ms 50 >/dev/null
has "config set then get" "$($DJ config get suggest.debounce_ms)" "50"
out=$($DJ config set suggest.debounce_ms fast 2>&1); (( $? == 1 )) && ok "bad value is refused" || bad "bad value is refused" $out
has "refused value is not saved" "$($DJ config get suggest.debounce_ms)" "50"
out=$($DJ config set provider nosuch 2>&1); (( $? == 1 )) && ok "unknown provider is refused" || bad "unknown provider is refused" $out
[[ $(perm $XDG_CONFIG_HOME/djehuty/config.yaml) == 600 ]] && ok "config file is private (600)" || bad "config file is private (600)"
# A config that is a link into a dotfiles folder stays a link.
mv $XDG_CONFIG_HOME/djehuty/config.yaml $T/dotfile.yaml
ln -s $T/dotfile.yaml $XDG_CONFIG_HOME/djehuty/config.yaml
$DJ config set suggest.debounce_ms 60 >/dev/null
[[ -L $XDG_CONFIG_HOME/djehuty/config.yaml && $($DJ config get suggest.debounce_ms) == 60 && "$(<$T/dotfile.yaml)" == *"debounce_ms: 60"* ]] \
  && ok "a linked config file stays a link" || bad "a linked config file stays a link" "$(ls -l $XDG_CONFIG_HOME/djehuty)"
$DJ config set suggest.debounce_ms 50 >/dev/null

# ---------------------------------------------------------------- daemon
print "daemon"
$DJ daemon start && ok "daemon starts" || bad "daemon starts"
has "daemon status" "$($DJ daemon status)" "Running"
pid_before=${${"$($DJ daemon status)"#*pid }%%\)*}
$DJ daemon start && ok "second start is a no-op" || bad "second start is a no-op"
# A second daemon on the same socket must give up at once.
$DJ daemon run; (( $? == 0 )) && ok "a second daemon exits" || bad "a second daemon exits"
pid_after=${${"$($DJ daemon status)"#*pid }%%\)*}
[[ -n $pid_before && $pid_before == $pid_after ]] && ok "the first daemon keeps running" || bad "the first daemon keeps running" "$pid_before / $pid_after"
[[ $(perm $XDG_STATE_HOME/djehuty) == 700 ]] && ok "state folder is private (700)" || bad "state folder is private (700)"
[[ $(perm $XDG_STATE_HOME/djehuty/daemon.sock) == 600 ]] && ok "socket is private (600)" || bad "socket is private (600)"
if (( $+commands[lsof] )); then
  out=$(lsof -a -p $pid_after -d cwd -Fn 2>/dev/null)
  [[ $out == *$'\nn/' ]] && ok "daemon does not stay in the folder it was started in" || bad "daemon does not stay in the folder it was started in" $out
fi

[[ "$(<$XDG_STATE_HOME/djehuty/plugin.zsh)" == "$($DJ init zsh)" ]] && ok "daemon saves a copy of the plugin" || bad "daemon saves a copy of the plugin"
has "history suggestion" "$($DJ suggest 'docker co')" "ghost: mpose up -d"
has "spec suggestion" "$($DJ suggest 'git che')" "ghost: ckout"
has "menu lists sub-commands" "$($DJ suggest 'git st')" "menu: stash  |  "
has "menu lists flags" "$($DJ suggest 'git commit --am')" "menu: --amend  |  "
has "menu lists commands from PATH" "$($DJ suggest 'zs')" "menu: zsh"
has "menu lists the next part of a URL" "$($DJ suggest 'wget https://api.example.com/')" "menu: https://api.example.com/v1/  |  history"
mkdir -p $T/proj/src $T/proj/.git/refs/heads
print "ref: refs/heads/main" > $T/proj/.git/HEAD
: > $T/proj/.git/refs/heads/main; : > $T/proj/.git/refs/heads/feature-login
: > $T/proj/src/main.zig; : > "$T/proj/my notes.md"
print '{"scripts":{"build":"tsc -p ."}}' > $T/proj/package.json
has "menu lists files" "$(cd $T/proj && $DJ suggest 'cat m')" 'menu: my\ notes.md  |  file'
has "menu lists folders for cd" "$(cd $T/proj && $DJ suggest 'cd s')" "menu: src/  |  folder"
hasnt "cd shows no files" "$(cd $T/proj && $DJ suggest 'cd ')" "package.json"
has "menu lists git branches" "$(cd $T/proj && $DJ suggest 'git checkout f')" "menu: feature-login  |  branch"
print '[remote "origin"]' > $T/proj/.git/config
print "ref: refs/heads/feature-login" > $T/proj/.git/HEAD
out=$(cd $T/proj && $DJ suggest 'git push ')
has "git push suggests the remote" "$out" "ghost: origin"
out=$(cd $T/proj && $DJ suggest 'git push origin ')
has "git push origin suggests the current branch" "$out" "ghost: feature-login"
has "the current branch is the first row" "$out" $'source: smart\nmenu: feature-login  |  current branch'
hasnt "no file list after a finished command" "$(cd $T/proj && $DJ suggest 'git status ')" "menu:"
print "ref: refs/heads/main" > $T/proj/.git/HEAD
has "menu lists package.json scripts" "$(cd $T/proj && $DJ suggest 'npm run ')" "menu: build  |  tsc -p ."
has "flag suggestion" "$($DJ suggest 'git commit --am')" "ghost: end"
has "no suggestion for nonsense" "$($DJ suggest 'qqqq')" $'ghost: \n'
# A file named like an option must not become one, like in "rm -rf".
mkdir -p $T/odd; : > $T/odd/-rf; : > $T/odd/plain.txt
has "a file named like an option gets ./ in front" "$(cd $T/odd && $DJ suggest 'cat ')" "menu: ./-rf  |  file"
# The daemon reads its settings once, so it stops when the file changes.
# Otherwise a privacy setting would wait for a restart.
print '# changed by hand' >> $T/dotfile.yaml
repeat 40; do $DJ daemon status >/dev/null 2>&1 || break; sleep 0.1; done
$DJ daemon status >/dev/null 2>&1 && bad "the daemon stops when the config file is changed by hand" || ok "the daemon stops when the config file is changed by hand"
$DJ daemon start

# ---------------------------------------------------------------- context
# The history has lines from other folders. Only suggest what works here.
print "context"
print -r -- ': 1700000010:0;cd gone-folder
: 1700000011:0;cd src
: 1700000012:0;git checkout old-branch
: 1700000013:0;git push origin old-branch
: 1700000014:0;npm run deploy
: 1700000015:0;mytool alpha --fast
: 1700000016:0;mytool alpha --slow
: 1700000017:0;mytool beta' >> $HISTFILE
# Commands from other folders, in the daemon's format.
# "make deep" belongs to one folder. "make other" is newer, but from somewhere else.
mkdir -p $HOME/work/deep-project
for i in 1 2 3; do
  print -r -- "$HOME/work/deep-project"$'\t'"make deep"$'\t'"77" >> $XDG_STATE_HOME/djehuty/history.tsv
done
for i in 1 2 3 4 5; do
  print -r -- "$HOME/work/other"$'\t'"make other"$'\t'"78" >> $XDG_STATE_HOME/djehuty/history.tsv
done
$DJ daemon restart >/dev/null
out=$(cd $T/proj && $DJ suggest 'cd ')
has "cd suggests a folder that is here" "$out" "ghost: src"
hasnt "cd never suggests a folder that is not here" "$out" "gone-folder"
out=$(cd $T/proj && $DJ suggest 'git checkout ')
hasnt "a branch that is gone is not suggested" "$out" "old-branch"
out=$(cd $T/proj && $DJ suggest 'git pu')
has "git push stops before the branch" "$out" $'ghost: sh origin\n'
out=$(cd $T/proj && $DJ suggest 'git push origin ')
has "git push origin suggests the branch you are on, not an old one" "$out" "ghost: main"
out=$(cd $T/proj && $DJ suggest 'npm run ')
has "the only script is the grey text" "$out" $'ghost: build\nsource: menu'
hasnt "a script from another project is not suggested" "$out" "deploy"
has "the only file that fits is the grey text" "$(cd $T/proj && $DJ suggest 'cat my')" 'ghost: \ notes.md'
out=$($DJ suggest 'mytool ')
has "a word typed before is a row" "$out" "menu: alpha  |  history"
has "the grey text stops where past commands differ" "$out" $'ghost: alpha\n'
out=$(cd $T/proj && $DJ suggest 'cd deep')
has "cd offers a folder from somewhere else" "$out" 'menu: ~/work/deep-project/  |  ~/work'
has "what was used last comes first" "$(cd $T/proj && $DJ suggest 'ma')" $'ghost: ke other\n'
has "but in its own folder the usual command wins" "$(cd $HOME/work/deep-project && $DJ suggest 'ma')" $'ghost: ke deep\n'

# ---------------------------------------------------------------- anthropic (fake)
print "anthropic provider"
$DJ config set providers.mock.kind anthropic >/dev/null
$DJ config set providers.mock.base_url http://127.0.0.1:$PORT >/dev/null
$DJ config set providers.mock.model test-model >/dev/null
$DJ config set providers.mock.api_key_env MOCK_KEY >/dev/null
$DJ config set provider mock >/dev/null
export MOCK_KEY=test-key

has "cmd returns a clean command" "$($DJ cmd list files 2>&1)" "ls -la"
hasnt "cmd strips the code fence" "$($DJ cmd list files 2>&1)" '```'
has "ask streams the answer" "$($DJ ask hello there 2>&1 </dev/null)" "mock answer: hello there"
print -r -- "first line" > $T/append.txt
$DJ version >> $T/append.txt
has "output added with >> keeps what was there" "$(<$T/append.txt)" "first line"
$DJ ask hello there </dev/null 2>$T/head.err | head -c 4 >/dev/null; rc=$pipestatus[1]
[[ $rc == 0 && ! -s $T/head.err ]] && ok "a closed pipe is not an error" || bad "a closed pipe is not an error" "rc=$rc $(<$T/head.err)"
has "ask reads piped input" "$(print piped-text | $DJ ask review 2>&1)" "mock answer: review"
has "the request has piped input" "$(tail -1 $T/requests.log)" "piped-text"
has "explain uses the last command" "$(print 'fatal: boom' | DJEHUTY_LAST_CMD='git push' DJEHUTY_LAST_EXIT=1 $DJ explain 2>&1)" "mock answer: Command: git push"
# Anyone on this machine can take a local port, so a local server gets no secrets.
$DJ ask 'why does DB_PASSWORD=hunter2secret fail' >/dev/null 2>&1 </dev/null
hasnt "a local server is not told a secret" "$(tail -1 $T/requests.log)" "hunter2secret"
has "the secret is hidden, the rest is sent" "$(tail -1 $T/requests.log)" "DB_PASSWORD=[REDACTED]"
has "doctor says who can listen on a local port" "$($DJ doctor 2>&1)" "another user of this machine"
has "request uses the new API version" "$(tail -1 $T/requests.log)" '"anthropic-version": "2026-10-21"'
hasnt "request has no temperature" "$(tail -1 $T/requests.log)" "temperature"
# Nothing piped in, so explain reads the screen. Here a fake tmux prints it.
mkdir -p $T/fake
print -r -- '#!/bin/sh
printf "%s\n" "$ make" "boom-from-screen" "$ djehuty explain"' > $T/fake/tmux
chmod +x $T/fake/tmux
PATH=$T/fake:$PATH TMUX=x DJEHUTY_LAST_CMD=make DJEHUTY_LAST_EXIT=2 $DJ explain >/dev/null 2>&1 </dev/null
has "explain reads the screen in tmux" "$(tail -1 $T/requests.log)" "boom-from-screen"
# --rerun uses the new exit code and not the old one.
has "explain --rerun sees that the command works now" "$(DJEHUTY_LAST_CMD=true DJEHUTY_LAST_EXIT=1 $DJ explain --rerun 2>&1 </dev/null)" "The last command worked"
out=$(DJEHUTY_LAST_CMD=false DJEHUTY_LAST_EXIT=0 $DJ explain --rerun 2>&1 </dev/null)
has "explain --rerun sees that the command fails now" $out "mock answer: Command: false"
out=$(DJEHUTY_LAST_CMD='head -c 500000 /dev/zero' DJEHUTY_LAST_EXIT=1 $DJ explain --rerun 2>&1 </dev/null)
has "explain --rerun says when the output is too big" $out "printed too much"
out=$(MOCK_KEY=wrong $DJ ask hi 2>&1 </dev/null); rc=$?
has "wrong key shows the server message" $out "invalid x-api-key"
(( rc == 1 )) && ok "wrong key exits 1" || bad "wrong key exits 1" $rc
out=$(MOCK_KEY= $DJ ask hi 2>&1 </dev/null)
if (( LINUX )); then
  # No Keychain on Linux: the key comes from the environment.
  has "missing key says how to fix it" $out "export MOCK_KEY="
  out=$(print 'some-key' | $DJ key set mock 2>&1); rc=$?
  has "key set says keys are not stored" $out "keys aren't stored on Linux"
  (( rc == 1 )) && ok "key set exits 1" || bad "key set exits 1" $rc
else
  has "missing key says how to fix it" $out "djehuty key set mock"
  # This stops before the Keychain is asked.
  out=$(print 'two words' | $DJ key set mock 2>&1); rc=$?
  has "a key with a space in it is refused" $out "doesn't look like an API key"
  (( rc == 1 )) && ok "a refused key exits 1" || bad "a refused key exits 1" $rc
fi
has "server error is shown" "$($DJ ask FAIL 2>&1 </dev/null)" "overloaded_error"
out=$($DJ ask CUTOFF 2>&1 </dev/null); rc=$?
has "an answer that ends early is not taken as whole" $out "stopped before its end"
(( rc == 1 )) && ok "an answer that ends early exits 1" || bad "an answer that ends early exits 1" $rc
has "chat keeps history" "$(print 'one\ntwo\n/exit' | $DJ chat 2>&1)" "mock answer: two"
(( $(tail -1 $T/requests.log | python3 -c 'import json,sys; print(len(json.loads(sys.stdin.read())["body"]["messages"]))') == 3 )) \
  && ok "second chat turn sends 3 messages" || bad "second chat turn sends 3 messages"

# ---------------------------------------------------------------- openai (fake)
print "openai-compatible provider"
$DJ config set providers.mock2.base_url http://127.0.0.1:$PORT/v1 >/dev/null
$DJ config set providers.mock2.model local-model >/dev/null
$DJ config set provider mock2 >/dev/null
has "ask works without a key on a local server" "$($DJ ask hello 2>&1 </dev/null)" "mock answer: hello"
has "cmd works" "$($DJ cmd list files 2>&1)" "ls -la"
has "server error is shown" "$($DJ ask FAIL 2>&1 </dev/null)" "model crashed"
$DJ config set providers.mock2.base_url http://127.0.0.1:1/v1 >/dev/null
has "dead server gives a clear message" "$($DJ ask hello 2>&1 </dev/null)" "Is the local model server running"
$DJ config set providers.mock2.base_url http://127.0.0.1:$PORT/v1 >/dev/null

# ---------------------------------------------------------------- a program as the model
print "a program as the model"
# Works like "claude -p": the prompt comes in, the answer goes out.
print -r -- '#!/bin/sh
printf "program answer: "; tail -n 1' > $T/fakecli
chmod +x $T/fakecli
$DJ config set providers.fake.kind cli >/dev/null
$DJ config set providers.fake.command "$T/fakecli --flag \"\"" >/dev/null
$DJ config set provider fake >/dev/null
has "a program can be the model" "$($DJ ask hello 2>&1 </dev/null)" "program answer: hello"
has "doctor shows the program" "$($DJ doctor 2>&1)" "fakecli --flag"
has "a program needs no key" "$($DJ key set fake 2>&1 </dev/null)" "needs no key"
# A program can send the text anywhere, so it doesn't get the folder.
$DJ config set providers.fake.command "tee $T/cmd-prompt.txt" >/dev/null
$DJ cmd list files >/dev/null 2>&1
has "cmd sends the request to the program" "$(<$T/cmd-prompt.txt)" "Request: list files"
hasnt "cmd does not tell a program the folder" "$(<$T/cmd-prompt.txt)" "Folder:"
$DJ config set providers.fake.command "exit 3" >/dev/null
out=$($DJ ask hello 2>&1 </dev/null); rc=$?
has "a program that fails is reported" $out "exit code 3"
(( rc == 1 )) && ok "a program that fails exits 1" || bad "a program that fails exits 1" $rc
$DJ config set providers.fake.command "$T/no-such-program" >/dev/null
has "a missing program is reported" "$($DJ ask hello 2>&1 </dev/null)" "was not found"

# ---------------------------------------------------------------- no model
print "no model"
$DJ config set provider none >/dev/null
out=$($DJ ask hello 2>&1 </dev/null); rc=$?
has "without a model, ask says how to add one" $out "djehuty init"
(( rc == 1 )) && ok "without a model, ask exits 1" || bad "without a model, ask exits 1" $rc
has "doctor says AI is off" "$($DJ doctor 2>&1)" "AI is off"
$DJ config set provider mock2 >/dev/null

# ---------------------------------------------------------------- interactive shell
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

# The shell keeps working when the daemon dies.
$DJ daemon stop >/dev/null
PTY_OUT=""
send 'echo typed-while-down'
sleep 0.3
send $'\x15'
send $'print alive-$((3+3))\n'
wait_for "alive-6" 3 && ok "shell survives a dead daemon" || bad "shell survives a dead daemon" $PTY_OUT
sleep 1.5
send 'git '
sleep 1
send $'\x15'
has "shell restarts the daemon by itself" "$($DJ daemon status 2>&1)" "Running"
PTY_OUT=""
send 'docker co'
wait_for "mpose up -d" 3 && ok "suggestions work again" || bad "suggestions work again" $PTY_OUT
send $'\x15exit\n'

# zsh-autosuggestions puts all text after the cursor on the line, so our menu too.
# This small copy does the same. It can load before us or after us.
print -r -- 'autoload -Uz add-zsh-hook
_zsh_autosuggest_invoke_original_widget() { (( $# )) && zle $1 }
_zsh_autosuggest_widget_accept() { BUFFER+=$POSTDISPLAY; POSTDISPLAY=; CURSOR=$#BUFFER }
_bound_forward() { _zsh_autosuggest_widget_accept orig-forward }
_zsh_autosuggest_start() {
  [[ $widgets[forward-char] == user:_bound_forward ]] && return
  zle -A forward-char orig-forward
  zle -N forward-char _bound_forward
}
add-zsh-hook precmd _zsh_autosuggest_start' > $T/zsh-autosuggestions.zsh
print -r -- "save_line() { print -r -- \"\$BUFFER\" > $T/line }
zle -N save_line; bindkey '^X^B' save_line" > $T/save_line.zsh
dj_line='eval "$(djehuty init zsh)"'
for order in before after; do
  zpty -d sh
  rm -f $T/line
  zpty -b sh "TERM=xterm-256color zsh -f -i"
  if [[ $order == before ]]; then
    send "PS1='P> '; . $T/save_line.zsh; . $T/zsh-autosuggestions.zsh; $dj_line; print loaded-\$((1+1))"$'\n'
  else
    send "PS1='P> '; . $T/save_line.zsh; $dj_line; . $T/zsh-autosuggestions.zsh; print loaded-\$((1+1))"$'\n'
  fi
  PTY_OUT=""
  wait_for "loaded-2" 5
  PTY_OUT=""
  send 'git st'
  # No menu means no file, and then the test fails.
  wait_for "Show the working tree status" 3 && send $'\e[C\x18\x02'
  line=""
  for i in {1..20}; do [[ -s $T/line ]] && { line=$(<$T/line); break }; sleep 0.1; done
  [[ $line == "git st"* && $line != *$'\n'* ]] && ok "the menu stays off the line, zsh-autosuggestions loaded $order us" || bad "the menu stays off the line, zsh-autosuggestions loaded $order us" $line
  send $'\x15exit\n'
done

# Ctrl-C must clear the grey text and the menu, also when something else has a trap for it.
# "theme" sets its trap again on every prompt, like some prompt themes do.
print -r -- "save_post() { print -r -- \"\$POSTDISPLAY\" > $T/post }
zle -N save_post; bindkey '^X^P' save_post
on_int() { print handler-ran }
theme_precmd() { trap 'on_int; return 130' INT }" > $T/int.zsh
for kind in none theme code; do
  case $kind in
    none) set_trap=: ;;
    theme) set_trap='add-zsh-hook precmd theme_precmd' ;;
    code) set_trap="trap 'print handler-ran; return 130' INT" ;;
  esac
  zpty -d sh
  rm -f $T/post
  zpty -b sh "TERM=xterm-256color zsh -f -i"
  PTY_OUT=""
  send "PS1='P> '; . $T/int.zsh; $dj_line; $set_trap; print loaded-\$((1+1))"$'\n'
  wait_for "loaded-2" 5
  PTY_OUT=""
  send 'git st'
  wait_for "Show the working tree status" 3 && send $'\x18\x10'
  sleep 0.3
  shown="" left=""
  [[ -s $T/post ]] && shown=$(<$T/post)
  rm -f $T/post
  PTY_OUT=""
  send $'\x03'
  # A Mac shell waits until its output is read. Then give the daemon time to answer.
  wait_for "P> " 2
  sleep 0.5
  send $'\x18\x10'
  sleep 0.3
  [[ -s $T/post ]] && left=$(<$T/post)
  # The new line can have its own grey text, but not the old one.
  [[ $shown == *$'\n'* && -s $T/post && $left != "${shown%%$'\n'*}"* ]] && ok "Ctrl-C clears the menu, other trap: $kind" || bad "Ctrl-C clears the menu, other trap: $kind" "before: $shown after: $left"
  [[ $kind == none ]] || has "the other Ctrl-C trap still runs: $kind" $PTY_OUT "handler-ran"
  send $'\x15exit\n'
done

# Ctrl-R and Alt-N write the same line again, and then zsh loses the colors of our text.
# "look" saves what's after the cursor: nothing, plain text or text with colors.
print -r -- "look() {
  local -a last=(\${=region_highlight[-1]})
  if [[ -z \$POSTDISPLAY ]]; then print nothing; elif (( last[2] > \$#BUFFER )); then print colors; else print plain; fi > $T/look
}
zle -N look; bindkey '^X^P' look" > $T/look.zsh
# looks: press the key of "look" and wait for its file.
looks() {
  rm -f $T/look
  send $'\x18\x10'
  REPLY=""
  for i in {1..20}; do [[ -s $T/look ]] && { REPLY=$(<$T/look); break }; sleep 0.1; done
}
zpty -d sh
zpty -b sh "TERM=xterm-256color zsh -f -i"
PTY_OUT=""
send "PS1='P> '; . $T/look.zsh; $dj_line; print loaded-\$((1+1))"$'\n'
wait_for "loaded-2" 5
PTY_OUT=""
send 'git st'
wait_for "Show the working tree status" 3
looks; [[ $REPLY == colors ]] && ok "the menu has colors" || bad "the menu has colors" $REPLY
send $'\x1bn'
wait_for "nothing-to-wait-for" 0.5
looks; [[ $REPLY == colors ]] && ok "the menu keeps its colors after Alt-N" || bad "the menu keeps its colors after Alt-N" $REPLY
PTY_OUT=""
send $'\x12'
wait_for "bck-i-search" 2
# This key also ends the search.
looks; [[ $REPLY == nothing ]] && ok "no menu while Ctrl-R is open" || bad "no menu while Ctrl-R is open" $REPLY
wait_for "Show the working tree status" 3
looks; [[ $REPLY == colors ]] && ok "the menu is back after Ctrl-R" || bad "the menu is back after Ctrl-R" $REPLY
# Ctrl-G cancels the search: the old line is back, and no model is asked.
PTY_OUT=""
send $'\x12loaded'
wait_for "bck-i-search: loaded" 2
PTY_OUT=""
send $'\x07'
wait_for "Show the working tree status" 3
hasnt "Ctrl-G in a search does not ask the model" $PTY_OUT "djehuty: "
looks; [[ $REPLY == colors ]] && ok "Ctrl-G in a search brings the line back" || bad "Ctrl-G in a search brings the line back" $REPLY
PTY_OUT=""
send $'\x07'
wait_for "djehuty: " 3 && ok "Ctrl-G still asks the model outside a search" || bad "Ctrl-G still asks the model outside a search" $PTY_OUT
send $'\x15exit\n'

# A terminal with only 8 colors gets a menu with colors too. Your own small numbers stay.
for own in "" 2; do
  zpty -d sh
  zpty -b sh "TERM=screen DJEHUTY_MENU_BG=$own zsh -f -i"
  PTY_OUT=""
  send "PS1='P> '; $dj_line; print loaded-\$((1+1))"$'\n'
  wait_for "loaded-2" 5
  PTY_OUT=""
  send 'git st'
  wait_for "Show the working tree status" 3
  has "a terminal with 8 colors shows the menu color ${own:-4}" $PTY_OUT $'\e[4'${own:-4}m
  [[ -n $own ]] || has "a terminal with 8 colors shows the color of the grey text" $PTY_OUT $'\e[36m'
  send $'\x15exit\n'
done

# ---------------------------------------------------------------- setup wizard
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
out=$(zsh -f -i $T/inject.zsh ${PLUGIN:-$ROOT/shell/djehuty.zsh} $T 2>&1 </dev/null)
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
  # Wide letters: all rows of the box have the same width.
  _dj_clear_all; _DJ_SEQ=9; BUFFER='cat '; CURSOR=4
  exec {fd}<<<$'s\t9\t\t\t\t0\tf\t日本語のファイル.txt\t\tfile\tf\tplain.txt\t\tfile'
  _dj_on_data $fd
  rows=("${(@f)POSTDISPLAY}")
  (( $#rows == 3 && ${(m)#rows[2]} == ${(m)#rows[3]} )) && print box-even || print "box-uneven ${(m)#rows[2]} ${(m)#rows[3]}"
}
check
EOS
out=$(LC_ALL=en_US.UTF-8 zsh -f -i $T/plug.zsh ${PLUGIN:-$ROOT/shell/djehuty.zsh} $T 2>&1 </dev/null)
has "the word length from the socket is never run as code" "$out" "safe2"
has "a row with non-ASCII letters replaces the right word" "$out" "insert:[cat résumé.txt ]"
has "two answers in one read: the new one wins" "$out" $'two:[atus][s|status||a\\b\tc]'
has "an answer with one field for each row is read" "$out" $'rows:[atus][2][s|status||a\\b\tc]'
has "typing on narrows the list at once" "$out" "kept:[1][status]"
has "a folder somewhere else stays in the list by its name" "$out" "jump:[work-here/,~/far/Work-a/]"
has "odd letters do not confuse the list" "$out" "odd1:[1]"$'\n'"odd2:[1]"
has "the plugin asks for the list in the new format" "$out" "asks:[pt]"
has "the plugin says when cd can go anywhere" "$out" "asks:[ptc]"
has "the plugin says when it is not the first line of a command" "$out" "asks:[ptn]"
has "the plugin sends nothing from vared" "$out" "asks:[ptn]"$'\n'"vared-done"
has "half an answer does not block the shell" "$out" "part1:[]"
has "the rest of the answer completes it" "$out" "part2:[ -la]"
has "a late answer does not show after Ctrl-G" "$out" "late:[ls -la][]"
has "wide letters keep the list box even" "$out" "box-even"

# The plugin and the binary must use the same socket path.
# There's no djehuty in PATH here, so sourcing the plugin starts nothing.
out=$(XDG_STATE_HOME=rel/st DJEHUTY_SOCKET=rel.sock PATH=/usr/bin:/bin zsh -f -i -c "source ${PLUGIN:-$ROOT/shell/djehuty.zsh} 2>/dev/null; print -r -- \$_DJ_SOCK" 2>/dev/null </dev/null)
[[ $out == $HOME/.local/state/djehuty/daemon.sock ]] && ok "a socket path that is not a full path is ignored" || bad "a socket path that is not a full path is ignored" $out

# ---------------------------------------------------------------- bash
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
  has "the model is asked for a bash command" "$(tail -1 $T/requests.log)" "one shell command for bash"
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

# ---------------------------------------------------------------- protocol abuse
print "robustness"
if zsocket $XDG_STATE_HOME/djehuty/daemon.sock; then
  fd=$REPLY
  print -r -u $fd -- $'garbage\twith\ttabs'
  print -r -u $fd -- ""
  print -r -u $fd -- $'s\tnot-a-number\t/tmp\tgit st'
  print -r -u $fd -- $'s\t9\t/tmp\tgit st'
  IFS= read -r -t 2 -u $fd line
  has "daemon ignores bad lines and answers the good one" $line $'s\t9\tatus'
  # Three key presses at once: only the newest gets an answer.
  print -r -u $fd -- $'s\t21\t/tmp\tgit s\ns\t22\t/tmp\tgit st\ns\t23\t/tmp\tgit sta'
  # A late model answer for the line before can come first, so skip it.
  while IFS= read -r -t 2 -u $fd line && [[ $line != $'s\t2'* ]]; do :; done
  has "lines typed over are skipped" $line $'s\t23\ttus'
  # A huge line must not crash it. The daemon hangs up on us, so ignore SIGPIPE.
  trap '' PIPE
  print -r -u $fd -- "s"$'\t'"1"$'\t'"/tmp"$'\t'"${(l:200000::x:)}" 2>/dev/null
  exec {fd}>&-
fi
sleep 0.3
has "daemon is alive after abuse" "$($DJ daemon status 2>&1)" "Running"

$DJ daemon stop >/dev/null
out=$($DJ daemon status 2>&1); (( $? == 1 )) && ok "daemon stops on request" || bad "daemon stops on request" $out
[[ ! -e $XDG_STATE_HOME/djehuty/daemon.sock ]] && ok "socket is removed on stop" || bad "socket is removed on stop"

print
print "passed: $PASSED   failed: $FAILED   (files: $T)"
(( FAILED == 0 ))
