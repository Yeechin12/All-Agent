package ai.openclaw.app.screencontrol

import android.graphics.Point
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

/**
 * Facade over [AutoAccessibilityService]. Business code depends on this
 * object only; the service binds only after the user enables accessibility
 * in system settings.
 *
 * Gesture calls suspend until the system reports completion/cancellation
 * (with a timeout), so callers never report success for a gesture that was
 * rejected or cancelled. Callers serialize actions themselves.
 */
object ScreenControl {

    /** True once the user has enabled the accessibility service. */
    fun isReady(): Boolean = AutoAccessibilityService.instance != null

    fun isKeyguardLocked(): Boolean =
        AutoAccessibilityService.instance?.isKeyguardLocked() ?: false

    fun foregroundPackage(): String? = AutoAccessibilityService.instance?.foregroundPackage()

    fun orientationName(): String =
        AutoAccessibilityService.instance?.orientationName() ?: "undefined"

    /** Real screen size (including system bars), matching screenshot coordinates. */
    fun realScreenSize(): Point? = AutoAccessibilityService.instance?.realScreenSize()

    suspend fun tap(x: Float, y: Float): Boolean =
        gesture(TAP_DURATION_MS) { service, onResult -> service.tap(x, y, onResult = onResult) }

    suspend fun longPress(x: Float, y: Float, durationMs: Long = 600): Boolean =
        gesture(durationMs) { service, onResult -> service.longPress(x, y, durationMs, onResult) }

    suspend fun swipe(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long = 300,
    ): Boolean =
        gesture(durationMs) { service, onResult ->
            service.swipe(x1, y1, x2, y2, durationMs, onResult)
        }

    private suspend fun gesture(
        durationMs: Long,
        start: (AutoAccessibilityService, (Boolean) -> Unit) -> Unit,
    ): Boolean {
        val service = AutoAccessibilityService.instance ?: return false
        // Timeout must outlast the gesture itself: a 5 s long-press with a
        // 5 s timeout reports failure for an action that actually ran, and
        // releases the caller's mutex while the finger is still down.
        return withTimeoutOrNull(gestureTimeoutMs(durationMs)) {
            suspendCancellableCoroutine { cont ->
                start(service) { ok ->
                    if (cont.isActive) cont.resume(ok)
                }
            }
        } ?: false
    }

    fun back(): Boolean = AutoAccessibilityService.instance?.back() ?: false

    fun home(): Boolean = AutoAccessibilityService.instance?.home() ?: false

    fun setText(
        text: String,
        expectedPackage: String? = null,
    ): AutoAccessibilityService.SetTextResult =
        AutoAccessibilityService.instance?.setText(text, expectedPackage)
            ?: AutoAccessibilityService.SetTextResult.UNAVAILABLE

    fun clickTextUnique(text: String): AutoAccessibilityService.ClickTextResult =
        AutoAccessibilityService.instance?.clickTextUnique(text)
            ?: AutoAccessibilityService.ClickTextResult.Failed

    /**
     * On-demand screenshot through the accessibility service (API 30+;
     * the app minSdk is 31). Callbacks with null on failure.
     */
    fun screenshot(onResult: (AutoAccessibilityService.CaptureFrame?) -> Unit) {
        AutoAccessibilityService.instance?.screenshot(onResult)
            ?: onResult(null)
    }

    private const val TAP_DURATION_MS = 40L
}

/** Gesture wait budget: the gesture duration plus completion slack. */
internal fun gestureTimeoutMs(durationMs: Long): Long =
    durationMs.coerceAtLeast(1L) + GESTURE_TIMEOUT_SLACK_MS

internal const val GESTURE_TIMEOUT_SLACK_MS = 2_000L
