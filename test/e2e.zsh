#!/bin/zsh
# End-to-end tests: a real daemon, a real interactive zsh and bash, a fake cloud server.
# Usage: zsh test/e2e.zsh <path-to-djehuty>
# The tests are in test/e2e/. They share one daemon and one folder, so the order matters.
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

PORT=$(( 20000 + RANDOM % 20000 ))
python3 $ROOT/test/mock_server.py $PORT $T/requests.log &
MOCK_PID=$!
for i in {1..50}; do
  (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break
  sleep 0.1
done

for part in basics providers zsh zsh_more setup plugin bash robust; do
  source $ROOT/test/e2e/$part.zsh
done

print
print "passed: $PASSED   failed: $FAILED   (files: $T)"
(( FAILED == 0 ))
