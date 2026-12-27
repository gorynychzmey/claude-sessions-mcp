import { describe, expect, it, vi } from "vitest";
import { ApiError, type RawSession } from "../src/api.js";
import { sessionStatus } from "../src/tools.js";
import type { ToolDeps } from "../src/tools.js";

const raw = (over: Partial<RawSession> = {}): RawSession => ({
  id: "s-1", title: "demo", status: "active", status_bucket: "working", worker_status: "running",
  connection_status: "connected", environment_id: "env-1", ...over,
});

function status(answer: RawSession | Error) {
  const getSession = vi.fn(async () => {
    if (answer instanceof Error) throw answer;
    return answer;
  });
  const toolDeps = { api: { getSession } } as unknown as ToolDeps;
  return sessionStatus(toolDeps, { session_id: "s-1" });
}

describe("session_status", () => {
  it("reports an active session with a worker and where its turn stands", async () => {
    expect(await status(raw())).toEqual({
      session_id: "s-1", title: "demo", state: "active", worker: true, turn: "working", can_receive: true,
    });
  });

  it("can reach an active session without a worker, since send_message wakes it", async () => {
    expect(await status(raw({ connection_status: "disconnected", status_bucket: "idle" }))).toEqual({
      session_id: "s-1", title: "demo", state: "active", worker: false, turn: "idle", can_receive: true,
      note: "It has no worker right now; send_message wakes it.",
    });
  });

  it("promises no wake-up where send_message has no bridge to ask", async () => {
    const answer = await status(raw({ connection_status: "disconnected", environment_id: undefined }));
    expect(answer.note).toBe("It has no worker right now, and no bridge to ask for one.");
  });

  it("cannot reach an archived session", async () => {
    expect(await status(raw({ status: "archived", status_bucket: "completed" }))).toEqual({
      session_id: "s-1", title: "demo", state: "archived", worker: false, turn: "completed",
      can_receive: false,
      note: "Archived, so it accepts no messages. unarchive_session makes it active again, " +
        "but does not restart its worker.",
    });
  });

  it("answers for a missing session instead of failing", async () => {
    expect(await status(new ApiError("GET /s-1 failed (404): {}", 404, null, "not_found_error"))).toEqual({
      session_id: "s-1", title: "", state: "deleted", worker: false, turn: "", can_receive: false,
      note: "No such session: it was deleted, or the id never existed; the two look the same.",
    });
  });

  it("does not guess a state when the lookup fails otherwise", async () => {
    const failure = new ApiError("GET /s-1 failed (500): {}", 500, null, "api_error");
    await expect(status(failure)).rejects.toBe(failure);
  });
});
