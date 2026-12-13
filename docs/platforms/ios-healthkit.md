---
summary: "Enable and invoke privacy-gated HealthKit summaries from an iOS node"
read_when:
  - Enabling HealthKit summaries on an iOS node
  - Invoking health.summary or troubleshooting missing health metrics
  - Reviewing what health data can leave an iOS device
title: "HealthKit summaries"
---

# HealthKit summaries

OpenClaw can request a read-only health summary for today, the last 7 days,
or the last 30 days from a connected iPhone or iPad node. The device computes
the aggregate on-device and returns steps, sleep duration and stages, average
resting heart rate, HRV, blood oxygen, heart-rate zones, workout
count/duration, and a per-day trend series. Individual HealthKit samples,
sources, metadata, clinical records, background ingestion, and writes are not
supported.

This feature is off by default. It requires separate consent on the iOS device and
authorization on the Gateway.

## Requirements

- An iPhone or iPad running the OpenClaw iOS app where HealthKit reports health data as
  available.
- A connected and approved iOS node. See [iOS app setup](/platforms/ios).
- A current Gateway that can reach the iOS node.
- Readable Health data for any metrics you expect to see. An Apple Watch can
  contribute data to the Apple Health store, but the OpenClaw watchOS app is
  not required for HealthKit summaries.

## Enable access

### 1. Authorize the Gateway command

Add `health.summary` to the existing `gateway.nodes.commands.allow` array in
`openclaw.json`. Preserve any commands already present:

```json5
{
  gateway: {
    nodes: {
      commands: { allow: ["health.summary"] },
    },
  },
}
```

