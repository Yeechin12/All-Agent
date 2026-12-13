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

// Approval titles are capped at 80 chars and descriptions at 1600 by core;
// the full action preview lives in the description, so preview segments are
// budgeted by their encoded length. Invisible/spoofing characters are
// pre-escaped so core sanitization cannot expand the preview past the cap
// (which would fail the approval closed instead of showing the payload).
const PREVIEW_HEAD_ENCODED_MAX = 560;
const PREVIEW_TAIL_ENCODED_MAX = 140;

function encodePreviewText(text: string): string {
  return JSON.stringify(text).replace(
    /[\p{Cf}\p{Zl}\p{Zp}\u00A0\u1680\u2000-\u200A\u202F\u205F\u3000\u115F\u1160\u3164\uFFA0]/gu,
    (char) => `\\u{${char.codePointAt(0)?.toString(16).toUpperCase() ?? "FFFD"}}`,
  );
}

/** Longest prefix of `text` whose encoded preview fits `encodedMax`. */
function previewPrefix(text: string, encodedMax: number): string {
  let end = Math.min(text.length, encodedMax);
  while (end > 0 && encodePreviewText(text.slice(0, end)).length > encodedMax) {
    end -= Math.max(1, Math.floor(end / 8));
  }
  // Avoid splitting a surrogate pair at the cut.
  if (end > 0 && end < text.length) {
    const code = text.charCodeAt(end - 1);
    if (code >= 0xd800 && code <= 0xdbff) {
      end -= 1;
    }
  }
  return text.slice(0, end);
}

/** Longest suffix of `text` whose encoded preview fits `encodedMax`. */
function previewSuffix(text: string, encodedMax: number): string {
  let start = Math.max(0, text.length - encodedMax);
  while (start < text.length && encodePreviewText(text.slice(start)).length > encodedMax) {
    start += Math.max(1, Math.floor((text.length - start) / 8));
  }
  if (start > 0 && start < text.length) {
    const code = text.charCodeAt(start);
    if (code >= 0xdc00 && code <= 0xdfff) {
      start += 1;
    }
  }
  return text.slice(start);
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
      } else if (text.length <= 600 && encodePreviewText(text).length <= 720) {
        action = `Type text (${text.length} characters): ${encodePreviewText(text)}`;
      } else {
        // Show enough to verify the payload: head, total length, and tail.
        // The middle is the only part not shown, and that is stated with
        // exact counts. Segments are budgeted by encoded length so the
        // whole description fits the core approval cap untruncated.
        const head = previewPrefix(text.slice(0, 500), PREVIEW_HEAD_ENCODED_MAX);
        const tail = previewSuffix(text.slice(-100), PREVIEW_TAIL_ENCODED_MAX);
        const middle = text.length - head.length - tail.length;
        action =
          `Type text (${text.length} characters; first ${head.length} shown, ` +
          `middle ${middle} characters not shown, last ${tail.length} shown): ` +
          `${encodePreviewText(head)} … ${encodePreviewText(tail)}`;
      }
      break;
    }
    case "mobile.ui.clickText": {
      const text = typeof record.text === "string" ? record.text : "";
      // A control label longer than the preview budget is shown head+tail
      // with exact counts rather than silently truncated by core.
      const label =
        encodePreviewText(text).length <= 720
          ? encodePreviewText(text)
          : `${encodePreviewText(previewPrefix(text, PREVIEW_HEAD_ENCODED_MAX))} … ` +
            `${encodePreviewText(previewSuffix(text, PREVIEW_TAIL_ENCODED_MAX))} ` +
            `(${text.length} characters total)`;
      action =
        `Click the visible, enabled control exactly labeled ${label} ` +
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

/**
 * Short approval title (core caps titles at 80 chars). Carries no payload:
 * the full action preview, expectedPackage, and node info are in the
 * description, which core bounds generously enough to show untruncated.
 */
function summarizeTitle(command: string, params: unknown): string {
  const record = isRecord(params) ? params : {};
  switch (command as ActionCommand) {
    case "mobile.ui.tap":
      return (
        `Screen control: tap at (${readCoordinate(record, "x")}, ` +
        `${readCoordinate(record, "y")})`
      );
    case "mobile.ui.longPress":
      return (
        `Screen control: long-press at (${readCoordinate(record, "x")}, ` +
        `${readCoordinate(record, "y")}) for ${readDurationMs(record, 600, 100)} ms`
      );
    case "mobile.ui.swipe":
      return `Screen control: swipe over ${readDurationMs(record, 300, 50)} ms`;
    case "mobile.ui.setText": {
      const text = typeof record.text === "string" ? record.text : "";
      return text === ""
        ? "Screen control: clear the focused text field"
        : `Screen control: type text (${text.length} characters)`;
    }
    case "mobile.ui.clickText":
      return "Screen control: click a labeled control";
    case "mobile.ui.back":
      return "Screen control: press system Back";
    case "mobile.ui.home":
      return "Screen control: press system Home";
    default:
      return command === "mobile.screen.capture"
        ? "Screen control: capture a screenshot"
        : `Screen control: ${command}`;
  }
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
    title: summarizeTitle(ctx.command, ctx.params),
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
