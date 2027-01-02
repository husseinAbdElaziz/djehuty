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
# The program has its own group, so the terminal doesn't send it Ctrl-C. djehuty does.
$DJ config set providers.fake.command "cat >/dev/null; echo up > $T/slow-up; sleep 9731 | cat" >/dev/null
zpty -b cc "TERM=xterm-256color zsh -f -i"
zpty -w -n cc $'djehuty ask hello\n'
# Read what the shell prints, or it waits for us and never runs the line.
drain() { local chunk; while zpty -r -t cc chunk 2>/dev/null; do :; done }
for i in {1..100}; do drain; [[ -e $T/slow-up ]] && break; sleep 0.1; done
zpty -w -n cc $'\x03'
for i in {1..50}; do drain; pgrep -f 'sleep 9731' >/dev/null || break; sleep 0.1; done
if [[ ! -e $T/slow-up ]]; then
  bad "Ctrl-C stops a program that is the model" "the program didn't start"
elif pgrep -f 'sleep 9731' >/dev/null; then
  bad "Ctrl-C stops a program that is the model" "it still runs"
  pkill -f 'sleep 9731'
else
  ok "Ctrl-C stops a program that is the model"
fi
zpty -d cc

print "no model"
$DJ config set provider none >/dev/null
out=$($DJ ask hello 2>&1 </dev/null); rc=$?
has "without a model, ask says how to add one" $out "djehuty init"
(( rc == 1 )) && ok "without a model, ask exits 1" || bad "without a model, ask exits 1" $rc
has "doctor says AI is off" "$($DJ doctor 2>&1)" "AI is off"
$DJ config set provider mock2 >/dev/null

