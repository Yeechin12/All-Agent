import { definePluginEntry, type AnyAgentTool } from "openclaw/plugin-sdk/plugin-entry";
import type { OpenClawPluginNodeInvokePolicyContext } from "openclaw/plugin-sdk/plugin-entry";
import { SCREEN_CAPTURE_TOOL_DESCRIPTOR } from "./src/capture-tool-descriptor.js";

/**
 * Screen Control plugin — Android computer-use bridge.
 *
 * Registers node-invoke commands routed to Android nodes that advertise the
 * matching capability (AccessibilityService-backed screen control):
 *
 *  - mobile.screen.capture : capture the screen
 *  - mobile.ui.tap        : tap at coordinates
 *  - mobile.ui.swipe      : swipe between coordinates
 *  - mobile.ui.setText    : set text via accessibility ACTION_SET_TEXT
 *
 * The agent loop orchestrates: screen_capture tool -> model sees the screen
 * as an image -> model calls tap/swipe/setText -> capture again. The
 * dedicated screen_capture tool returns a real image content block plus the
 * image/screen size and coordinate scale. Touch actions are sensitive:
 * every tap/swipe/setText requires an explicit per-action operator approval
 * before it reaches the phone, and fails closed when no approval channel is
 * available. Approvals are allow-once only; there is no standing grant for
 * screen actions, because each action targets different coordinates/text.
 */

type ActionCommand = "mobile.ui.tap" | "mobile.ui.swipe" | "mobile.ui.setText";

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

function readCoordinate(params: Record<string, unknown>, key: string): string {
  const value = params[key];
  return typeof value === "number" && Number.isFinite(value) ? String(value) : "?";
}

function describeAction(command: string, params: unknown): string {
  const record = isRecord(params) ? params : {};
  switch (command as ActionCommand) {
    case "mobile.ui.tap":
      return `Tap at (${readCoordinate(record, "x")}, ${readCoordinate(record, "y")})`;
    case "mobile.ui.swipe":
      return (
        `Swipe from (${readCoordinate(record, "x1")}, ${readCoordinate(record, "y1")}) ` +
        `to (${readCoordinate(record, "x2")}, ${readCoordinate(record, "y2")})`
      );
    case "mobile.ui.setText": {
      const text = typeof record.text === "string" ? record.text : "";
      const preview = text.length > 80 ? `${text.slice(0, 80)}…` : text;
      return `Type text: ${JSON.stringify(preview)}`;
    }
    default:
      return command;
  }
}

async function handleTouchAction(ctx: OpenClawPluginNodeInvokePolicyContext) {
  const action = describeAction(ctx.command, ctx.params);
  const subject = ctx.node?.displayName ?? ctx.nodeId;
  if (!ctx.approvals) {
    return {
      ok: false as const,
      code: "APPROVAL_UNAVAILABLE",
      message: `${ctx.command} APPROVAL_UNAVAILABLE: plugin approvals unavailable`,
    };
  }
  const approval = await ctx.approvals.request({
    title: `Screen control: ${action}`,
    description:
      `Allow this screen action on ${subject}?\n${action}\nNode ID: ${ctx.nodeId}\n\n` +
      "This approval covers only this one action.",
    severity: "warning",
    toolName: ctx.command,
    allowedDecisions: ["allow-once", "deny"],
  });
  if (approval.decision !== "allow-once") {
    const unavailable = approval.decision === null || approval.decision === undefined;
    return {
      ok: false as const,
      code: unavailable ? "APPROVAL_UNAVAILABLE" : "APPROVAL_DENIED",
      message: unavailable
        ? `${ctx.command} APPROVAL_UNAVAILABLE: no operator client connected to approve the request`
        : `${ctx.command} APPROVAL_DENIED: operator denied the prompt`,
    };
  }
  return await ctx.invokeNode();

function createLazyCaptureTool(): AnyAgentTool {
  let toolPromise: Promise<AnyAgentTool> | undefined;
  return {
    ...SCREEN_CAPTURE_TOOL_DESCRIPTOR,
    async execute(toolCallId, args, signal, onUpdate) {
      toolPromise ??= import("./src/capture-tool.js").then((module) =>
        module.createScreenCaptureTool(),
      );
      const tool = await toolPromise;
      return await tool.execute(toolCallId, args, signal, onUpdate);
    },
  };
}

export default definePluginEntry({
  id: "screen-control",
  name: "Screen Control",
  description:
    "Computer-use bridge for Android nodes: screen capture and accessibility-driven touch actions.",
  register(api) {
    api.registerTool(createLazyCaptureTool());
    api.registerNodeInvokePolicy({
      commands: ["mobile.screen.capture"],
      handle: async (ctx) => await ctx.invokeNode(),
    });
    api.registerNodeInvokePolicy({
      commands: ["mobile.ui.tap", "mobile.ui.swipe", "mobile.ui.setText"],
      dangerous: true,
      handle: handleTouchAction,
    });
  },
});
