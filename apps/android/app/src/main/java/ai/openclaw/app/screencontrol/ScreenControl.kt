package ai.openclaw.app.screencontrol

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.view.Display

/**
 * Facade over [AutoAccessibilityService]. Business code depends on this
 * object only; the service binds only after the user enables accessibility
 * in system settings.
 */
object ScreenControl {

    /** True once the user has enabled the accessibility service. */
    fun isReady(): Boolean = AutoAccessibilityService.instance != null

    fun openAccessibilitySettings(context: Context) {
        context.startActivity(
            android.content.Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)
                .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }

    fun tap(x: Float, y: Float): Boolean {
        val service = AutoAccessibilityService.instance ?: return false
        service.tap(x, y)
        return true
    }

    fun longPress(x: Float, y: Float, durationMs: Long = 600): Boolean {
        val service = AutoAccessibilityService.instance ?: return false
        service.longPress(x, y, durationMs)
        return true
    }

    fun swipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long = 300): Boolean {
        val service = AutoAccessibilityService.instance ?: return false
        service.swipe(x1, y1, x2, y2, durationMs)
        return true
    }

    fun back(): Boolean = AutoAccessibilityService.instance?.back() ?: false

    fun home(): Boolean = AutoAccessibilityService.instance?.home() ?: false

    fun recents(): Boolean = AutoAccessibilityService.instance?.recents() ?: false

    fun setText(text: String): Boolean =
        AutoAccessibilityService.instance?.setText(text) ?: false

    fun clickText(text: String): Boolean =
        AutoAccessibilityService.instance?.clickText(text) ?: false

    /**
     * On-demand screenshot through the accessibility service (API 30+;
     * the app minSdk is 31). Callbacks with null on failure.
     */
    fun screenshot(onResult: (Bitmap?) -> Unit) {
        AutoAccessibilityService.instance?.screenshot(onResult)
            ?: onResult(null)
    }

    /** Real screen size (including system bars), matching screenshot coordinates. */
    @Suppress("DEPRECATION")
    fun realScreenSize(context: Context): Point {
        val manager = context.getSystemService(DisplayManager::class.java)
        val display: Display = manager.getDisplay(Display.DEFAULT_DISPLAY) ?: return Point()
        val size = Point()
        display.getRealSize(size)
        return size
    }
}
