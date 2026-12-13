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

it("requires per-action approval before capture reaches the node", async () => {
  const policies = register();
  const capturePolicy = policies.find((policy) =>
    policy.commands.includes("mobile.screen.capture"),
  );
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  const result = await capturePolicy?.handle({
    command: "mobile.screen.capture",
    params: {},
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  expect(result).toEqual({ ok: true });
  expect(request).toHaveBeenCalledTimes(1);
  expect(request.mock.calls[0]?.[0]?.title).toBe("Screen control: capture a screenshot");
  expect(request.mock.calls[0]?.[0]?.description).toContain(
    "Capture a screenshot of the current screen",
  );
  expect(invokeNode).toHaveBeenCalledTimes(1);
});

it("does not capture when the operator denies or no channel answers", async () => {
  const policies = register();
  const capturePolicy = policies.find((policy) =>
    policy.commands.includes("mobile.screen.capture"),
  );
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const denied = await capturePolicy?.handle({
    command: "mobile.screen.capture",
    params: {},
    nodeId: "phone-1",
    approvals: { request: vi.fn().mockResolvedValue({ decision: "deny" }) },
    invokeNode,
  } as never);
  expect(denied).toMatchObject({ ok: false, code: "APPROVAL_DENIED" });
  const unavailable = await capturePolicy?.handle({
    command: "mobile.screen.capture",
    params: {},
    nodeId: "phone-1",
    invokeNode,
  } as never);
  expect(unavailable).toMatchObject({ ok: false, code: "APPROVAL_UNAVAILABLE" });
  expect(invokeNode).not.toHaveBeenCalled();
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
    params: { x: 120, y: 340, expectedPackage: "com.example.app" },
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
  expect(request.mock.calls[0]?.[0]?.title).toBe("Screen control: tap at (120, 340)");
  expect(request.mock.calls[0]?.[0]?.description).toContain(
    "Tap at (120, 340) (only if com.example.app is in front)",
  );
  expect(invokeNode).toHaveBeenCalledTimes(1);
});

it("does not invoke the node when the operator denies", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "deny" });
  const result = await actionPolicy()?.handle({
    command: "mobile.ui.setText",
    params: { text: "hello", expectedPackage: "com.example.app" },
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
    params: { x1: 0, y1: 0, x2: 10, y2: 10, expectedPackage: "com.example.app" },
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
    params: { x: 1, y: 2, expectedPackage: "com.example.app" },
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
  expect(request.mock.calls[0]?.[0]?.title).toBe("Screen control: click a labeled control");
  expect(request.mock.calls[0]?.[0]?.description).toContain(
    'Click the visible, enabled control exactly labeled "发送"',
  );
  expect(request.mock.calls[0]?.[0]?.description).toContain("com.tencent.mm");
  expect(invokeNode).toHaveBeenCalledTimes(1);
});

it("refuses coordinate/text actions without expectedPackage before approval", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  for (const [command, params] of [
    ["mobile.ui.tap", { x: 1, y: 2 }],
    ["mobile.ui.longPress", { x: 1, y: 2 }],
    ["mobile.ui.swipe", { x1: 0, y1: 0, x2: 1, y2: 1 }],
    ["mobile.ui.setText", { text: "hi" }],
    ["mobile.ui.clickText", { text: "发送" }],
    ["mobile.ui.tap", { x: 1, y: 2, expectedPackage: "  " }],
  ] as const) {
    const result = await actionPolicy()?.handle({
      command,
      params,
      nodeId: "phone-1",
      approvals: { request },
      invokeNode,
    } as never);
    expect(result).toMatchObject({ ok: false, code: "EXPECTED_PACKAGE_REQUIRED" });
  }
  expect(request).not.toHaveBeenCalled();
  expect(invokeNode).not.toHaveBeenCalled();
});

it("exempts back/home from expectedPackage and does not claim a Home package check", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  for (const command of ["mobile.ui.back", "mobile.ui.home"]) {
    const result = await actionPolicy()?.handle({
      command,
      params: { expectedPackage: "com.example.app" },
      nodeId: "phone-1",
      approvals: { request },
      invokeNode,
    } as never);
    expect(result).toEqual({ ok: true });
  }
  expect(request.mock.calls[0]?.[0]?.description).toContain("only if com.example.app is in front");
  expect(request.mock.calls[1]?.[0]?.description).toContain("foreground app is not checked");
  expect(request.mock.calls[1]?.[0]?.description).not.toContain("only if");
});

it("shows duration and full setText payload in the approval prompt", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  await actionPolicy()?.handle({
    command: "mobile.ui.longPress",
    params: { x: 1, y: 2, durationMs: 5000, expectedPackage: "com.example.app" },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  expect(request.mock.calls[0]?.[0]?.title).toContain("for 5000 ms");
  expect(request.mock.calls[0]?.[0]?.description).toContain("for 5000 ms");

  const text = `${"a".repeat(500)}${"b".repeat(400)}${"c".repeat(100)}`;
  await actionPolicy()?.handle({
    command: "mobile.ui.setText",
    params: { text, expectedPackage: "com.example.app" },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  const description = request.mock.calls[1]?.[0]?.description ?? "";
  expect(description).toContain("1000 characters");
  expect(description).toContain("middle 400 characters not shown");
  expect(description).toContain("a".repeat(500));
  expect(description).toContain("c".repeat(100));

  // 501-600 chars are shown in full; no negative "middle not shown".
  const medium = "d".repeat(550);
  await actionPolicy()?.handle({
    command: "mobile.ui.setText",
    params: { text: medium, expectedPackage: "com.example.app" },
    nodeId: "phone-1",
    approvals: { request },
    invokeNode,
  } as never);
  const mediumDescription = request.mock.calls[2]?.[0]?.description ?? "";
  expect(mediumDescription).toContain("550 characters");
  expect(mediumDescription).toContain(medium);
  expect(mediumDescription).not.toContain("not shown");
});

it("keeps the title short and the full setText preview inside core approval caps", async () => {
  const invokeNode = vi.fn().mockResolvedValue({ ok: true });
  const request = vi.fn().mockResolvedValue({ decision: "allow-once" });
  // Core caps: title 80, description 1600. The preview must fit untruncated
  // or the operator approves blind.
  const cases = [
    `${"a".repeat(500)}${"b".repeat(400)}${"c".repeat(100)}`,
    "d".repeat(550),
    // Escape-heavy payload: quotes, backslashes, bidi controls, emoji.
    `${'"\\\u202E'.repeat(200)}${"🛡️".repeat(100)}`,
  ];
  for (const text of cases) {
    await actionPolicy()?.handle({
      command: "mobile.ui.setText",
      params: { text, expectedPackage: "com.example.app" },
      nodeId: "phone-1",
      approvals: { request },
      invokeNode,
    } as never);
  }
  expect(request).toHaveBeenCalledTimes(cases.length);
  for (const [input] of request.mock.calls) {
    expect(input.title.length).toBeLessThanOrEqual(80);
    expect(input.title).not.toContain("aaaa");
    expect(input.description.length).toBeLessThanOrEqual(1600);
    expect(input.description).toContain("only if com.example.app is in front");
    expect(input.description).toContain("Node ID: phone-1");
  }
  const longDescription = request.mock.calls[0]?.[0]?.description ?? "";
  expect(longDescription).toContain("first 500 shown");
  expect(longDescription).toContain("a".repeat(500));
  expect(longDescription).toContain("c".repeat(100));
});
