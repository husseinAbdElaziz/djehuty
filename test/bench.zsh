#!/bin/zsh
# Speed check. Usage: zsh test/bench.zsh <path-to-djehuty>
# Best run on a release build: zig build bench -Doptimize=fast
# Limits: a suggestion must take under 10 ms (p99), loading the plugin under 5 ms.
# The plugin is loaded the way "djehuty init" sets it up: from the saved copy.
# bash, when there is one from 5.0 on: loading its plugin under 5 ms,
# and what it does before each prompt under 2 ms.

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

# bash starts a program after each command, zsh does not. So bash has its own limits.
# The clock is new in bash 5.0. An older bash is not timed.
if bash -c '(( BASH_VERSINFO[0] >= 5 ))' 2>/dev/null; then
  print "bash: plugin load, and the work before each prompt:"
  # Both in microseconds. Each prompt comes after a new command, so each one tells the daemon.
  bash_us=($(HISTFILE=$T/bash_hist bash --noprofile --norc -i -c '
    best=999999
    for n in 1 2 3 4 5; do
      unset _DJ_LOADED
      t0=${EPOCHREALTIME/[.,]/}
      source $XDG_STATE_HOME/djehuty/plugin.bash
      t1=${EPOCHREALTIME/[.,]/}
      (( t1 - t0 < best )) && best=$(( t1 - t0 ))
    done
    PROMPT_COMMAND=
    t0=${EPOCHREALTIME/[.,]/}
    for n in {1..200}; do
      history -s "bench command $n"
      _DJ_RAN=1
      _dj_precmd
    done
    t1=${EPOCHREALTIME/[.,]/}
    echo $best $(( (t1 - t0) / 200 ))
  ' 2>/dev/null))
  if (( $#bash_us == 2 )); then
    printf "  load, best of 5: %.2f ms   before a prompt, average of 200: %.2f ms\n" $(( bash_us[1] / 1000.0 )) $(( bash_us[2] / 1000.0 ))
    (( bash_us[1] < 5000 )) || { print "FAIL: bash plugin load is over 5 ms"; fail=1 }
    (( bash_us[2] < 2000 )) || { print "FAIL: bash takes over 2 ms before a prompt"; fail=1 }
  else
    print "FAIL: the bash plugin did not load"; fail=1
  fi
else
  print "bash: not timed (no bash from 5.0 on here)"
fi

(( fail == 0 )) && print "ok: all limits met"
exit $fail