`health.summary` is classified as privacy-heavy and is never allowed by the
iOS platform default. An entry in `gateway.nodes.commands.deny` overrides the
allow entry. See [Node command policy](/nodes/command-policy#command-policy).

### 2. Enable sharing on the iOS device

In the iOS app:

1. Open **Settings** and tap the toolbar's **Device** button. In the native
   fallback (offline, Limited access, or no embedded Dashboard), open
   **Device Settings** instead.
2. Turn on **Health summaries**.
3. Read the disclosure, then choose which Health categories OpenClaw may read
   in Apple's permission sheet.

The switch records your explicit OpenClaw sharing choice. It does not claim
that Apple granted every requested category.

Enabling Health summaries adds `health.summary` to the node's declared command
surface. Approve the resulting node pairing update:

```bash
openclaw nodes pending
openclaw nodes approve <requestId>
```

Then verify that the connected iOS device exposes an effective `health.summary`
command:

```bash
openclaw nodes describe --node "<iOS device name>"
```

## Request a summary

The `period` parameter accepts `today`, `week`, or `month` and defaults to
`today` when omitted. `today` covers local midnight through the request time;
`week` covers the last 7 calendar days including today, and `month` covers
the last 30 calendar days including today — rolling windows ending at the
request time, not the current calendar week or month to date — using the
iOS device's current calendar and time zone. The `daily` series returns one
point per day in the period (a single point for `today`), so a `month`
request returns 30 day-by-day aggregates.

```bash
openclaw nodes invoke \
  --node "<iOS device name>" \
  --command health.summary \
  --params '{"period":"today"}' \
  --json
```

Agents can call the same command with the `nodes` tool:

```json
{
  "action": "invoke",
  "node": "<iOS device name>",
  "invokeCommand": "health.summary",
  "invokeParamsJson": "{\"period\":\"today\"}"
}
```

The summary payload contains:

| Field                       | Meaning                                                        |
| --------------------------- | -------------------------------------------------------------- |
| `period`                    | `today`, `week`, or `month`                                    |
| `startISO`                  | Period start, encoded as an ISO instant                        |
| `endISO`                    | Request time, encoded as an ISO instant                        |
| `timeZoneIdentifier`        | iOS device time-zone identifier                                |
| `stepCount`                 | Rounded cumulative steps                                       |
| `sleepDurationMinutes`      | Net asleep time (awake segments subtracted, overlapping sources merged), attributed to the day the sleeper woke up |
| `restingHeartRateBpm`       | Average resting heart rate                                     |
| `workoutCount`              | Merged workout sessions overlapping the period (the same workout recorded by watch and phone counts once) |
| `workoutDurationMinutes`    | Total merged duration of those sessions, clipped to the period |
| `hrvMs`                     | Average HRV (SDNN), milliseconds                               |
| `oxygenSaturationPercent`   | Average blood oxygen (SpO2), percent 0-100                     |
| `sleepStageMinutes`         | Minutes per stage: `inBed`, `asleep`, `awake`, `asleepCore`, `asleepDeep`, `asleepREM` |
| `heartRateZoneMinutes`      | Minutes per zone: `rest`, `fatBurn`, `cardio`, `peak`          |
| `heartRateZoneAnchorSource` | `period` or `recent7Days` (fallback anchor)                    |
| `daily`                     | Per-day points: `dateISO`, `stepCount`, `sleepDurationMinutes`, `restingHeartRateBpm`, `hrvMs` |

Metric fields are optional and are omitted when HealthKit returns no readable
value. Sleep stages and overlapping sources are merged before duration is
calculated, so the same minute is not counted twice. A night's sleep belongs
entirely to the day the sleeper woke up, so a `today` summary includes last
night's sleep even though most of it happened before midnight, and the
`daily` sleep points follow the same wake-day attribution. Workouts are
merged the same way: overlapping recordings of one session count once, with
duration clipped to the period.

## Privacy behavior

- Aggregation happens on the iOS device. Raw samples do not leave the device.
- The requested aggregate leaves the device through your Gateway. When an agent
  requests it, the aggregate reaches the configured AI provider and may remain
  in chat history. A direct CLI invocation returns it to the CLI operator.
- OpenClaw requests read access only. It cannot add or modify Health data.
- OpenClaw reads HealthKit only when `health.summary` is invoked. There is no
  background health ingestion. Note that an agent can invoke it on its own
  schedule (for example a daily morning briefing) without asking each time,
  as long as both gates above stay enabled; the aggregate then reaches the
  configured AI provider like any other agent-requested summary.
- HealthKit deliberately does not reveal whether read access was denied. A
  missing metric can mean denied access, no matching samples, or an unavailable
  data type. OpenClaw cannot distinguish those cases.
- The summary is for personal health and fitness context, not diagnosis or
  medical advice.

To stop sharing, turn off **Health summaries** in the same place. Revoking
takes effect immediately: scheduled or in-flight agent requests stop
returning data (a summary already being computed is discarded), and the iOS
device removes the Health capability and `health.summary` command from its
node surface. You can also remove `health.summary` from
`gateway.nodes.commands.allow` to close the Gateway side of the gate.

## Troubleshooting

### Command is not declared by the node

Confirm Apple Health summaries are enabled in the iOS app and the device is connected.
Run `openclaw nodes pending` and approve any capability update, then inspect
`openclaw nodes describe --node "<iOS device name>"` again.

### Command requires explicit opt-in

Add `health.summary` to `gateway.nodes.commands.allow`. Also check that
`gateway.nodes.commands.deny` does not contain it; the deny list wins.

### `HEALTH_DISABLED`

The app-side sharing switch is off. Turn on **Health summaries** under
**Settings** -> **Device** (or **Device Settings** in the native fallback) on
the iOS device.

### Summary succeeds but metrics are missing

Open Apple's Health app and confirm that data exists for today. Review
OpenClaw's access in Apple's Health settings, but do not treat an empty result
as proof that access was denied: HealthKit intentionally hides that distinction.

### Older ranges

Only `today`, the last 7 days (`week`), and the last 30 days (`month`) are
supported. Arbitrary historical ranges are not; every period ends at the
request time.

## Related

- [iOS app](/platforms/ios)
- [Nodes](/nodes)
- [Gateway configuration reference](/gateway/config-gateway#gateway)
- [Security audit](/gateway/security)
