#!/usr/bin/env python3
"""Decides whether a pull request or push can change the app, or only its documentation.

Only Markdown files and the docs/ directory count as documentation; none of them is part of
any build target. Anything else, an empty or truncated file list, a manual run, or any error
means the app may have changed, so CI builds and tests it.

    classify_changes.py --repo OWNER/REPO --event EVENT [--pr N] [--before SHA --sha SHA] [--github-output PATH]
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path
from typing import Callable, Optional

# The compare API lists at most 300 files; a pull request's file list stops at 3000.
COMPARE_FILE_LIMIT = 300
PULL_FILE_LIMIT = 3000

Gh = Callable[[list[str]], str]


def is_documentation(path: str) -> bool:
    return path.lower().endswith(".md") or path.startswith("docs/")


def documentation_only(paths: list[str]) -> bool:
    return bool(paths) and all(is_documentation(path) for path in paths)


def changed_paths(repo: str, event: str, pr: Optional[str], before: Optional[str], sha: Optional[str], gh: Gh) -> Optional[list[str]]:
    """The changed paths, or None when they cannot be known completely."""
    if event == "pull_request" and pr:
        paths = json.loads(gh(["api", "--paginate", "--slurp", f"repos/{repo}/pulls/{pr}/files"]))
        files = [entry["filename"] for page in paths for entry in page]
        return None if len(files) >= PULL_FILE_LIMIT else files
    if event == "push" and before and sha and set(before) != {"0"}:
        files = [entry["filename"] for entry in json.loads(gh(["api", f"repos/{repo}/compare/{before}...{sha}"]))["files"]]
        return None if len(files) >= COMPARE_FILE_LIMIT else files
    return None


def _gh(args: list[str]) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def main(argv: list[str], gh: Gh = _gh) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--event", required=True)
    parser.add_argument("--pr")
    parser.add_argument("--before")
    parser.add_argument("--sha")
    parser.add_argument("--github-output", type=Path)
    args = parser.parse_args(argv)

    try:
        paths = changed_paths(args.repo, args.event, args.pr, args.before, args.sha, gh)
    except Exception as error:  # Any doubt means building and testing the app.
        print(f"::warning::Could not list the changed files; treating this as an app change: {error}")
        paths = None

    app = not (paths is not None and documentation_only(paths))
    if paths is None:
        print("The changed files are unknown or incomplete; building and testing the app.")
    elif app:
        print(f"{len(paths)} changed files include more than documentation; building and testing the app.")
    else:
        print(f"Only documentation changed ({len(paths)} files); skipping the app build and tests.")
    if args.github_output:
        with open(args.github_output, "a") as output:
            output.write(f"app={'true' if app else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
