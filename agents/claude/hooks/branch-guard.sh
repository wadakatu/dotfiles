#!/bin/sh
# branch-guard: PreToolUse(Bash) hook for Claude Code and Codex.
#
# Blocks `git commit` / `git push` while HEAD is on a protected branch,
# pushes that explicitly target a protected branch from anywhere, and
# `git commit` / `git switch` / `git checkout <branch>` in the main checkout
# of a repository other than the session's own (that is where a person works).
# Guards only agent-driven Bash commands; manual git in a terminal is
# unaffected. Exit 2 = block (stderr goes back to the agent), exit 0 = allow.
# Both agents send tool_input.command and cwd. Claude Code also sets
# CLAUDE_PROJECT_DIR (the session's root); Codex has no such variable and its
# cwd is the session's working directory, so it is the root there
# (https://code.claude.com/docs/en/hooks, https://learn.chatgpt.com/docs/hooks).
#
# Register in ~/.claude/settings.json:
#   "PreToolUse": [{ "matcher": "Bash", "hooks": [
#     { "type": "command", "command": "/Users/wadakatu/.claude/hooks/branch-guard.sh" } ] }]
# Codex gets it from /etc/codex/hooks.json, which modules/codex.nix generates.

PROTECTED="main master dev"

input=$(cat)

# Extract the Bash command from the hook payload. jq is accurate; the raw
# fallback over-matches (payload noise) but only costs a false block.
if command -v jq >/dev/null 2>&1; then
  cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
  payload_cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
  scratch=$(printf '%s' "$input" | jq -r '.scratchpad_dir // empty')
  # Only Codex sends turn_id. A Codex started from a Claude session inherits
  # CLAUDE_PROJECT_DIR, which is not Codex's root.
  codex=$(printf '%s' "$input" | jq -r 'has("turn_id")')
else
  cmd=$input
  payload_cwd=""
  scratch=""
  codex=false
fi

# Bodies of quoted heredocs that only feed text to cat/tee (`cat > f <<'EOF'`,
# `-m "$(cat <<'EOF' ...)"`) are data, not commands: drop them so a file or a
# message that mentions `git commit` is not read as one. Kept: unquoted
# delimiters (the shell runs `$(...)` in the body), a body whose terminator
# never comes, and any command that could run the text (a shell, eval, an
# interpreter, chmod for a script written and then run).
stripped=$(printf '%s\n' "$cmd" | awk -v sq="'" '
  end != "" {
    buf = buf $0 "\n"
    t = $0; if (tabs) sub(/^\t+/, "", t)
    if (t == end) { end = ""; buf = "" }
    next
  }
  { print }
  index($0, "<<") && !index($0, "<<<") {
    s = $0
    if (gsub(/<</, "", s) != 1) next
    if (!match($0, "(^|[^[:alnum:]_./-])(cat|tee)([[:space:]][^;&|<()`$]*)?<<-?[[:space:]]*(\"[^\"]+\"|" sq "[^" sq "]+" sq ")")) next
    d = substr($0, RSTART, RLENGTH)
    sub(/.*<</, "", d)
    tabs = substr(d, 1, 1) == "-"
    sub(/^-?[[:space:]]*/, "", d)
    end = substr(d, 2, length(d) - 2)
  }
  END { printf "%s", buf }')
printf '%s' "$stripped" \
  | grep -Eq '(^|[^[:alnum:]_.-])(sh|bash|zsh|dash|ksh|fish|eval|source|exec|xargs|chmod|python[0-9.]*|perl|ruby|node|osascript)([^[:alnum:]_./-]|$)|(^|[;&|(`[:space:]])\.[[:space:]]' \
  || cmd=$stripped

# Match on the command with git's global options removed, so that
# `git -C repo push`, `git -c k=v commit` and `git --no-pager push` are
# checked like `git push` / `git commit`.
# ponytail: values are split on whitespace, so a quoted value with spaces
# (`git -c "k=a b" commit`) still slips through; parse argv if that shows up.
norm=$(printf '%s' "$cmd" \
  | sed -E 's/git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?))+/git/g')

case $norm in
  *"git commit"*|*"git push"*|*"git switch"*|*"git checkout"*) ;;
  *) exit 0 ;;
esac

# Which repository does this command actually act on? CLAUDE_PROJECT_DIR is
# only the session's root, and some projects keep sibling checkouts nested
# inside an outer repository. Judging those by the outer repo's HEAD blocks
# every commit in a sub-repo whenever the outer one sits on master.
#
# Order: an explicit `git -C <dir>` beats a leading `cd` (below), which beats
# the session cwd, which beats the project dir. A relative -C path is resolved
# against the cwd git itself would use, so they stay consistent.
dir=${CLAUDE_PROJECT_DIR:-$PWD}
[ -n "$payload_cwd" ] && [ -d "$payload_cwd" ] && dir=$payload_cwd
cwd0=$dir
root=${CLAUDE_PROJECT_DIR:-$cwd0}
[ "$codex" = true ] && root=$cwd0

