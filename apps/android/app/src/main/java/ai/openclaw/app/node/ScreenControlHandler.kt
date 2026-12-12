package ai.openclaw.app.node

import ai.openclaw.app.gateway.InvokeResult
import ai.openclaw.app.screencontrol.ScreenControl
import android.content.Context
import android.graphics.Bitmap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put
import java.io.ByteArrayOutputStream
import java.util.Base64
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume

private val FLOAT_ARRAY_NAN = floatArrayOf(Float.NaN, Float.NaN, Float.NaN, Float.NaN)

/** Gateway screen-control commands backed by the accessibility service. */
class ScreenControlHandler(private val appContext: Context) {

    // Serializes captures: the system screenshot API is rate-limited (~3/s),
    // so concurrent invokes would mostly fail or return stale frames.
    private val captureMutex = Mutex()

    /** True when the accessibility service is bound (user enabled it in settings). */
    fun isReady(): Boolean = ScreenControl.isReady()

    /**
     * Handles mobile.screen.capture: returns the screen as base64 image data.
     *
     * Params (all optional): maxWidth (default 1080, clamped 320..1200 so the
     * image stays within downstream tool-image limits), quality (JPEG,
     * default 80), format ("jpeg" default, or "png"). The payload reports the
     * returned image size, the original screen size, and the scale between
     * them so callers can map image coordinates back to screen pixels for
     * tap/swipe. Captures are serialized; a concurrent invoke gets
     * SCREENSHOT_BUSY instead of a stale frame or a rate-limit failure.
     */
    suspend fun handleCapture(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val maxWidth = (params?.readNumber("maxWidth")?.toInt() ?: DEFAULT_CAPTURE_MAX_WIDTH)
            .coerceIn(MIN_CAPTURE_MAX_WIDTH, MAX_CAPTURE_MAX_WIDTH)
        val quality = (params?.readNumber("quality")?.toInt() ?: DEFAULT_CAPTURE_QUALITY)
            .coerceIn(1, 100)
        val format = params?.readString("format")?.lowercase()
        val usePng = format == "png"
        if (!captureMutex.tryLock()) {
            return nodeInvokeError("SCREENSHOT_BUSY", "another screen capture is in progress")
        }
        try {
            return captureLocked(maxWidth, quality, usePng)
        } finally {
            captureMutex.unlock()
        }
    }

    private suspend fun captureLocked(
        maxWidth: Int,
        quality: Int,
        usePng: Boolean,
    ): InvokeResult {
        return try {
            val bitmap = withContext(Dispatchers.Main) {
                suspendCancellableBitmap { onResult ->
                    ScreenControl.screenshot(onResult)
                }
            }
            if (bitmap == null) {
                return nodeInvokeError(
                    "SCREENSHOT_UNAVAILABLE",
                    "accessibility screenshot failed (service not connected, rate-limited, or secure window)",
                )
            }
            withContext(Dispatchers.Default) {
                encodeCapture(bitmap, maxWidth, quality, usePng)
            }
        } catch (err: CancellationException) {
            throw err
        } catch (err: Throwable) {
            InvokeResult.error(
                code = "SCREENSHOT_FAILED",
                message = err.message ?: "screenshot failed",
            )
        }
    }

    private fun encodeCapture(
        bitmap: Bitmap,
        maxWidth: Int,
        quality: Int,
        usePng: Boolean,
    ): InvokeResult {
        val screenWidth = bitmap.width
        val screenHeight = bitmap.height
        val (width, height) = captureScaledSize(screenWidth, screenHeight, maxWidth)
        var scaled: Bitmap? = null
        try {
            val target =
                if (width == screenWidth && height == screenHeight) {
                    bitmap
                } else {
                    Bitmap.createScaledBitmap(bitmap, width, height, true).also { scaled = it }
                }
            val out = ByteArrayOutputStream()
            val compressFormat =
                if (usePng) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
            if (!target.compress(compressFormat, quality, out) || out.size() == 0) {
                return nodeInvokeError("SCREENSHOT_FAILED", "screenshot encoding failed")
            }
            val mime = if (usePng) "image/png" else "image/jpeg"
            return InvokeResult.ok(
                Json.encodeToString(
                    buildJsonObject {
                        put("format", if (usePng) "png" else "jpeg")
                        put("mimeType", mime)
                        put("base64", Base64.getEncoder().encodeToString(out.toByteArray()))
                        put("width", width)
                        put("height", height)
                        put("screenWidth", screenWidth)
                        put("screenHeight", screenHeight)
                        put("scale", if (width > 0) screenWidth.toDouble() / width else 1.0)
                    },
                ),
            )
        } finally {
            scaled?.recycle()
            bitmap.recycle()
        }
    }

