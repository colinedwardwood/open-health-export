# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
"""The published integration recipes (#306) apply the receiver contract.

Runs the notebook's core cell and the Node-RED flow's function node against
synthetic batches. The flow's SQL needs Postgres and is not run here.
"""

import base64
import gzip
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
            "computation": "hkStatisticsCollectionQuery", "computedAt": "2026-03-02T09:00:00.000Z",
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
            (folder / "019f-5.ndjson").write_text(TAMPERED, encoding="utf-8")
            (folder / "019f-1.encodings").mkdir()
            scope = run_core(folder)
        self.assertEqual({u: r["value"] for u, r in scope["samples"].items()}, {B: 700})
        self.assertEqual(scope["deleted"], {A})
        (total,) = scope["totals"].values()
        self.assertEqual((total["value"], total["emitSeq"]), (700, 3))
        self.assertEqual(scope["skipped"], ["019f-5.ndjson"])

    def test_core_cell_matches_the_receiver_conformance_fixture(self):
        expected = json.loads((FIXTURES / "receiver-expected-state.json").read_text())
        with tempfile.TemporaryDirectory() as tmp:
            shutil.copy(FIXTURES / "receiver-sequence.ndjson", Path(tmp) / "sequence.ndjson")
            scope = run_core(tmp)
        quantities = {u: r["value"] for u, r in scope["samples"].items() if r["kind"] == "sample.quantity"}
        self.assertEqual(quantities, expected["quantities"])
        self.assertEqual(sorted(scope["deleted"]), sorted(expected["tombstones"]))


NODE_RUNNER = r"""
const zlib = require("zlib"), crypto = require("crypto"), fs = require("fs");
const input = JSON.parse(fs.readFileSync(0, "utf8"));
const fn = new Function("msg", "env", "node", "zlib", "crypto", "Buffer", input.func);
const results = input.cases.map(c => {
  const msg = { payload: Buffer.from(c.body, "base64") };
  if (c.headers) msg.req = { headers: c.headers };
  const warnings = [];
  const out = fn(msg, { get: k => input.env[k] }, { warn: w => warnings.push(w) }, zlib, crypto, Buffer);
  if (out === null) return { warning: warnings[0] };
  if (out[0]) return { records: JSON.parse(out[0].params[0]), accepted: out[0].accepted };
  return { status: out[1].statusCode, text: out[1].payload };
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

    def run_function(self, cases):
        payload = {"func": self.node("Parse ohe.wire/1 batch")["func"], "env": {"OHE_TOKEN": "synthetic-token"},
                   "cases": cases}
        result = subprocess.run(["node", "-e", NODE_RUNNER], input=json.dumps(payload),
                                capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    @staticmethod
    def http(body, token="synthetic-token"):
        data = base64.b64encode(gzip.compress(body.encode())).decode()
        return {"body": data, "headers": {"authorization": "Bearer " + token}}

    @staticmethod
    def mqtt(body):
        return {"body": base64.b64encode(body.encode()).decode()}

    def test_function_parses_gzip_https_and_plain_mqtt(self):
        https, mqtt = self.run_function([self.http(THIRD), self.mqtt(THIRD)])
        for result in (https, mqtt):
            self.assertEqual([r["kind"] for r in result["records"]], ["tombstone", "aggregate"])
            self.assertEqual(result["accepted"], 2)

    def test_function_rejects_bad_token_and_tampered_batch(self):
        bad_token, tampered, mqtt_tampered = self.run_function([
            self.http(FIRST, token="wrong"),
            self.http(TAMPERED),
            self.mqtt(TAMPERED),
        ])
        self.assertEqual(bad_token["status"], 401)
        self.assertEqual(tampered["status"], 400)
        self.assertIn("contentDigest mismatch", tampered["text"])
        self.assertIn("contentDigest mismatch", mqtt_tampered["warning"])

    def test_function_passes_the_conformance_fixture_records_through(self):
        # Unknown kinds (future.record) are dropped; every record with an identity is kept.
        sequence = (FIXTURES / "receiver-sequence.ndjson").read_text(encoding="utf-8")
        (result,) = self.run_function([self.mqtt(sequence)])
        expected = [json.loads(l) for l in sequence.splitlines() if '"uuid"' in l]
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
    # Home Assistant derives these ids from the device and sensor names. Emitting a
    # fixed default_entity_id in the discovery config would remove the dependency.
    def test_entity_ids_follow_the_app_device_name(self):
        display = re.search(r"^DISPLAY_NAME\s*=\s*(.+)$", (ROOT / "Brand.xcconfig").read_text(), re.M).group(1)
        prefix = "sensor." + re.sub(r"[^a-z0-9]+", "_", display.strip().lower()).strip("_") + "_"
        dashboard = (RECIPES / "home-assistant-dashboard.yaml").read_text(encoding="utf-8")
        entities = set(re.findall(r"sensor\.[a-z0-9_]+", dashboard))
        self.assertEqual(entities, {prefix + s for s in (
            "step_count", "active_energy", "resting_heart_rate_daily_mean", "heart_rate_variability_daily_mean")})


if __name__ == "__main__":
    unittest.main()
