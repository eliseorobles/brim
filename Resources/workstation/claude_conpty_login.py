#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Robles Consulting LLC
"""Headless OAuth sign-in runner for isolated Claude Code slots on Windows GPU workstations."""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import threading
import time

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="claude_conpty_login.py")
    parser.add_argument("slot_name")
    parser.add_argument("email")
    parser.add_argument("--slots-root", default=os.environ.get("BRIM_SLOTS_ROOT", ""))
    parser.add_argument("--auth-dir", default=os.environ.get("BRIM_AUTH_DIR", r"C:\ProgramData\Brim\account"))
    parser.add_argument("--claude-exe", default=os.environ.get("BRIM_CLAUDE_EXE", ""))
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    slots_root = args.slots_root or os.path.join(os.path.expanduser("~"), "slots")
    slot_dir = os.path.join(slots_root, args.slot_name)
    slot_cfg = os.path.join(slot_dir, ".claude-config")
    url_file = os.path.join(slot_dir, "claude-oauth.url")
    log_file = os.path.join(slot_dir, "claude-oauth.log")
    code_file = os.path.join(args.auth_dir, f"claude-auth-{args.slot_name}.code")

    claude_exe = args.claude_exe
    if not claude_exe:
        default_bin = r"C:\ProgramData\Brim\tools\bin\claude.exe"
        claude_exe = default_bin if os.path.isfile(default_bin) else (shutil.which("claude.exe") or "claude.exe")

    os.makedirs(slot_cfg, exist_ok=True)
    for path in (url_file, log_file):
        try:
            os.remove(path)
        except OSError:
            pass

    env = dict(os.environ)
    for key in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_SECURESTORAGE_CONFIG_DIR"):
        env.pop(key, None)
    env["CLAUDE_CONFIG_DIR"] = slot_cfg
    env["DISABLE_AUTOUPDATER"] = "1"

    proc = subprocess.Popen(
        [claude_exe, "auth", "login", "--claudeai", "--email", args.email],
        cwd=slot_dir,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )

    chunks: list[str] = []

    def reader() -> None:
        assert proc.stdout is not None
        while True:
            ch = proc.stdout.read(1)
            if not ch:
                break
            chunks.append(ch)
            full = ANSI_RE.sub("", "".join(chunks))
            if len(chunks) % 16 == 0 or ch == "\n":
                with open(log_file, "w", encoding="utf-8") as fh:
                    fh.write(full)
                match = re.search(r"(https://(?:claude\.ai|claude\.com)/\S+)\s", full)
                if match and not os.path.exists(url_file):
                    with open(url_file, "w", encoding="utf-8") as uf:
                        uf.write(match.group(1).strip())

    threading.Thread(target=reader, daemon=True).start()

    deadline = time.time() + 1200
    sent = False
    while time.time() < deadline and proc.poll() is None:
        if not sent and os.path.isfile(code_file):
            with open(code_file, "r", encoding="utf-8") as cf:
                code = cf.read().strip()
            try:
                os.remove(code_file)
            except OSError:
                pass
            if code and proc.stdin:
                proc.stdin.write(code + "\n")
                proc.stdin.flush()
                sent = True
        time.sleep(0.25)

    with open(log_file, "a", encoding="utf-8") as fh:
        fh.write(f"\nEXIT={proc.returncode}\n")
    return proc.returncode or 0


if __name__ == "__main__":
    sys.exit(main())
