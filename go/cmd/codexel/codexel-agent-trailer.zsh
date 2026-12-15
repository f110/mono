#!/bin/zsh
# installed by codexel setup; reinstalling overwrites this file.
#
# Hook of the Bash tool of Claude Code and pi. Adds the Agent and Agent-Session trailers by `jj-trailer --agent-session`
# to the commits whose description is changed by the command. The input is the JSON of the hook of Claude Code, and the
# extension of pi gives tool_use_id and cwd in the same form.
#   pre:  records the latest operation of the repository of cwd
#   post: runs jj-trailer for the commits which are not visible at the recorded operation and whose description differs
#         from the one at the recorded operation

(( $+commands[jq] && $+commands[jj] && $+commands[jj-trailer] )) || exit 0
input=$(cat)
tool_use_id=$(jq -r .tool_use_id <<<"$input")
state=${TMPDIR:-/tmp}/codexel-agent-trailer
case $1 in
pre)
  cwd=$(jq -r .cwd <<<"$input")
  op=$(cd "$cwd" 2>/dev/null && jj --ignore-working-copy op log --no-graph -n 1 -T 'id.short(16)' 2>/dev/null) || exit 0
  mkdir -p $state && print -r -- "$op $cwd" > $state/$tool_use_id
  ;;
post)
  [[ -f $state/$tool_use_id ]] || exit 0
  read -r op cwd < $state/$tool_use_id
  rm -f $state/$tool_use_id
  cd "$cwd" 2>/dev/null || exit 0
  jj --ignore-working-copy log --no-graph -r "(mutable() & ~description(exact:\"\")) ~ at_operation($op, all())" \
    -T 'change_id ++ "\t" ++ json(description) ++ "\n"' 2>/dev/null |
  while IFS=$'\t' read -r cid desc; do
    old=$(jj --ignore-working-copy --at-op "$op" log --no-graph -r "present(change_id($cid))" -T 'json(description) ++ "\n"' 2>/dev/null)
    [[ "$old" == "$desc" ]] && continue
    jj-trailer --agent-session -r "change_id($cid)" </dev/null >/dev/null 2>&1
  done
  ;;
esac
exit 0