# One cd form is followed, because agents write it for sibling repos:
# `cd /abs/path && ...` at the very start, with nothing before the first
# commit/push that could run elsewhere (subshell, pipe, `;`, `||`, newline),
# and nowhere a `&` (it backgrounds the cd), another cd, or a command that
# moves HEAD (checkout/switch/branch). The "nowhere" part reads the raw
# command, since $norm swallows option values like `-c k=v&`. Anything else
# keeps the cwd, since reading shell loosely would let currently blocked
# commands through.
# ponytail: a deny list, so env -C, GIT_DIR=... and the like still retarget
# git unseen; add them here if they show up.
cd_dir=$(printf '%s\n' "$cmd" | head -n1 \
  | sed -nE "s/^[[:space:]]*cd[[:space:]]+(\"[^\"]*\"|'[^']*'|[^[:space:]\"']+)[[:space:]]*&&.*/\1/p" \
  | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
case $cd_dir in
  /*[!-[:alnum:]._/@+,:=\ ]*|"") ;;
  /*)
    rest=${norm#*&&}
    pre=${rest%%git commit*}
    p=${rest%%git push*}
    [ ${#p} -lt ${#pre} ] && pre=$p
    case $pre in *'
'*) ;;
    *)
      printf '%s' "$pre" | grep -Eq '[;|()`]' \
        || printf '%s' "${cmd#*&&}" | grep -Eq '(^|[^&>])&([^&>]|$)|(^|[^[:alnum:]_./-])(cd|pushd|popd|switch|checkout|branch)([^[:alnum:]_./-]|$)' \
        || { [ -d "$cd_dir" ] && dir=$cd_dir; }
      ;;
    esac
    ;;
esac

target=$(printf '%s' "$cmd" \
  | sed -nE 's/.*git([[:space:]]+(-c[[:space:]]+[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?))*[[:space:]]+-C[[:space:]]+([^[:space:]]+).*/\4/p' \
  | head -n1 \
  | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")
if [ -n "$target" ]; then
  case $target in
    /*) dir=$target ;;
    *)  dir="$dir/$target" ;;
  esac
fi

# Per-repo opt-out for repos that deliberately ship straight to main
# (e.g. a solo, experimental tool): `git config branchguard.allowProtected true`.
# Lives in the repo's own .git/config, so its worktrees share it. Checked per
# git call below and for $dir after that.

# Main checkouts of other repositories: list the git calls the shell would
# actually run (quoted text and comments are not calls), with the directory
# each runs in (following `cd` and `-C`), as "dir<TAB>commit|switch|checkout<TAB>ref".
# "?" marks a directory that can't be known without running the shell.
# ponytail: $(...) inside double quotes and `( )` subshell scope are not
# followed; parse them if agents start committing that way.
calls=$(printf '%s\n' "$cmd" | awk -v sq="'" -v base="$cwd0" -v home="$HOME" '
  function flushw() { if (inw) { W[nw++] = w; w = ""; inw = 0 } }
  function join(b, p) {
    if (b == "?" || p ~ /[$`*?]/) return "?"
    if (p == "~") return home
    if (substr(p, 1, 2) == "~/") return home substr(p, 2)
    if (substr(p, 1, 1) == "/") return p
    return b "/" p
  }
  function endcmd(   i, j, n, A, d, kind, ref) {
    flushw()
    n = 0
    for (i = 0; i < nw; i++) {
      if (W[i] ~ /^[0-9]*[<>]/) { if (W[i] ~ /^[0-9]*[<>]+&?$/) i++; continue }
      A[n++] = W[i]
    }
    nw = 0
    i = 0
    while (i < n && (A[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || A[i] ~ /^(command|exec|time|nohup|env|sudo|then|do|else|if|while|until|!|\{)$/)) i++
    if (i >= n) return
    if (A[i] == "cd") {
      if (i + 1 >= n) base = home
      else if (A[i + 1] == "-") base = "?"
      else base = join(base, A[i + 1])
      return
    }
    if (A[i] !~ /(^|\/)git$/) return
    d = base
    for (i++; i < n && A[i] ~ /^-/; i++) {
      if (A[i] == "-C") d = join(d, A[++i])
      else if (A[i] ~ /^(--git-dir|--work-tree)$/) { d = "?"; i++ }
      else if (A[i] ~ /^(-c|--namespace|--config-env)$/) i++
      else if (A[i] ~ /^--(git-dir|work-tree)=/) d = "?"
    }
    if (i >= n) return
    kind = A[i]; ref = ""
    if (kind == "checkout") {
      for (j = i + 1; j < n; j++) {
        if (A[j] == "--") { if (j + 1 < n) return; break }
        if (A[j] ~ /^(-|-b|-B|--orphan|--detach)$/) { kind = "switch"; break }
        if (ref == "" && A[j] !~ /^-/) ref = A[j]
      }
      if (kind == "checkout" && ref == "") return
    } else if (kind != "commit" && kind != "switch") return
    print d "\t" kind "\t" ref
  }
  { s = s $0 "\n" }
  END {
    L = length(s)
    for (k = 1; k <= L; k++) {
      c = substr(s, k, 1)
      if (q == sq) { if (c == sq) q = ""; else w = w c; continue }
      if (q == "\"") {
        if (c == "\\") { c2 = substr(s, ++k, 1); if (c2 ~ /[$`"\\]/) w = w c2; else if (c2 != "\n") w = w c c2 }
        else if (c == "\"") q = ""
        else w = w c
        continue
      }
      if (c == "\\") { c2 = substr(s, ++k, 1); if (c2 != "\n") { w = w c2; inw = 1 }; continue }
      if (c == sq || c == "\"") { q = c; inw = 1; continue }
      if (c == "#" && !inw) { while (k < L && substr(s, k + 1, 1) != "\n") k++; continue }
      if (c == " " || c == "\t") { flushw(); continue }
      if (c == "$" && substr(s, k + 1, 1) == "(") { endcmd(); k++; continue }
      if (index(";&|()`\n", c)) { endcmd(); continue }
      w = w c; inw = 1
    }
    endcmd()
  }')

root_top=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)
tab=$(printf '\t')
while IFS=$tab read -r gdir kind ref; do
  case $gdir in ""|*"?"*) continue ;; esac
  [ -d "$gdir" ] || continue
  [ "$(git -C "$gdir" config --bool branchguard.allowProtected 2>/dev/null)" = true ] && continue
  # Main checkout: its git dir is the common one (a linked worktree's isn't).
  gd=$(git -C "$gdir" rev-parse --absolute-git-dir 2>/dev/null) || continue
  [ "$gd" = "$(git -C "$gdir" rev-parse --path-format=absolute --git-common-dir)" ] || continue
  top=$(git -C "$gdir" rev-parse --show-toplevel 2>/dev/null) || continue
  [ "$top" = "$root_top" ] && continue
  # `git checkout <path>` restores files; only a ref (local, or a remote one
  # it would create a branch from) moves HEAD.
  if [ "$kind" = checkout ] \
    && ! git -C "$gdir" rev-parse -q --verify "$ref^{commit}" >/dev/null \
    && [ -z "$(git -C "$gdir" for-each-ref --count=1 "refs/remotes/*/$ref")" ]; then
    continue
  fi
  def=$(git -C "$top" symbolic-ref -q --short refs/remotes/origin/HEAD) || def="origin/<default>"
  echo "branch-guard: $top is the main checkout of another repository (session root: ${root_top:-$root})." >&2
  echo "A person works in that checkout; a commit or branch switch there changes their tree under them." >&2
  echo "Work in an isolated worktree instead, then run git -C <that path> ...:" >&2
  echo "  git -C $top worktree add ${scratch:-<scratchpad>}/wt/<name> -b <branch> $def" >&2
  exit 2
