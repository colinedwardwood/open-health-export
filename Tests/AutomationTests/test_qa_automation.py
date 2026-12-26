# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2

import importlib.util
import json
import re
import subprocess
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).parents[2]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_tool(name, filename):
    spec = importlib.util.spec_from_file_location(
        name, ROOT / "Tools" / "upstream-canary" / filename
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


coverage = load("coverage_report", "coverage-report.py")
flakes = load("nightly_flake_rate", "nightly-flake-rate.py")
release = load("validate_release", "validate-release.py")
canary = load("upstream_canary_status", "upstream-canary-status.py")


class CoverageTests(unittest.TestCase):
    def test_aggregates_modules_without_global_gate(self):
        files = [
            {
                "filename": "/repo/Sources/CoreDomain/Domain.swift",
                "summary": {"lines": {"covered": 9, "count": 10}},
            },
            {
                "filename": "/repo/Tests/CoreTests.swift",
                "summary": {"lines": {"covered": 100, "count": 100}},
            },
        ]
        self.assertEqual(coverage.module_totals(files), {"CoreDomain": (9, 10)})

    def test_critical_threshold_fails(self):
        files = [
            {
                "filename": "/repo/Sources/CoreDomain/Domain.swift",
                "summary": {"lines": {"covered": 8, "count": 10}},
            }
        ]
        _, _, failures = coverage.report(
            files,
            {
                "criticalModules": {"CoreDomain": 90.0},
                "patchLineMinimum": 80.0,
                "transitionCoverage": {},
            },
            None,
            "HEAD",
        )
        self.assertIn("CoreDomain: 80.00% is below 90.00%", failures)


class FlakeTests(unittest.TestCase):
    def test_excludes_cancelled_and_non_scheduled_runs(self):
        payload = {
            "workflow_runs": [
                {"id": 1, "event": "schedule", "conclusion": "failure"},
                {"id": 2, "event": "schedule", "conclusion": "success"},
                {"id": 3, "event": "schedule", "conclusion": "cancelled"},
                {"id": 4, "event": "workflow_dispatch", "conclusion": "failure"},
            ]
        }
        result = flakes.calculate(payload, 20)
        self.assertEqual(result["windowObserved"], 2)
        self.assertEqual(result["ratePercent"], 50.0)


class ReleaseTests(unittest.TestCase):
    def test_first_release_migration_evidence_matches_the_current_store(self):
        manifest = json.loads((ROOT / "qa/migrations/v1.json").read_text())
        self.assertEqual(manifest["schemaVersion"], 1)
        self.assertTrue(manifest["firstRelease"])
        fixture = manifest["fixture"].removeprefix("programmatic:")
        self.assertTrue((ROOT / fixture).is_file())
        self.assertEqual(manifest["ciCheck"], "export-core")

        store_source = (ROOT / "Sources/StorageSQLite/SQLiteStateStore.swift").read_text()
        expected = re.search(r"expectedSchemaVersion\s*=\s*(\d+)", store_source)
        self.assertIsNotNone(expected)
        self.assertEqual(manifest["targetSchemaVersion"], int(expected.group(1)))

        tests = "\n".join(
            path.read_text()
            for path in (ROOT / "Tests").rglob("*.swift")
        )
        for test in manifest["automatedTests"]:
            self.assertIn(f"func {test}(", tests)

    def test_repository_requires_machine_readable_status_and_matrix(self):
        policy = {
            "maintenanceStatuses": ["maintained"],
            "requiredMatrix": {"iOS": "18.0"},
        }
        readme = "<!-- maintenance-status: maintained -->\n| iOS | 18.0 | supported |\n"
        self.assertEqual(release.check_repository(readme, policy), [])

    def test_unchecked_issue_gate_is_rejected(self):
        body = "### App version\n\nv1.0.0\n\n- [ ] Device pass\n"
        policy = {"requiredIssueSections": ["App version"]}
        self.assertIn(
            "release issue has 1 unchecked gate(s)",
            release.check_issue(body, policy, "v1.0.0"),
        )

    def test_release_evidence_terms_must_each_be_linked(self):
        policy = {
            "requiredIssueSections": ["QA evidence"],
            "requiredEvidenceTerms": {"QA evidence": ["device pass", "soak"]},
        }
        body = (
            "### QA evidence\n\n"
            "- [device pass](https://example.invalid/device)\n"
            "- soak completed without an artifact\n"
            "\n- [x] Required gate\n"
        )
        self.assertEqual(
            release.check_issue(body, policy, None),
            ["QA evidence evidence is not linked: soak"],
        )

    def test_an_update_needs_its_baseline_but_the_first_release_does_not(self):
        crash, terminations = "Baseline crash-free", "Baseline terminations"
        policy = {
            "requiredIssueSections": ["App version"],
            "updateBaseline": {
                "firstRelease": "v1.0.0",
                "expeditedSection": "Expedited fix",
                "expeditedChoices": ["Expedited: launch crash"],
                "sections": {crash: "percentage", terminations: "daily count"},
            },
        }
        def body(version, crash_value, terminations_value):
            # The template's checkboxes come before its Baseline and First week boxes.
            return (f"### App version\n\n{version}\n\n### Gates\n\n- [x] Gate\n\n"
                    f"### {crash}\n\n{crash_value}\n\n### {terminations}\n\n{terminations_value}\n")
        empty = "_No response_"
        self.assertEqual(release.check_issue(body("v1.0.0", empty, empty), policy, None), [])
        self.assertEqual(
            release.check_issue(body("v1.0.1", empty, empty), policy, None),
            [f"an update needs a percentage in: {crash}",
             f"an update needs a daily count in: {terminations}"],
        )
        self.assertEqual(
            release.check_issue(body("v1.0.1", "99.8 %", "TBD after 7 days"), policy, None),
            [f"an update needs a daily count in: {terminations}"],
        )
        self.assertEqual(
            release.check_issue(body("v1.0.1", "see v1.0.0", "3/day"), policy, None),
            [f"an update needs a percentage in: {crash}"],
        )
        self.assertEqual(
            release.check_issue(body("v1.0.1", "120 %", "3"), policy, None),
            [f"an update needs a percentage in: {crash}"],
        )
        self.assertEqual(release.check_issue(body("v1.0.1", "99.8 %", "3"), policy, None), [])
        def expedited(choice):
            return body("v1.0.1", empty, empty) + f"\n### Expedited fix\n\n{choice}\n"
        self.assertEqual(release.check_issue(expedited("Expedited: launch crash"), policy, None), [])
        self.assertEqual(
            len(release.check_issue(expedited("Not an expedited fix"), policy, None)), 2)
        self.assertEqual(len(release.check_issue(expedited("No"), policy, None)), 2)
        self.assertEqual(len(release.check_issue(expedited("Expedited: anything"), policy, None)), 2)

    def test_the_release_template_offers_exactly_the_policys_expedited_choices(self):
        # Read without PyYAML, which the Linux runner doesn't install.
        root = Path(__file__).resolve().parents[2]
        policy = json.loads((root / "qa/release-gate.json").read_text())["updateBaseline"]
        template = (root / ".github/ISSUE_TEMPLATE/release.yml").read_text()
        field = template[template.index("id: expedited-fix"):]
        field = field[:field.index("default:")]
        self.assertIn(f"label: {policy['expeditedSection']}", field)
        options = re.findall(r'^        - "(Expedited: [^"]+)"$', field, re.MULTILINE)
        self.assertEqual(options, policy["expeditedChoices"])

    def test_repository_paths_are_accepted_as_evidence(self):
        policy = {
            "requiredIssueSections": ["QA evidence"],
            "requiredEvidenceTerms": {"QA evidence": ["migration"]},
        }
        body = "### QA evidence\n\n- migration: `qa/migrations/v1.json`\n\n- [x] Gate\n"
        self.assertEqual(release.check_issue(body, policy, None), [])

    def test_all_required_checks_must_succeed(self):
        payload = {
            "check_runs": [
                {"name": "export-core", "status": "completed", "conclusion": "failure"}
            ]
        }
        self.assertEqual(
            release.check_runs(payload, ["export-core"]),
            ["required check is not successful: export-core"],
        )

    def test_release_rejects_an_unacceptable_canary_report(self):
        self.assertEqual(release.check_canary({"acceptable": True}), [])
        self.assertEqual(
            release.check_canary({
                "acceptable": False,
                "problems": ["red without a tracking issue"],
            }),
            ["upstream canary: red without a tracking issue"],
        )

    def test_old_red_canary_requires_its_tracking_issue(self):
        now = datetime(2026, 9, 15, 18, tzinfo=timezone.utc)
        run_url = "https://example.invalid/actions/runs/42"
        runs = {
            "workflow_runs": [{
                "id": 42,
                "event": "schedule",
                "status": "completed",
                "conclusion": "failure",
                "updated_at": (now - timedelta(hours=25)).isoformat(),
                "html_url": run_url,
            }]
        }
        untracked = canary.evaluate(runs, [], now)
        self.assertFalse(untracked["acceptable"])
        tracked = canary.evaluate(
            runs,
            [{
                "number": 7,
                "state": "open",
                "title": "QA-22 canary: Home Assistant contract divergence",
                "body": f"Workflow run: {run_url}",
                "html_url": "https://example.invalid/issues/7",
            }],
            now,
        )
        self.assertTrue(tracked["acceptable"])

    def test_stale_canary_evidence_fails_closed(self):
        now = datetime(2026, 9, 15, 18, tzinfo=timezone.utc)
        report = canary.evaluate(
            {"workflow_runs": [{
                "id": 1,
                "event": "schedule",
                "status": "completed",
                "conclusion": "success",
                "updated_at": (now - timedelta(hours=49)).isoformat(),
                "html_url": "https://example.invalid/actions/runs/1",
            }]},
            [],
            now,
        )
        self.assertFalse(report["acceptable"])
        self.assertIn("49.0 hours old", report["problems"][0])

    def test_every_determinism_matrix_leg_must_succeed(self):
        required = [
            "utc-fixed-offset (ubuntu-24.04, true)",
            "utc-fixed-offset (ubuntu-24.04-arm, true)",
            "utc-fixed-offset (xcode-27, false)",
        ]
        one_green = {
            "check_runs": [
                {
                    "name": required[0],
                    "status": "completed",
                    "conclusion": "success",
                }
            ]
        }
        self.assertEqual(
            release.check_runs(one_green, required),
            [
                f"required check is not successful: {required[1]}",
                f"required check is not successful: {required[2]}",
            ],
        )
        all_green = {
            "check_runs": [
                {"name": name, "status": "completed", "conclusion": "success"}
                for name in required
            ]
        }
        self.assertEqual(release.check_runs(all_green, required), [])

    def test_every_ios_ui_shard_must_succeed(self):
        required = [
            f"ios-ui ({shard}, {family})"
            for shard in range(3)
            for family in ("iPhone", "iPad")
        ]
        five_green = {
            "check_runs": [
                {"name": name, "status": "completed", "conclusion": "success"}
                for name in required[:-1]
            ]
        }
        self.assertEqual(
            release.check_runs(five_green, required),
            [f"required check is not successful: {required[-1]}"],
        )

    def test_both_accessibility_device_matrices_must_succeed(self):
        required = [
            f"full-state-matrix ({family}, {shard})"
            for family in ("iPhone", "iPad")
            for shard in range(6)
        ]
        iphone_only = {
            "check_runs": [
                {
                    "name": name,
                    "status": "completed",
                    "conclusion": "success",
                }
                for name in required[:6]
            ]
        }
        self.assertEqual(
            release.check_runs(iphone_only, required),
            [
                f"required check is not successful: {name}"
                for name in required[6:]
            ],
        )

    def test_accessibility_shards_cover_every_ui_test_once(self):
        source = (ROOT / "Tests/ExporterUITests/ExporterUITests.swift").read_text()
        expected = set(re.findall(r"^\s*func (test[A-Za-z0-9_]*)\(\)", source, re.MULTILINE))
        selected = []
        for shard in range(6):
            output = subprocess.check_output(
                ["bash", "scripts/ui-test-shard.sh", str(shard), "6"],
                cwd=ROOT,
                text=True,
            )
            selected.extend(line.rsplit("/", 1)[-1] for line in output.splitlines())
        self.assertEqual(set(selected), expected)
        self.assertEqual(len(selected), len(expected))


class UpstreamPublishableTests(unittest.TestCase):
    def test_mosquitto_ignores_alpine_and_moving_tags(self):
        publishable = load_tool("publishable", "publishable.py")
        latest = publishable.latest_plain_semver(
            ["latest", "2.1.2-alpine", "2.1-alpine", "2.0.22", "2.0.21", "2"]
        )
        self.assertEqual(latest, "2.0.22")

    def test_mosquitto_prefers_newer_plain_semver(self):
        publishable = load_tool("publishable", "publishable.py")
        self.assertEqual(
            publishable.latest_plain_semver(["2.0.22", "2.1.2"]),
            "2.1.2",
        )


class MutationAndQuarantineTests(unittest.TestCase):
    def test_mutation_catalog_self_test(self):
        mutation = load("mutation_check", "mutation-check.py")
        mutants = mutation.load_catalog(ROOT)
        mutation.validate(ROOT, mutants)
        self.assertGreaterEqual(len(mutants), 3)

    def test_darwin_host_is_skipped_on_linux(self):
        mutation = load("mutation_check", "mutation-check.py")
        self.assertFalse(
            mutation.host_matches({"host": "darwin"}, "linux")
        )
        self.assertTrue(mutation.host_matches({"host": "darwin"}, "darwin"))
        self.assertTrue(mutation.host_matches({}, "linux"))
        self.assertTrue(mutation.ran_zero_tests("Test run with 0 tests in 0 suites passed"))
        self.assertTrue(callable(mutation.apply_mutant))

    def test_unmarked_skip_is_rejected(self):
        quarantine = load("quarantine_check", "quarantine-check.py")
        problems = quarantine.skip_windows('try XCTSkip("flaky on CI")\n')
        self.assertEqual(len(problems), 1)
        marked = (
            "// quarantine https://github.com/colinedwardwood/open-health-export/issues/9 "
            "expires: 2026-09-26\n"
            "try XCTSkip(\"flaky on CI\")\n"
        )
        self.assertTrue(quarantine.ISSUE_RE.search(marked))
        self.assertTrue(quarantine.EXPIRY_RE.search(marked))


if __name__ == "__main__":
    unittest.main()


class CanaryIssueTests(unittest.TestCase):
    """QA-22: one issue per canary, updated in place, commented on only when it changes."""

    def setUp(self):
        import tempfile
        self.tmp = Path(tempfile.mkdtemp())
        self.state = self.tmp / "gh.json"

    def report(self, state, version="2.0.23", run="1"):
        env = {
            "PATH": f"{ROOT / 'Tests' / 'AutomationTests' / 'fakes'}:/usr/bin:/bin",
            "FAKE_GH_STATE": str(self.state),
            "REPORT_SERVICE": "Mosquitto",
            "REPORT_STATE": state,
            "REPORT_VERSION": version,
            "GITHUB_SERVER_URL": "https://example.invalid",
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_RUN_ID": run,
            "GITHUB_SHA": "0" * 40,
        }
        subprocess.run(
            ["bash", str(ROOT / "Tools" / "upstream-canary" / "check.sh")],
            env=env, check=True, capture_output=True,
        )
        return json.loads(self.state.read_text())["issues"]

    def test_first_red_run_opens_one_issue(self):
        issues = self.report("red")
        self.assertEqual(len(issues), 1)
        self.assertEqual(issues[0]["title"], "QA-22 canary: Mosquitto contract divergence")
        self.assertIn("actions/runs/1", issues[0]["body"])

    def test_unchanged_red_run_updates_the_body_without_a_comment(self):
        self.report("red", run="1")
        issues = self.report("red", run="2")
        self.assertEqual(len(issues), 1)
        self.assertIn("actions/runs/2", issues[0]["body"])
        self.assertNotIn("actions/runs/1", issues[0]["body"])
        self.assertEqual(issues[0]["comments"], [])

    def test_a_new_observed_version_comments_once(self):
        self.report("red", version="2.0.23")
        issues = self.report("red", version="2.0.24", run="2")
        self.assertEqual(len(issues[0]["comments"]), 1)
        self.assertIn("2.0.24", issues[0]["comments"][0])
        self.assertIn("2.0.23", issues[0]["comments"][0])

    def test_green_run_closes_the_issue_once(self):
        self.report("red")
        issues = self.report("green", run="2")
        self.assertEqual(issues[0]["state"], "closed")
        self.assertEqual(len(issues[0]["comments"]), 1)
        issues = self.report("green", run="3")
        self.assertEqual(len(issues[0]["comments"]), 1)

    def test_red_after_green_opens_a_new_issue(self):
        self.report("red")
        self.report("green", run="2")
        issues = self.report("red", run="3")
        self.assertEqual([i["state"] for i in issues], ["closed", "open"])

    def test_startup_failure_without_a_version_is_tracked(self):
        issues = self.report("red", version="")
        self.assertIn("Observed version: `unknown`", issues[0]["body"])


class SoakDiffTests(unittest.TestCase):
    """#210: scripts/soak-diff.sh decides mechanically whether the soak restarts."""

    def setUp(self):
        import shutil
        import tempfile

        self.repo = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.repo)
        (self.repo / "scripts").mkdir()
        shutil.copy(ROOT / "scripts" / "soak-diff.sh", self.repo / "scripts")
        self.git("init", "-q")
        self.write("README.md", "start")
        self.commit()
        self.git("tag", "rc1")

    def git(self, *args):
        subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
             "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false", *args],
            cwd=self.repo, check=True, capture_output=True,
        )

    def write(self, path, text):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "change")

    def verdict(self, base="rc1"):
        result = subprocess.run(
            ["bash", "scripts/soak-diff.sh", base], cwd=self.repo, capture_output=True, text=True
        )
        return result.returncode, result.stdout

    def test_docs_tests_and_ci_have_no_soak_impact(self):
        for path in ["docs/a.md", "Tests/ExportCoreTests/A.swift", ".github/workflows/a.yml",
                     "Sources/TestSupport/Fake.swift", "Apps/Companion-macOS/A.swift"]:
            self.write(path, "x")
        self.commit()
        code, out = self.verdict()
        self.assertEqual(code, 0, out)
        self.assertIn("no soak impact", out)

    def test_copy_and_assets_only_get_the_mini_soak(self):
        self.write("Apps/Localizable.xcstrings", "{}")
        self.write("Apps/Exporter-iOS/Assets.xcassets/Contents.json", "{}")
        self.commit()
        code, out = self.verdict()
        self.assertEqual(code, 10, out)
        self.assertIn("72-hour mini-soak", out)

    def test_code_plist_entitlements_or_toolchain_restart_the_soak(self):
        for path in ["Sources/AppServices/A.swift", "Apps/Exporter-iOS/Info.plist",
                     "Apps/Exporter-iOS/Exporter.entitlements", "Apps/StatusWidget/W.swift",
                     "project.yml", "Package.resolved", ".xcode-version",
                     "scripts/generate-project.sh", "scripts/select-xcode.sh"]:
            with self.subTest(path=path):
                self.git("reset", "-q", "--hard", "rc1")
                self.write(path, "x")
                self.write("Apps/Localizable.xcstrings", "{}")
                self.commit()
                code, out = self.verdict()
                self.assertEqual(code, 20, out)
                self.assertIn(path, out)

    def test_moving_a_file_out_of_a_shipped_path_restarts_the_soak(self):
        self.write("Sources/AppServices/A.swift", "x")
        self.commit()
        self.git("tag", "-f", "rc1")
        (self.repo / "docs").mkdir()
        self.git("mv", "Sources/AppServices/A.swift", "docs/A.swift")
        self.commit()
        code, out = self.verdict()
        self.assertEqual(code, 20, out)

    def test_every_source_of_the_shipped_targets_is_classified(self):
        # The app and widget build from what project.yml lists; a new source path there
        # must not fall through to "no soak impact".
        text = (ROOT / "project.yml").read_text()
        paths = []
        for target in ("ExporteriOS", "StatusWidget"):
            block = re.search(rf"^  {target}:\n(.*?)(?=^  \S|\Z)", text, re.M | re.S).group(1)
            paths += re.findall(r"^\s+- path: (\S+)", block, re.M)
            paths += re.findall(r"^\s+(?:INFOPLIST_FILE|CODE_SIGN_ENTITLEMENTS): (\S+)", block, re.M)
        self.assertGreater(len(paths), 6)
        for path in paths:
            with self.subTest(path=path):
                self.git("reset", "-q", "--hard", "rc1")
                self.write(path if (ROOT / path).is_file() else f"{path}/probe", "x")
                self.commit()
                code, out = self.verdict()
                self.assertIn(code, (10, 20), out)

    def test_every_script_the_archive_runs_before_export_restarts_the_soak(self):
        # A script that shapes the archive (toolchain, stamp, project generation) can
        # change the shipped binary; one that only checks the exported IPA can't.
        text = (ROOT / "scripts" / "archive-appstore.sh").read_text()
        before_export = text.split("xcodebuild -exportArchive", 1)[0]
        body = "\n".join(l for l in before_export.splitlines() if not l.lstrip().startswith("#"))
        scripts = sorted(set(re.findall(r"(?:\./)?(scripts/[\w.-]+\.sh)", body)))
        scripts.append("scripts/archive-appstore.sh")
        self.assertGreaterEqual(len(scripts), 4, scripts)
        for path in scripts:
            with self.subTest(path=path):
                self.git("reset", "-q", "--hard", "rc1")
                self.write(path, "x")
                self.commit()
                code, out = self.verdict()
                self.assertEqual(code, 20, out)

    def test_a_non_ascii_shipped_path_restarts_the_soak(self):
        self.write("Sources/AppServices/Caf\u00e9.swift", "x")
        self.commit()
        code, out = self.verdict()
        self.assertEqual(code, 20, out)

    def test_an_unknown_tag_is_a_usage_error(self):
        code, _ = self.verdict("nope")
        self.assertEqual(code, 2)
