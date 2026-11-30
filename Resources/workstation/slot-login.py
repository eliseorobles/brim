#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
"""Headless ConPTY OAuth sign-in helper for isolated `agy` and `claude` slots on
Windows GPU workstations.

Spawns the target CLI inside a wide Windows Pseudo Console (500x40 so OAuth URLs
never wrap) with its per-slot environment (`USERPROFILE=<slot>` for `agy` with
`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`, or `CLAUDE_CONFIG_DIR=<slot>\\.claude-config`
for `claude`), logs the authorization URL (never logging auth codes or tokens),
waits for an administrator-placed code file, feeds it to ConPTY, and exits 0
once authenticated.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
import time

URL_RE = re.compile(r"https://(?:accounts\.google\.com|claude\.ai|claude\.com|console\.anthropic\.com)/\S+")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="slot-login.py")
    parser.add_argument("--provider", required=True, choices=["agy", "claude"])
    parser.add_argument("--slot-dir", required=True, help="Path to isolated slot folder (e.g. %USERPROFILE%\\slots\\<name>)")
    parser.add_argument("--exe", required=True, help="Path to agy.cmd or claude.exe")
    parser.add_argument("--log", required=True, help="Path to status log file (no secrets logged)")
    parser.add_argument("--code-file", required=True, help="Path where admin writes one-time OAuth code")
    return parser.parse_args()


def build_slot_env(provider: str, slot_dir: Path) -> dict[str, str]:
    env = dict(os.environ)
    for key in (
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR",
    ):
        env.pop(key, None)

    if provider == "agy":
        env["USERPROFILE"] = str(slot_dir)
        env["HOME"] = str(slot_dir)
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "true"
    else:
        cfg = slot_dir / ".claude-config"
        cfg.mkdir(parents=True, exist_ok=True)
        env["CLAUDE_CONFIG_DIR"] = str(cfg)
        env["DISABLE_AUTOUPDATER"] = "1"
    return env


def verify_slot(provider: str, exe: str, env: dict[str, str]) -> tuple[bool, str]:
    cmd = [exe, "models"] if provider == "agy" else [exe, "auth", "status"]
    proc = subprocess.run(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    tail = " | ".join(line.strip() for line in proc.stdout.splitlines()[-4:] if line.strip())
    if provider == "agy":
        ok = proc.returncode == 0 and "gemini-4-carbon-high" in proc.stdout
    else:
        lower = proc.stdout.lower()
        ok = proc.returncode == 0 and "not logged in" not in lower and ("logged in" in lower or "@" in lower)
    return (ok, tail)


def main() -> int:
    args = parse_args()
    slot_dir = Path(args.slot_dir)
    log_path = Path(args.log)
    code_path = Path(args.code_file)

    env = build_slot_env(args.provider, slot_dir)
    ok, summary = verify_slot(args.provider, args.exe, env)
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("a", encoding="utf-8") as log:
        log.write(f"pre-check provider={args.provider} slot={slot_dir.name} ok={ok}: {summary}\n")
    if ok:
        if code_path.exists():
            code_path.unlink(missing_ok=True)
        return 0

    if sys.platform != "win32":
        with log_path.open("a", encoding="utf-8") as log:
            log.write("non-win32 platform; interactive ConPTY skipped\n")
        return 1

    agy_pty_env = os.environ.get("BRIM_AGY_PTY_HELPER", "")
    setup_agy_pty = Path(agy_pty_env) if agy_pty_env else Path(r"C:\ProgramData\Brim\setup\agy-pty-login.py")
    if args.provider == "agy" and setup_agy_pty.is_file():
        proc = subprocess.run(
            [sys.executable, "-I", "-B", str(setup_agy_pty), "--agy-cmd", args.exe, "--log", str(log_path), "--code-file", str(code_path)],
            env=env,
            check=False,
        )
        return proc.returncode

    proc = subprocess.Popen(
        [args.exe, "auth", "login"],
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    deadline = time.time() + 600
    saw_url = False
    while time.time() < deadline and proc.poll() is None:
        line = proc.stdout.readline() if proc.stdout else ""
        if line:
            match = URL_RE.search(line)
            if match and not saw_url:
                saw_url = True
                with log_path.open("a", encoding="utf-8") as log:
                    log.write(f"OAUTH_URL: {match.group(0)}\n")
        if code_path.is_file():
            code = code_path.read_text(encoding="utf-8").strip()
            code_path.unlink(missing_ok=True)
            if code and proc.stdin:
                proc.stdin.write(code + "\n")
                proc.stdin.flush()
        time.sleep(0.2)

    ok_after, summary_after = verify_slot(args.provider, args.exe, env)
    with log_path.open("a", encoding="utf-8") as log:
        log.write(f"post-check ok={ok_after}: {summary_after}\n")
    return 0 if ok_after else 1


if __name__ == "__main__":
    sys.exit(main())
