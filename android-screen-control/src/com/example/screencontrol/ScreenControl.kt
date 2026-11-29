package com.example.screencontrol

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.os.Build
import android.provider.Settings
import android.view.Display

/**
 * 对外门面：业务代码只依赖这个对象，不直接碰 AccessibilityService。
 */
object ScreenControl {

    /** 用户在系统设置里打开无障碍服务后，这里才会变成 true。 */
    fun isReady(): Boolean = AutoAccessibilityService.instance != null

    fun openAccessibilitySettings(context: Context) {
        context.startActivity(
            Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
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

    fun tapCenter(context: Context): Boolean {
        val size = realScreenSize(context)
        return tap(size.x / 2f, size.y / 2f)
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
     * 优先用无障碍截图（API 30+，按需、便宜）。
     * 低版本回落到 MediaProjection 采集到的最新一帧（可能为 null）。
     */
    fun screenshot(onResult: (Bitmap?) -> Unit) {
        val service = AutoAccessibilityService.instance
        if (service != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            service.screenshot(onResult)
        } else {
            onResult(ScreenCaptureService.latestFrame)
        }
    }

    /** 真实屏幕尺寸（含状态栏 / 导航栏），与截图坐标系一致。 */
    @Suppress("DEPRECATION")
    fun realScreenSize(context: Context): Point {
        val manager = context.getSystemService(DisplayManager::class.java)
        val display: Display = manager.getDisplay(Display.DEFAULT_DISPLAY) ?: return Point()
        val size = Point()
        display.getRealSize(size)
        return size
    }
}
