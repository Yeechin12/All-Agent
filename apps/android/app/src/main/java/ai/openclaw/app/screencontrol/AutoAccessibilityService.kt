package ai.openclaw.app.screencontrol

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.annotation.TargetApi
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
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
        val gesture = GestureDescription.Builder()
            .addStroke(
                GestureDescription.StrokeDescription(
                    path,
                    0L,
                    durationMs.coerceAtLeast(1L),
                ),
            )
            .build()

        val accepted = try {
            dispatchGesture(
                gesture,
                object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        onResult?.invoke(true)
                    }

                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        onResult?.invoke(false)
                    }
                },
                main,
            )
        } catch (t: Throwable) {
            // Service unbinding mid-gesture etc.: report failure, never throw
            // through the invoke path as an untyped error.
            false
        }

        if (!accepted) onResult?.invoke(false)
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

    fun recents(): Boolean = runCatching { performGlobalAction(GLOBAL_ACTION_RECENTS) }.getOrDefault(false)

    // ------------------------------------------------- node-level operations

    /**
     * Writes text into the currently focused input field (ACTION_SET_TEXT).
     * Uses the service-level focus search so split-screen/floating windows
     * work, refuses password fields, and re-checks focus right before acting
     * so text cannot land in a field that lost focus in between.
     */
    fun setText(text: String): Boolean {
        val focused = try {
            findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
        } catch (t: Throwable) {
            null
        } ?: return false
        try {
            if (focused.isPassword || !focused.isEditable) return false
            val packageName = focused.packageName?.toString()
            if (!focused.refresh()) return false
            if (!focused.isFocused || focused.isPassword) return false
            if (focused.packageName?.toString() != packageName) return false
            val args = Bundle().apply {
                putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                    text,
                )
            }
            return try {
                focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
            } catch (t: Throwable) {
                false
            }
        } finally {
            recycleQuietly(focused)
        }
    }

    /** Clicks the nearest visible control matching [text], if any. */
    fun clickText(text: String): Boolean {
        val root = rootInActiveWindow ?: return false
        try {
            val matches = try {
                root.findAccessibilityNodeInfosByText(text)
            } catch (t: Throwable) {
                return false
            }
            for (node in matches) {
                val chain = mutableListOf<AccessibilityNodeInfo>()
                try {
                    var current: AccessibilityNodeInfo? = node
                    while (current != null) {
                        chain.add(current)
                        if (current.isClickable) {
                            return try {
                                current.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                            } catch (t: Throwable) {
                                false
                            }
                        }
                        current = current.parent
                    }
                } finally {
                    // node itself is in chain; recycle every collected node once.
                    chain.forEach(::recycleQuietly)
                }
            }
            return false
        } finally {
            recycleQuietly(root)
        }
    }

    @Suppress("DEPRECATION")
    private fun recycleQuietly(node: AccessibilityNodeInfo) {
        // Node pooling still applies on API 31-32 (minSdk 31); recycle is a
        // no-op on newer versions.
        runCatching { node.recycle() }
    }
}
