import { definePluginEntry, type AnyAgentTool } from "openclaw/plugin-sdk/plugin-entry";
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
 * dedicated screen_capture tool exists because the generic nodes invoke path
 * would hand the model the screenshot as base64 text; the tool returns a
 * real image content block plus the image/screen size and coordinate scale.
 * Each action is a separate command so the core node-command policy can
 * gate sensitive actions.
 */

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
      handle: async (ctx) => await ctx.invokeNode(),
    });
  },
});
