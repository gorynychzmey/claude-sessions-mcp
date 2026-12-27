import { describe, expect, it, vi } from "vitest";
import { ApiError } from "../src/api.js";
import { reattachSessions, sendMessage } from "../src/tools.js";
import type { ToolDeps } from "../src/tools.js";

const bridge = {
  name: "alpha", cwd: "/srv/alpha", pid: 1, environmentId: "env-1",
  capacity: 8, workers: 0, spawnMode: "same-dir",
};

const session = (id: string, over: Record<string, string> = {}) => ({
  id, title: id, status: "active", status_bucket: "idle", worker_status: "idle",
  connection_status: "disconnected", environment_id: "env-1", tags: [], ...over,
});

function deps(sessions: ReturnType<typeof session>[], opts: { reconnectFails?: string[] } = {}) {
  const reconnectSession = vi.fn(async (_env: string, id: string) => {
    if (opts.reconnectFails?.includes(id)) throw new Error(`reconnect ${id} failed (400)`);
  });
  const postUserMessage = vi.fn(async () => {});
  const getSession = vi.fn(async (id: string) => sessions.find((s) => s.id === id) ?? session(id));
  const listSessions = vi.fn(async () => sessions);
  const toolDeps = {
    api: { reconnectSession, postUserMessage, getSession, listSessions },
    discovery: {}, maxSpawned: 6,
    discover: async () => [bridge],
  } as unknown as ToolDeps;
  return { toolDeps, reconnectSession, postUserMessage, getSession };
}

describe("reattach", () => {
  it("reconnects only this bridge's active sessions that have no worker attached", async () => {
    const { toolDeps, reconnectSession } = deps([
      session("cse_idle"),
      session("cse_live", { connection_status: "connected" }),
      session("cse_old", { status: "archived" }),
      session("cse_other", { environment_id: "env-2" }),
    ]);

    const result = await reattachSessions(toolDeps, { instance: "alpha" });

    expect(reconnectSession).toHaveBeenCalledTimes(1);
    expect(reconnectSession).toHaveBeenCalledWith("env-1", "cse_idle");
    expect(result).toEqual({ instance: "alpha", environmentId: "env-1", reattached: ["cse_idle"], failed: [] });
  });

  it("keeps going past a session that fails and reports it", async () => {
    const { toolDeps } = deps([session("cse_a"), session("cse_b")], { reconnectFails: ["cse_a"] });

    const result = await reattachSessions(toolDeps, { instance: "alpha" });

    expect(result.reattached).toEqual(["cse_b"]);
    expect(result.failed).toEqual([{ session_id: "cse_a", error: "reconnect cse_a failed (400)" }]);
  });
});

describe("send_message", () => {
  it("delivers text and leaves a session with a worker alone", async () => {
    const { toolDeps, postUserMessage, reconnectSession } = deps([
      session("s-1", { connection_status: "connected" }),
    ]);
    expect(await sendMessage(toolDeps, { session_id: "s-1", text: "ping" }))
      .toEqual({ delivered: true, reattached: false });
    expect(postUserMessage).toHaveBeenCalledWith("s-1", "ping");
    expect(reconnectSession).not.toHaveBeenCalled();
  });

  it("wakes a detached session, since a message alone never gets it a worker", async () => {
    const { toolDeps, reconnectSession } = deps([session("s-1")]);
    expect(await sendMessage(toolDeps, { session_id: "s-1", text: "ping" }))
      .toEqual({ delivered: true, reattached: true });
    expect(reconnectSession).toHaveBeenCalledWith("env-1", "s-1");
  });

  it("does not call an accepted message undelivered when the session cannot be woken", async () => {
    const { toolDeps } = deps([session("s-1")], { reconnectFails: ["s-1"] });
    expect(await sendMessage(toolDeps, { session_id: "s-1", text: "ping" })).toEqual({
      delivered: true, reattached: false,
      note: "The message was accepted, but session s-1 has no worker and could not be woken " +
        "(reconnect s-1 failed (400)). It reads the message once it runs again; do not send it twice.",
    });
  });

  it("says a session archived since the post may never read it, and leaves it alone", async () => {
    const { toolDeps, reconnectSession } = deps([session("s-1", { status: "archived" })]);
    expect(await sendMessage(toolDeps, { session_id: "s-1", text: "ping" })).toEqual({
      delivered: true, reattached: false,
      note: "Session s-1 was archived after the message was accepted and may never read it.",
    });
    expect(reconnectSession).not.toHaveBeenCalled();
  });

  it.each([
    ["is gone", new ApiError("GET /s-1 failed (404): {}", 404, null, "not_found_error")],
    ["cannot be reached", new Error("fetch failed")],
  ])("still reports the message as accepted when the look afterwards %s", async (_name, failure) => {
    const { toolDeps, getSession, reconnectSession } = deps([session("s-1")]);
    getSession.mockRejectedValueOnce(failure);
    expect(await sendMessage(toolDeps, { session_id: "s-1", text: "ping" })).toEqual({
      delivered: true, reattached: false,
      note: "The message was accepted, but session s-1 could not be checked afterwards. " +
        "session_status tells whether it can still be reached.",
    });
    expect(reconnectSession).not.toHaveBeenCalled();
  });

  it.each([
    ["is archived", 409, "session_not_active",
      "Session s-1 is archived; the message was not delivered. unarchive_session makes it " +
      "active again, and send_message then wakes it."],
    ["does not exist", 404, "not_found_error",
      "Session s-1 does not exist or was deleted; the message was not delivered."],
  ])("says plainly that a session %s", async (_name, status, type, message) => {
    const { toolDeps, postUserMessage, getSession } = deps([session("s-1")]);
    const refusal = new ApiError(`POST /s-1/events failed (${status}): {}`, status, "req_1", type);
    postUserMessage.mockRejectedValueOnce(refusal);

    const failure = await sendMessage(toolDeps, { session_id: "s-1", text: "ping" })
      .catch((e: unknown) => e as Error);

    expect((failure as Error).message).toBe(message);
    expect((failure as Error).cause).toBe(refusal);
    expect(getSession).not.toHaveBeenCalled();
  });

  it.each([
    ["a 409 of another type", new ApiError("POST /s-1/events failed (409): {}", 409, null, "conflict")],
    ["a 500", new ApiError("POST /s-1/events failed (500): {}", 500, null, "api_error")],
    ["a network error", new Error("fetch failed")],
  ])("passes %s through as it is", async (_name, refusal) => {
    const { toolDeps, postUserMessage } = deps([session("s-1")]);
    postUserMessage.mockRejectedValueOnce(refusal);
    await expect(sendMessage(toolDeps, { session_id: "s-1", text: "ping" })).rejects.toBe(refusal);
  });
});
