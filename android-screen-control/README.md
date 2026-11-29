# Android 屏幕控制最小集成（截屏 + 点击）

在自己的 Android 原生 App 里实现「自动截屏 + 自动点击」，**不 root、不接电脑、不装第三方 App**。

核心只有两件事：

| 能力 | 实现 | 最低版本 |
|---|---|---|
| 点击 / 长按 / 滑动 | `AccessibilityService.dispatchGesture()` | Android 7.0（API 24） |
| 按需截屏 | `AccessibilityService.takeScreenshot()` | Android 11（API 30） |
| 连续取帧（可选） | `MediaProjection` + `ImageReader` | Android 5.0（API 21） |
| 文字输入 | `AccessibilityNodeInfo.ACTION_SET_TEXT` | Android 5.0 |
| 返回 / Home / 多任务 | `performGlobalAction()` | Android 4.1 |

> 这套组合是「设备端自动化」最常见的做法：无障碍负责“手”，截屏负责“眼”。
> 如果你需要的是 shell 级能力（`screencap`、`input`、跑 scrcpy-server），看文末「进阶」。

## 环境要求

```kotlin
android {
    compileSdk = 35          // 至少 30，因为用到了 canTakeScreenshot
    defaultConfig {
        minSdk = 24          // 手势注入的最低版本
        targetSdk = 35
    }
}
```

不需要额外依赖（没有 androidx / AppCompat），Kotlin 标准库即可。
示例按 API 35 编写；如果你的 AGP / Kotlin 版本较旧，个别 API 的空安全标注可能需要微调。


---

## 文件说明

```
android-screen-control/
├── AndroidManifest.snippet.xml                 # 合并进你的 Manifest
├── res/
│   ├── xml/accessibility_service_config.xml    # 无障碍服务声明
│   └── values/strings.xml                      # 描述文案
└── src/com/example/screencontrol/
    ├── AutoAccessibilityService.kt             # 手势 + 截图 + 控件操作
    ├── ScreenControl.kt                        # 对外的门面（只依赖这个）
    ├── ScreenCaptureService.kt                 # 可选：MediaProjection 连续取帧
    └── MainActivity.kt                         # 可选：最小演示页
```

代码不依赖 AppCompat / androidx，直接继承 `android.app.Activity`，只要 Kotlin 标准库。

---

## 集成 4 步

### 1. 拷贝代码

把 `src/com/example/screencontrol/` 整个目录拷进你的 `app/src/main/java/`，
把 `package com.example.screencontrol` 改成你自己的包名。

### 2. 合并 Manifest

把 `AndroidManifest.snippet.xml` 里的权限、`<service>`、`<meta-data>` 合并进你的 Manifest。
如果包名变了，`.AutoAccessibilityService` / `.ScreenCaptureService` 要写完整类名或保持相对包名。

### 3. 放资源

- `res/xml/accessibility_service_config.xml`
- `res/values/strings.xml` 里的 `accessibility_description`

### 4. 引导用户开启无障碍

```kotlin
ScreenControl.openAccessibilitySettings(context)   // 跳到系统无障碍设置
```

用户手动打开后，`AutoAccessibilityService.instance` 才有值，`ScreenControl.isReady()` 返回 true。

---

## 业务代码怎么调

```kotlin
// 点击（屏幕像素坐标，左上角原点）
ScreenControl.tap(540f, 1200f)

// 长按 600ms
ScreenControl.longPress(540f, 1200f, 600)

// 滑动
ScreenControl.swipe(540f, 1600f, 540f, 400f, 300)

// 截屏：回调 Bitmap（API 30+；低版本回落到 MediaProjection 最新帧）
ScreenControl.screenshot { bitmap ->
    bitmap?.let { /* 交给视觉模型 / 存文件 / 算坐标 */ }
}

// 按控件点，比坐标稳
ScreenControl.clickText("登录")
ScreenControl.setText("你好，世界")      // 写入当前聚焦输入框
ScreenControl.back()
```

坐标从截图来的时候注意缩放换算：

```kotlin
val screen = ScreenControl.realScreenSize(context)
val realX = imageX * screen.x / bitmap.width
val realY = imageY * screen.y / bitmap.height
```

---

## 关键限制（先看这段，能省很多坑）

