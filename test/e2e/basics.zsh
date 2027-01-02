print "basics"
has "version" "$($DJ version)" "djehuty "
has "help lists commands" "$($DJ help)" "djehuty doctor"
out=$($DJ nope 2>&1); (( $? == 1 )) && ok "unknown command fails" || bad "unknown command fails" $out
has "init zsh prints the plugin" "$($DJ init zsh)" "_dj_on_redraw"
$DJ version >&- 2>$T/closed.err; rc=$?
[[ $rc == 1 && "$(<$T/closed.err)" == *"can't write the output"* ]] && ok "output that can not be written is an error" || bad "output that can not be written is an error" "rc=$rc $(<$T/closed.err)"
zsh -n =($DJ init zsh) && ok "plugin has valid zsh syntax" || bad "plugin has valid zsh syntax"
# Errors are hidden, like in the line that setup adds to the start file.
out=$(zsh -fic 'ZSH_VERSION=5.8.1; eval "$(djehuty init zsh)" 2>/dev/null; print loaded=${+_DJ_LOADED}' 2>&1 </dev/null)
has "an old zsh is told what the plugin needs" "$out" "needs zsh 5.9 or newer. This is zsh 5.8.1."
# The line after the plugin still runs, like the rest of a start file.
has "an old zsh skips the plugin, not what comes after it" "$out" "loaded=0"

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