    /** Handles mobile.ui.tap at screen coordinates. */
    suspend fun handleTap(paramsJson: String?): InvokeResult {
        val (x, y) = parseTapTarget(paramsJson)
        if (x.isNaN() || y.isNaN()) {
            return nodeInvokeError("INVALID_REQUEST", "tap requires numeric x and y")
        }
        val ok = ScreenControl.tap(x, y)
        return if (ok) InvokeResult.ok(Json.encodeToString(buildJsonObject { put("clicked", true) }))
        else nodeInvokeError("ACCESSIBILITY_UNAVAILABLE", "accessibility service is not connected")
    }

    /** Handles mobile.ui.swipe between two coordinate pairs. */
    suspend fun handleSwipe(paramsJson: String?): InvokeResult {
        val (x1, y1, x2, y2) = parseSwipeTarget(paramsJson)
        if (x1.isNaN() || y1.isNaN() || x2.isNaN() || y2.isNaN()) {
            return nodeInvokeError("INVALID_REQUEST", "swipe requires numeric x1, y1, x2, y2")
        }
        val ok = ScreenControl.swipe(x1, y1, x2, y2)
        return if (ok) InvokeResult.ok(Json.encodeToString(buildJsonObject { put("swiped", true) }))
        else nodeInvokeError("ACCESSIBILITY_UNAVAILABLE", "accessibility service is not connected")
    }

    /** Handles mobile.ui.setText into the focused input field. */
    suspend fun handleSetText(paramsJson: String?): InvokeResult {
        val text = parseSetText(paramsJson)
        if (text.isNullOrBlank()) {
            return nodeInvokeError("INVALID_REQUEST", "setText requires non-empty text")
        }
        val ok = ScreenControl.setText(text)
        return if (ok) InvokeResult.ok(Json.encodeToString(buildJsonObject { put("setText", true) }))
        else nodeInvokeError("ACCESSIBILITY_UNAVAILABLE", "accessibility service is not connected")
    }

    // ---------------------------------------------------------------- helpers

    private fun parseTapTarget(paramsJson: String?): Pair<Float, Float> {
        val params = parseJsonParamsObject(paramsJson) ?: return Float.NaN to Float.NaN
        val x = params.readNumber("x") ?: return Float.NaN to Float.NaN
        val y = params.readNumber("y") ?: return Float.NaN to Float.NaN
        return x to y
    }

    private fun parseSwipeTarget(paramsJson: String?): FloatArray {
        val params = parseJsonParamsObject(paramsJson) ?: return FLOAT_ARRAY_NAN
        val x1 = params.readNumber("x1") ?: return FLOAT_ARRAY_NAN
        val y1 = params.readNumber("y1") ?: return FLOAT_ARRAY_NAN
        val x2 = params.readNumber("x2") ?: return FLOAT_ARRAY_NAN
        val y2 = params.readNumber("y2") ?: return FLOAT_ARRAY_NAN
        return floatArrayOf(x1, y1, x2, y2)
    }

    private fun parseSetText(paramsJson: String?): String? {
        val params = parseJsonParamsObject(paramsJson) ?: return null
        return params.readString("text")
    }

    /** Reads a JSON number as float, tolerating string-encoded numbers. */
    private fun JsonObject.readNumber(key: String): Float? {
        val raw = readJsonPrimitive(this, key)?.contentOrNull?.trim() ?: return null
        return raw.toFloatOrNull() ?: raw.toDoubleOrNull()?.toFloat()
    }

    private fun JsonObject.readString(key: String): String? =
        readJsonPrimitive(this, key)?.contentOrNull?.takeIf { it.isNotEmpty() }

    private suspend fun suspendCancellableBitmap(
        start: (onResult: (Bitmap?) -> Unit) -> Unit,
    ): Bitmap? =
        withTimeoutOrNull(SCREENSHOT_TIMEOUT_MS) {
            suspendCancellableCoroutine { cont ->
                val settled = AtomicBoolean(false)
                start { bitmap ->
                    if (!settled.compareAndSet(false, true)) {
                        bitmap?.recycle()
                        return@start
                    }
                    if (cont.isActive) {
                        cont.resume(bitmap)
                    } else {
                        // Caller already cancelled/timed out: free the frame
                        // instead of leaking a full-screen bitmap to GC.
                        bitmap?.recycle()
                    }
                }
            }
        }

    private companion object {
        const val SCREENSHOT_TIMEOUT_MS = 5_000L
    }

}

internal const val DEFAULT_CAPTURE_MAX_WIDTH = 1080
internal const val MIN_CAPTURE_MAX_WIDTH = 320
internal const val MAX_CAPTURE_MAX_WIDTH = 1200
internal const val DEFAULT_CAPTURE_QUALITY = 80

/** Downscales to maxWidth preserving aspect ratio; never upscales. */
internal fun captureScaledSize(width: Int, height: Int, maxWidth: Int): Pair<Int, Int> {
    if (width <= maxWidth || width <= 0) return width to height
    val scaledHeight = (height.toDouble() * maxWidth / width).toInt().coerceAtLeast(1)
    return maxWidth to scaledHeight
}
