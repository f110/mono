#!/bin/zsh
# installed by codexel setup; reinstalling overwrites this file.
#
# SessionStart hook of Claude Code. Labels the terminal of herdr-core with the kind and the session of the agent so that
# Codexel finds the agent by the Agent and Agent-Session trailers. The labels are updated when the session is changed by
# /clear or resume. The sessions of the subagents are ignored.

[[ -n $HC_TERMINAL_ID ]] && (( $+commands[jq] && $+commands[hc] )) || exit 0
session=$(jq -r 'select(.agent_id == null) | .session_id // empty')
[[ -n $session ]] || exit 0
hc label "$HC_TERMINAL_ID" agent_session.agent=claude "agent_session.value=$session" >/dev/null 2>&1
exit 0
