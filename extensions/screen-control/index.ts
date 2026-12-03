import { definePluginEntry } from "openclaw/plugin-sdk/plugin-entry";

/**
 * Screen Control plugin — Android computer-use bridge.
 *
 * Registers node-invoke commands routed to Android nodes that advertise the
 * matching capability (AccessibilityService-backed screen control):
 *
 *  - mobile.screen.capture : capture the screen, return image to the model
 *  - mobile.ui.tap        : tap at coordinates
 *  - mobile.ui.swipe      : swipe between coordinates
 *  - mobile.ui.setText    : set text via accessibility ACTION_SET_TEXT
 *
 * The agent loop orchestrates: capture -> model sees the screen -> model
 * calls tap/swipe/setText -> capture again. Each action is a separate
 * command so the core node-command policy can gate sensitive actions.
 */
export default definePluginEntry({
  id: "screen-control",
  name: "Screen Control",
  description:
    "Computer-use bridge for Android nodes: screen capture and accessibility-driven touch actions.",
  register(api) {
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
