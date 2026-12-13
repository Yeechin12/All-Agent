package ai.openclaw.app

import java.time.Instant
import java.time.ZoneId

private val nativeChannelNotificationPackages =
  setOf(
    "com.discord",
    "com.whatsapp",
    "com.whatsapp.w4b",
    "org.telegram.messenger",
    "org.telegram.messenger.web",
    "org.thunderdog.challegram",
    "org.thoughtcrime.securesms",
  )

/** Package-filter mode used before notification events are forwarded to the gateway. */
enum class NotificationPackageFilterMode(
  val rawValue: String,
) {
  Allowlist("allowlist"),
  Blocklist("blocklist"),
  ;

  companion object {
    /**
     * Parses persisted filter mode text. Unknown or missing values fail closed
     * to allowlist (empty allowlist forwards nothing) instead of blocklist,
     * which would forward every package except the configured ones.
     */
    fun fromRawValue(raw: String?): NotificationPackageFilterMode = entries.firstOrNull { it.rawValue == raw?.trim()?.lowercase() } ?: Allowlist
  }
}

/** Runtime policy used before forwarding notification events to a node session. */
internal data class NotificationForwardingPolicy(
  val enabled: Boolean,
  val mode: NotificationPackageFilterMode,
  val packages: Set<String>,
  val quietHoursEnabled: Boolean,
  val quietStart: String,
  val quietEnd: String,
  val maxEventsPerMinute: Int,
  val sessionKey: String?,
  val selfPackageName: String = "",
)

/** Applies the operator-configured package allow/block list after trimming input. */
internal fun NotificationForwardingPolicy.allowsPackage(packageName: String): Boolean {
  val normalized = packageName.trim()
  if (normalized.isEmpty()) return false
  if (normalized == selfPackageName.trim()) return false
  // Native channel sessions own these messages. Forwarding their notifications creates an
  // unbound duplicate that can be answered from the wrong conversation.
  if (normalized in nativeChannelNotificationPackages) return false
  return when (mode) {
    NotificationPackageFilterMode.Allowlist -> packages.contains(normalized)
    NotificationPackageFilterMode.Blocklist -> !packages.contains(normalized)
  }
}

/**
 * Whether a gateway notification action may touch [packageName].
 * Read/open actions follow the forwarding policy; write actions (reply,
 * dismiss) additionally require the package to be explicitly allowlisted so
 * blocklist mode stays read-only.
 */
internal fun NotificationForwardingPolicy.allowsNotificationAction(
  packageName: String,
  write: Boolean,
): Boolean {
  if (!enabled) return false
  if (!allowsPackage(packageName)) return false
  return !write || mode == NotificationPackageFilterMode.Allowlist
}

/** Returns true for both same-day and overnight quiet-hour windows. */
internal fun NotificationForwardingPolicy.isWithinQuietHours(
  nowEpochMs: Long,
  zoneId: ZoneId = ZoneId.systemDefault(),
): Boolean {
  if (!quietHoursEnabled) return false
  val startMinutes = parseLocalHourMinute(quietStart) ?: return false
  val endMinutes = parseLocalHourMinute(quietEnd) ?: return false
  if (startMinutes == endMinutes) return true
  val now =
    Instant
      .ofEpochMilli(nowEpochMs)
      .atZone(zoneId)
      .toLocalTime()
  val nowMinutes = now.hour * 60 + now.minute
  return if (startMinutes < endMinutes) {
    nowMinutes in startMinutes until endMinutes
  } else {
    nowMinutes >= startMinutes || nowMinutes < endMinutes
  }
}

private val localHourMinuteRegex = Regex("""^([01]\d|2[0-3]):([0-5]\d)$""")

/** Normalizes persisted or user-entered local times to strict HH:mm form. */
internal fun normalizeLocalHourMinute(raw: String): String? = raw.trim().takeIf(localHourMinuteRegex::matches)

/** Converts strict local HH:mm text to minutes since midnight for window checks. */
internal fun parseLocalHourMinute(raw: String): Int? {
  val normalized = normalizeLocalHourMinute(raw) ?: return null
  val (hour, minute) = normalized.split(':')
  return hour.toInt() * 60 + minute.toInt()
}

/** Fixed-window limiter that bounds notification bursts per wall-clock minute. */
internal class NotificationBurstLimiter {
  private val lock = Any()
  private var windowStartMs: Long = -1L
  private var eventsInWindow: Int = 0

  /** Returns true when the current minute bucket still has forwarding capacity. */
  fun allow(
    nowEpochMs: Long,
    maxEventsPerMinute: Int,
  ): Boolean {
    if (maxEventsPerMinute <= 0) return false
    // Align all callers to the same minute bucket so concurrent notifications
    // share the quota even when they arrive with slightly different timestamps.
    val currentWindow = nowEpochMs - (nowEpochMs % 60_000L)
    synchronized(lock) {
      if (currentWindow != windowStartMs) {
        windowStartMs = currentWindow
        eventsInWindow = 0
      }
      if (eventsInWindow >= maxEventsPerMinute) return false
      eventsInWindow += 1
      return true
    }
  }
}

/**
 * Epoch ms when the quiet-hours window containing [epochMs] ends, or null
 * when quiet hours are off or [epochMs] is outside the window. Deferred
 * notification events age from this instant, not from their post time, so
 * a message posted at 23:00 is not expired by the 07:00 delivery.
 */
internal fun NotificationForwardingPolicy.quietHoursEndEpochMs(
  epochMs: Long,
  zoneId: ZoneId = ZoneId.systemDefault(),
): Long? {
  if (!quietHoursEnabled) return null
  val startMinutes = parseLocalHourMinute(quietStart) ?: return null
  val endMinutes = parseLocalHourMinute(quietEnd) ?: return null
  val zoned = Instant.ofEpochMilli(epochMs).atZone(zoneId)
  val nowMinutes = zoned.hour * 60 + zoned.minute
  val endToday = zoned.toLocalDate().atTime(endMinutes / 60, endMinutes % 60).atZone(zoneId)
  if (startMinutes == endMinutes) {
    // All-day quiet (start == end): the window rolls daily, so a deferred
    // event ages from the next occurrence of that time instead of never.
    // Delivery still waits for a policy change; this only bounds ageing.
    val boundary = endToday.toInstant().toEpochMilli()
    return if (boundary > epochMs) boundary else endToday.plusDays(1).toInstant().toEpochMilli()
  }
  return when {
    startMinutes < endMinutes ->
      if (nowMinutes in startMinutes until endMinutes) endToday.toInstant().toEpochMilli() else null
    nowMinutes >= startMinutes -> endToday.plusDays(1).toInstant().toEpochMilli()
    nowMinutes < endMinutes -> endToday.toInstant().toEpochMilli()
    else -> null
  }
}
