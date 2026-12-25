#!/bin/zsh
# Speed check. Usage: zsh test/bench.zsh <path-to-djehuty>
# Best run on a release build: zig build bench -Doptimize=fast
# Limits: a suggestion must take under 10 ms (p99), loading the plugin under 5 ms.
# The plugin is loaded the way "djehuty init" sets it up: from the saved copy.

emulate -L zsh
zmodload zsh/datetime

DJ=${1:A}
[[ -x $DJ ]] || { print "usage: zsh test/bench.zsh <path-to-djehuty>"; exit 2 }

T=$(mktemp -d /tmp/dj-bench.XXXXXX)
export HOME=$T/home XDG_CONFIG_HOME=$T/cfg XDG_STATE_HOME=$T/st HISTFILE=$T/hist ZDOTDIR=$T/home
export PATH=${DJ:h}:$PATH
unset DJEHUTY_SOCKET
mkdir -p $HOME
trap '$DJ daemon stop >/dev/null 2>&1' EXIT

# A big history: 20000 different commands. Most start like many others, as in real life.
for i in {1..20000}; do
  case $(( i % 8 )) in
    0) print -r -- ": 17000$i:0;git commit -m \"change number $i\"" ;;
    1) print -r -- ": 17000$i:0;git checkout feature/branch-$i" ;;
    2) print -r -- ": 17000$i:0;docker run --rm -it image-$i sh" ;;
    3) print -r -- ": 17000$i:0;kubectl get pods -n namespace-$i" ;;
    4) print -r -- ": 17000$i:0;npm run script-$i" ;;
    5) print -r -- ": 17000$i:0;cd /some/path/$i" ;;
    6) print -r -- ": 17000$i:0;cat src/file-$i.txt" ;;
    7) print -r -- ": 17000$i:0;command-$i --flag value-$i /some/path/$i" ;;
  esac
done > $HISTFILE
print -r -- ": 1800000000:0;git status" >> $HISTFILE

$DJ daemon start || { print "daemon did not start"; exit 1 }

print "suggestion round trip (20000 commands in history):"
result=$($DJ daemon bench 5000)
print "  $result"
p99=${${result#*p99_us=}%% *}

print "plugin load time in an interactive zsh:"
load_ms=$(zsh -f -i -c '
  zmodload zsh/datetime
  best=999
  for n in 1 2 3 4 5; do
    unset _DJ_LOADED
    t0=$EPOCHREALTIME
    source $XDG_STATE_HOME/djehuty/plugin.zsh
    t1=$EPOCHREALTIME
    ms=$(( (t1 - t0) * 1000 ))
    (( ms < best )) && best=$ms
  done
  printf "%.2f" $best
' 2>/dev/null)
print "  best of 5: ${load_ms} ms"

fail=0
(( p99 < 10000 )) || { print "FAIL: p99 is over 10 ms"; fail=1 }
(( load_ms < 5.0 )) || { print "FAIL: plugin load is over 5 ms"; fail=1 }
(( fail == 0 )) && print "ok: both limits met"
exit $fail
