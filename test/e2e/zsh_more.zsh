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

