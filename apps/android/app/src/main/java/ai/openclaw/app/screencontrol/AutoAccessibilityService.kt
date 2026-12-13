package ai.openclaw.app.screencontrol

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.annotation.TargetApi
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Point
import android.graphics.Rect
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

        private const val MAX_CLICK_TEXT_NODES = 10_000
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

    /** A captured frame plus metadata read when the pixels arrived. */
    data class CaptureFrame(
        val bitmap: Bitmap,
        val packageName: String?,
        val timestampMs: Long,
        val orientation: String,
    )

    /**
     * Available since API 30; the app's minSdk is 31, so this path always
     * applies. Rate-limited by the system (~3/s). Fails with null when
     * unauthorized, rate-limited, the window is FLAG_SECURE, or the
     * foreground app changed mid-capture.
     */
    fun screenshot(onResult: (CaptureFrame?) -> Unit) {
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
    private fun screenshotApi30(onResult: (CaptureFrame?) -> Unit) {
        // Bracket the capture: if the foreground app changes while the
        // shutter is in flight, the pixels and the reported package could
        // describe different apps, and expectedPackage binding would then
        // authorize taps on the wrong screen. Fail instead of guessing.
        val packageBefore = foregroundPackage()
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
                    if (bitmap == null) {
                        onResult(null)
                        return
                    }
                    val packageAfter = foregroundPackage()
                    if (packageBefore != null && packageAfter != null &&
                        packageBefore != packageAfter
                    ) {
                        bitmap.recycle()
                        onResult(null)
                        return
                    }
                    onResult(
                        CaptureFrame(
                            bitmap = bitmap,
                            packageName = packageAfter ?: packageBefore,
                            timestampMs = System.currentTimeMillis(),
                            orientation = orientationName(),
                        ),
                    )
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
     * Clicks the control exactly labeled [text] only when exactly one
     * distinct visible, enabled clickable target matches; multiple targets
     * are reported instead of guessing (e.g. two "发送" buttons). Matching
     * is exact (after trimming) on text or content description, never a
     * substring: approving "删除" must not click "删除账号". Every node
     * touched is recycled exactly once, except retained targets, which are
     * recycled after the click attempt.
     */
    fun clickTextUnique(text: String): ClickTextResult {
        val target = text.trim()
        if (target.isEmpty()) return ClickTextResult.NotFound
        val root = rootInActiveWindow ?: return ClickTextResult.NotFound
        val retained: MutableSet<AccessibilityNodeInfo> =
            Collections.newSetFromMap(IdentityHashMap())
        val targetsByIdentity = LinkedHashMap<String, AccessibilityNodeInfo>()
        var visited = 0
        var overflow = false

        // Depth-first walk carrying the nearest clickable ancestor. Nodes
        // are recycled on the way out unless retained as click targets;
        // ancestors still on the stack are recycled by their own frame.
        fun walk(node: AccessibilityNodeInfo, clickableAncestor: AccessibilityNodeInfo?) {
            if (overflow) return
            visited += 1
            if (visited > MAX_CLICK_TEXT_NODES) {
                overflow = true
                return
            }
            val clickable = if (node.isClickable) node else clickableAncestor
            val labeled =
                clickTextExactMatch(node.text?.toString(), target) ||
                    clickTextExactMatch(node.contentDescription?.toString(), target)
            if (labeled && node.isVisibleToUser && clickable != null &&
                clickable.isVisibleToUser && clickable.isEnabled
            ) {
                val bounds = Rect().also { clickable.getBoundsInScreen(it) }
                val identity =
                    clickTargetIdentityKey(
                        packageName = clickable.packageName?.toString(),
                        className = clickable.className?.toString(),
                        viewIdResourceName = clickable.viewIdResourceName,
                        windowId = clickable.windowId,
                        bounds = bounds,
                        text = clickable.text?.toString(),
                        contentDescription = clickable.contentDescription?.toString(),
                    )
                // The same button can appear twice in the tree (or match via
                // both its own label and a child); identical identity is one
                // target, not an ambiguity.
                if (!targetsByIdentity.containsKey(identity)) {
                    targetsByIdentity[identity] = clickable
                    retained.add(clickable)
                }
            }
            for (index in 0 until node.childCount) {
                val child = try {
                    node.getChild(index)
                } catch (t: Throwable) {
                    null
                } ?: continue
                try {
                    walk(child, clickable)
                } finally {
                    if (!retained.contains(child)) recycleQuietly(child)
                }
                if (overflow) break
            }
        }

        try {
            try {
                walk(root, null)
            } catch (t: Throwable) {
                return ClickTextResult.Failed
            }
            if (overflow) return ClickTextResult.Failed
            return when {
                targetsByIdentity.isEmpty() -> ClickTextResult.NotFound
                targetsByIdentity.size > 1 ->
                    ClickTextResult.Ambiguous(targetsByIdentity.size)
                else -> {
                    val only = targetsByIdentity.values.single()
                    // Re-check right before acting: the control may have
                    // been hidden or disabled since the walk.
                    if (!only.refresh() || !only.isVisibleToUser || !only.isEnabled) {
                        ClickTextResult.Failed
                    } else {
                        val ok = try {
                            only.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                        } catch (t: Throwable) {
                            false
                        }
                        if (ok) ClickTextResult.Clicked else ClickTextResult.Failed
                    }
                }
            }
        } finally {
            retained.forEach(::recycleQuietly)
            if (!retained.contains(root)) recycleQuietly(root)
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

/** Exact label match for clickText: trimmed equality, never substring. */
internal fun clickTextExactMatch(candidate: String?, target: String): Boolean {
    val normalized = candidate?.trim().orEmpty()
    return normalized.isNotEmpty() && normalized == target.trim()
}

/**
 * Stable identity of a clickable target, so the same button reached via
 * different tree paths (or duplicate nodes) counts once. Bounds are part
 * of the key: two genuinely separate identical buttons sit in different
 * places and stay ambiguous.
 */
internal fun clickTargetIdentityKey(
    packageName: String?,
    className: String?,
    viewIdResourceName: String?,
    windowId: Int,
    bounds: Rect,
    text: String?,
    contentDescription: String?,
): String =
    listOf(
        packageName.orEmpty(),
        className.orEmpty(),
        viewIdResourceName.orEmpty(),
        windowId.toString(),
        "${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}",
        text?.trim().orEmpty(),
        contentDescription?.trim().orEmpty(),
    ).joinToString("|")