1. **无障碍必须用户手动开**
   不能代码自动开启。卸载重装、部分 OEM 清理后台后会掉，需要引导用户重新开。
   常见入口：`Settings.ACTION_ACCESSIBILITY_SETTINGS`。

2. **`takeScreenshot` 需要 Android 11+，且有限流（约 333ms 一次，每秒最多 3 次）**
   连续调用会返回 `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`。
   高频循环请用 `MediaProjection`，或把截图节奏控制在 350ms 以上。

3. **`FLAG_SECURE` 页面截出来是黑的**
   银行、支付、DRM 视频、部分密码框。无解，这是系统安全设计。

4. **手势在部分界面会被系统拦截**
   锁屏、系统权限弹窗、安全键盘、部分 OEM 的“权限监控”界面。
   另外，前一个手势未结束时再发会取消前一个，做连点要等回调。

5. **Google Play 政策**
   无障碍 API 的使用需要在商店页面说明用途，自动化类 App 审核通过率不高。
   自用 / 企业分发 / sideload 没有这个问题。

6. **后台限制**
   无障碍服务本身可以在后台跑，但 Android 12+ 对后台启动前台服务有限制；
   `MediaProjection` 必须在前台服务里、且 Android 14+ 每次开始采集都要重新弹授权。

7. **文字不要靠“点键盘”**
   用 `ACTION_SET_TEXT`；点软键盘既慢又容易受布局影响。

---

## 可选：连续取帧（MediaProjection）

`ScreenCaptureService` 已经写好：

- 启动前在 Activity 里弹系统授权：`MediaProjectionManager.createScreenCaptureIntent()`
- 把 `resultCode` + `data` 通过 `startForegroundService` 传给服务
- 服务里先 `startForeground(... mediaProjection ...)`，再 `getMediaProjection()`（Android 14+ 强制顺序）
- `ImageReader` 以 RGBA_8888 取帧，约 5 fps 回调

Manifest 里需要：

```xml
<uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION" />
<service
    android:name=".ScreenCaptureService"
    android:exported="false"
    android:foregroundServiceType="mediaProjection" />
```

注意：全屏 1080p 每帧转 Bitmap 很吃内存，示例做了 5 fps 节流。
生产环境建议只保留最新 `Image`、用 `ImageReader` + 原生缓冲区 / `MediaCodec`，不要每帧建 Bitmap。

已知不足（示例刻意保持最小）：

- 旋转屏幕后，`MediaProjection` 的虚拟显示尺寸不会自动跟着变，需要重建 `VirtualDisplay`
- 没有做手势队列：连续 `tap()` 时后一个会取消前一个，业务侧要等回调或加间隔
- `latestFrame` 是静态引用，退出时已置空，但大 Bitmap 仍建议由业务侧主动回收


---

## 进阶：需要 shell 级能力时

| 需求 | 方案 |
|---|---|
| 直接跑 `screencap` / `input tap` / scrcpy-server | [Shizuku](https://github.com/RikkaApps/Shizuku)（Apache-2.0）：用户装 Shizuku，用无线调试启动一次，App 即可以 shell 身份执行命令 |
| 完全后台、虚拟屏里跑 App、纯视觉 agent | [Droidance](https://github.com/ybblab/Droidance)（Apache-2.0，Kotlin）：无线调试配对 + `app_process` sidecar + 虚拟显示，代码可参考 |
| MediaProjection + 无障碍注入的完整实现 | [droidVNC-NG](https://github.com/bk138/droidVNC-NG)（GPL-2.0，仅参考，别闭源链接） |
| 设备端 UI 自动化小样本 | [Svate](https://github.com/JIEAO-re/Svate)（MIT） |

如果你要做的是 **手机 A 通过 USB OTG 控制手机 B**，路线完全不同：
`UsbManager` + ADB 协议 + scrcpy server（参考 [dadb](https://github.com/mobile-dev-inc/dadb)），
不是这套无障碍方案。

---

## 参考

- [AccessibilityService](https://developer.android.com/reference/android/accessibilityservice/AccessibilityService)
- [MediaProjection](https://developer.android.com/media/grow/media-projection)
- [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy)（同类能力的 PC 端实现，协议可借鉴）
