import type { AnyAgentTool } from "openclaw/plugin-sdk/plugin-entry";

export type ScreenCaptureToolDescriptor = Pick<
  AnyAgentTool,
  "label" | "name" | "description" | "parameters"
>;

export const SCREEN_CAPTURE_TOOL_DESCRIPTOR: ScreenCaptureToolDescriptor = {
  label: "Screen Capture",
  name: "screen_capture",
  description:
    "Capture the screen of a paired Android phone (screen-control node) and return it as an image you can see. " +
    "Use this before mobile.ui.tap / mobile.ui.swipe / mobile.ui.setText / mobile.ui.clickText so you act on what is actually on screen. " +
    "Prefer mobile.ui.clickText for labeled buttons (unique match only). Each capture needs the operator's per-action approval. Pass the foreground package from the result as expectedPackage on tap/longPress/swipe/setText/clickText: it is required, actions without it are refused, and the phone refuses if the app changed. " +
    "The result states the image size, the phone's real screen size, and the scale between them: tap/swipe coordinates are real screen pixels, so multiply a point in the image by the scale. " +
    "Requires the phone's in-app accessibility switch on, the screen-control accessibility service enabled in Android settings, and 'mobile.screen.capture' allowed in gateway.nodes.commands.allow.",
  parameters: {
    type: "object",
    properties: {
      node: {
        type: "string",
        description:
          "Paired node id or display name. Omit when exactly one connected node offers screen capture.",
      },
      maxWidth: {
        type: "integer",
        minimum: 320,
        maximum: 1200,
        description: "Max image width in pixels. Default 1080.",
      },
      quality: {
        type: "integer",
        minimum: 1,
        maximum: 100,
        description: "JPEG quality. Default 80.",
      },
      gatewayUrl: { type: "string" },
      gatewayToken: { type: "string" },
      timeoutMs: { type: "integer", minimum: 1 },
    },
    additionalProperties: false,
  },
};
