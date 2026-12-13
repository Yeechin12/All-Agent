package ai.openclaw.app.node

import ai.openclaw.app.gateway.InvokeResult
import ai.openclaw.app.screencontrol.AutoAccessibilityService
import ai.openclaw.app.screencontrol.ScreenControl
import android.graphics.Bitmap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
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

/**
 * Gateway screen-control commands backed by the accessibility service.
 *
 * All commands share one mutex: a tap waits for the previous gesture, and a
 * capture after a tap sees the settled UI instead of the pre-tap frame.
 * Captures fail fast with SCREENSHOT_BUSY instead of queueing a stale frame.
 *
 * Params are strictly typed (numbers must be JSON numbers, text must be a
 * JSON string) so what the operator approval prompt shows is exactly what
 * executes. Coordinate/text actions carry expectedPackage (required by the
 * plugin policy): when the foreground app no longer matches the captured
 * screen, the action is refused with TARGET_STALE instead of tapping the
 * wrong app.
 */
class ScreenControlHandler {

    private val actionMutex = Mutex()

    /** True when the accessibility service is bound (user enabled it in settings). */
    fun isReady(): Boolean = ScreenControl.isReady()

    /**
     * Handles mobile.screen.capture: returns the screen as base64 image data.
     *
     * Params (all optional): maxWidth (default 1080, clamped 320..1200 so the
     * image stays within downstream tool-image limits), quality (JPEG,
     * default 80), format ("jpeg" default, or "png"). The payload reports the
     * returned image size, the original screen size, the scale between them
     * (tap/swipe coordinates are screen pixels), plus packageName,
     * timestampMs, and orientation so callers can bind follow-up actions to
     * this frame via expectedPackage.
     */
    suspend fun handleCapture(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val maxWidth = when (val raw = params.strictNumber("maxWidth")) {
            is StrictNumber.Absent -> DEFAULT_CAPTURE_MAX_WIDTH
            is StrictNumber.Invalid -> return invalidRequest("maxWidth must be a number")
            is StrictNumber.Value -> raw.value.toInt()
        }.coerceIn(MIN_CAPTURE_MAX_WIDTH, MAX_CAPTURE_MAX_WIDTH)
        val quality = when (val raw = params.strictNumber("quality")) {
            is StrictNumber.Absent -> DEFAULT_CAPTURE_QUALITY
            is StrictNumber.Invalid -> return invalidRequest("quality must be a number")
            is StrictNumber.Value -> raw.value.toInt()
        }.coerceIn(1, 100)
        val format = when (val raw = params.strictString("format")) {
            is StrictString.Absent -> null
            is StrictString.Invalid -> return invalidRequest("format must be a string")
            is StrictString.Value -> raw.value.lowercase()
        }
        val usePng = format == "png"
        if (!actionMutex.tryLock()) {
            return nodeInvokeError("SCREENSHOT_BUSY", "another screen action is in progress")
        }
        try {
            lockedCheck()?.let { return it }
            return captureLocked(maxWidth, quality, usePng)
        } finally {
            actionMutex.unlock()
        }
    }

    private suspend fun captureLocked(
        maxWidth: Int,
        quality: Int,
        usePng: Boolean,
    ): InvokeResult {
        return try {
            val frame = withContext(Dispatchers.Main) {
                suspendCancellableFrame { onResult ->
                    ScreenControl.screenshot(onResult)
                }
            }
            if (frame == null) {
                return nodeInvokeError(
                    "SCREENSHOT_UNAVAILABLE",
                    "accessibility screenshot failed (service not connected, rate-limited, or secure window)",
                )
            }
            withContext(Dispatchers.Default) {
                encodeCapture(frame, maxWidth, quality, usePng)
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
        frame: AutoAccessibilityService.CaptureFrame,
        maxWidth: Int,
        quality: Int,
        usePng: Boolean,
    ): InvokeResult {
        val bitmap = frame.bitmap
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
                        // Metadata captured with the pixels, not at encode
                        // time: the foreground app may have changed since.
                        frame.packageName?.let { put("packageName", it) }
                        put("timestampMs", frame.timestampMs)
                        put("orientation", frame.orientation)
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
        val params = parseJsonParamsObject(paramsJson)
        val x = params.coordinate("x") ?: return invalidRequest("tap requires numeric x and y")
        val y = params.coordinate("y") ?: return invalidRequest("tap requires numeric x and y")
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected)?.let { return@withLock it }
            coordinatesOutOfBounds(x to y)?.let { return@withLock it }
            val ok = ScreenControl.tap(x, y)
            if (ok) okJson("clicked")
            else gestureFailed()
        }
    }

