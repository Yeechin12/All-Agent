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

    /** Handles mobile.screen.capture: returns the screen as a base64 PNG. */
    suspend fun handleCapture(_paramsJson: String?): InvokeResult {
        if (!captureMutex.tryLock()) {
            return nodeInvokeError("SCREENSHOT_BUSY", "another screen capture is in progress")
        }
        try {
            return captureLocked()
        } finally {
            captureMutex.unlock()
        }
    }

    private suspend fun captureLocked(): InvokeResult =
        withContext(Dispatchers.Main) {
            try {
                val bitmap = suspendCancellableBitmap { onResult ->
                    ScreenControl.screenshot(onResult)
                }
                if (bitmap == null) {
                    return@withContext nodeInvokeError(
                        "SCREENSHOT_UNAVAILABLE",
                        "accessibility screenshot failed (service not connected, rate-limited, or secure window)",
                    )
                }
                val width = bitmap.width
                val height = bitmap.height
                val (bytes, mime) =
                    try {
                        compressPng(bitmap)
                    } finally {
                        bitmap.recycle()
                    }
                InvokeResult.ok(
                    Json.encodeToString(
                        buildJsonObject {
                            put("mimeType", mime)
                            put("width", width)
                            put("height", height)
                            put("image", "data:$mime;base64,${Base64.getEncoder().encodeToString(bytes)}")
                        },
                    ),
                )
            } catch (err: CancellationException) {
                throw err
            } catch (err: Throwable) {
                InvokeResult.error(
                    code = "SCREENSHOT_FAILED",
                    message = err.message ?: "screenshot failed",
                )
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

    private fun compressPng(bitmap: Bitmap): Pair<ByteArray, String> {
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        return out.toByteArray() to "image/png"
    }
}
