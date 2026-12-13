import crypto from "node:crypto";
import {
  callGatewayTool,
  listNodes,
  resolveNodeIdFromList,
  type NodeListNode,
} from "openclaw/plugin-sdk/agent-harness-runtime";
import type { AnyAgentTool } from "openclaw/plugin-sdk/plugin-entry";
import { SCREEN_CAPTURE_TOOL_DESCRIPTOR } from "./capture-tool-descriptor.js";

const CAPTURE_COMMAND = "mobile.screen.capture";
const DEFAULT_MAX_WIDTH = 1080;
const MAX_MAX_WIDTH = 1200;
const DEFAULT_QUALITY = 80;

type CapturePayload = {
  base64: string;
  mimeType: string;
  width?: number;
  height?: number;
  screenWidth?: number;
  screenHeight?: number;
  scale?: number;
  packageName?: string;
  timestampMs?: number;
  orientation?: string;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

function readNumber(record: Record<string, unknown>, key: string): number | undefined {
  const value = record[key];
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function clampInt(value: unknown, fallback: number, min: number, max: number): number {
  const parsed = typeof value === "number" && Number.isFinite(value) ? Math.trunc(value) : fallback;
  return Math.min(max, Math.max(min, parsed));
}

/**
 * Parses a mobile.screen.capture payload. Accepts the current shape
 * ({ base64, mimeType, width, height, screenWidth, screenHeight, scale })
 * and the legacy shape ({ image: "data:<mime>;base64,...", width, height })
 * from nodes that have not updated yet.
 */
export function parseCapturePayload(payload: unknown): CapturePayload {
  if (!isRecord(payload)) {
    throw new Error("invalid mobile.screen.capture payload");
  }
  if (payload.ok === false) {
    const message = typeof payload.message === "string" ? payload.message : "capture failed";
    throw new Error(message);
  }
  let base64 = typeof payload.base64 === "string" ? payload.base64 : "";
  let mimeType = typeof payload.mimeType === "string" ? payload.mimeType : "image/jpeg";
  if (!base64 && typeof payload.image === "string") {
    const match = /^data:([^;,]+);base64,(.*)$/s.exec(payload.image);
    if (match) {
      mimeType = match[1] ?? mimeType;
      base64 = match[2] ?? "";
    }
  }
  if (!base64) {
    throw new Error("mobile.screen.capture returned no image data");
  }
  return {
    base64,
    mimeType,
    width: readNumber(payload, "width"),
    height: readNumber(payload, "height"),
    screenWidth: readNumber(payload, "screenWidth"),
    screenHeight: readNumber(payload, "screenHeight"),
    scale: readNumber(payload, "scale"),
    packageName: typeof payload.packageName === "string" ? payload.packageName : undefined,
    timestampMs: readNumber(payload, "timestampMs"),
    orientation: typeof payload.orientation === "string" ? payload.orientation : undefined,
  };
}

function pickCaptureNode(nodes: NodeListNode[], query: string | undefined): string {
  if (query) {
    return resolveNodeIdFromList(nodes, query, false);
  }
  const connected = nodes.filter((node) => node.connected);
  const offering = connected.filter((node) => node.commands?.includes(CAPTURE_COMMAND));
  const candidates = offering.length > 0 ? offering : connected;
  if (candidates.length === 1 && candidates[0]) {
    return candidates[0].nodeId;
  }
  if (candidates.length === 0) {
    throw new Error(
      "no connected node offers screen capture; check the phone is paired, the in-app accessibility switch is on, and the screen-control service is enabled in Android Accessibility settings",
    );
  }
  throw new Error(
    `multiple nodes could capture (${candidates.map((node) => node.displayName ?? node.nodeId).join(", ")}); pass node to choose one`,
  );
}

export function createScreenCaptureTool(): AnyAgentTool {
  return {
    ...SCREEN_CAPTURE_TOOL_DESCRIPTOR,
    execute: async (_toolCallId, args) => {
      const params = isRecord(args) ? args : {};
      const maxWidth = clampInt(params.maxWidth, DEFAULT_MAX_WIDTH, 320, MAX_MAX_WIDTH);
      const quality = clampInt(params.quality, DEFAULT_QUALITY, 1, 100);
      const gatewayOpts = {
        ...(typeof params.gatewayUrl === "string" && params.gatewayUrl.trim()
          ? { gatewayUrl: params.gatewayUrl.trim() }
          : {}),
        ...(typeof params.gatewayToken === "string" && params.gatewayToken.trim()
          ? { gatewayToken: params.gatewayToken.trim() }
          : {}),
        ...(typeof params.timeoutMs === "number" && params.timeoutMs > 0
          ? { timeoutMs: Math.trunc(params.timeoutMs) }
          : {}),
      };
      const nodes = await listNodes(gatewayOpts);
      const nodeQuery =
        typeof params.node === "string" && params.node.trim() ? params.node.trim() : undefined;
      const nodeId = pickCaptureNode(nodes, nodeQuery);
      const invokeCapture = () =>
        callGatewayTool<{ payload: unknown }>("node.invoke", gatewayOpts, {
          nodeId,
          command: CAPTURE_COMMAND,
          params: { maxWidth, quality, format: "jpeg" },
          idempotencyKey: crypto.randomUUID(),
        });
      let raw: { payload: unknown };
      try {
        raw = await invokeCapture();
        // The phone serializes screen actions; a capture racing a tap gets
        // SCREENSHOT_BUSY. Wait briefly and retry once instead of failing.
        const payload = isRecord(raw) ? raw.payload : raw;
        if (isRecord(payload) && payload.ok === false && payload.code === "SCREENSHOT_BUSY") {
          await new Promise((resolve) => setTimeout(resolve, 400));
          raw = await invokeCapture();
        }
      } catch (err) {
        if (!(err instanceof Error) || !err.message.includes("SCREENSHOT_BUSY")) {
          throw err;
        }
        await new Promise((resolve) => setTimeout(resolve, 400));
        raw = await invokeCapture();
      }
      const capture = parseCapturePayload(isRecord(raw) ? raw.payload : raw);
      const scale =
        capture.scale ??
        (capture.width && capture.screenWidth ? capture.screenWidth / capture.width : 1);
      const sizeText =
        (capture.width && capture.height
          ? `Image ${capture.width}x${capture.height}` +
            (capture.screenWidth && capture.screenHeight
              ? `, screen ${capture.screenWidth}x${capture.screenHeight}, scale ${scale.toFixed(3)} (tap/swipe coordinates are screen pixels = image point x scale)`
              : "")
          : "Screen capture") +
        (capture.packageName
          ? `. Foreground app: ${capture.packageName} — pass expectedPackage: ${JSON.stringify(capture.packageName)} on tap/longPress/swipe/setText/clickText (required; refused without it) so the phone refuses if the app changed`
          : "");
      return {
        content: [
          { type: "text" as const, text: sizeText },
          { type: "image" as const, data: capture.base64, mimeType: capture.mimeType },
        ],
        details: {
          nodeId,
          width: capture.width,
          height: capture.height,
          screenWidth: capture.screenWidth,
          screenHeight: capture.screenHeight,
          scale,
          mimeType: capture.mimeType,
          packageName: capture.packageName,
          timestampMs: capture.timestampMs,
          orientation: capture.orientation,
        },
      };
    },
  };
}
