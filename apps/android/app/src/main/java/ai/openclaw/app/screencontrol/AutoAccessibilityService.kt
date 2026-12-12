package ai.openclaw.app.screencontrol

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.annotation.TargetApi
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.graphics.Bitmap
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.util.Collections
import java.util.IdentityHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Accessibility service for computer-use: touch gestures, global actions,
 * and on-demand screenshots. Users must enable it in system settings:
 * Settings -> Accessibility -> OpenClaw Screen Control.
 *
 * All coordinates are screen pixel coordinates (origin top-left), matching
 * the screenshot coordinate space.
 */
class AutoAccessibilityService : AccessibilityService() {

    companion object {
        @Volatile
        var instance: AutoAccessibilityService? = null
            private set

        private val _isConnected = MutableStateFlow(false)

        /** True while the service is bound; drives capability broadcast refresh. */
        val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()
    }

    private val main = Handler(Looper.getMainLooper())

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        _isConnected.value = true
    }

    override fun onUnbind(intent: Intent?): Boolean {
        if (instance === this) {
            instance = null
            _isConnected.value = false
        }
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        if (instance === this) {
            instance = null
            _isConnected.value = false
        }
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit

    override fun onInterrupt() = Unit

    // ---------------------------------------------------------------- gestures

    fun tap(x: Float, y: Float, durationMs: Long = 40, onResult: ((Boolean) -> Unit)? = null) {
        dispatch(Path().apply { moveTo(x, y) }, durationMs, onResult)
    }

    fun longPress(x: Float, y: Float, durationMs: Long = 600, onResult: ((Boolean) -> Unit)? = null) {
        dispatch(Path().apply { moveTo(x, y) }, durationMs, onResult)
    }

    fun swipe(
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        durationMs: Long = 300,
        onResult: ((Boolean) -> Unit)? = null,
    ) {
        val path = Path().apply {
            moveTo(x1, y1)
            lineTo(x2, y2)
        }
        dispatch(path, durationMs, onResult)
    }

    private fun dispatch(path: Path, durationMs: Long, onResult: ((Boolean) -> Unit)?) {
        // Exactly one callback: rejection, cancellation, and completion race.
        val settled = AtomicBoolean(false)
        fun settle(ok: Boolean) {
            if (settled.compareAndSet(false, true)) onResult?.invoke(ok)
        }
        val accepted = try {
            val gesture = GestureDescription.Builder()
                .addStroke(
                    GestureDescription.StrokeDescription(
                        path,
                        0L,
                        durationMs.coerceAtLeast(1L),
                    ),
                )
                .build()
            dispatchGesture(
                gesture,
                object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        settle(true)
                    }

                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        settle(false)
                    }
                },
                main,
            )
        } catch (t: Throwable) {
            // Gesture construction (bad coordinates) or service unbinding
            // mid-gesture: report failure, never throw through the invoke
            // path as an untyped error.
            false
        }
        if (!accepted) settle(false)
    }

    // ---------------------------------------------------------------- screenshot

    /**
     * Available since API 30; the app's minSdk is 31, so this path always
     * applies. Rate-limited by the system (~3/s). Fails with null when
     * unauthorized, rate-limited, or the window is FLAG_SECURE.
     */
    fun screenshot(onResult: (Bitmap?) -> Unit) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                screenshotApi30(onResult)
            } else {
                onResult(null)
            }
        } catch (t: Throwable) {
            onResult(null)
        }
    }

    @TargetApi(Build.VERSION_CODES.R)
    private fun screenshotApi30(onResult: (Bitmap?) -> Unit) {
        takeScreenshot(
            Display.DEFAULT_DISPLAY,
            mainExecutor,
            object : TakeScreenshotCallback {
                override fun onSuccess(result: ScreenshotResult) {
                    val buffer = result.hardwareBuffer
                    val bitmap = try {
                        Bitmap.wrapHardwareBuffer(buffer, result.colorSpace)
                            ?.copy(Bitmap.Config.ARGB_8888, false)
                    } catch (t: Throwable) {
                        null
                    } finally {
                        buffer.close()
                    }
                    onResult(bitmap)
                }

                override fun onFailure(errorCode: Int) {
                    onResult(null)
                }
            },
        )
    }

    // ------------------------------------------------------------ global actions

    fun back(): Boolean = runCatching { performGlobalAction(GLOBAL_ACTION_BACK) }.getOrDefault(false)

    fun home(): Boolean = runCatching { performGlobalAction(GLOBAL_ACTION_HOME) }.getOrDefault(false)

    // ------------------------------------------------- node-level operations

    /**
     * Writes text into the currently focused input field (ACTION_SET_TEXT).
     * Uses the service-level focus search so split-screen/floating windows
     * work, refuses password fields, and re-checks focus (and the expected
     * foreground package, when given) right before acting so text cannot
     * land in a field that lost focus or in the wrong app.
     */
    fun setText(text: String, expectedPackage: String? = null): SetTextResult {
        val focused = try {
            findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        } catch (t: Throwable) {
            null
        } ?: return SetTextResult.UNAVAILABLE
        try {
            if (focused.isPassword || !focused.isEditable) return SetTextResult.UNAVAILABLE
            val packageName = focused.packageName?.toString()
            if (expectedPackage != null && packageName != expectedPackage) {
                return SetTextResult.TARGET_STALE
            }
            if (!focused.refresh()) return SetTextResult.UNAVAILABLE
            if (!focused.isFocused || focused.isPassword) return SetTextResult.UNAVAILABLE
            if (focused.packageName?.toString() != packageName) return SetTextResult.TARGET_STALE
            val args = Bundle().apply {
                putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                    text,
                )
            }
            val ok = try {
                focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
            } catch (t: Throwable) {
                false
            }
            return if (ok) SetTextResult.OK else SetTextResult.UNAVAILABLE
        } finally {
            recycleQuietly(focused)
        }
    }

    enum class SetTextResult { OK, UNAVAILABLE, TARGET_STALE }

    /** Outcome of [clickTextUnique]. */
    sealed interface ClickTextResult {
        data object Clicked : ClickTextResult
        data object NotFound : ClickTextResult
        data class Ambiguous(val candidates: Int) : ClickTextResult
        data object Failed : ClickTextResult
    }

    /**
     * Clicks the control matching [text] only when exactly one distinct
     * clickable target matches; multiple targets are reported instead of
     * guessing (e.g. two "发送" buttons). Every node touched — matches and
     * their ancestor chains — is recycled exactly once.
     */
    fun clickTextUnique(text: String): ClickTextResult {
        val root = rootInActiveWindow ?: return ClickTextResult.NotFound
        val toRecycle: MutableSet<AccessibilityNodeInfo> =
            Collections.newSetFromMap(IdentityHashMap())
        toRecycle.add(root)
        try {
            val matches = try {
                root.findAccessibilityNodeInfosByText(text)
            } catch (t: Throwable) {
                return ClickTextResult.Failed
            }
            toRecycle.addAll(matches)
            // Distinct clickable ancestors: a text node and its parent often
            // both match but resolve to the same button — that is one target.
            val targets = mutableListOf<AccessibilityNodeInfo>()
            for (node in matches) {
                var current: AccessibilityNodeInfo? = node
                while (current != null) {
                    toRecycle.add(current)
                    if (current.isClickable) {
                        if (targets.none { it === current }) targets.add(current)
                        break
                    }
                    current = current.parent
                }
            }
            return when {
                targets.isEmpty() -> ClickTextResult.NotFound
                targets.size > 1 -> ClickTextResult.Ambiguous(targets.size)
                else -> {
                    val ok = try {
                        targets.single().performAction(AccessibilityNodeInfo.ACTION_CLICK)
                    } catch (t: Throwable) {
                        false
                    }
                    if (ok) ClickTextResult.Clicked else ClickTextResult.Failed
                }
            }
        } finally {
            toRecycle.forEach(::recycleQuietly)
        }
    }

    /** Package of the active window, for capture metadata and target checks. */
    fun foregroundPackage(): String? {
        val root = rootInActiveWindow ?: return null
        try {
            return root.packageName?.toString()
        } finally {
            recycleQuietly(root)
        }
    }

    fun isKeyguardLocked(): Boolean =
        runCatching {
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == true
        }.getOrDefault(false)

    fun orientationName(): String =
        when (resources.configuration.orientation) {
            Configuration.ORIENTATION_PORTRAIT -> "portrait"
            Configuration.ORIENTATION_LANDSCAPE -> "landscape"
            else -> "undefined"
        }

    /** Real display size (including system bars), matching screenshot pixels. */
    @Suppress("DEPRECATION")
    fun realScreenSize(): Point? =
        runCatching {
            val manager = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
            val display = manager?.getDisplay(Display.DEFAULT_DISPLAY) ?: return null
            Point().also { display.getRealSize(it) }
        }.getOrNull()

    @Suppress("DEPRECATION")
    private fun recycleQuietly(node: AccessibilityNodeInfo) {
        // Node pooling still applies on API 31-32 (minSdk 31); recycle is a
        // no-op on newer versions.
        runCatching { node.recycle() }
    }
}
