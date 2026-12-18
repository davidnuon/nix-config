#!/usr/bin/env python3
"""Format flake.lock updates into a GitHub PR body with a table and HEAD commit messages."""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from typing import Any

MAX_COMMIT_SUBJECT_LEN = 140
TRAILER_PREFIXES = (
    "co-authored-by:",
    "signed-off-by:",
    "reviewed-by:",
    "acked-by:",
    "tested-by:",
)
STATUS_DISPLAY = {
    "pending": "⏳ Pending",
    "success": "✅ Passed",
    "failure": "❌ Failed",
    "error": "⚠️ Error",
    "skipped": "⏭️ Skipped (already up to date)",
}


def resolve_inputs(lock: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Map canonical flake input paths (e.g. 'graphite-editor/crane') to locked metadata."""
    nodes = lock.get("nodes", {})
    root = lock.get("root", "root")
    resolved: dict[str, dict[str, Any]] = {}
    queue: list[tuple[str, list[str]]] = [(root, [])]
    visited = {root}

    while queue:
        node_name, path = queue.pop(0)
        node = nodes.get(node_name, {})
        for input_name, target in sorted(node.get("inputs", {}).items()):
            # Skip `follows` references (represented as lists of path segments)
            if not isinstance(target, str):
                continue
            if target in visited:
                continue
            visited.add(target)
            input_path = path + [input_name]
            locked = nodes.get(target, {}).get("locked")
            if isinstance(locked, dict):
                resolved["/".join(input_path)] = locked
            queue.append((target, input_path))

    return resolved


def github_repo_for(locked: dict[str, Any] | None) -> tuple[str, str] | None:
    """Return (owner, repo) if the locked input corresponds to a GitHub repository."""
    if not locked:
        return None
    if locked.get("type") == "github":
        owner = locked.get("owner")
        repo = locked.get("repo")
        if owner and repo:
            return (owner, repo)
    if (
        locked.get("type") == "tarball"
        and isinstance(locked.get("url"), str)
        and locked["url"].startswith("https://releases.nixos.org/nixos/")
        and locked.get("rev")
    ):
        return ("NixOS", "nixpkgs")
    return None


def short_rev(locked: dict[str, Any]) -> str:
    """Return a concise identifier for a locked flake input."""
    rev = locked.get("rev")
    if isinstance(rev, str) and rev:
        return rev[:7]
    url = locked.get("url")
    if isinstance(url, str) and url:
        parsed = urllib.parse.urlparse(url)
        tail = parsed.path.rstrip("/").split("/")[-1]
        return tail or url
    nar_hash = locked.get("narHash")
    if isinstance(nar_hash, str) and nar_hash:
        return nar_hash[:16]
    return "unknown"


def format_date(locked: dict[str, Any] | None) -> str:
    """Format a locked input's lastModified timestamp as YYYY-MM-DD (UTC)."""
    if not locked:
        return "—"
    ts = locked.get("lastModified")
    if isinstance(ts, (int, float)):
        return datetime.fromtimestamp(ts, tz=timezone.utc).strftime("%Y-%m-%d")
    return "—"


def format_commit_link(locked: dict[str, Any]) -> str:
    """Format a single locked revision as a markdown code link when possible."""
    rev_label = short_rev(locked)
    gh = github_repo_for(locked)
    rev = locked.get("rev")
    if gh and isinstance(rev, str) and rev:
        owner, repo = gh
        return f"[`{rev_label}`](https://github.com/{owner}/{repo}/commit/{rev})"
    return f"`{rev_label}`"


def format_change_cell(old: dict[str, Any] | None, new: dict[str, Any] | None) -> str:
    """Format the revision transition cell for an updated, added, or removed input."""
    if old is None and new is not None:
        return f"*(added)* {format_commit_link(new)}"
    if new is None and old is not None:
        return f"{format_commit_link(old)} *(removed)*"
    assert old is not None and new is not None

    old_gh = github_repo_for(old)
    new_gh = github_repo_for(new)
    old_rev = old.get("rev")
    new_rev = new.get("rev")

    if (
        old_gh
        and old_gh == new_gh
        and isinstance(old_rev, str)
        and isinstance(new_rev, str)
        and old_rev
        and new_rev
    ):
        owner, repo = new_gh
        url = f"https://github.com/{owner}/{repo}/compare/{old_rev}...{new_rev}"
        return f"[`{short_rev(old)}` → `{short_rev(new)}`]({url})"

    return f"{format_commit_link(old)} → {format_commit_link(new)}"


def format_date_cell(old: dict[str, Any] | None, new: dict[str, Any] | None) -> str:
    """Format the date cell for an updated, added, or removed input."""
    old_date = format_date(old)
    new_date = format_date(new)
    if old is None:
        return new_date
    if new is None:
        return old_date
    if old_date == new_date:
        return new_date
    return f"{old_date} → {new_date}"


def summarize_commit_message(raw_message: str) -> str:
    """Extract a clean one-line summary from a commit message."""
    lines = [line.strip() for line in raw_message.splitlines() if line.strip()]
    if not lines:
        return "—"

    subject = lines[0]
    if subject.startswith("Merge pull request #") and len(lines) > 1:
        second = lines[1]
        if not second.lower().startswith(TRAILER_PREFIXES):
            pr_match = re.match(r"Merge pull request (#\d+)", subject)
            if pr_match:
                subject = f"{second} ({pr_match.group(1)})"
            else:
                subject = f"{subject} — {second}"

    # Collapse internal whitespace
    subject = re.sub(r"\s+", " ", subject).strip()

    # Truncate cleanly if overly long
    if len(subject) > MAX_COMMIT_SUBJECT_LEN:
        subject = subject[: MAX_COMMIT_SUBJECT_LEN - 1].rstrip() + "…"

    # Prevent accidental GitHub cross-references and user pings in PR bodies
    subject = re.sub(r"(?<![A-Za-z0-9_/])#(\d+)", "#\u200b\\1", subject)
    subject = re.sub(r"(?<![A-Za-z0-9_])@([A-Za-z0-9-]+)", "@\u200b\\1", subject)

    # Escape markdown table pipe separators
    subject = subject.replace("|", "\\|")
    return subject


def fetch_github_commit_message(
    owner: str,
    repo: str,
    rev: str,
    token: str | None,
    cache: dict[tuple[str, str, str], str],
) -> str:
    """Fetch and summarize a GitHub commit message using the REST API."""
    key = (owner, repo, rev)
    if key in cache:
        return cache[key]

    url = f"https://api.github.com/repos/{owner}/{repo}/commits/{rev}"
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "nixbot-update-flakes",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        message = payload.get("commit", {}).get("message", "")
        summary = summarize_commit_message(message)
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError, OSError) as exc:
        print(
            f"Warning: failed to fetch commit message for {owner}/{repo}@{rev[:7]}: {exc}",
            file=sys.stderr,
        )
        summary = "—"

    cache[key] = summary
    return summary


