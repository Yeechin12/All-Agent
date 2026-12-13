package ai.openclaw.app

import ai.openclaw.app.gateway.NodeEventSendOutcome
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.assertEquals
import org.junit.Test

class NotificationNodeEventOutboxTest {
  @Test
  fun deliverRetainsAcceptedEventsAcrossReconnectAndPreservesOrder() =
    runBlocking {
      val attempted = mutableListOf<String>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      val firstBlockedAttempt = CompletableDeferred<Unit>()
      var connected = false
      val outbox =
        NotificationNodeEventOutbox(capacity = 2) { pending ->
          attempted += pending.payloadJson.orEmpty()
          if (!connected) {
            firstBlockedAttempt.complete(Unit)
            NodeEventSendOutcome.DISCONNECTED
          } else {
            delivered.send(pending.payloadJson.orEmpty())
            NodeEventSendOutcome.COMPLETED
          }
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("first"))
        withTimeout(1_000) { firstBlockedAttempt.await() }
        outbox.enqueue(notificationEvent("second"))

        connected = true
        outbox.onConnected()

        val received =
          listOf(
            withTimeout(1_000) { delivered.receive() },
            withTimeout(1_000) { delivered.receive() },
          )
        assertEquals(listOf("first", "second"), received)
        assertEquals(listOf("first", "first", "second"), attempted)
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun enqueueDropsOldestBufferedEventAtCapacity() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      var connected = false
      val outbox =
        NotificationNodeEventOutbox(
          capacity = 2,
          isConnected = { connected },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }

      outbox.enqueue(notificationEvent("first"))
      outbox.enqueue(notificationEvent("second"))
      outbox.enqueue(notificationEvent("third"))
      connected = true
      outbox.onConnected()

      try {
        assertEquals("second", withTimeout(1_000) { delivered.receive() })
        assertEquals("third", withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun clearDropsCurrentAndBufferedEvents() =
    runBlocking {
      val firstAttempt = CompletableDeferred<Unit>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      var connected = false
      val outbox =
        NotificationNodeEventOutbox { pending ->
          if (!connected) {
            firstAttempt.complete(Unit)
            NodeEventSendOutcome.DISCONNECTED
          } else {
            delivered.send(pending.payloadJson.orEmpty())
            NodeEventSendOutcome.COMPLETED
          }
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("first"))
        withTimeout(1_000) { firstAttempt.await() }
        outbox.enqueue(notificationEvent("second"))
        outbox.clear()
        connected = true
        outbox.onConnected()

        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
        outbox.enqueue(notificationEvent("third"))
        assertEquals("third", withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun ambiguousSendFailureIsNotRetried() =
    runBlocking {
      val failedAttempt = CompletableDeferred<Unit>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      val attempted = mutableListOf<String>()
      val outbox =
        NotificationNodeEventOutbox { pending ->
          val payload = pending.payloadJson.orEmpty()
          attempted += payload
          if (payload == "failed") {
            failedAttempt.complete(Unit)
            NodeEventSendOutcome.FAILED
          } else {
            delivered.send(payload)
            NodeEventSendOutcome.COMPLETED
          }
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("failed"))
        withTimeout(1_000) { failedAttempt.await() }
        outbox.enqueue(notificationEvent("next"))
        assertEquals("next", withTimeout(1_000) { delivered.receive() })
        assertEquals(listOf("failed", "next"), attempted)
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun ambiguousSendFailureConsumesDeliverySlot() =
    runBlocking {
      val sleepStarted = CompletableDeferred<Long>()
      val releaseSleep = CompletableDeferred<Unit>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      var nowEpochMs = 1_000L
      val outbox =
        NotificationNodeEventOutbox(
          deliveryIntervalMs = { 100L },
          nowEpochMs = { nowEpochMs },
          sleep = { delayMs ->
            sleepStarted.complete(delayMs)
            releaseSleep.await()
            nowEpochMs += delayMs
          },
        ) { pending ->
          if (pending.payloadJson == "failed") {
            NodeEventSendOutcome.FAILED
          } else {
            delivered.send(pending.payloadJson.orEmpty())
            NodeEventSendOutcome.COMPLETED
          }
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("failed"))
        outbox.enqueue(notificationEvent("next"))
        assertEquals(100L, withTimeout(1_000) { sleepStarted.await() })
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
        releaseSleep.complete(Unit)
        assertEquals("next", withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun deliveryPacesQueuedEvents() =
    runBlocking {
      val sleepStarted = CompletableDeferred<Long>()
      val releaseSleep = CompletableDeferred<Unit>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      var nowEpochMs = 1_000L
      val outbox =
        NotificationNodeEventOutbox(
          deliveryIntervalMs = { 100L },
          nowEpochMs = { nowEpochMs },
          sleep = { delayMs ->
            sleepStarted.complete(delayMs)
            releaseSleep.await()
            nowEpochMs += delayMs
          },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("first"))
        outbox.enqueue(notificationEvent("second"))
        assertEquals("first", withTimeout(1_000) { delivered.receive() })
        assertEquals(100L, withTimeout(1_000) { sleepStarted.await() })
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
        releaseSleep.complete(Unit)
        assertEquals("second", withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun clearInvalidatesRateWaitWithoutDelayingReplacement() =
    runBlocking {
      val sleepStarted = CompletableDeferred<Unit>()
      val releaseSleep = CompletableDeferred<Unit>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      var nowEpochMs = 1_000L
      val outbox =
        NotificationNodeEventOutbox(
          deliveryIntervalMs = { 100L },
          nowEpochMs = { nowEpochMs },
          sleep = { delayMs ->
            sleepStarted.complete(Unit)
            releaseSleep.await()
            nowEpochMs += delayMs
          },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("first"))
        assertEquals("first", withTimeout(1_000) { delivered.receive() })
        outbox.enqueue(notificationEvent("stale"))
        withTimeout(1_000) { sleepStarted.await() }
        outbox.clear()
        outbox.enqueue(notificationEvent("replacement"))
        releaseSleep.complete(Unit)

        assertEquals("replacement", withTimeout(1_000) { delivered.receive() })
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun clearInvalidatesOnlyAnInFlightSend() =
    runBlocking {
      val firstSendStarted = CompletableDeferred<Unit>()
      val finishFirstSend = CompletableDeferred<Unit>()
      val delivered = Channel<String>(Channel.UNLIMITED)
      var invalidationCount = 0
      var firstSend = true
      val outbox =
        NotificationNodeEventOutbox(
          invalidateConnection = { invalidationCount += 1 },
        ) { pending ->
          if (firstSend) {
            firstSend = false
            firstSendStarted.complete(Unit)
            finishFirstSend.await()
            NodeEventSendOutcome.FAILED
          } else {
            delivered.send(pending.payloadJson.orEmpty())
            NodeEventSendOutcome.COMPLETED
          }
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("stale"))
        withTimeout(1_000) { firstSendStarted.await() }
        outbox.clear()
        outbox.enqueue(notificationEvent("replacement"))
        finishFirstSend.complete(Unit)

        assertEquals("replacement", withTimeout(1_000) { delivered.receive() })
        assertEquals(1, invalidationCount)
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun clearWithOnlyQueuedEventsDoesNotInvalidateConnection() =
    runBlocking {
      var invalidationCount = 0
      val outbox =
        NotificationNodeEventOutbox(
          isConnected = { false },
          invalidateConnection = { invalidationCount += 1 },
        ) { NodeEventSendOutcome.COMPLETED }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.enqueue(notificationEvent("queued"))
        outbox.clear()
        assertEquals(0, invalidationCount)
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun policyUpdateIsVisibleBeforeNewGenerationCanSend() =
    runBlocking {
      var authorized = true
      val delivered = Channel<String>(Channel.UNLIMITED)
      val outbox =
        NotificationNodeEventOutbox(
          isAuthorized = { authorized },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }

      try {
        outbox.updatePolicy { authorized = false }
        outbox.enqueue(notificationEvent("blocked"))
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun enqueueMergesSameNotificationKeyKeepingLatest() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      var connected = false
      val outbox =
        NotificationNodeEventOutbox(isConnected = { connected }, nowEpochMs = { 3_000L }) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        outbox.enqueue(notificationEvent("""{"key":"k1","postTimeMs":1000,"text":"old"}"""))
        outbox.enqueue(notificationEvent("""{"key":"k1","postTimeMs":2000,"text":"new"}"""))
        outbox.enqueue(notificationEvent("""{"key":"k2","postTimeMs":2000,"text":"other"}"""))
        connected = true
        outbox.onConnected()
        assertEquals(
          """{"key":"k1","postTimeMs":2000,"text":"new"}""",
          withTimeout(1_000) { delivered.receive() },
        )
        assertEquals(
          """{"key":"k2","postTimeMs":2000,"text":"other"}""",
          withTimeout(1_000) { delivered.receive() },
        )
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun deliverDropsEventsOlderThanTtl() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      val now = 10_000_000L
      val outbox =
        NotificationNodeEventOutbox(
          nowEpochMs = { now },
          maxAgeMs = 15L * 60L * 1000L,
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        outbox.enqueue(notificationEvent("""{"key":"stale","postTimeMs":${now - 16L * 60L * 1000L}}"""))
        outbox.enqueue(notificationEvent("""{"key":"fresh","postTimeMs":${now - 60_000L}}"""))
        assertEquals(
          """{"key":"fresh","postTimeMs":${now - 60_000L}}""",
          withTimeout(1_000) { delivered.receive() },
        )
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun deferredEventsAreHeldNotDropped() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      var deferred = true
      val outbox =
        NotificationNodeEventOutbox(
          isDeferred = { deferred },
          sleep = { deferred = false },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        outbox.enqueue(notificationEvent("quiet"))
        assertEquals("quiet", withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun deferredEventsAgeFromDeferralEndNotPostTime() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      val quietEnd = 10_000_000L
      val now = quietEnd + 60_000L // one minute after quiet hours end
      val outbox =
        NotificationNodeEventOutbox(
          nowEpochMs = { now },
          maxAgeMs = 15L * 60L * 1000L,
          deferralEndMs = { quietEnd },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        // Posted 8 hours ago during quiet hours: not expired.
        outbox.enqueue(
          notificationEvent(
            """{"key":"quiet","postTimeMs":${quietEnd - 8L * 60L * 60L * 1000L}}""",
          ),
        )
        assertEquals(
          """{"key":"quiet","postTimeMs":${quietEnd - 8L * 60L * 60L * 1000L}}""",
          withTimeout(1_000) { delivered.receive() },
        )
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }


  @Test
  fun removedEventsAgeFromRemovalNotOriginalPostTime() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      val now = 100_000_000L
      val outbox =
        NotificationNodeEventOutbox(
          nowEpochMs = { now },
          maxAgeMs = 15L * 60L * 1000L,
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        // Posted 8 hours ago, removed just now: fresh, not expired.
        val payload =
          """{"change":"removed","key":"k1","packageName":"com.example.app","postTimeMs":${now - 8L * 60L * 60L * 1000L}}"""
        outbox.enqueue(notificationEvent(payload))
        assertEquals(payload, withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun quietHoursPolicyChangeReleasesQueuedEventsImmediately() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      var deferred = true
      val now = 100_000_000L
      val sleepGate = CompletableDeferred<Unit>()
      val outbox =
        NotificationNodeEventOutbox(
          isDeferred = { deferred },
          nowEpochMs = { now },
          maxAgeMs = 15L * 60L * 1000L,
          sleep = { sleepGate.await() },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        // Posted 8 hours ago during quiet hours and held in the outbox.
        val payload =
          """{"change":"posted","key":"k1","packageName":"com.example.app","postTimeMs":${now - 8L * 60L * 60L * 1000L}}"""
        outbox.enqueue(notificationEvent(payload))
        delay(50)
        assertEquals(null, withTimeoutOrNull(50) { delivered.receive() })

        // User shortens/disables quiet hours mid-window: the queued event
        // is re-evaluated and delivered, not dropped as expired.
        deferred = false
        outbox.updateQuietHours { }
        sleepGate.complete(Unit)
        assertEquals(payload, withTimeout(1_000) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun deferredBacklogCapsPerPackageAndTotalWithoutEvictingOthers() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      var deferred = true
      var connected = false
      // capacity 16 -> deferred cap 8, per-package cap 2.
      val outbox =
        NotificationNodeEventOutbox(
          capacity = 16,
          isDeferred = { deferred },
          nowEpochMs = { 2_000L },
          isConnected = { connected },
          sleep = { delay(5) },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        fun payload(key: String, pkg: String) =
          """{"change":"posted","key":"$key","packageName":"$pkg","postTimeMs":1000}"""
        // Package A floods: only its newest 2 survive, its own oldest goes.
        outbox.enqueue(notificationEvent(payload("a1", "com.a")))
        outbox.enqueue(notificationEvent(payload("a2", "com.a")))
        outbox.enqueue(notificationEvent(payload("a3", "com.a")))
        // Fill the deferred backlog to its cap with other packages.
        for ((key, pkg) in
          listOf("b1" to "com.b", "c1" to "com.c", "d1" to "com.d", "e1" to "com.e", "f1" to "com.f", "g1" to "com.g")) {
          outbox.enqueue(notificationEvent(payload(key, pkg)))
        }
        // Backlog full: a new package's deferred event is dropped instead
        // of evicting another app's queued message.
        outbox.enqueue(notificationEvent(payload("h1", "com.h")))

        deferred = false
        connected = true
        outbox.onConnected()
        val received = (1..8).map { withTimeout(1_000) { delivered.receive() } }
        assertEquals(
          listOf("a2", "a3", "b1", "c1", "d1", "e1", "f1", "g1").map {
            payload(it, "com.${it.first()}")
          },
          received,
        )
        assertEquals(null, withTimeoutOrNull(100) { delivered.receive() })
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  @Test
  fun normalArrivalEvictsOldestDeferredBeforeNormalEvents() =
    runBlocking {
      val delivered = Channel<String>(Channel.UNLIMITED)
      var deferred = true
      var connected = false
      val outbox =
        NotificationNodeEventOutbox(
          capacity = 4,
          isDeferred = { deferred },
          nowEpochMs = { 2_000L },
          isConnected = { connected },
          sleep = { delay(5) },
        ) { pending ->
          delivered.send(pending.payloadJson.orEmpty())
          NodeEventSendOutcome.COMPLETED
        }
      val deliveryJob = launch { outbox.deliver() }
      try {
        fun payload(key: String, pkg: String) =
          """{"change":"posted","key":"$key","packageName":"$pkg","postTimeMs":1000}"""
        outbox.enqueue(notificationEvent(payload("d1", "com.a")))
        outbox.enqueue(notificationEvent(payload("d2", "com.b")))
        deferred = false
        outbox.enqueue(notificationEvent(payload("n1", "com.c")))
        outbox.enqueue(notificationEvent(payload("n2", "com.d")))
        // Outbox full: the normal arrival evicts the oldest deferred
        // event (d1), never a queued normal event.
        outbox.enqueue(notificationEvent(payload("n3", "com.e")))

        connected = true
        outbox.onConnected()
        val received = (1..4).map { withTimeout(1_000) { delivered.receive() } }
        assertEquals(
          listOf(
            payload("d2", "com.b"),
            payload("n1", "com.c"),
            payload("n2", "com.d"),
            payload("n3", "com.e"),
          ),
          received,
        )
      } finally {
        deliveryJob.cancelAndJoin()
      }
    }

  private fun notificationEvent(payload: String) =
    PendingNotificationNodeEvent(
      event = "notifications.changed",
      payloadJson = payload,
    )
}
