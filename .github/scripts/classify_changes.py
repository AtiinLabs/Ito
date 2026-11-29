#!/usr/bin/env python3
"""Decides whether a pull request or push can change the app, or only files outside it.

Outside the app: Markdown, docs/, and the website (site/ and the files only the site workflow
uses to publish it and the builds page). None of them is in a build target or shapes the IPA;
the site workflow publishes its own changes. Workflows and the other scripts stay app changes:
the toolchain and packaging they define shape the shipped app (#220).

A pull request is compared with its base. A push is compared with the commit of the last
published dev build, not the previous push: a newer push cancels an in-progress publication, so
a push outside the app must still publish an app change that never got its build. Anything
else, an empty or truncated file list, a manual run, or any error means the app may have
changed, so CI builds, tests and publishes it.

    classify_changes.py --repo OWNER/REPO --event EVENT [--pr N] [--sha SHA] [--github-output PATH]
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


# Only the site workflow uses these; gh_pages.sh is not among them because the dev feeds use it too.
SITE_FILES = {
    ".github/workflows/site.yml",
    ".github/scripts/publish_site.sh",
    ".github/scripts/render_install_page.py",
    ".github/scripts/test_render_install_page.py",
}


def outside_the_app(path: str) -> bool:
    return (path.lower().endswith(".md") or path.startswith(("docs/", "site/"))
            or path in SITE_FILES)


def app_unaffected(paths: list[str]) -> bool:
    return bool(paths) and all(outside_the_app(path) for path in paths)


def last_dev_build_commit(repo: str, gh: Gh) -> Optional[str]:
    """The commit the newest published dev build was made from, if any."""
    releases = [entry for page in json.loads(gh(["api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"]))
                for entry in page]
    builds = [release for release in releases if release.get("prerelease") and release["tag_name"].startswith("dev-")]
    return max(builds, key=lambda release: release["created_at"])["target_commitish"] if builds else None


def changed_paths(repo: str, event: str, pr: Optional[str], sha: Optional[str], gh: Gh) -> Optional[list[str]]:
    """The changed paths, or None when they cannot be known completely."""
    if event == "pull_request" and pr:
        paths = json.loads(gh(["api", "--paginate", "--slurp", f"repos/{repo}/pulls/{pr}/files"]))
        files = [entry["filename"] for page in paths for entry in page]
        return None if len(files) >= PULL_FILE_LIMIT else files
    if event == "push" and sha:
        base = last_dev_build_commit(repo, gh)
        if not base:
            return None
        files = [entry["filename"] for entry in json.loads(gh(["api", f"repos/{repo}/compare/{base}...{sha}"]))["files"]]
        return None if len(files) >= COMPARE_FILE_LIMIT else files
    return None


def _gh(args: list[str]) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def main(argv: list[str], gh: Gh = _gh) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--event", required=True)
    parser.add_argument("--pr")
    parser.add_argument("--sha")
    parser.add_argument("--github-output", type=Path)
    args = parser.parse_args(argv)

    try:
        paths = changed_paths(args.repo, args.event, args.pr, args.sha, gh)
    except Exception as error:  # Any doubt means building and testing the app.
        print(f"::warning::Could not list the changed files; treating this as an app change: {error}")
        paths = None

    app = not (paths is not None and app_unaffected(paths))
    if paths is None:
        print("The changed files are unknown or incomplete; building and testing the app.")
    elif app:
        print(f"{len(paths)} changed files include app files; building and testing the app.")
    else:
        print(f"Only files outside the app changed ({len(paths)} files); skipping the app build, tests and dev build.")
    if args.github_output:
        with open(args.github_output, "a") as output:
            output.write(f"app={'true' if app else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
