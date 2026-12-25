// sbar-agent-activity-v1. Requires pi 1.4.0 lifecycle and UI prompt events.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { createConnection } from "node:net";
import { randomUUID } from "node:crypto";

export default function (pi: ExtensionAPI) {
  const socketPath = __SOCKET__;
  let run = randomUUID(), sequence = 0, session = "", project = "";
  let state = "idle", outcome = "completed", timer: ReturnType<typeof setInterval> | undefined;
  let queue = Promise.resolve();
  function request(arguments_: string[], value?: unknown): Promise<any> {
    return new Promise((resolve, reject) => {
      const socket = createConnection(socketPath);
      let data = "";
      socket.setTimeout(500, () => socket.destroy(new Error("sbar timeout")));
      socket.on("error", reject);
      socket.on("close", () => { if (!data.includes("\n")) reject(new Error("sbar closed without acknowledgement")); });
      socket.on("connect", () => socket.write(JSON.stringify({ command: "agents", arguments: arguments_, value }) + "\n"));
      socket.on("data", chunk => {
        data += chunk;
        if (data.length > 4000000) socket.destroy(new Error("Oversized response"));
        if (!data.includes("\n")) return;
        socket.end();
        try { const result = JSON.parse(data.split("\n")[0]); result.ok ? resolve(result.value) : reject(new Error(result.error)); }
        catch (error) { reject(error); }
      });
    });
  }
  function publish() {
    const report: any = { version: 1, source: "pi", agent: "pi", session, run, sequence: ++sequence, state, project, identity: `pi:${session}`, heartbeatSeconds: 30 };
    queue = queue.then(async () => {
      const entries = await request(["list"]);
      const old = entries.find((entry: any) => entry.report.source === "pi" && entry.report.session === report.session);
      if (old && old.report.run !== report.run) report.replaces = old.report.run;
      await request(["report"], report);
    }).catch(() => {});
  }
  function end() {
    clearInterval(timer);
    const ended = session;
    if (ended) queue = queue.then(() => request(["dismiss", "pi", ended])).catch(() => {});
  }
  pi.on("session_start", (_event, ctx) => {
    const next = ctx.sessionManager.getSessionId();
    if (next !== session) { end(); state = "idle"; } else clearInterval(timer);
    session = next; project = ctx.cwd;
    publish(); timer = setInterval(publish, 10000); timer.unref();
  });
  pi.on("before_agent_start", () => { run = randomUUID(); state = "working"; outcome = "completed"; publish(); });
  pi.on("turn_end", event => { outcome = event.outcome; });
  pi.on("agent_settled", event => { state = event.aborted ? "interrupted" : outcome === "error" ? "failed" : "idle"; publish(); });
  pi.on("ui_prompt_start", () => { state = "needsInput"; publish(); });
  pi.on("ui_prompt_end", (_event, ctx) => { state = ctx.isIdle() ? "idle" : "working"; publish(); });
  pi.on("session_shutdown", () => { end(); });
}
