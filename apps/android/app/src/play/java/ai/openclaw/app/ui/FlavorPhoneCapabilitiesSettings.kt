package ai.openclaw.app.ui

import ai.openclaw.app.MainViewModel
import ai.openclaw.app.i18n.nativeString
import ai.openclaw.app.screencontrol.AutoAccessibilityService
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ScreenShare
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp

@Composable
internal fun FlavorPhoneCapabilitiesSettings(viewModel: MainViewModel) {
  val context = LocalContext.current
  val enabled by viewModel.accessibilityControlEnabled.collectAsState()
  var showDisclosure by rememberSaveable { mutableStateOf(false) }

  fun setAccessibilityComponent(enabled: Boolean) {
    val state = if (enabled) {
      PackageManager.COMPONENT_ENABLED_STATE_ENABLED
    } else {
      PackageManager.COMPONENT_ENABLED_STATE_DISABLED
    }
    context.applicationContext.packageManager.setComponentEnabledSetting(
      ComponentName(context, AutoAccessibilityService::class.java),
      state,
      PackageManager.DONT_KILL_APP,
    )
  }

  fun setControlEnabled(checked: Boolean) {
    if (checked) {
      showDisclosure = true
      return
    }
    viewModel.setAccessibilityControlEnabled(false)
    setAccessibilityComponent(false)
  }

  SettingsTogglePanel(
    rows =
      listOf(
        SettingsToggleRow(
          title = nativeString("Control other apps"),
          subtitle =
            if (enabled) {
              nativeString("Turn on both 'All-Agent' and 'OpenClaw UI control' in Android Accessibility settings.")
            } else {
              nativeString("Other apps stay untouched.")
            },
          icon = Icons.AutoMirrored.Filled.ScreenShare,
          checked = enabled,
          onCheckedChange = ::setControlEnabled,
        ),
      ),
  )

  if (showDisclosure) {
    AppConfirmationDialog(
      onDismiss = { showDisclosure = false },
      title = nativeString("Allow control of other apps?"),
      confirmLabel = nativeString("Enable and Open Settings"),
      dismissLabel = nativeString("Not Now"),
      onConfirm = {
        showDisclosure = false
        viewModel.setAccessibilityControlEnabled(true)
        setAccessibilityComponent(true)
        context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
      },
      text = {
        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
          Text(
            nativeString(
              "Enabling lets OpenClaw view other apps' screens (including screenshots sent to your configured AI provider) and tap, swipe, and type on your behalf. In Android Accessibility settings, turn on both entries: 'All-Agent' and 'OpenClaw UI control'.",
            ),
          )
        }
      },
    )
  }
}
