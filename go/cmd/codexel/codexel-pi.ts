// installed by codexel setup; reinstalling overwrites this file.
//
// Extension of pi. Labels the terminal of herdr-core with the kind and the session of the agent, and adds the Agent and
// Agent-Session trailers to the commits made by the bash tool by codexel-agent-trailer.zsh beside this file in the same
// way as the hooks of Claude Code. Only the interactive session labels the terminal so that pi run by the other
// programs in the same terminal doesn't overwrite the labels.
// @ts-nocheck

import { spawn } from "node:child_process";
import os from "node:os";
import path from "node:path";

const trailerScript = path.join(os.homedir(), ".pi", "agent", "extensions", "codexel", "codexel-agent-trailer.zsh");

function run(command, args, input, env) {
  return new Promise((resolve) => {
    const child = spawn(command, args, { stdio: ["pipe", "ignore", "ignore"], env: { ...process.env, ...env } });
    child.on("error", () => resolve());
    child.on("close", () => resolve());
    child.stdin.on("error", () => {});
    child.stdin.end(input);
  });
}

export default function (pi) {
  pi.on("session_start", async (_event, ctx) => {
    const terminal = process.env.HC_TERMINAL_ID;
    const session = ctx.sessionManager.getSessionId();
    if (ctx.mode !== "tui" || !terminal || !session) {
      return;
    }
    await run("hc", ["label", terminal, "agent_session.agent=pi", `agent_session.value=${session}`], "");
  });

  pi.on("tool_call", async (event, ctx) => {
    if (event.toolName !== "bash") {
      return;
    }
    await run("zsh", [trailerScript, "pre"], JSON.stringify({ tool_use_id: event.toolCallId, cwd: ctx.cwd }));
  });

  pi.on("tool_result", async (event, ctx) => {
    if (event.toolName !== "bash") {
      return;
    }
    const env = { PI_SESSION_ID: ctx.sessionManager.getSessionId() };
    await run("zsh", [trailerScript, "post"], JSON.stringify({ tool_use_id: event.toolCallId }), env);
  });
}
