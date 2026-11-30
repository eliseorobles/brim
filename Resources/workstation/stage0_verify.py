#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
"""Deterministic Stage-0 pin verifier, research track classifier, and post-run ML
integrity gate for Brim's multi-account pool and GPU workstation runner.

Zero third-party dependencies (Python 3.9+ stdlib only; runs identically on
macOS, Linux/WSL, and Windows).

Subcommands:
  prestage   Verify pins.json SHA-256/git pins in 0 LLM tokens and classify the
             brief into `track-a` (novel math/physics/solver/plan) vs `track-b`
             (structured autoresearch/backbone/sweep/qualification).
  postcheck  Verify streamed model IDs (preventing silent `refusal_fallback`),
             output degeneration, Python AST training-loop invariants, and
             prose-vs-artifact consistency (`result.json` vs `last.md`).
"""

from __future__ import annotations

import argparse
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any, Dict, List, Optional, Tuple

HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
QUEUE_HEADER_RE = re.compile(r"<!--\s*queue:(.*?)-->", re.IGNORECASE | re.DOTALL)

DEFAULT_TRACK_A_SIGNALS = (
    "plan-",
    "architecture",
    "novel",
    "solver",
    "theorem",
    "proof",
    "kernel",
    "cuda",
    "triton",
    "metal",
    "compiler",
)

DEFAULT_TRACK_B_SIGNALS = (
    "autoresearch",
    "backbone",
    "ablation",
    "sweep",
    "hyperparam",
    "finetune",
    "linear-probe",
    "calibration",
    "benchmark",
    "qualification",
    "replay",
)


