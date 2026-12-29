# Integrator quickstart: ohe.wire/1

What you need to write a receiver, dashboard or script for KeepMyMetrics exports. The full
specification is [`docs/02-design/03-wire-format-spec.md`](../02-design/03-wire-format-spec.md); the
machine-readable schema is [`spec/v1.0.0/schema/ohe.wire.1.json`](../../spec/v1.0.0/schema/ohe.wire.1.json).

## Stability

Version 1.0.0 is **frozen** (`spec/v1.0.0/FROZEN`). From here:

- Nothing is removed, renamed or retyped in `ohe.wire/1`. `swift run policycheck` compares the schema
  with the frozen baseline at every depth and fails a removed or retyped field, a newly required
  field or a changed closed enum. The baseline, like everything under `spec/`, changes only with the
  owner's review (CODEOWNERS).
- New things arrive only as additions (new optional fields, new record kinds, new members of open
  enums), each with a MINOR bump of `specVersion` (1.0, 1.1, ...).
- So a receiver that ignores what it doesn't know (C6, C7) keeps working across every 1.x release.

## How a batch arrives

- NDJSON, one JSON object per line, every line ending in `\n`. Line 1 is `batch.header`, the last line
  is `batch.footer`. A file can hold several batches one after another.
- **Check the footer before you store anything.** `contentDigest` is `sha256:` plus the hex SHA-256 of
  every line between header and footer, each with its `\n`, exactly as received. Also check that the
  footer's `batchId` equals the header's, that `recordCount` matches the lines in between, and that
  `complete` is `true` (C13, C19).
- **gzip:** HTTPS bodies are sent with `Content-Encoding: gzip`, so decompress first (C20). The digest
  is over the uncompressed bytes. Files and MQTT payloads are not compressed.
- Delivery is at least once and in any order. Expect the same batch twice and an older batch after a
  newer one (C4, C5).

## Storing records

| Record | Key | Rule |
|---|---|---|
| `sample.*`, `workout`, `medicationDose`, `series.*` | `uuid` | Upsert: a known `uuid` replaces the stored record in full (C1) |
| `aggregate` | `bucketKey` | Upsert when the incoming `emitSeq` is at least the stored one (C2). Treat `bucketKey` as opaque |
| `tombstone` | `uuid` | Terminal: see below (C3) |
| `characteristic` | header `exporterId` + `characteristicId` | Keep the record with the highest `batchSeq` for that pair, so a late older batch can't bring back an old value. Off by default in the app, and `reidentifying` is always true: store it only if you need it |
| `canary` | none | Sent only by the app's destination test, in a batch whose header has `reason: "destinationTest"`. Acknowledge it and store nothing |

Never use `start`, `end`, `observedAt`, `emittedAt` or `computedAt` to order or de-duplicate (C5).
Store `unit` with every value (C8) and `tzOffsetMinutes`/`tzSource` as sent (C9).

## Handling tombstones

A tombstone means the sample was deleted in Health. Its `reason` is one of `healthKitDeleted`,
`reconciliationAbsent` or `authorizationRevoked`. Treat all three the same way; 1.0 sends only the
first. Because batches can arrive out of order, the
sample's own record may arrive *after* its tombstone, so a receiver has to remember deletions:

1. On a `tombstone`, add its `uuid` to a deleted set (a table with one column is enough) and delete or
   hide the stored sample with that `uuid`.
2. On any record with a `uuid`, skip it if the `uuid` is in the deleted set.
3. Never prune the deleted set. A receiver that hard-deletes the row and forgets the `uuid` brings the
   sample back when a late copy arrives.

```python
def apply(record, samples, deleted):
    if record["kind"] == "tombstone":
        deleted.add(record["uuid"])
        samples.pop(record["uuid"], None)
    elif "uuid" in record and record["uuid"] not in deleted:
        samples[record["uuid"]] = record
```

The [pandas notebook recipe](../../landing/recipes/pandas-notebook.ipynb) does exactly this over a
folder of exports, digest check included.

## One record of each kind

Each example below passes the v1.0.0 schema. The `aggregate` one is a daily bucket on the day
Berlin moves its clocks forward, so it lasts 82,800 seconds, not 86,400. Most come from the committed synthetic fixtures; the
last three kinds have no fixture, so their examples are synthetic too.

### `batch.header`

From `spec/v1.0.0/fixtures/g1/expected.ndjson`; schema `$defs/header`.

```json
{"batchId":"a1000000-0000-4000-8000-000000000001","completeThrough":"2024-01-01T00:00:00Z","emittedAt":"2024-01-01T00:00:00Z","exporterId":"00000000-0000-4000-8000-0000000000e1","kind":"batch.header","mode":"samples","producer":{"name":"open-health-exporter","version":"0.1.0"},"reason":"delta","recordCount":1,"seq":1,"spec":"ohe.wire/1","specVersion":"1.0","types":["heart_rate"]}
```