    /** Handles mobile.ui.longPress at screen coordinates. */
    suspend fun handleLongPress(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val x = params.coordinate("x") ?: return invalidRequest("longPress requires numeric x and y")
        val y = params.coordinate("y") ?: return invalidRequest("longPress requires numeric x and y")
        val durationMs = when (val raw = params.strictNumber("durationMs")) {
            is StrictNumber.Absent -> DEFAULT_LONG_PRESS_MS
            is StrictNumber.Invalid -> return invalidRequest("durationMs must be a number")
            is StrictNumber.Value -> raw.value.toLong()
        }.coerceIn(100L, 5_000L)
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected)?.let { return@withLock it }
            coordinatesOutOfBounds(x to y)?.let { return@withLock it }
            val ok = ScreenControl.longPress(x, y, durationMs)
            if (ok) okJson("longPressed")
            else gestureFailed()
        }
    }

    /** Handles mobile.ui.swipe between two coordinate pairs. */
    suspend fun handleSwipe(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val x1 = params.coordinate("x1") ?: return invalidRequest("swipe requires numeric x1, y1, x2, y2")
        val y1 = params.coordinate("y1") ?: return invalidRequest("swipe requires numeric x1, y1, x2, y2")
        val x2 = params.coordinate("x2") ?: return invalidRequest("swipe requires numeric x1, y1, x2, y2")
        val y2 = params.coordinate("y2") ?: return invalidRequest("swipe requires numeric x1, y1, x2, y2")
        val durationMs = when (val raw = params.strictNumber("durationMs")) {
            is StrictNumber.Absent -> DEFAULT_SWIPE_MS
            is StrictNumber.Invalid -> return invalidRequest("durationMs must be a number")
            is StrictNumber.Value -> raw.value.toLong()
        }.coerceIn(50L, 5_000L)
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected)?.let { return@withLock it }
            coordinatesOutOfBounds(x1 to y1, x2 to y2)?.let { return@withLock it }
            val ok = ScreenControl.swipe(x1, y1, x2, y2, durationMs)
            if (ok) okJson("swiped")
            else gestureFailed()
        }
    }

    /**
     * Handles mobile.ui.setText into the focused input field. Empty text is
     * valid and clears the field; whitespace is written as given.
     */
    suspend fun handleSetText(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val text = when (val raw = params.strictString("text")) {
            is StrictString.Absent -> return invalidRequest("setText requires text")
            is StrictString.Invalid -> return invalidRequest("text must be a string")
            is StrictString.Value -> raw.value
        }
        if (text.length > MAX_SET_TEXT_LENGTH) {
            return invalidRequest("text exceeds $MAX_SET_TEXT_LENGTH characters")
        }
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected)?.let { return@withLock it }
            when (ScreenControl.setText(text, expected)) {
                AutoAccessibilityService.SetTextResult.OK -> okJson("setText")
                AutoAccessibilityService.SetTextResult.TARGET_STALE -> targetStale(expected)
                AutoAccessibilityService.SetTextResult.UNAVAILABLE ->
                    nodeInvokeError(
                        "ACCESSIBILITY_UNAVAILABLE",
                        "no editable focused field, or accessibility service is not connected",
                    )
            }
        }
    }

    /**
     * Handles mobile.ui.clickText: clicks the unique control matching the
     * text. Ambiguous matches are refused with the candidate count.
     */
    suspend fun handleClickText(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val text = when (val raw = params.strictString("text")) {
            is StrictString.Absent -> return invalidRequest("clickText requires text")
            is StrictString.Invalid -> return invalidRequest("text must be a string")
            is StrictString.Value -> raw.value
        }
        if (text.isBlank() || text.length > MAX_CLICK_TEXT_LENGTH) {
            return invalidRequest("clickText text must be 1..$MAX_CLICK_TEXT_LENGTH characters")
        }
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected)?.let { return@withLock it }
            when (val result = ScreenControl.clickTextUnique(text)) {
                AutoAccessibilityService.ClickTextResult.Clicked -> okJson("clicked")
                AutoAccessibilityService.ClickTextResult.NotFound ->
                    nodeInvokeError("TARGET_NOT_FOUND", "no clickable control matches the text")
                is AutoAccessibilityService.ClickTextResult.Ambiguous ->
                    nodeInvokeError(
                        "TARGET_AMBIGUOUS",
                        "${result.candidates} clickable controls match the text; capture and tap coordinates instead",
                    )
                AutoAccessibilityService.ClickTextResult.Failed -> gestureFailed()
            }
        }
    }

    /** Handles mobile.ui.back (system Back). */
    suspend fun handleBack(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected)?.let { return@withLock it }
            if (ScreenControl.back()) okJson("back") else gestureFailed()
        }
    }

    /** Handles mobile.ui.home (system Home). */
    suspend fun handleHome(paramsJson: String?): InvokeResult {
        val params = parseJsonParamsObject(paramsJson)
        val (expectedValid, expected) = expectedPackage(params)
        if (!expectedValid) return invalidRequest("expectedPackage must be a string")
        return actionMutex.withLock {
            preActionCheck(expected, checkPackage = false)?.let { return@withLock it }
            if (ScreenControl.home()) okJson("home") else gestureFailed()
        }
    }

    // ---------------------------------------------------------------- checks

    /** Null when the device is usable; DEVICE_LOCKED error otherwise. */
    private fun lockedCheck(): InvokeResult? =
        if (ScreenControl.isKeyguardLocked()) {
            nodeInvokeError("DEVICE_LOCKED", "device is locked; unlock it before screen control")
        } else {
            null
        }

    /**
     * Pre-action gate inside the mutex: service bound, device unlocked, and
     * foreground package still matches the captured frame when bound.
     */
    private fun preActionCheck(
        expectedPackage: String?,
        checkPackage: Boolean = true,
    ): InvokeResult? {
        if (!ScreenControl.isReady()) {
            return nodeInvokeError(
                "ACCESSIBILITY_UNAVAILABLE",
                "accessibility service is not connected",
            )
        }
        lockedCheck()?.let { return it }
        if (checkPackage && expectedPackage != null &&
            ScreenControl.foregroundPackage() != expectedPackage
        ) {
            return targetStale(expectedPackage)
        }
        return null
    }

    private fun targetStale(expectedPackage: String?): InvokeResult =
        nodeInvokeError(
            "TARGET_STALE",
            "foreground app no longer matches expectedPackage ${expectedPackage ?: ""}; capture again".trim(),
        )

    private fun gestureFailed(): InvokeResult =
        nodeInvokeError("GESTURE_FAILED", "gesture was rejected, cancelled, or timed out")

    private fun invalidRequest(message: String): InvokeResult =
        nodeInvokeError("INVALID_REQUEST", message)

    private fun okJson(key: String): InvokeResult =
        InvokeResult.ok(Json.encodeToString(buildJsonObject { put(key, true) }))

    // ---------------------------------------------------------------- params

    private sealed interface StrictNumber {
        data object Absent : StrictNumber
        data object Invalid : StrictNumber
        data class Value(val value: Double) : StrictNumber
    }

    private sealed interface StrictString {
        data object Absent : StrictString
        data object Invalid : StrictString
        data class Value(val value: String) : StrictString
    }

    /** JSON numbers only: string-encoded numbers are rejected, not coerced. */
    private fun JsonObject?.strictNumber(key: String): StrictNumber {
        val primitive = readJsonPrimitive(this, key) ?: return StrictNumber.Absent
        if (primitive.isString) return StrictNumber.Invalid
        val value = primitive.contentOrNull?.toDoubleOrNull() ?: return StrictNumber.Invalid
        return if (value.isFinite()) StrictNumber.Value(value) else StrictNumber.Invalid
    }

    /** JSON strings only: numbers/booleans are rejected, not stringified. */
    private fun JsonObject?.strictString(key: String): StrictString {
        val primitive = readJsonPrimitive(this, key) ?: return StrictString.Absent
        if (!primitive.isString) return StrictString.Invalid
        return StrictString.Value(primitive.contentOrNull ?: return StrictString.Invalid)
    }

    /**
     * A screen-pixel coordinate: finite and non-negative. Display bounds
     * are checked inside the action mutex (see [coordinatesOutOfBounds]),
     * because the display can rotate while the action queues. Null means
     * invalid.
     */
    private fun JsonObject?.coordinate(key: String): Float? {
        val value = (strictNumber(key) as? StrictNumber.Value)?.value ?: return null
        if (value < 0) return null
        return value.toFloat()
    }

    /** Error when any point falls outside the current display; null when usable. */
    private fun coordinatesOutOfBounds(vararg points: Pair<Float, Float>): InvokeResult? {
        val size = ScreenControl.realScreenSize() ?: return null
        return if (pointsWithinDisplay(points.toList(), size.x, size.y)) {
            null
        } else {
            invalidRequest("coordinates outside the current display bounds; capture again")
        }
    }

    /** Optional expectedPackage as (valid, package); absent is valid with null. */
    private fun expectedPackage(params: JsonObject?): Pair<Boolean, String?> =
        when (val raw = params.strictString("expectedPackage")) {
            is StrictString.Absent -> true to null
            is StrictString.Invalid -> false to null
            is StrictString.Value ->
                if (raw.value.isBlank()) false to null else true to raw.value
        }

    private suspend fun suspendCancellableFrame(
        start: (onResult: (AutoAccessibilityService.CaptureFrame?) -> Unit) -> Unit,
    ): AutoAccessibilityService.CaptureFrame? =
        withTimeoutOrNull(SCREENSHOT_TIMEOUT_MS) {
            suspendCancellableCoroutine { cont ->
                val settled = AtomicBoolean(false)
                start { frame ->
                    if (!settled.compareAndSet(false, true)) {
                        frame?.bitmap?.recycle()
                        return@start
                    }
                    if (cont.isActive) {
                        cont.resume(frame)
                    } else {
                        // Caller already cancelled/timed out: free the frame
                        // instead of leaking a full-screen bitmap to GC.
                        frame?.bitmap?.recycle()
                    }
                }
            }
        }

    private companion object {
        const val SCREENSHOT_TIMEOUT_MS = 5_000L
        const val DEFAULT_LONG_PRESS_MS = 600L
        const val DEFAULT_SWIPE_MS = 300L
        const val MAX_SET_TEXT_LENGTH = 10_000
        const val MAX_CLICK_TEXT_LENGTH = 200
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

/**
 * True when every point lies inside a display of the given size. Unknown
 * or degenerate sizes cannot prove a point wrong, so they pass; the
 * gesture itself will fail honestly if the point is unreachable.
 */
internal fun pointsWithinDisplay(
    points: List<Pair<Float, Float>>,
    displayWidth: Int,
    displayHeight: Int,
): Boolean {
    if (displayWidth <= 0 || displayHeight <= 0) return true
    return points.all { (x, y) ->
        x >= 0f && y >= 0f && x < displayWidth && y < displayHeight
    }
}
