"""Write readable and machine-readable scorecards in a private /tmp run."""

import json
import os
import tempfile
from collections import defaultdict
from dataclasses import asdict
from pathlib import Path

from .metrics import aggregate, outcome_label

ARTIFACT_ROOT = Path("/tmp/opendive-bench-runs")


def new_run():
    ARTIFACT_ROOT.mkdir(mode=0o700, exist_ok=True)
    stat = ARTIFACT_ROOT.stat()
    if ARTIFACT_ROOT.is_symlink() or stat.st_uid != os.getuid() or stat.st_mode & 0o077:
        raise PermissionError(
            f"{ARTIFACT_ROOT} must be a private directory owned by this account"
        )
    return Path(tempfile.mkdtemp(prefix="run-", dir=ARTIFACT_ROOT))


def _pct(value):
    return "—" if value is None else f"{value:.1%}"


def _cell(value):
    return str(value).replace("|", "\\|").replace("\n", " ").replace("\r", " ")


def write_report(directory, outcomes, **metadata):
    directory = Path(directory).resolve(strict=True)
    root = ARTIFACT_ROOT.resolve(strict=True)
    if directory.parent != root or not directory.name.startswith("run-"):
        raise ValueError(
            "Report directory must be a benchmark run under /tmp/opendive-bench-runs"
        )
    grouped = defaultdict(list)
    for outcome in outcomes:
        grouped[outcome.app].append(outcome)
    all_metrics = aggregate(outcomes)
    data = {
        "run": metadata,
        "overall": all_metrics,
        "by_app": {app: aggregate(items) for app, items in grouped.items()},
        "cases": [asdict(o) | {"outcome": outcome_label(o)} for o in outcomes],
    }
    (directory / "report.json").write_text(
        json.dumps(data, indent=2, allow_nan=False) + "\n"
    )

    lines = [
        "# OpenDive outcomes benchmark",
        "",
        (
            f"Seed **{metadata.get('seed', '—')}** · suite **{metadata.get('suite', '—')}** · "
            f"tier **{metadata.get('tier') or 'all'}** · skills **{metadata.get('skills', '—')}**"
        ),
        "",
        "| Scope | Scored / run | Complete | Mean score | False success | Silent failure | Actions | Model calls |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for name, m in [("Overall", all_metrics), *data["by_app"].items()]:
        lines.append(
            f"| {name} | {m['scored']}/{m['cases']} | {_pct(m['completion_rate'])} | "
            f"{_pct(m['partial_score'])} | {_pct(m['false_success_rate'])} | {_pct(m['silent_failure_rate'])} | "
            f"{m['actions']} | {m['model_calls']} |"
        )
    m = all_metrics
    lines += [
        "",
        (
            f"Grading coverage **{m['scored']}/{m['cases']}**. "
            f"Complete over all attempted cases **{_pct(m['coverage_completion_rate'])}**. "
            f"Cleanup errors **{m['cleanup_errors']}**."
        ),
        "",
        (
            f"Measured ineffective actions **{m['ineffective_actions']}/{m['assessed_actions']}** "
            f"({_pct(m['ineffective_action_ratio'])}). This uses executor errors and attributable settled frame changes. "
            "The artifact grade measures success."
        ),
        "",
        (
            f"Recorded usage **{m['prompt_tokens']:,} prompt / {m['completion_tokens']:,} completion tokens** "
            f"from {m['usage_samples']}/{m['model_calls']} calls. "
            f"Sent **{m['request_bytes']:,}** request bytes and received **{m['frame_bytes']:,}** image bytes. "
            f"Recorded cost **${m['cost_usd']:.6f}** with {m['cost_samples']}/{m['model_calls']} price samples."
        ),
        "",
        "## Six Clocks",
        "",
        "| Clock (ms) | Samples | p50 | p95 |",
        "|---|---:|---:|---:|",
    ]
    for name, s in m["six_clocks_ms"].items():
        lines.append(
            f"| {name} | {s['n']} | {s.get('p50', '—')} | {s.get('p95', '—')} |"
        )
    lines += [
        "",
        "## Cases",
        "",
        "| Case | Outcome | Score | Actions | Wall turn ms | Diagnostic |",
        "|---|---|---:|---:|---:|---|",
    ]
    for outcome in outcomes:
        issue = [outcome.error, outcome.cleanup_error]
        if outcome.grade:
            issue.extend(
                key for key, result in outcome.grade.checks.items() if not result
            )
        diagnostic = _cell("; ".join(x for x in issue if x))
        score = f"{outcome.grade.score:.2f}" if outcome.grade else "—"
        elapsed = outcome.telemetry.elapsed_ms
        lines.append(
            f"| {outcome.case_id} | {outcome_label(outcome)} | {score} | "
            f"{outcome.telemetry.actions} | {elapsed if elapsed is not None else '—'} | {diagnostic} |"
        )
    markdown = "\n".join(lines) + "\n"
    (directory / "report.md").write_text(markdown)
    return markdown
