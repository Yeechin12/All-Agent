import { definePluginEntry, type AnyAgentTool } from "openclaw/plugin-sdk/plugin-entry";
import type { OpenClawPluginNodeInvokePolicyContext } from "openclaw/plugin-sdk/plugin-entry";
import { SCREEN_CAPTURE_TOOL_DESCRIPTOR } from "./src/capture-tool-descriptor.js";

/**
 * Screen Control plugin — Android computer-use bridge.
 *
 * Registers node-invoke commands routed to Android nodes that advertise the
 * matching capability (AccessibilityService-backed screen control):
 *
 *  - mobile.screen.capture : capture the screen (dangerous: full-screen view)
 *  - mobile.ui.tap        : tap at coordinates
 *  - mobile.ui.longPress  : long-press at coordinates
 *  - mobile.ui.swipe      : swipe between coordinates
 *  - mobile.ui.setText    : set text via accessibility ACTION_SET_TEXT
 *  - mobile.ui.clickText  : click the unique control matching a text
 *  - mobile.ui.back/home  : system Back / Home
 *
 * The agent loop orchestrates: screen_capture tool -> model sees the screen
 * as an image -> model calls tap/swipe/setText/clickText -> capture again. The
 * dedicated screen_capture tool returns a real image content block plus the
 * image/screen size and coordinate scale. Screen actions are sensitive:
 * every capture and touch action requires an explicit per-action operator
 * approval before it reaches the phone, and fails closed when no approval
 * channel is available. Approvals are allow-once only; there is no standing
 * grant for screen actions, because each action targets a different screen,
 * coordinates, or text. Coordinate/text actions must carry expectedPackage
 * (from the capture payload); without it they are refused before approval,
 * and the phone refuses with TARGET_STALE when the foreground app has
 * changed. Back/Home are exempt: they do not target the foreground app.
 */

type ActionCommand =
  | "mobile.ui.tap"
  | "mobile.ui.longPress"
  | "mobile.ui.swipe"
  | "mobile.ui.setText"
  | "mobile.ui.clickText"
  | "mobile.ui.back"
  | "mobile.ui.home";

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

function readCoordinate(params: Record<string, unknown>, key: string): string {
  const value = params[key];
  return typeof value === "number" && Number.isFinite(value) ? String(value) : "?";
}

function readDurationMs(
  params: Record<string, unknown>,
  fallbackMs: number,
  minMs: number,
): number {
  // Mirror the phone-side clamp so the prompt shows the executed duration.
  const value = params.durationMs;
  return typeof value === "number" && Number.isFinite(value)
    ? Math.min(5000, Math.max(minMs, Math.trunc(value)))
    : fallbackMs;
}

function describeAction(command: string, params: unknown): string {
  if (command === "mobile.screen.capture") {
    return "Capture a screenshot of the current screen";
  }
  const record = isRecord(params) ? params : {};
  let action: string;
  switch (command as ActionCommand) {
    case "mobile.ui.tap":
      action = `Tap at (${readCoordinate(record, "x")}, ${readCoordinate(record, "y")})`;
      break;
    case "mobile.ui.longPress":
      action =
        `Long-press at (${readCoordinate(record, "x")}, ${readCoordinate(record, "y")}) ` +
        `for ${readDurationMs(record, 600, 100)} ms`;
      break;
    case "mobile.ui.swipe":
      action =
        `Swipe from (${readCoordinate(record, "x1")}, ${readCoordinate(record, "y1")}) ` +
        `to (${readCoordinate(record, "x2")}, ${readCoordinate(record, "y2")}) ` +
        `over ${readDurationMs(record, 300, 50)} ms`;
      break;
    case "mobile.ui.setText": {
      const text = typeof record.text === "string" ? record.text : "";
      if (text === "") {
        action = "Clear the focused text field";
      } else {
        if (text.length > 600) {
          // Show enough to verify the payload: head, total length, and tail.
          // The middle is the only part not shown, and that is stated.
          action =
            `Type text (${text.length} characters; first 500 shown, ` +
            `middle ${text.length - 600} characters not shown, last 100 shown): ` +
            `${JSON.stringify(text.slice(0, 500))} … ${JSON.stringify(text.slice(-100))}`;
        } else {
          action = `Type text (${text.length} characters): ${JSON.stringify(text)}`;
        }
      }
      break;
    }
    case "mobile.ui.clickText": {
      const text = typeof record.text === "string" ? record.text : "";
      action =
        `Click the visible, enabled control exactly labeled ${JSON.stringify(text)} ` +
        `(exact text/content-description match only)`;
      break;
    }
    case "mobile.ui.back":
      action = "Press system Back";
      break;
    case "mobile.ui.home":
      action = "Press system Home";
      break;
    default:
      action = command;
  }
  const expected =
    typeof record.expectedPackage === "string" && record.expectedPackage.trim()
      ? record.expectedPackage.trim()
      : undefined;
  if (!expected) {
    return action;
  }
  // Home does not check the foreground package on the phone; do not claim
  // a guard that will not run.
  return command === "mobile.ui.home"
    ? `${action} (foreground app is not checked for Home)`
    : `${action} (only if ${expected} is in front)`;
}

const EXPECTED_PACKAGE_COMMANDS = new Set([
  "mobile.ui.tap",
  "mobile.ui.longPress",
  "mobile.ui.swipe",
  "mobile.ui.setText",
  "mobile.ui.clickText",
]);

async function handleScreenAction(ctx: OpenClawPluginNodeInvokePolicyContext) {
  if (EXPECTED_PACKAGE_COMMANDS.has(ctx.command)) {
    const record = isRecord(ctx.params) ? ctx.params : {};
    const expected =
      typeof record.expectedPackage === "string" ? record.expectedPackage.trim() : "";
    if (!expected) {
      return {
        ok: false as const,
        code: "EXPECTED_PACKAGE_REQUIRED",
        message:
          `${ctx.command} EXPECTED_PACKAGE_REQUIRED: capture the screen first and pass ` +
          "expectedPackage from the capture result so the action cannot land in the wrong app",
      };
    }
  }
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
}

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
      // Full-screen view: same grading as screen.record / camera.snap.
      // Explicit allow only; no defaultPlatforms.
      dangerous: true,
      // Per-action approval, same gate as touch actions: an allow-listed
      // capture command must not let the agent screenshot at will.
      handle: handleScreenAction,
    });
    api.registerNodeInvokePolicy({
      commands: [
        "mobile.ui.tap",
        "mobile.ui.longPress",
        "mobile.ui.swipe",
        "mobile.ui.setText",
        "mobile.ui.clickText",
        "mobile.ui.back",
        "mobile.ui.home",
      ],
      dangerous: true,
      handle: handleScreenAction,
    });
  },
});
