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

it("registers capture as a safe node command", () => {
  const policies = register();
  const capture = policies.find((policy) =>
    policy.commands.includes("mobile.screen.capture"),
  );
  expect(capture).toBeDefined();
  expect(capture?.dangerous).toBeFalsy();
});

it("registers touch actions as dangerous node commands", () => {
  const policies = register();
  const actions = policies.find((policy) =>
    policy.commands.includes("mobile.ui.tap"),
  );
  expect(actions).toBeDefined();
  expect(actions?.dangerous).toBe(true);
  expect(actions?.commands).toEqual(
    expect.arrayContaining(["mobile.ui.tap", "mobile.ui.swipe", "mobile.ui.setText"]),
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
