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