def format_head_commit_cell(
    new: dict[str, Any] | None,
    token: str | None,
    cache: dict[tuple[str, str, str], str],
    fetch: bool,
) -> str:
    """Format the HEAD commit description cell for an input."""
    if new is None:
        return "*(removed)*"

    gh = github_repo_for(new)
    rev = new.get("rev")
    if fetch and gh and isinstance(rev, str) and rev:
        owner, repo = gh
        return fetch_github_commit_message(owner, repo, rev, token, cache)

    if new.get("type") == "tarball" and isinstance(new.get("url"), str):
        parts = urllib.parse.urlparse(new["url"]).path.rstrip("/").split("/")
        if len(parts) >= 2 and parts[-1] == "nixexprs.tar.xz":
            return f"`{parts[-2]}`"
        return f"`{parts[-1]}`"

    return "—"


def load_cache(path: str | None) -> dict[tuple[str, str, str], str]:
    """Load cached commit summaries from disk if available."""
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            raw = json.load(f)
        if not isinstance(raw, dict):
            return {}
        out: dict[tuple[str, str, str], str] = {}
        for k, v in raw.items():
            if isinstance(k, str) and isinstance(v, str):
                parts = k.split("/", 2)
                if len(parts) == 3:
                    out[(parts[0], parts[1], parts[2])] = v
        return out
    except (OSError, json.JSONDecodeError):
        return {}


