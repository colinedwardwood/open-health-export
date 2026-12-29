# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
"""The published integration recipes (#306) apply the receiver contract.

Runs the notebook's core cell and the Node-RED flow's function node against
synthetic batches. The flow's SQL needs Postgres and is not run here.
"""

import hashlib
import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).parents[2]
RECIPES = ROOT / "landing" / "recipes"
FIXTURES = ROOT / "spec" / "v1.0.0" / "fixtures"

EXPORTER = "00000000-0000-4000-8000-0000000000e1"
A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"


def line(record):
    return json.dumps(record, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def batch(seq, records):
    body = [line(r) for r in records]
    digest = hashlib.sha256("".join(l + "\n" for l in body).encode()).hexdigest()
    batch_id = "019f0000-0000-7000-8000-%012d" % seq
    header = {"batchId": batch_id, "emittedAt": "2026-03-02T09:00:00.000Z", "exporterId": EXPORTER,
              "kind": "batch.header", "mode": "samples", "producer": {"name": "ohe-recipe-test", "version": "1"},
              "reason": "delta", "recordCount": len(body), "seq": seq, "spec": "ohe.wire/1",
              "specVersion": "1.0", "synthetic": True}
    footer = {"batchId": batch_id, "complete": True, "contentDigest": "sha256:" + digest,
              "counts": {}, "kind": "batch.footer"}
    return "".join(l + "\n" for l in [line(header)] + body + [line(footer)])


def steps(uuid, seq, value):
    return {"batchSeq": seq, "end": "2026-03-01T14:00:00.000Z", "hkIdentifier": "HKQuantityTypeIdentifierStepCount",
            "kind": "sample.quantity", "metricId": "step_count", "observedAt": "2026-03-02T09:00:00.000Z",
            "semantics": "curated", "start": "2026-03-01T14:00:00.000Z", "tzOffsetMinutes": None,
            "tzSource": "unknown", "unit": "count", "uuid": uuid, "v": 1, "value": value}


def daily_steps(value, emit_seq):
    start = "2026-03-01T05:00:00.000Z"
    return {"bucketDurationSeconds": 86400, "bucketEnd": "2026-03-02T05:00:00.000Z",
            "bucketKey": "%s|step_count|sum|P1D|all|%s" % (EXPORTER, start), "bucketStart": start,
            "computation": "healthKitStatisticsCollectionQuery", "computedAt": "2026-03-02T09:00:00.000Z",
            "emitSeq": emit_seq, "granularity": "P1D", "hkIdentifier": "HKQuantityTypeIdentifierStepCount",
            "kind": "aggregate", "localStart": "2026-03-01T00:00:00", "metricId": "step_count", "sampleCount": 2,
            "sourceScope": "all", "state": "final", "statistic": "sum", "tzId": "America/New_York",
            "unit": "count", "v": 1, "value": value}


def tombstone(uuid, seq):
    return {"batchSeq": seq, "bestEffort": True, "kind": "tombstone", "metricId": "step_count",
            "observedAt": "2026-03-02T10:00:00.000Z", "reason": "healthKitDeleted", "uuid": uuid, "v": 1}


# Delivery order: the second batch arrives last, after the tombstone, so A must not
# come back and its older daily revision must not replace the newer one.
FIRST = batch(1, [steps(A, 1, 500), steps(B, 1, 700), daily_steps(1200, 1)])
SECOND = batch(2, [steps(A, 2, 500), daily_steps(1200, 2)])
THIRD = batch(3, [tombstone(A, 3), daily_steps(700, 3), {"kind": "future.record", "v": 1}])
# One changed value after the footer digest was computed.
TAMPERED = FIRST.replace('"value":700', '"value":9', 1)
# Cut short after a whole record, before the footer.
TRUNCATED = FIRST[:FIRST.rindex('{"batchId"')]
# Cut short in the middle of the footer line.
CUT_MID_LINE = FIRST[:-20]
# A damaged line that is JSON but not a record.
NOT_AN_OBJECT = FIRST.replace("\n", "\nnull\n", 1)
# An envelope that doesn't agree with itself: the footer names another batch, or
# the header counts a record the body doesn't have.
_HEAD, _ID, _FOOT = FIRST.rpartition('"batchId":"019f0000-0000-7000-8000-000000000001"')
WRONG_BATCH_ID = _HEAD + '"batchId":"019f0000-0000-7000-8000-000000000099"' + _FOOT
WRONG_COUNT = FIRST.replace('"recordCount":3', '"recordCount":4', 1)
assert WRONG_COUNT != FIRST and WRONG_BATCH_ID != FIRST
# The app knew it truncated the batch.
INCOMPLETE = FIRST.replace('"complete":true', '"complete":false')
# receiver-sequence.ndjson holds bare records; FIXTURE_FRAMED wraps them in one batch.
FIXTURE_BARE = (FIXTURES / "receiver-sequence.ndjson").read_text(encoding="utf-8")
FIXTURE_FRAMED = batch(9, [json.loads(l) for l in FIXTURE_BARE.splitlines() if l])


def notebook_core():
    notebook = json.loads((RECIPES / "pandas-notebook.ipynb").read_text(encoding="utf-8"))
    cells = [c for c in notebook["cells"] if "ohe-core" in c["metadata"].get("tags", [])]
    assert len(cells) == 1, "expected one cell tagged ohe-core"
    return "".join(cells[0]["source"])


def run_core(folder):
    scope = {"EXPORT_FOLDER": str(folder)}
    exec(compile(notebook_core(), "pandas-notebook.ipynb", "exec"), scope)
    return scope


class NotebookTests(unittest.TestCase):
    def test_core_cell_applies_upserts_revisions_and_tombstones(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name, text in (("019f-1", FIRST), ("019f-2", THIRD), ("019f-3", SECOND)):
                (folder / (name + ".ndjson")).write_text(text, encoding="utf-8")
            (folder / "DEMO-019f-4.ndjson").write_text(batch(4, [steps("dddddddd-dddd-4ddd-8ddd-dddddddddddd", 4, 1)]))
            (folder / "ohe-canary.ndjson").write_text("ohe destination test\n")
            (folder / "019f-5.ndjson").write_text(TAMPERED, encoding="utf-8")
            (folder / "019f-6.ndjson").write_text(TRUNCATED, encoding="utf-8")
            (folder / "019f-7.ndjson").write_text(INCOMPLETE, encoding="utf-8")
            (folder / "019f-8.ndjson").write_text(CUT_MID_LINE, encoding="utf-8")
            (folder / "019f-9.ndjson").write_text(NOT_AN_OBJECT, encoding="utf-8")
            (folder / "019f-a.ndjson").write_text(WRONG_BATCH_ID, encoding="utf-8")
            (folder / "019f-b.ndjson").write_text(WRONG_COUNT, encoding="utf-8")
            (folder / "019f-1.encodings").mkdir()
            scope = run_core(folder)
        self.assertEqual({u: r["value"] for u, r in scope["samples"].items()}, {B: 700})
        self.assertEqual(scope["deleted"], {A})
        (total,) = scope["totals"].values()
        self.assertEqual((total["value"], total["emitSeq"]), (700, 3))
        self.assertEqual(scope["skipped"], ["019f-5.ndjson", "019f-6.ndjson", "019f-7.ndjson", "019f-8.ndjson", "019f-9.ndjson",
                                             "019f-a.ndjson", "019f-b.ndjson"])

    def test_core_cell_matches_the_receiver_conformance_fixture(self):
        expected = json.loads((FIXTURES / "receiver-expected-state.json").read_text())
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "sequence.ndjson").write_text(FIXTURE_FRAMED, encoding="utf-8")
            scope = run_core(tmp)
        quantities = {u: r["value"] for u, r in scope["samples"].items() if r["kind"] == "sample.quantity"}
        self.assertEqual(quantities, expected["quantities"])
        self.assertEqual(sorted(scope["deleted"]), sorted(expected["tombstones"]))


NODE_RUNNER = r"""
const crypto = require("crypto"), fs = require("fs");
const input = JSON.parse(fs.readFileSync(0, "utf8"));
const fn = new Function("msg", "node", "crypto", input.func);
const results = input.payloads.map(payload => {
  const warnings = [];
  const out = fn({ payload: Buffer.from(payload, "utf8") }, { warn: w => warnings.push(w) }, crypto);
  return out === null ? { warning: warnings[0] }
    : { records: JSON.parse(out.params[0]), exporterId: out.params[1] };
});
process.stdout.write(JSON.stringify(results));
"""


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class NodeRedFlowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.flow = json.loads((RECIPES / "node-red-flow.json").read_text(encoding="utf-8"))

    def node(self, name):
        (found,) = [n for n in self.flow if n.get("name") == name]
        return found

    def run_function(self, *payloads):
        payload = {"func": self.node("Parse ohe.wire/1 batch")["func"], "payloads": payloads}
        result = subprocess.run(["node", "-e", NODE_RUNNER], input=json.dumps(payload),
                                capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    def test_function_keeps_records_with_an_identity(self):
        (result,) = self.run_function(THIRD)
        self.assertEqual([r["kind"] for r in result["records"]], ["tombstone", "aggregate"])

    def test_function_skips_a_batch_that_is_not_whole(self):
        tampered, truncated, cut, not_object, incomplete, unframed, empty, wrong_id, wrong_count = self.run_function(
            TAMPERED, TRUNCATED, CUT_MID_LINE, NOT_AN_OBJECT, INCOMPLETE, FIXTURE_BARE, "", WRONG_BATCH_ID, WRONG_COUNT)
        self.assertIn("contentDigest", tampered["warning"])
        self.assertIn("no footer", truncated["warning"])
        self.assertIn("incomplete", incomplete["warning"])
        self.assertIn("not JSON", cut["warning"])
        self.assertIn("not a JSON object", not_object["warning"])
        self.assertIn("outside a batch", unframed["warning"])
        self.assertIn("no batch", empty["warning"])
        self.assertIn("batchId doesn't match", wrong_id["warning"])
        self.assertIn("recordCount", wrong_count["warning"])

    def test_function_passes_the_exporter_and_refuses_a_mixed_message(self):
        other = SECOND.replace(EXPORTER, "00000000-0000-4000-8000-0000000000e2", 1)
        (single, mixed) = self.run_function(THIRD, FIRST + other)
        self.assertEqual(single["exporterId"], EXPORTER)
        self.assertIn("two exporters", mixed["warning"])

    def test_function_passes_the_conformance_fixture_records_through(self):
        # Unknown kinds (future.record) are dropped; every record with an identity is kept.
        (result,) = self.run_function(FIXTURE_FRAMED)
        expected = [json.loads(l) for l in FIXTURE_BARE.splitlines() if '"uuid"' in l]
        self.assertEqual(result["records"], expected)

    def test_sql_survives_the_postgres_nodes_mustache_rendering(self):
        # node-red-contrib-postgresql renders its query as a Mustache template.
        for name in ("Upsert batch", "Create tables"):
            self.assertNotIn("{{", self.node(name)["query"])

    def test_flow_holds_no_credentials(self):
        (config,) = [n for n in self.flow if n["type"] == "postgreSQLConfig"]
        self.assertEqual((config["userFieldType"], config["passwordFieldType"]), ("env", "env"))
        self.assertFalse(any("credentials" in n for n in self.flow))


class HomeAssistantDashboardTests(unittest.TestCase):
    def test_dashboard_names_the_fixed_entity_ids_discovery_sends(self):
        # HADiscovery.defaultEntityId: sensor.ohe_<wireId>_daily_<sum|mean>.
        dashboard = (RECIPES / "home-assistant-dashboard.yaml").read_text(encoding="utf-8")
        entities = set(re.findall(r"sensor\.[a-z0-9_]+", dashboard))
        catalogue = json.loads((ROOT / "spec" / "v1.0.0" / "catalogue" / "metrics.json").read_text())
        metric_ids = {m["metricId"] for m in catalogue["metrics"]}
        for entity in entities:
            self.assertIn(re.fullmatch(r"sensor\.ohe_(\w+?)_daily_(?:sum|mean)", entity).group(1), metric_ids)
        self.assertEqual(entities, {
            "sensor.ohe_step_count_daily_sum", "sensor.ohe_active_energy_daily_sum",
            "sensor.ohe_resting_heart_rate_daily_mean", "sensor.ohe_heart_rate_variability_sdnn_daily_mean"})


if __name__ == "__main__":
    unittest.main()
