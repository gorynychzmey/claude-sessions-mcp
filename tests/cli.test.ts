import { describe, expect, it, vi } from "vitest";
import { main } from "../src/cli.js";

function io() {
  const out: string[] = [];
  const err: string[] = [];
  return { out, err, write: (s: string) => out.push(s), warn: (s: string) => err.push(s) };
}

describe("claude-sessions CLI", () => {
  it("show prints id, status and tags", async () => {
    const o = io();
    const getSession = vi.fn(async () => ({ id: "cse_1", title: "t", status: "active", tags: ["role:scheduled-task"] }));
    const code = await main(["show", "cse_1"], { api: { getSession } as never, runTask: vi.fn(), ...o } as never);
    expect(code).toBe(0);
    expect(JSON.parse(o.out.join(""))).toEqual({ id: "cse_1", title: "t", status: "active", tags: ["role:scheduled-task"] });
  });

  it("run maps the report to the exit code", async () => {
    const o = io();
    const runTask = vi.fn(async () => ({ ok: false, sessionId: "s", outcome: "timeout", detail: "slow" }));
    const code = await main(["run", "beta--ci-monitor"], { runTask, ...o } as never);
    expect(runTask).toHaveBeenCalledWith("beta", "ci-monitor");
    expect(code).toBe(1);
    expect(JSON.parse(o.out.join("")).outcome).toBe("timeout");
  });

  it("run turns a thrown setup error into exit 2 with the message on stderr", async () => {
    const o = io();
    const runTask = vi.fn(async () => { throw new Error('No running bridge named "beta"'); });
    const code = await main(["run", "beta--ci-monitor"], { runTask, ...o } as never);
    expect(code).toBe(2);
    expect(o.err.join("")).toContain("No running bridge");
  });

  it("reattach prints the report and fails only when the bridge is missing", async () => {
    const o = io();
    const reattach = vi.fn(async () => ({ instance: "beta", environmentId: "env-1", reattached: ["cse_1"], failed: [] }));
    expect(await main(["reattach", "beta"], { reattach, ...o } as never)).toBe(0);
    expect(reattach).toHaveBeenCalledWith("beta");
    expect(JSON.parse(o.out.join("")).reattached).toEqual(["cse_1"]);

    const o2 = io();
    const missing = vi.fn(async () => { throw new Error('No running bridge named "beta"'); });
    expect(await main(["reattach", "beta"], { reattach: missing, ...o2 } as never)).toBe(1);
    expect(o2.err.join("")).toContain("No running bridge");
  });

  it("dispatch passes the prompt from stdin and prints the session", async () => {
    const o = io();
    const dispatch = vi.fn(async () => ({ session_id: "cse_1", instance: "alpha", title: "t" }));
    const readStdin = vi.fn(async () => "do it");
    expect(await main(["dispatch", "alpha", "t"], { dispatch, readStdin, ...o } as never)).toBe(0);
    expect(dispatch).toHaveBeenCalledWith("alpha", "t", "do it");
    expect(JSON.parse(o.out.join("")).session_id).toBe("cse_1");
    expect(await main(["dispatch", "alpha"], { dispatch, readStdin, ...io() } as never)).toBe(1);
  });

  it("rejects an unknown command", async () => {
    const o = io();
    expect(await main(["frobnicate"], { ...o } as never)).toBe(2);
  });
});