def save_cache(path: str | None, cache: dict[tuple[str, str, str], str]) -> None:
    """Persist cached commit summaries to disk."""
    if not path:
        return
    serialized = {f"{owner}/{repo}/{rev}": msg for (owner, repo, rev), msg in cache.items()}
    try:
        with open(path, "w", encoding="utf-8") as f:
            json.dump(serialized, f)
    except OSError as exc:
        print(f"Warning: failed to write commit cache {path}: {exc}", file=sys.stderr)


def format_pr_body(
    old_lock: dict[str, Any],
    new_lock: dict[str, Any],
    *,
    token: str | None = None,
    fetch: bool = True,
    x86_status: str | None = None,
    aarch64_status: str | None = None,
    cache_file: str | None = None,
) -> str:
    """Generate the complete Markdown PR body."""
    old_inputs = resolve_inputs(old_lock)
    new_inputs = resolve_inputs(new_lock)
    changed_paths = sorted(
        path
        for path in (set(old_inputs) | set(new_inputs))
        if old_inputs.get(path) != new_inputs.get(path)
    )

    lines: list[str] = ["Automated `flake.lock` update."]

    if changed_paths:
        cache = load_cache(cache_file)
        lines.extend(
            [
                "",
                "## Flake Updates",
                "",
                "| Input | Change | Updated | Head Commit |",
                "| :--- | :--- | :--- | :--- |",
            ]
        )
        for path in changed_paths:
            old = old_inputs.get(path)
            new = new_inputs.get(path)
            safe_path = path.replace("|", "\\|")
            change_cell = format_change_cell(old, new)
            date_cell = format_date_cell(old, new)
            commit_cell = format_head_commit_cell(new, token, cache, fetch)
            lines.append(
                f"| `{safe_path}` | {change_cell} | {date_cell} | {commit_cell} |"
            )
        save_cache(cache_file, cache)

    if x86_status or aarch64_status:
        lines.extend(
            [
                "",
                "## Build Status",
                "",
                "| Target | Status |",
                "| :--- | :--- |",
            ]
        )
        if x86_status:
            label = STATUS_DISPLAY.get(x86_status, x86_status)
            lines.append(f"| `x86_64-linux` (`all-x86`) | {label} |")
        if aarch64_status:
            label = STATUS_DISPLAY.get(aarch64_status, aarch64_status)
            lines.append(f"| `aarch64-linux` (`all-aarch64`) | {label} |")

    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Format flake.lock diff into a Markdown PR description."
    )
    parser.add_argument("--old-lock", required=True, help="Path to old flake.lock")
    parser.add_argument("--new-lock", required=True, help="Path to new flake.lock")
    parser.add_argument(
        "--x86-status",
        choices=sorted(STATUS_DISPLAY.keys()),
        help="Build status for x86_64-linux (all-x86)",
    )
    parser.add_argument(
        "--aarch64-status",
        choices=sorted(STATUS_DISPLAY.keys()),
        help="Build status for aarch64-linux (all-aarch64)",
    )
    parser.add_argument(
        "--cache-file",
        help="Optional JSON file path to cache fetched GitHub commit messages",
    )
    parser.add_argument(
        "--no-fetch",
        action="store_true",
        help="Skip fetching commit messages from GitHub API",
    )
    args = parser.parse_args()

    with open(args.old_lock, encoding="utf-8") as f:
        old_lock = json.load(f)
    with open(args.new_lock, encoding="utf-8") as f:
        new_lock = json.load(f)

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    body = format_pr_body(
        old_lock,
        new_lock,
        token=token,
        fetch=not args.no_fetch,
        x86_status=args.x86_status,
        aarch64_status=args.aarch64_status,
        cache_file=args.cache_file,
    )
    sys.stdout.write(body)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
