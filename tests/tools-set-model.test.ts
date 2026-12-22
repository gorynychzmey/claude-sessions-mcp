import { describe, expect, it, vi } from "vitest";
import { setModel } from "../src/tools.js";
import type { ToolDeps } from "../src/tools.js";

const reply = (requestId: string, response: Record<string, unknown>) => ({
  event_type: "control_response",
  payload: { type: "control_response", response: { request_id: requestId, ...response } },
});

function deps(opts: {
  session?: Record<string, string>;
  replies?: (requestId: string) => unknown[][];
} = {}) {
  let requestId = "";
  let polls = 0;
  const postControlRequest = vi.fn(async (_id: string, rid: string) => { requestId = rid; });
  const listEvents = vi.fn(async () => {
    const pages = opts.replies?.(requestId) ?? [];
    return { events: pages[Math.min(polls++, pages.length - 1)] ?? [], resumeCursor: null };
  });
  const getSession = vi.fn(async (id: string) => ({
    id, status: "active", connection_status: "connected", ...opts.session,
  }));
  return {
    toolDeps: { api: { postControlRequest, listEvents, getSession } } as unknown as ToolDeps,
    postControlRequest,
  };
}
const fast = { pollMs: 1, timeoutMs: 50 };

describe("setModel", () => {
  it("sends set_model and returns the model the session confirmed", async () => {
    const { toolDeps, postControlRequest } = deps({
      replies: (rid) => [
        [reply("someone-else", { subtype: "success", response: { model: "claude-haiku-5-5" } })],
        [reply(rid, { subtype: "success", response: { model: "claude-opus-5-6" } })],
      ],
    });
    expect(await setModel(toolDeps, { session_id: "s-1", model: "claude-opus-5-6" }, fast))
      .toEqual({ session_id: "s-1", model: "claude-opus-5-6" });
    expect(postControlRequest).toHaveBeenCalledWith(
      "s-1", expect.any(String), { subtype: "set_model", model: "claude-opus-5-6" });
  });

  it("reports the reason when the session refuses", async () => {
    const { toolDeps } = deps({ replies: (rid) => [[reply(rid, { subtype: "error", error: "unknown model" })]] });
    await expect(setModel(toolDeps, { session_id: "s-1", model: "nope" }, fast)).rejects.toThrow(/unknown model/);
  });

  it("does not claim success when no confirmation arrives", async () => {
    const { toolDeps } = deps();
    await expect(setModel(toolDeps, { session_id: "s-1", model: "claude-opus-5-6" }, fast))
      .rejects.toThrow(/did not confirm/);
  });

  it.each([
    ["archived", { status: "archived" }],
    ["without a worker", { connection_status: "disconnected" }],
  ])("sends nothing to a session that is %s", async (_name, session) => {
    const { toolDeps, postControlRequest } = deps({ session });
    await expect(setModel(toolDeps, { session_id: "s-1", model: "claude-opus-5-6" }, fast)).rejects.toThrow();
    expect(postControlRequest).not.toHaveBeenCalled();
  });
});
