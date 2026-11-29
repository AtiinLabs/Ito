#!/usr/bin/env python3
"""Decides whether a push to main was already built and tested by its pull request.

A squash merge of an up-to-date pull request puts exactly the tree its CI tested on main. Each
successful pull request run records the tree it tested in a `tested-tree` artifact. When the
pull request that produced the pushed commit has a successful CI run that recorded the commit's
tree, the push need not build and test it again.

Any doubt (no pull request, no matching run, an API error) means "not tested", so CI runs in full.

    find_tested_tree.py --repo OWNER/REPO --sha SHA --tree TREE [--workflow ci.yml] [--github-output PATH]
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Optional

ARTIFACT_NAME = "tested-tree"
ARTIFACT_FILE = "tested-tree.txt"

Gh = Callable[[list[str]], str]
ReadArtifact = Callable[[int], Optional[str]]


def find_tested_run(repo: str, sha: str, tree: str, workflow: str, gh: Gh, read_artifact: ReadArtifact) -> Optional[str]:
    """Returns the URL of a successful pull request run that tested `tree`, or None."""
    pulls = json.loads(gh(["api", f"repos/{repo}/commits/{sha}/pulls"]))
    heads = [pull["head"]["sha"] for pull in pulls if pull.get("merge_commit_sha") == sha]
    for head in heads:
        query = f"repos/{repo}/actions/workflows/{workflow}/runs?event=pull_request&status=success&head_sha={head}&per_page=20"
        for run in json.loads(gh(["api", query])).get("workflow_runs", []):
            if run.get("event") != "pull_request" or run.get("conclusion") != "success":
                continue
            if read_artifact(run["id"]) == tree:
                return run["html_url"]
    return None


def _gh(args: list[str]) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def _artifact_reader(repo: str) -> ReadArtifact:
    def read(run_id: int) -> Optional[str]:
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                ["gh", "run", "download", str(run_id), "--repo", repo, "--name", ARTIFACT_NAME, "--dir", directory],
                capture_output=True, text=True,
            )
            path = Path(directory) / ARTIFACT_FILE
            if result.returncode != 0 or not path.is_file():
                return None
            return path.read_text().strip()

    return read


def main(argv: list[str], gh: Gh = _gh, read_artifact: Optional[ReadArtifact] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--tree", required=True)
    parser.add_argument("--workflow", default="ci.yml")
    parser.add_argument("--github-output", type=Path)
    args = parser.parse_args(argv)

    try:
        url = find_tested_run(
            args.repo, args.sha, args.tree, args.workflow, gh, read_artifact or _artifact_reader(args.repo)
        )
    except (subprocess.CalledProcessError, json.JSONDecodeError, KeyError, TypeError) as error:
        print(f"::warning::Could not look for a tested pull request run; testing in full: {error}")
        url = None

    if url:
        print(f"Tree {args.tree} was built and tested by {url}")
    else:
        print(f"No successful pull request run tested tree {args.tree}; testing in full.")
    if args.github_output:
        with open(args.github_output, "a") as output:
            output.write(f"tested={'true' if url else 'false'}\n")
            output.write(f"run_url={url or ''}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
