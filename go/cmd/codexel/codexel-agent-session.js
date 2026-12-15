// installed by codexel setup; reinstalling overwrites this file.
//
// Plugin of opencode. Exports the session ID as OPENCODE_SESSION_ID to the shell commands run by the agent so that
// jj-trailer --agent-session adds the Agent and Agent-Session trailers.

export const CodexelAgentSession = async () => ({
  "shell.env": async (input, output) => {
    if (input.sessionID) {
      output.env.OPENCODE_SESSION_ID = input.sessionID
    }
  },
})
