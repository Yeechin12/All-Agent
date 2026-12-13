import { beforeEach, expect, it, vi } from "vitest";

const listNodes = vi.fn();
const callGatewayTool = vi.fn();
const resolveNodeIdFromList = vi.fn();

vi.mock("openclaw/plugin-sdk/agent-harness-runtime", () => ({
  listNodes: (...args: unknown[]) => listNodes(...args),
  callGatewayTool: (...args: unknown[]) => callGatewayTool(...args),
  resolveNodeIdFromList: (...args: unknown[]) => resolveNodeIdFromList(...args),
}));

import { createScreenCaptureTool, parseCapturePayload } from "./capture-tool.js";

beforeEach(() => {
  vi.resetAllMocks();
  listNodes.mockResolvedValue([
    { nodeId: "phone-1", displayName: "Pixel", connected: true, commands: ["mobile.screen.capture"] },
  ]);
});

it("returns the screenshot as an image block with coordinate scale", async () => {
  callGatewayTool.mockResolvedValue({
    payload: {
      format: "jpeg",
      mimeType: "image/jpeg",
      base64: "aGVsbG8=",
      width: 720,
      height: 1600,
      screenWidth: 1080,
      screenHeight: 2400,
      scale: 1.5,
    },
  });
  const tool = createScreenCaptureTool();
  const result = await tool.execute("call-1", {});
  expect(callGatewayTool).toHaveBeenCalledWith(
    "node.invoke",
    {},
    expect.objectContaining({
      nodeId: "phone-1",
      command: "mobile.screen.capture",
      params: { maxWidth: 1080, quality: 80, format: "jpeg" },
    }),
  );
  expect(result.content).toEqual([
    {
      type: "text",
      text: expect.stringContaining("Image 720x1600, screen 1080x2400, scale 1.500"),
    },
    { type: "image", data: "aGVsbG8=", mimeType: "image/jpeg" },
  ]);
});

it("parses the legacy data-uri payload from older nodes", () => {
  const parsed = parseCapturePayload({
    mimeType: "image/png",
    width: 1080,
    height: 2400,
    image: "data:image/png;base64,aGVsbG8=",
  });
  expect(parsed.base64).toBe("aGVsbG8=");
  expect(parsed.mimeType).toBe("image/png");
});

it("throws instead of returning an image when capture fails", async () => {
  callGatewayTool.mockResolvedValue({
    payload: { ok: false, code: "SCREENSHOT_UNAVAILABLE", message: "screenshot failed" },
  });
  const tool = createScreenCaptureTool();
  await expect(tool.execute("call-1", {})).rejects.toThrow("screenshot failed");
});

it("asks for a node when several could capture", async () => {
  listNodes.mockResolvedValue([
    { nodeId: "phone-1", displayName: "Pixel", connected: true, commands: ["mobile.screen.capture"] },
    { nodeId: "phone-2", displayName: "Galaxy", connected: true, commands: ["mobile.screen.capture"] },
  ]);
  const tool = createScreenCaptureTool();
  await expect(tool.execute("call-1", {})).rejects.toThrow("pass node to choose one");
});

it("retries once when the phone reports SCREENSHOT_BUSY", async () => {
  callGatewayTool
    .mockResolvedValueOnce({
      payload: { ok: false, code: "SCREENSHOT_BUSY", message: "busy" },
    })
    .mockResolvedValueOnce({
      payload: {
        format: "jpeg",
        mimeType: "image/jpeg",
        base64: "aGVsbG8=",
        width: 720,
        height: 1600,
        screenWidth: 1080,
        screenHeight: 2400,
        scale: 1.5,
        packageName: "com.tencent.mm",
        timestampMs: 123,
        orientation: "portrait",
      },
    });
  const tool = createScreenCaptureTool();
  const result = await tool.execute("call-1", {});
  expect(callGatewayTool).toHaveBeenCalledTimes(2);
  expect(result.content[0]).toEqual({
    type: "text",
    text: expect.stringContaining("Foreground app: com.tencent.mm"),
  });
  expect(result.details).toMatchObject({ packageName: "com.tencent.mm" });
});
