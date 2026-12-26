#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
"""Fail closed unless repository, issue, checks, and nightly evidence permit release."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path


def issue_sections(body: str) -> dict[str, str]:
    matches = list(re.finditer(r"^### (.+?)\s*$", body, re.MULTILINE))
    return {
        match.group(1): body[match.end() : matches[index + 1].start() if index + 1 < len(matches) else None].strip()
        for index, match in enumerate(matches)
    }


def check_repository(readme: str, policy: dict) -> list[str]:
    problems: list[str] = []
    status = re.search(r"<!--\s*maintenance-status:\s*([a-z-]+)\s*-->", readme)
    if not status or status.group(1) not in policy["maintenanceStatuses"]:
        problems.append("README maintenance-status marker is missing or invalid")
    for platform, minimum in policy["requiredMatrix"].items():
        row = re.search(
            rf"^\|\s*{re.escape(platform)}\s*\|\s*([^|]+?)\s*\|",
            readme,
            re.MULTILINE,
        )
        if not row or minimum not in row.group(1):
            problems.append(f"README supported-OS matrix lacks {platform} {minimum}")
    return problems


def check_issue(body: str, policy: dict, tag: str | None) -> list[str]:
    problems: list[str] = []
    sections = issue_sections(body)
    for heading in policy["requiredIssueSections"]:
        value = sections.get(heading, "")
        if not value or value.lower() in {"_no response_", "n/a", "none"}:
            problems.append(f"release issue section is empty: {heading}")
    for heading, terms in policy.get("requiredEvidenceTerms", {}).items():
        value = sections.get(heading, "")
        for term in terms:
            matching_lines = [
                line for line in value.splitlines() if term.casefold() in line.casefold()
            ]
            if not matching_lines:
                problems.append(f"{heading} lacks required evidence: {term}")
            elif not any(evidence_reference(line) for line in matching_lines):
                problems.append(f"{heading} evidence is not linked: {term}")
    unchecked = re.findall(r"^- \[ \] (.+)$", body, re.MULTILINE)
    if unchecked:
        problems.append(f"release issue has {len(unchecked)} unchecked gate(s)")
    checked = re.findall(r"^- \[[xX]\] ", body, re.MULTILINE)
    if not checked:
        problems.append("release issue contains no completed checklist gates")
    baseline = policy.get("updateBaseline")
    expedited = sections.get(baseline["expeditedSection"], "") if baseline else ""
    # Only one of the template's expedited choices waives the baseline, never free text.
    is_expedited = bool(baseline) and expedited.strip() in baseline.get("expeditedChoices", [])
    if (baseline and not is_expedited
            and sections.get("App version", "").strip() != baseline["firstRelease"]):
        # One box per metric, each holding just its figure.
        for heading, kind in baseline["sections"].items():
            if baseline_figure(sections.get(heading, ""), kind) is None:
                problems.append(f"an update needs a {kind} in: {heading}")
    if tag:
        version = sections.get("App version", "").strip()
        if version != tag:
            problems.append(f"release tag {tag!r} does not match issue app version {version!r}")
    return problems


def baseline_figure(value: str, kind: str) -> float | None:
    """A percentage from 0 to 100 ("99.8 %"), or a count of zero or more per day ("3/day")."""
    unit = r"\s*%?" if kind == "percentage" else r"(?:\s*(?:/\s*day|a day|per day))?"
    match = re.fullmatch(r"(\d+(?:\.\d+)?)" + unit, value.strip(), re.IGNORECASE)
    if not match:
        return None
    figure = float(match.group(1))
    return figure if kind != "percentage" or figure <= 100 else None


def evidence_reference(line: str) -> bool:
    return bool(
        re.search(r"https://\S+", line)
        or re.search(r"\[[^\]]+\]\([^)]+\)", line)
        or re.search(r"`[^`/]+/[^`]+`", line)
    )


def check_runs(payload: dict, required: list[str]) -> list[str]:
    runs = payload.get("check_runs", payload if isinstance(payload, list) else [])
    successful = {
        run.get("name", "")
        for run in runs
        if run.get("status") == "completed" and run.get("conclusion") == "success"
    }
    return [
        f"required check is not successful: {name}"
        for name in required
        if not any(observed == name or observed.startswith(name + " ") or observed.startswith(name + " (") for observed in successful)
    ]

def check_canary(report: dict) -> list[str]:
    if report.get("acceptable", False):
        return []
    details = report.get("problems") or ["report did not permit release"]
    return [f"upstream canary: {detail}" for detail in details]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--readme", type=Path, default=Path("README.md"))
    parser.add_argument("--policy", type=Path, default=Path("qa/release-gate.json"))
    parser.add_argument("--issue-body", type=Path, required=True)
    parser.add_argument("--checks", type=Path, required=True)
    parser.add_argument("--flake-report", type=Path, required=True)
    parser.add_argument("--canary-report", type=Path, required=True)
    parser.add_argument("--tag")
    args = parser.parse_args()

    policy = json.loads(args.policy.read_text())
    problems = check_repository(args.readme.read_text(), policy)
    problems += check_issue(args.issue_body.read_text(), policy, args.tag)
    problems += check_runs(json.loads(args.checks.read_text()), policy["requiredChecks"])
    flake = json.loads(args.flake_report.read_text())
    if flake.get("windowObserved", 0) < policy["flakeWindow"]:
        problems.append(
            f"nightly evidence has {flake.get('windowObserved', 0)} runs; "
            f"{policy['flakeWindow']} required"
        )
    if float(flake.get("ratePercent", 100.0)) > policy["flakeRateMaximum"]:
        problems.append(
            f"nightly flake proxy {flake.get('ratePercent')}% exceeds "
            f"{policy['flakeRateMaximum']}%"
        )
    canary = json.loads(args.canary_report.read_text())
    problems += check_canary(canary)
    if problems:
        print("release refused:\n- " + "\n- ".join(problems), file=sys.stderr)
        return 1
    print("release evidence: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
