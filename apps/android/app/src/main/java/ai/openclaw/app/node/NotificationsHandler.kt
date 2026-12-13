package ai.openclaw.app.node

import ai.openclaw.app.NotificationForwardingPolicy
import ai.openclaw.app.NotificationPackageFilterMode
import ai.openclaw.app.SecurePrefs
import ai.openclaw.app.allowsNotificationAction
import ai.openclaw.app.allowsPackage
import ai.openclaw.app.isWithinQuietHours
import ai.openclaw.app.gateway.InvokeResult
import ai.openclaw.app.nonBlankString
import android.content.Context
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

class NotificationsHandler internal constructor(
  appContext: Context,
  private val readSnapshot: () -> DeviceNotificationSnapshot = {
    if (DeviceNotificationListenerService.isAccessEnabled(appContext)) {
      DeviceNotificationListenerService.snapshot(appContext, enabled = true)
    } else {
      DeviceNotificationSnapshot(enabled = false, connected = false, notifications = emptyList())
    }
  },
  private val requestServiceRebind: () -> Unit = { DeviceNotificationListenerService.requestServiceRebind(appContext) },
  private val executeAction: (NotificationActionRequest) -> NotificationActionResult = {
    DeviceNotificationListenerService.executeAction(appContext, it)
  },
  private val readPolicy: () -> NotificationForwardingPolicy = {
    SecurePrefs(appContext).getNotificationForwardingPolicy(appPackageName = appContext.packageName)
  },
  private val nowEpochMs: () -> Long = System::currentTimeMillis,
) {
  /**
   * Lists notifications the forwarding policy allows the gateway to see.
   * The pull path obeys the same consent boundary as pushed events:
   * forwarding off (or a package outside the policy) means not listed.
   */
  suspend fun handleNotificationsList(_paramsJson: String?): InvokeResult {
    val snapshot = readSnapshotWithRebind()
    val policy = readPolicy()
    // Quiet hours bind the pull path too: what push defers, list must not
    // reveal early. The marker lets the agent tell "quiet" from "none".
    val inQuietHours = policy.enabled && policy.isWithinQuietHours(nowEpochMs = nowEpochMs())
    val visible =
      if (policy.enabled && !inQuietHours) {
        snapshot.notifications.filter { policy.allowsPackage(it.packageName) }
      } else {
        emptyList()
      }
    return InvokeResult.ok(
      snapshotPayloadJson(snapshot, visible, forwardingEnabled = policy.enabled, quietHours = inQuietHours),
    )
  }

  suspend fun handleNotificationsActions(paramsJson: String?): InvokeResult {
    val snapshot = readSnapshotWithRebind()

    val params =
      parseJsonParamsObject(paramsJson)
        ?: return nodeInvokeError("INVALID_REQUEST", "expected JSON object")
    val key =
      params.nonBlankString("key")
        ?: return nodeInvokeError("INVALID_REQUEST", "key required")
    val actionRaw =
      params.nonBlankString("action")?.lowercase()
        ?: return nodeInvokeError("INVALID_REQUEST", "action required (open|dismiss|reply)")
    // Keep accepted action names aligned with the cross-platform notification
    // command contract rather than Android-specific PendingIntent labels.
    val action =
      when (actionRaw) {
        "open" -> NotificationActionKind.Open
        "dismiss" -> NotificationActionKind.Dismiss
        "reply" -> NotificationActionKind.Reply
        else -> return nodeInvokeError("INVALID_REQUEST", "action must be open|dismiss|reply")
      }
    val replyText = params.nonBlankString("replyText")
    if (action == NotificationActionKind.Reply && replyText.isNullOrBlank()) {
      return nodeInvokeError("INVALID_REQUEST", "replyText required for reply action")
    }

    val policy = readPolicy()
    // Quiet hours bind actions too: what push defers and list hides, an
    // action with a known key must not open/dismiss/reply early.
    if (policy.enabled && policy.isWithinQuietHours(nowEpochMs = nowEpochMs())) {
      return nodeInvokeError(
        "NOTIFICATIONS_QUIET_HOURS",
        "notification actions are unavailable during quiet hours",
      )
    }

    // Policy gate before touching the notification. Reply/dismiss are write
    // actions and require an explicit allowlist entry; blocklist mode is
    // read-only. The listener service re-checks against the live
    // StatusBarNotification, so a stale snapshot cannot widen access.
    val policy = readPolicy()
    val target = snapshot.notifications.firstOrNull { it.key == key }
    if (target != null &&
      !policy.allowsNotificationAction(target.packageName, write = action != NotificationActionKind.Open)
    ) {
      return nodeInvokeError(
        "NOTIFICATIONS_FORBIDDEN",
        "notification actions require forwarding enabled for this app" +
          if (action != NotificationActionKind.Open && policy.mode != NotificationPackageFilterMode.Allowlist) {
            "; reply/dismiss require allowlist mode"
          } else {
            ""
          },
      )
    }
    if (target == null && !policy.enabled) {
      return nodeInvokeError("NOTIFICATIONS_FORBIDDEN", "notification forwarding is disabled in Settings")
    }

    val result =
      executeAction(
        NotificationActionRequest(
          key = key,
          kind = action,
          replyText = replyText,
        ),
      )
    if (!result.ok) {
      return InvokeResult.error(
        code = result.code ?: "UNAVAILABLE",
        message = result.message ?: "notification action failed",
      )
    }

    val payload =
      buildJsonObject {
        put("ok", JsonPrimitive(true))
        put("key", JsonPrimitive(key))
        put("action", JsonPrimitive(actionRaw))
      }.toString()
    return InvokeResult.ok(payload)
  }

  private fun readSnapshotWithRebind(): DeviceNotificationSnapshot {
    val snapshot = readSnapshot()
    if (snapshot.enabled && !snapshot.connected) {
      // Access can be granted while Android has not rebound the listener yet.
      requestServiceRebind()
    }
    return snapshot
  }

  private fun snapshotPayloadJson(
    snapshot: DeviceNotificationSnapshot,
    visible: List<DeviceNotificationEntry>,
    forwardingEnabled: Boolean,
    quietHours: Boolean = false,
  ): String =
    buildJsonObject {
      put("enabled", JsonPrimitive(snapshot.enabled))
      put("connected", JsonPrimitive(snapshot.connected))
      put("forwardingEnabled", JsonPrimitive(forwardingEnabled))
      put("quietHours", JsonPrimitive(quietHours))
      put("count", JsonPrimitive(visible.size))
      put("notifications", JsonArray(visible.map { it.toJsonObject() }))
    }.toString()
}
