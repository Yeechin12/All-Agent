package ai.openclaw.app.node

import ai.openclaw.app.NotificationForwardingPolicy
import ai.openclaw.app.NotificationPackageFilterMode
import ai.openclaw.app.gateway.InvokeResult
import android.content.Context
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
class NotificationsHandlerTest {
  @Test
  fun notificationsListReturnsStatusPayloadWhenDisabled() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = false,
            connected = false,
            notifications = emptyList(),
          ),
        )
      provider.policy = provider.policy.copy(enabled = false)
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsList(null)

      assertTrue(result.ok)
      assertNull(result.error)
      val payload = parsePayload(result)
      assertFalse(payload.getValue("enabled").jsonPrimitive.boolean)
      assertFalse(payload.getValue("forwardingEnabled").jsonPrimitive.boolean)
      assertFalse(payload.getValue("connected").jsonPrimitive.boolean)
      assertEquals(0, payload.getValue("count").jsonPrimitive.int)
      assertEquals(0, payload.getValue("notifications").jsonArray.size)
      assertEquals(0, provider.rebindRequests)
    }

  @Test
  fun notificationsListRequestsRebindWhenEnabledButDisconnected() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = false,
            notifications = listOf(sampleEntry("n1")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsList(null)

      assertTrue(result.ok)
      assertNull(result.error)
      val payload = parsePayload(result)
      assertTrue(payload.getValue("enabled").jsonPrimitive.boolean)
      assertFalse(payload.getValue("connected").jsonPrimitive.boolean)
      assertEquals(1, payload.getValue("count").jsonPrimitive.int)
      assertEquals(1, payload.getValue("notifications").jsonArray.size)
      assertEquals(1, provider.rebindRequests)
    }

  @Test
  fun notificationsListDoesNotRequestRebindWhenConnected() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n2")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsList(null)

      assertTrue(result.ok)
      assertNull(result.error)
      val payload = parsePayload(result)
      assertTrue(payload.getValue("enabled").jsonPrimitive.boolean)
      assertTrue(payload.getValue("connected").jsonPrimitive.boolean)
      assertEquals(1, payload.getValue("count").jsonPrimitive.int)
      assertEquals(0, provider.rebindRequests)
    }

  @Test
  fun notificationsActions_executesDismissAction() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n2")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n2","action":"dismiss"}""")

      assertTrue(result.ok)
      assertNull(result.error)
      val payload = parsePayload(result)
      assertTrue(payload.getValue("ok").jsonPrimitive.boolean)
      assertEquals("n2", payload.getValue("key").jsonPrimitive.content)
      assertEquals("dismiss", payload.getValue("action").jsonPrimitive.content)
      assertEquals("n2", provider.lastAction?.key)
      assertEquals(NotificationActionKind.Dismiss, provider.lastAction?.kind)
    }

  @Test
  fun notificationsActions_requiresReplyTextForReplyAction() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n3")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n3","action":"reply"}""")

      assertFalse(result.ok)
      assertEquals("INVALID_REQUEST", result.error?.code)
      assertEquals(0, provider.actionRequests)
    }

  @Test
  fun notificationsActions_rejectsMissingKey() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n3")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"action":"open"}""")

      assertFalse(result.ok)
      assertEquals("INVALID_REQUEST", result.error?.code)
      assertEquals(0, provider.actionRequests)
    }

  @Test
  fun notificationsActions_rejectsInvalidAction() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n3")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n3","action":"archive"}""")

      assertFalse(result.ok)
      assertEquals("INVALID_REQUEST", result.error?.code)
      assertEquals(0, provider.actionRequests)
    }

  @Test
  fun notificationsActions_propagatesProviderError() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n4")),
          ),
        ).also {
          it.actionResult =
            NotificationActionResult(
              ok = false,
              code = "NOTIFICATION_NOT_FOUND",
              message = "NOTIFICATION_NOT_FOUND: notification key not found",
            )
        }
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n4","action":"open"}""")

      assertFalse(result.ok)
      assertEquals("NOTIFICATION_NOT_FOUND", result.error?.code)
      assertEquals(1, provider.actionRequests)
    }

  @Test
  fun notificationsActions_fallsBackWhenProviderOmitsErrorDetails() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n4")),
          ),
        ).also {
          it.actionResult = NotificationActionResult(ok = false)
        }
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n4","action":"open"}""")

      assertFalse(result.ok)
      assertEquals("UNAVAILABLE", result.error?.code)
      assertEquals("notification action failed", result.error?.message)
      assertEquals(1, provider.actionRequests)
    }

  @Test
  fun notificationsActions_requestsRebindWhenEnabledButDisconnected() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = false,
            notifications = listOf(sampleEntry("n5")),
          ),
        )
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n5","action":"open"}""")

      assertTrue(result.ok)
      assertEquals(1, provider.rebindRequests)
      assertEquals(1, provider.actionRequests)
    }

  @Test
  fun notificationsList_filtersPackagesOutsidePolicy() =
    runTest {
      val other = sampleEntry("n9").copy(packageName = "com.bank.app")
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n1"), other),
          ),
        )
      val handler = provider.handler(appContext())

      val payload = parsePayload(handler.handleNotificationsList(null))

      assertEquals(1, payload.getValue("count").jsonPrimitive.int)
      assertEquals(
        "com.example.app",
        payload.getValue("notifications").jsonArray[0].jsonObject.getValue("packageName").jsonPrimitive.content,
      )
    }

  @Test
  fun notificationsActions_blocklistModeRefusesReplyAndDismiss() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n2")),
          ),
        )
      provider.policy =
        provider.policy.copy(mode = NotificationPackageFilterMode.Blocklist, packages = emptySet())
      val handler = provider.handler(appContext())

      val reply = handler.handleNotificationsActions("""{"key":"n2","action":"reply","replyText":"hi"}""")
      assertFalse(reply.ok)
      assertEquals("NOTIFICATIONS_FORBIDDEN", reply.error?.code)

      val dismiss = handler.handleNotificationsActions("""{"key":"n2","action":"dismiss"}""")
      assertFalse(dismiss.ok)
      assertEquals("NOTIFICATIONS_FORBIDDEN", dismiss.error?.code)
      assertEquals(0, provider.actionRequests)

      // Open stays available in blocklist mode.
      val open = handler.handleNotificationsActions("""{"key":"n2","action":"open"}""")
      assertTrue(open.ok)
      assertEquals(1, provider.actionRequests)
    }

  @Test
  fun notificationsActions_forwardingDisabledRefusesActions() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n2")),
          ),
        )
      provider.policy = provider.policy.copy(enabled = false)
      val handler = provider.handler(appContext())

      val result = handler.handleNotificationsActions("""{"key":"n2","action":"open"}""")

      assertFalse(result.ok)
      assertEquals("NOTIFICATIONS_FORBIDDEN", result.error?.code)
      assertEquals(0, provider.actionRequests)
    }

  @Test
  fun sanitizeNotificationTextReturnsNullForBlankInput() {
    assertNull(sanitizeNotificationText(null))
    assertNull(sanitizeNotificationText("    "))
  }

  @Test
  fun sanitizeNotificationTextTrimsAndTruncates() {
    val value = "  ${"x".repeat(600)}  "
    val sanitized = sanitizeNotificationText(value)

    assertEquals(512, sanitized?.length)
    assertTrue((sanitized ?: "").all { it == 'x' })
  }

  @Test
  fun sanitizeNotificationTextPreservesUtf16BoundariesAtLimit() {
    val splitPairPrefix = "a".repeat(511)
    assertEquals(splitPairPrefix, sanitizeNotificationText("$splitPairPrefix🚀 trailing text"))

    val completePairPrefix = "a".repeat(510)
    assertEquals(
      "$completePairPrefix🚀",
      sanitizeNotificationText("$completePairPrefix🚀 trailing text"),
    )
  }

  @Test
  fun notificationsActionClearablePolicy_onlyRequiresClearableForDismiss() {
    assertTrue(actionRequiresClearableNotification(NotificationActionKind.Dismiss))
    assertFalse(actionRequiresClearableNotification(NotificationActionKind.Open))
    assertFalse(actionRequiresClearableNotification(NotificationActionKind.Reply))
  }

  @Test
  fun notificationsListHiddenDuringQuietHours() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n1")),
          ),
        )
      provider.policy = provider.policy.copy(quietHoursEnabled = true)
      // 23:30 UTC inside the 22:00-07:00 window; handler clock is injected
      // via the provider default timezone-agnostic instant below.
      val handler = provider.handler(appContext(), nowEpochMs = { quietInstantMs() })

      val result = handler.handleNotificationsList(null)

      assertTrue(result.ok)
      val payload = parsePayload(result)
      assertTrue(payload.getValue("quietHours").jsonPrimitive.boolean)
      assertEquals(0, payload.getValue("count").jsonPrimitive.int)
    }

  @Test
  fun notificationsActionsRefusedDuringQuietHours() =
    runTest {
      val provider =
        FakeNotificationsStateProvider(
          DeviceNotificationSnapshot(
            enabled = true,
            connected = true,
            notifications = listOf(sampleEntry("n1")),
          ),
        )
      provider.policy = provider.policy.copy(quietHoursEnabled = true)
      val handler = provider.handler(appContext(), nowEpochMs = { quietInstantMs() })

      for (action in listOf("open", "dismiss")) {
        val result = handler.handleNotificationsActions("""{"key":"n1","action":"$action"}""")
        assertFalse(result.ok)
        assertEquals("NOTIFICATIONS_QUIET_HOURS", result.error?.code)
      }
      val reply =
        handler.handleNotificationsActions("""{"key":"n1","action":"reply","replyText":"hi"}""")
      assertFalse(reply.ok)
      assertEquals("NOTIFICATIONS_QUIET_HOURS", reply.error?.code)
      assertEquals(0, provider.actionRequests)
    }

  private fun quietInstantMs(): Long {
    // Find an instant that is 23:30 in the device default zone.
    val zone = java.time.ZoneId.systemDefault()
    return java.time.LocalDateTime
      .of(2024, 1, 6, 23, 30)
      .atZone(zone)
      .toInstant()
      .toEpochMilli()
  }

  private fun parsePayload(result: InvokeResult): JsonObject {
    val payloadJson = result.payloadJson ?: error("expected payload")
    return Json.parseToJsonElement(payloadJson).jsonObject
  }

  private fun appContext(): Context = RuntimeEnvironment.getApplication()

  private fun sampleEntry(key: String): DeviceNotificationEntry =
    DeviceNotificationEntry(
      key = key,
      packageName = "com.example.app",
      title = "Title",
      text = "Text",
      subText = null,
      category = null,
      channelId = null,
      postTimeMs = 123L,
      isOngoing = false,
      isClearable = true,
    )
}

private class FakeNotificationsStateProvider(
  private val snapshot: DeviceNotificationSnapshot,
  var policy: NotificationForwardingPolicy =
    NotificationForwardingPolicy(
      enabled = true,
      mode = NotificationPackageFilterMode.Allowlist,
      packages = setOf("com.example.app"),
      quietHoursEnabled = false,
      quietStart = "22:00",
      quietEnd = "07:00",
      maxEventsPerMinute = 20,
      sessionKey = null,
    ),
) {
  var rebindRequests: Int = 0
    private set
  var actionRequests: Int = 0
    private set
  var actionResult: NotificationActionResult = NotificationActionResult(ok = true)
  var lastAction: NotificationActionRequest? = null

  fun handler(
    context: Context,
    nowEpochMs: () -> Long = System::currentTimeMillis,
  ): NotificationsHandler =
    NotificationsHandler(
      appContext = context,
      readSnapshot = { snapshot },
      requestServiceRebind = { rebindRequests += 1 },
      executeAction = { request ->
        actionRequests += 1
        lastAction = request
        actionResult
      },
      readPolicy = { policy },
      nowEpochMs = nowEpochMs,
    )
}
