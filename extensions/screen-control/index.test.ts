import { createTestPluginApi } from "openclaw/plugin-sdk/plugin-test-api";
import { beforeEach, expect, it, vi } from "vitest";
import plugin from "./index.js";

const respond = vi.fn();

function register() {
  const registerNodeInvokePolicy = vi.fn();
  const registerTool = vi.fn();
  plugin.register(createTestPluginApi({ registerNodeInvokePolicy, registerTool }));
  return registerNodeInvokePolicy.mock.calls.map(([policy]) => policy);
}

it("registers the screen_capture tool", () => {
  const registerTool = vi.fn();
  plugin.register(createTestPluginApi({ registerTool }));
  expect(registerTool).toHaveBeenCalledTimes(1);
  expect(registerTool.mock.calls[0]?.[0]?.name).toBe("screen_capture");
});

beforeEach(() => vi.resetAllMocks());

it("registers capture as a dangerous node command", () => {
  const policies = register();
  const capture = policies.find((policy) =>
    policy.commands.includes("mobile.screen.capture"),
  );
  expect(capture).toBeDefined();
  // Full-screen view: same grading as screen.record / camera.snap.
  expect(capture?.dangerous).toBe(true);
});

it("registers touch actions as dangerous node commands", () => {
  const policies = register();
  const actions = policies.find((policy) =>
    policy.commands.includes("mobile.ui.tap"),
  );
  expect(actions).toBeDefined();
  expect(actions?.dangerous).toBe(true);
  expect(actions?.commands).toEqual(
    expect.arrayContaining([
      "mobile.ui.tap",
      "mobile.ui.longPress",
      "mobile.ui.swipe",
      "mobile.ui.setText",
      "mobile.ui.clickText",
      "mobile.ui.back",
      "mobile.ui.home",
    ]),
  );
});

it("invokes the node for capture requests", async () => {
  const policies = register();
  const capturePolicy = policies.find((policy) =>
    policy.commands.includes("mobile.screen.capture"),
  );
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  await capturePolicy?.handle({ invokeNode } as never);
  expect(invokeNode).toHaveBeenCalledTimes(1);
});

function actionPolicy() {
  const policies = register();
  return policies.find((policy) => policy.commands.includes("mobile.ui.tap"));
}

it("requires per-action approval before touch actions reach the node", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  const result = await actionPolicy()?.handle({
    command: "mobile.ui.tap",
    params: { x: 120, y: 340 },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  expect(result).toEqual({ ok: true });
  expect(request).toHaveBeenCalledTimes(1);
  expect(request.mock.calls[0]?.[0]).toMatchObject({
    toolName: "mobile.ui.tap",
    allowedDecisions: ["allow-once", "deny"],
  });
  expect(request.mock.calls[0]?.[0]?.title).toContain("Tap at (120, 340)");
  expect(invokeNode).toHaveBeenCalledTimes(1);
});

it("does not invoke the node when the operator denies", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "deny" });
  const result = await actionPolicy()?.handle({
    command: "mobile.ui.setText",
    params: { text: "hello" },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  expect(result).toMatchObject({ ok: false, code: "APPROVAL_DENIED" });
  expect(invokeNode).not.toHaveBeenCalled();
});

it("fails closed when no approval channel is available", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const result = await actionPolicy()?.handle({
    command: "mobile.ui.swipe",
    params: { x1: 0, y1: 0, x2: 10, y2: 10 },
    nodeId: "phone-1",
    invokeNode,
  } as never);
  expect(result).toMatchObject({ ok: false, code: "APPROVAL_UNAVAILABLE" });
  expect(invokeNode).not.toHaveBeenCalled();
});

it("fails closed when no operator answers the approval prompt", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: null });
  const result = await actionPolicy()?.handle({
    command: "mobile.ui.tap",
    params: { x: 1, y: 2 },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  expect(result).toMatchObject({ ok: false, code: "APPROVAL_UNAVAILABLE" });
  expect(invokeNode).not.toHaveBeenCalled();
});

it("describes clickText and expectedPackage in the approval prompt", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  await actionPolicy()?.handle({
    command: "mobile.ui.clickText",
    params: { text: "发送", expectedPackage: "com.tencent.mm" },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  expect(request.mock.calls[0]?.[0]?.title).toContain('Click the control labeled "发送"');
  expect(request.mock.calls[0]?.[0]?.title).toContain("com.tencent.mm");
  expect(invokeNode).toHaveBeenCalledTimes(1);
});