done <<EOF
$calls
EOF

case $norm in
  *"git commit"*|*"git push"*) ;;
  *) exit 0 ;;
esac
[ "$(git -C "$dir" config --bool branchguard.allowProtected 2>/dev/null)" = true ] && exit 0

# Detached HEAD (or not a repo) has no branch to protect, but an explicit push
# to a protected ref must still be checked below, so don't exit early.
branch=$(git -C "$dir" symbolic-ref --short -q HEAD) || branch=""

for p in $PROTECTED; do
  if [ "$branch" = "$p" ]; then
    echo "branch-guard: HEAD is on protected branch '$branch' ($dir)." >&2
    echo "Create a feature branch first (e.g. git switch -c feature/<topic>) and retry." >&2
    echo "This hook does not follow cd (only a leading 'cd /abs/path && ...'). For another repository, use git -C <absolute path> instead." >&2
    exit 2
  fi
  case $norm in
  *"git push"*)
    # Catch pushes naming a protected ref: `git push origin main`,
    # `git push origin HEAD:dev`, `git push origin feature:main`,
    # `git push origin HEAD:refs/heads/dev`.
    if printf '%s' "$norm" | grep -Eq "git push[^&|;]*([[:space:]]|:)(refs/heads/)?${p}([[:space:]]|:|\$)"; then
      echo "branch-guard: this push explicitly targets protected branch '$p'. Open a PR instead." >&2
      exit 2
    fi
    ;;
  esac
done

exit 0
