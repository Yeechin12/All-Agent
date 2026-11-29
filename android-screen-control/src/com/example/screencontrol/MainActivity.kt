package com.example.screencontrol

import android.app.Activity
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.widget.Button
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast

/**
 * 最小演示页：不依赖 AppCompat，直接继承 Activity。
 * 真正接入时，把这些按钮换成你自己的业务入口即可。
 */
class MainActivity : Activity() {

    companion object {
        private const val REQ_PROJECTION = 1001
    }

    private lateinit var status: TextView
    private lateinit var preview: ImageView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(24, 64, 24, 24)
        }

        status = TextView(this).apply {
            textSize = 14f
            text = "请先开启无障碍服务"
        }
        preview = ImageView(this).apply {
            adjustViewBounds = true
            scaleType = ImageView.ScaleType.FIT_CENTER
        }

        root.addView(status)
        root.addView(button("① 开启无障碍服务") {
            ScreenControl.openAccessibilitySettings(this)
        })
        root.addView(button("② 截一张图") { captureOnce() })
        root.addView(button("③ 点击屏幕中心") {
            toast(if (ScreenControl.tapCenter(this)) "已发送点击" else "无障碍未开启")
        })
        root.addView(button("④ 返回键") {
            toast(if (ScreenControl.back()) "已发送返回" else "无障碍未开启")
        })
        root.addView(button("⑤ 开始连续采集（可选）") { requestProjection() })
        root.addView(button("⑥ 停止连续采集") {
            stopService(Intent(this, ScreenCaptureService::class.java))
            status.text = "已停止连续采集"
        })
        root.addView(
            preview,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f)
        )

        setContentView(root)
    }

    override fun onResume() {
        super.onResume()
        status.text = if (ScreenControl.isReady()) {
            "无障碍已连接，可以截图 / 点击"
        } else {
            "无障碍未开启：点①去系统设置里打开"
        }
    }

    override fun onPause() {
        ScreenCaptureService.frameListener = null
        super.onPause()
    }

    private fun captureOnce() {
        ScreenControl.screenshot { bitmap ->
            runOnUiThread {
                if (bitmap == null) {
                    status.text = "截图失败：需要 Android 11+、无障碍已开启，且两次截图间隔 ≥350ms"
                } else {
                    preview.setImageBitmap(bitmap)
                    status.text = "截图 ${bitmap.width} x ${bitmap.height}"
                }
            }
        }
    }

    private fun requestProjection() {
        val manager = getSystemService(MediaProjectionManager::class.java)
        startActivityForResult(manager.createScreenCaptureIntent(), REQ_PROJECTION)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PROJECTION || resultCode != RESULT_OK || data == null) {
            return
        }

        val intent = Intent(this, ScreenCaptureService::class.java).apply {
            action = ScreenCaptureService.ACTION_START
            putExtra(ScreenCaptureService.EXTRA_RESULT_CODE, resultCode)
            putExtra(ScreenCaptureService.EXTRA_RESULT_DATA, data)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }

        ScreenCaptureService.frameListener = { bitmap ->
            runOnUiThread {
                preview.setImageBitmap(bitmap)
                status.text = "连续采集 ${bitmap.width} x ${bitmap.height}"
            }
        }
        status.text = "连续采集已启动（约 5 fps）"
    }

    private fun button(label: String, onClick: () -> Unit): Button =
        Button(this).apply {
            text = label
            setOnClickListener { onClick() }
        }

    private fun toast(message: String) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
    }
}