### `batch.footer`

From `spec/v1.0.0/fixtures/g1/expected.ndjson`; schema `$defs/footer`.

```json
{"batchId":"a1000000-0000-4000-8000-000000000001","complete":true,"contentDigest":"sha256:75e50656f2a1d385d293afa1eaa64c7102fb9b77964877ae123ab175ecd1afe1","counts":{"sample.quantity":1},"kind":"batch.footer"}
```

### `sample.quantity`

From `spec/v1.0.0/fixtures/g1/expected.ndjson`; schema `$defs/quantity`.

```json
{"batchSeq":1,"end":"2024-01-01T12:00:00Z","hkIdentifier":"HKQuantityTypeIdentifierHeartRate","kind":"sample.quantity","metricId":"heart_rate","observedAt":"2024-01-01T12:00:00Z","semantics":"curated","start":"2024-01-01T12:00:00Z","tzOffsetMinutes":0,"tzSource":"unknown","unit":"bpm","uuid":"a1000000-0000-4000-8000-000000000002","v":1,"value":60}
```

### `sample.category`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/category`.

```json
{"batchSeq":1,"categoryName":"asleepDeep","categoryValue":3,"device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"durationSeconds":28800,"end":"2020-01-01T12:50:00Z","hkIdentifier":"HKCategoryTypeIdentifierSleepAnalysis","kind":"sample.category","metricId":"sleep_analysis","observedAt":"2020-01-01T12:50:00Z","semantics":"unmapped","source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-01T04:50:00Z","tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000001-0000-4000-8000-000000000000","v":1,"wasUserEntered":false}
```

### `sample.correlation`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/correlation`.

```json
{"batchSeq":2,"components":[{"hkIdentifier":"HKQuantityTypeIdentifierBloodPressureSystolic","metricId":"blood_pressure_systolic","unit":"mmHg","uuid":"82000002-0000-4000-8000-000000000001","value":101},{"hkIdentifier":"HKQuantityTypeIdentifierBloodPressureDiastolic","metricId":"blood_pressure_diastolic","unit":"mmHg","uuid":"82000003-0000-4000-8000-000000000001","value":61}],"correlationType":"bloodPressure","device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"end":"2020-01-02T14:03:00Z","hkIdentifier":"HKCorrelationTypeIdentifierBloodPressure","kind":"sample.correlation","metricId":"blood_pressure","observedAt":"2020-01-02T14:03:00Z","source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-02T14:03:00Z","tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000004-0000-4000-8000-000000000001","v":1,"wasUserEntered":false}
```

### `workout`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/workout`.

```json
{"activityType":"running","activityTypeRaw":37,"batchSeq":3,"device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"durationSeconds":3300,"end":"2020-01-03T16:13:00Z","events":[],"hasRoute":true,"isIndoor":false,"kind":"workout","metricId":"workout","observedAt":"2020-01-03T15:13:00Z","seriesIncluded":["workoutMetric","workoutRoute"],"source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-03T15:13:00Z","totals":{"active_energy":{"statistic":"sum","unit":"kcal","value":390.53}},"tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000005-0000-4000-8000-000000000002","v":1,"wasUserEntered":false}
```

### `sample.stateOfMind`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/stateOfMind`.

```json
{"associations":["community"],"batchSeq":4,"device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"end":"2020-01-04T18:03:00Z","kind":"sample.stateOfMind","kindOfEntry":"momentaryEmotion","labels":["content","happy"],"metricId":"state_of_mind","observedAt":"2020-01-04T18:03:00Z","source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-04T18:03:00Z","tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000006-0000-4000-8000-000000000003","v":1,"valence":-0.7,"valenceClassification":"pleasant","wasUserEntered":false}
```

### `sample.ecg`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/ecg`.

```json
{"averageHeartRate":64,"batchSeq":5,"classification":"sinusRhythm","device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"end":"2020-01-05T11:53:00Z","kind":"sample.ecg","metricId":"electrocardiogram","observedAt":"2020-01-05T11:53:00Z","samplingHz":512,"source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-05T11:53:00Z","symptomsStatus":"notSet","tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000007-0000-4000-8000-000000000004","v":1,"voltageCount":2,"wasUserEntered":false}
```

### `sample.audiogram`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/audiogram`.

```json
{"batchSeq":6,"device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"end":"2020-01-06T08:03:00Z","kind":"sample.audiogram","metricId":"audiogram","observedAt":"2020-01-06T08:03:00Z","sensitivityPoints":[{"frequencyHz":500,"leftEarDbHL":10,"rightEarDbHL":12},{"frequencyHz":2000,"leftEarDbHL":15}],"source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-06T08:03:00Z","tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000008-0000-4000-8000-000000000005","v":1,"wasUserEntered":false}
```