def load_track_signals() -> Tuple[Tuple[str, ...], Tuple[str, ...]]:
    cfg_env = os.environ.get("BRIM_STAGE0_CONFIG", "")
    cfg_path = Path(cfg_env) if cfg_env else (Path(__file__).resolve().parent / "stage0-signals.json")
    if cfg_path.is_file():
        try:
            doc = json.loads(cfg_path.read_text(encoding="utf-8"))
            a = tuple(str(x).lower() for x in doc.get("track_a", DEFAULT_TRACK_A_SIGNALS))
            b = tuple(str(x).lower() for x in doc.get("track_b", DEFAULT_TRACK_B_SIGNALS))
            return (a, b)
        except (OSError, ValueError):
            pass
    return (DEFAULT_TRACK_A_SIGNALS, DEFAULT_TRACK_B_SIGNALS)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(4 * 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def parse_queue_header(text: str) -> Dict[str, str]:
    match = QUEUE_HEADER_RE.search(text[:2048])
    if not match:
        return {}
    kv: Dict[str, str] = {}
    for token in match.group(1).split():
        if "=" in token:
            k, v = token.split("=", 1)
            kv[k.strip().lower()] = v.strip()
    return kv


def classify_brief(brief_name: str, brief_text: str) -> Tuple[str, str]:
    header = parse_queue_header(brief_text)
    explicit = header.get("track", "").lower()
    if explicit in ("a", "track-a", "tier1"):
        return ("track-a", "explicit header track=a")
    if explicit in ("b", "track-b", "opus"):
        return ("track-b", "explicit header track=b")

    slug = brief_name.lower()
    if "plan-" in slug and slug.split("-", 1)[0].isdigit():
        return ("track-a", "autonomous R&D planner brief")

    track_a_signals, track_b_signals = load_track_signals()
    has_a = [sig for sig in track_a_signals if sig in slug]
    has_b = [sig for sig in track_b_signals if sig in slug]

    if "qualification" in slug or "backbone" in slug or "benchmark" in slug:
        return ("track-b", f"structured qualification/backbone brief ({', '.join(has_b) or slug})")
    if has_a and "autoresearch" not in slug:
        return ("track-a", f"novel solver/photometric brief ({', '.join(has_a)})")
    if has_b:
        return ("track-b", f"structured autoresearch/sweep brief ({', '.join(has_b)})")
    return ("track-a", "unclassified brief defaults conservatively to Tier-1 Track A")


def verify_git_pin(repo: Path, sha: str, source: str) -> Optional[str]:
    if ":" in source:
        ref_part, rel_path = source.split(":", 1)
        if HEX64_RE.match(sha):
            # git:<commit>:<relpath> with 64-hex blob content SHA-256
            proc = subprocess.run(
                ["git", "-C", str(repo), "show", f"{ref_part}:{rel_path}"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
            if proc.returncode != 0:
                return f"git show {ref_part}:{rel_path} failed"
            actual = hashlib.sha256(proc.stdout).hexdigest()
            if actual != sha:
                return f"git blob sha256 mismatch for {source}: expected {sha}, got {actual}"
            return None
        if HEX40_RE.match(sha):
            # Either 40-hex git blob SHA-1 (`git rev-parse <ref>:<path> == sha`)
            # or 40-hex commit SHA (`ref_part == sha` and path exists in commit).
            rev = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "--verify", f"{ref_part}:{rel_path}"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
            )
            if rev.returncode != 0:
                return f"git rev-parse {ref_part}:{rel_path} failed"
            blob_sha = rev.stdout.strip().lower()
            if blob_sha == sha or ref_part.lower() == sha:
                return None
            return f"git blob sha1 mismatch for {source}: expected {sha}, got {blob_sha}"
        return f"invalid git pin format: {sha} {source}"

    if not HEX40_RE.match(sha):
        return f"invalid git pin format: {sha} {source}"

    proc = subprocess.run(
        ["git", "-C", str(repo), "cat-file", "-e", sha],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if proc.returncode != 0:
        return f"missing git object {sha} in {repo}"
    return None


def cmd_prestage(args: argparse.Namespace) -> int:
    brief_path = Path(args.brief)
    if not brief_path.is_file():
        print(f"ERROR: brief not found: {brief_path}", file=sys.stderr)
        return 2
    brief_text = brief_path.read_text(encoding="utf-8", errors="replace")
    slug_name = brief_path.parent.name if brief_path.stem.lower() in ("brief", "resume") else brief_path.name
    track, track_reason = classify_brief(slug_name, brief_text)

    mismatches: List[str] = []
    verified_count = 0

    if args.pins and Path(args.pins).is_file():
        pins_doc = json.loads(Path(args.pins).read_text(encoding="utf-8"))
        pins = pins_doc.get("pins", [])
        for entry in pins:
            sha = str(entry.get("sha", "")).strip()
            kind = str(entry.get("kind", "")).strip()
            source = str(entry.get("source", "")).strip()
            if not (HEX40_RE.match(sha) or HEX64_RE.match(sha)):
                mismatches.append(f"malformed pin hex '{sha}' for {kind}:{source}")
                continue
            if kind == "git":
                if args.repo:
                    err = verify_git_pin(Path(args.repo), sha, source)
                    if err:
                        mismatches.append(err)
                        continue
                verified_count += 1
            elif kind in ("5090", "file", "local"):
                target = Path(source)
                if not target.is_absolute() and args.data_root:
                    target = Path(args.data_root) / target
                if not target.is_file():
                    mismatches.append(f"missing pinned file: {target}")
                    continue
                if HEX64_RE.match(sha):
                    actual = sha256_file(target)
                    if actual != sha:
                        mismatches.append(f"sha256 mismatch for {target}: expected {sha}, got {actual}")
                        continue
                verified_count += 1
            else:
                verified_count += 1

    out_payload = {
        "schema": "brim.stage0.v1",
        "brief": brief_path.name,
        "verified": len(mismatches) == 0,
        "verified_pin_count": verified_count,
        "track": track,
        "track_reason": track_reason,
        "mismatches": mismatches,
    }
    encoded = json.dumps(out_payload, indent=2, sort_keys=True) + "\n"
    if args.out:
        Path(args.out).write_text(encoded, encoding="utf-8")
    else:
        sys.stdout.write(encoded)
    return 0 if not mismatches else 2


# ---- Post-run deterministic AST & artifact integrity checks ----


def check_output_degeneration(text: str) -> Optional[str]:
    if "\x00" in text:
        return "output_degeneration: NUL byte found in final report"
    if text.count("\ufffd") > 10:
        return "output_degeneration: UTF-8 replacement flood in final report"
    # Detect pathological token-repetition loops (same 24+ char phrase repeated 25+ times)
    if re.search(r"(.{24,80}?)\1{24,}", text, flags=re.DOTALL):
        return "output_degeneration: runaway repetition loop in final report"
    return None


def scan_python_ast(py_path: Path) -> Tuple[List[str], List[str]]:
    fatal: List[str] = []
    warnings: List[str] = []
    try:
        source = py_path.read_text(encoding="utf-8")
    except OSError:
        return fatal, warnings
    try:
        tree = ast.parse(source, filename=str(py_path))
    except SyntaxError as exc:
        return [f"{py_path}:{exc.lineno}: syntax_error: {exc.msg}"], warnings

    for node in ast.walk(tree):
        # 1. Negative named_parameters freeze pattern (warn for audit visibility; legitimate linear probes use this)
        if isinstance(node, ast.If) and isinstance(node.test, ast.Compare):
            if any(isinstance(op, ast.NotIn) for op in node.test.ops):
                for sub in ast.walk(node):
                    if (
                        isinstance(sub, ast.Assign)
                        and any(isinstance(t, ast.Attribute) and t.attr == "requires_grad" for t in sub.targets)
                        and isinstance(sub.value, ast.Constant)
                        and sub.value.value is False
                    ):
                        warnings.append(f"{py_path}:{sub.lineno}: selective_grad_freeze: negative `not in` freeze pattern")

        # 2. `.backward()` inside `with torch.no_grad():` (always fatal)
        if isinstance(node, ast.With):
            is_no_grad = False
            for item in node.items:
                expr = item.context_expr
                if isinstance(expr, ast.Call):
                    func_name = ast.unparse(expr.func) if hasattr(ast, "unparse") else ""
                    if func_name.endswith("no_grad") or func_name.endswith("inference_mode"):
                        is_no_grad = True
            if is_no_grad:
                for sub in ast.walk(node):
                    if isinstance(sub, ast.Call) and isinstance(sub.func, ast.Attribute) and sub.func.attr == "backward":
                        fatal.append(f"{py_path}:{sub.lineno}: detached_trainable_in_step: backward() inside no_grad")

        # 3. Hardcoded tiny slice cap on `dataset[:N]` / `train_items[:N]` (N <= 32) outside test/smoke files (warn)
        if (
            isinstance(node, ast.Subscript)
            and isinstance(node.value, ast.Name)
            and node.value.id in ("dataset", "train_dataset", "eval_dataset", "holdout_items", "train_items")
            and isinstance(node.slice, ast.Slice)
            and node.slice.lower is None
            and isinstance(node.slice.upper, ast.Constant)
            and isinstance(node.slice.upper.value, int)
            and 0 < node.slice.upper.value <= 32
            and not py_path.name.startswith("test_")
            and "smoke" not in py_path.name.lower()
        ):
            warnings.append(
                f"{py_path}:{node.lineno}: hardcoded_data_cap: {node.value.id}[:{node.slice.upper.value}]"
            )

    return fatal, warnings


def iter_candidate_python_files(workdir: Path) -> List[Path]:
    # Prefer git-modified/untracked `.py` files when inside a git worktree so
    # untouched third-party vendor trees are never scanned needlessly.
    proc = subprocess.run(
        ["git", "-C", str(workdir), "status", "--porcelain"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        check=False,
    )
    if proc.returncode == 0:
        changed: List[Path] = []
        for raw in proc.stdout.splitlines():
            if len(raw) < 4:
                continue
            rel = raw[3:].strip().strip('"')
            if " -> " in rel:
                rel = rel.split(" -> ", 1)[1]
            candidate = workdir / rel
            if candidate.suffix == ".py" and candidate.is_file():
                changed.append(candidate)
        return changed

    results: List[Path] = []
    skip_dirs = {".git", ".venv", "venv", "node_modules", "__pycache__", ".pytest_cache"}
    for root, dirs, files in os.walk(workdir):
        dirs[:] = [d for d in dirs if d not in skip_dirs]
        for fname in files:
            if fname.endswith(".py"):
                results.append(Path(root) / fname)
    return results


def verify_model_lock(expected: str, seen_csv: str) -> Optional[str]:
    expected_norm = expected.strip().lower()
    if not expected_norm or not seen_csv.strip():
        return None
    for raw in seen_csv.split(","):
        seen = raw.strip().lower()
        if not seen:
            continue
        # Claude returns dated IDs like `claude-opus-5-5-20261001` for alias `claude-opus-5-5`.
        if seen == expected_norm or seen.startswith(expected_norm + "-"):
            continue
        return f"model_fallback_detected: expected '{expected}', stream answered with '{raw.strip()}'"
    return None


def verify_claim_consistency(result_path: Path, last_text: str) -> List[str]:
    issues: List[str] = []
    try:
        result: Dict[str, Any] = json.loads(result_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"invalid_result_json: {exc}"]

    status = str(result.get("status", result.get("outcome", ""))).lower()
    claims_win = bool(re.search(r"\b(PASS|PROMOTE|NEW_SOTA|BEATS_BASELINE)\b", last_text))
    if claims_win and status in ("fail", "failed", "blocked", "error"):
        issues.append(f"claim_mismatch: report claims PASS/PROMOTE while result.json status='{status}'")

    for count_key in ("evaluated_count", "n_evaluated", "eval_samples", "sample_count"):
        if count_key in result and result[count_key] == 0 and status in ("pass", "ok", "done"):
            issues.append(f"zero_eval_starvation: {count_key}=0 in passing result.json")
    return issues


def cmd_postcheck(args: argparse.Namespace) -> int:
    violations: List[str] = []

    if args.expected_model and args.stream_models:
        mismatch = verify_model_lock(args.expected_model, args.stream_models)
        if mismatch:
            violations.append(mismatch)

    last_text = ""
    if args.last_md and Path(args.last_md).is_file():
        last_text = Path(args.last_md).read_text(encoding="utf-8", errors="replace")
        degen = check_output_degeneration(last_text)
        if degen:
            violations.append(degen)

    workdir = Path(args.workdir)
    if workdir.is_dir():
        for py_file in iter_candidate_python_files(workdir):
            fatal_issues, warn_issues = scan_python_ast(py_file)
            violations.extend(fatal_issues)
            for w in warn_issues:
                print(f"GUARD_WARNING: {w}", file=sys.stderr)

    if args.result_json and Path(args.result_json).is_file():
        violations.extend(verify_claim_consistency(Path(args.result_json), last_text))

    # Also delegate to full `claude-research-guard` audit.py when configured via BRIM_RESEARCH_GUARD_AUDIT.
    guard_env = os.environ.get("BRIM_RESEARCH_GUARD_AUDIT", "").strip()
    audit_script = Path(guard_env) if guard_env else None
    if audit_script and audit_script.is_file() and args.result_json and Path(args.result_json).is_file() and args.last_md:
        proc = subprocess.run(
            [
                sys.executable,
                "-I",
                "-B",
                str(audit_script),
                "eval",
                "--artifact",
                str(args.result_json),
                "--log",
                str(args.last_md),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            tail = " | ".join(line.strip() for line in proc.stdout.splitlines()[-5:] if line.strip())
            violations.append(f"research_guard_eval: {tail or 'failed'}")

    if violations:
        for item in violations:
            print(f"GUARD_VIOLATION: {item}", file=sys.stderr)
        return 1
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="stage0_verify.py")
    sub = parser.add_subparsers(dest="command", required=True)

    pre = sub.add_parser("prestage", help="Verify Stage-0 pins and classify research track")
    pre.add_argument("--brief", required=True, help="Path to brief markdown file")
    pre.add_argument("--pins", default="", help="Optional pins.json manifest ({pins: [{sha, kind, source}]})")
    pre.add_argument("--repo", default="", help="Optional git repository path for commit/blob pins")
    pre.add_argument("--data-root", default="", help="Optional base path for relative file pins")
    pre.add_argument("--out", default="", help="Write JSON summary to file instead of stdout")

    post = sub.add_parser("postcheck", help="Run post-execution AST, model-lock, and artifact checks")
    post.add_argument("--workdir", required=True, help="Job worktree directory")
    post.add_argument("--last-md", default="", help="Final agent markdown response file")
    post.add_argument("--result-json", default="", help="Structured result.json file if produced")
    post.add_argument("--expected-model", default="", help="Expected model ID prefix")
    post.add_argument("--stream-models", default="", help="Comma-separated model IDs observed in stream")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "prestage":
        return cmd_prestage(args)
    if args.command == "postcheck":
        return cmd_postcheck(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