### `medicationDose`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/medicationDose`.

```json
{"batchSeq":7,"device":{"manufacturer":"Synthetic","model":"fixture-1","name":"Synthetic Apple Watch","softwareVersion":"1.0"},"doseQuantity":10,"doseUnit":"mg","end":"2020-01-07T13:54:00Z","kind":"medicationDose","medicationName":"Synthetic lisinopril","metricId":"medication_dose","observedAt":"2020-01-07T13:54:00Z","source":{"bundleId":"com.apple.health.synthetic.watch","name":"Synthetic Apple Watch","productType":"Watch6,18"},"start":"2020-01-07T13:54:00Z","status":"taken","tzOffsetMinutes":0,"tzSource":"unknown","uuid":"82000009-0000-4000-8000-000000000006","v":1,"wasUserEntered":false}
```

### `series.ecgVoltage`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/ecgVoltage`.

```json
{"batchSeq":105,"chunkCount":1,"chunkIndex":0,"kind":"series.ecgVoltage","parentUuid":"82000007-0000-4000-8000-000000000004","samplingHz":512,"startIndex":0,"unit":"uV","uuid":"a853b944-32a8-5549-bab8-a036247af579","v":1,"voltages":[4,-2]}
```

### `series.heartbeat`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/heartbeat`.

```json
{"batchSeq":9,"chunkCount":1,"chunkIndex":0,"intervalsMs":[800,790,810],"kind":"series.heartbeat","parentUuid":"82000007-0000-4000-8000-000000000004","precededByGap":[false,false,true],"startIndex":0,"uuid":"994d7610-3df2-537a-9f7b-257c5874b79d","v":1}
```

### `series.workoutRoute`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/workoutRoute`.

```json
{"batchSeq":8,"chunkCount":1,"chunkIndex":0,"kind":"series.workoutRoute","parentUuid":"82000005-0000-4000-8000-000000000002","points":[{"lat":51.5073512,"lon":-0.1277585,"t":"2020-01-03T15:13:00Z"}],"startIndex":0,"uuid":"20d414ee-24eb-5592-99f9-6280df48e6ca","v":1}
```

### `series.workoutMetric`

From `spec/v1.0.0/fixtures/tier0.ndjson`; schema `$defs/workoutMetric`.

```json
{"batchSeq":10,"chunkCount":1,"chunkIndex":0,"kind":"series.workoutMetric","metricId":"heart_rate","parentUuid":"82000005-0000-4000-8000-000000000002","points":[{"t":"2020-01-03T15:13:00Z","value":128}],"startIndex":0,"unit":"count/min","uuid":"d0125366-0d73-5156-8bec-8669fd404b72","v":1}
```

### `tombstone`

From `spec/v1.0.0/fixtures/receiver-sequence.ndjson`; schema `$defs/tombstone`.

```json
{"batchSeq":4,"bestEffort":true,"hkIdentifier":"HKQuantityTypeIdentifierStepCount","kind":"tombstone","metricId":"step_count","observedAt":"2026-01-01T00:04:00Z","reason":"healthKitDeleted","uuid":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","v":1}
```

### `aggregate`

From `synthetic example`; schema `$defs/aggregate`.

```json
{"batchSeq":4471,"bucketDurationSeconds":82800,"bucketEnd":"2026-03-29T22:00:00.000Z","bucketKey":"step_count|sum|P1D|2026-03-28T23:00:00.000Z|Europe/Berlin|all","bucketStart":"2026-03-28T23:00:00.000Z","computation":"healthKitStatisticsCollectionQuery","computedAt":"2026-03-29T21:00:00.000Z","emitSeq":3,"granularity":"P1D","kind":"aggregate","localStart":"2026-03-29T00:00:00","metricId":"step_count","observedAt":"2026-03-29T21:00:00.000Z","sampleCount":214,"sourceScope":"all","state":"open","statistic":"sum","tzId":"Europe/Berlin","unit":"count","v":1,"value":8412}
```

### `characteristic`

From `synthetic example`; schema `$defs/characteristic`.

```json
{"batchSeq":4471,"characteristicId":"wheelchairUse","kind":"characteristic","observedAt":"2026-03-29T09:00:03.000Z","reidentifying":true,"v":1,"value":"notSet"}
```

### `canary`

From `synthetic example`; schema `$defs/canary`.

```json
{"batchSeq":4471,"code":"7Q4M-2KXD","kind":"canary","observedAt":"2026-03-29T09:00:03.000Z","v":1}
```

