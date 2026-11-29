import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import find_tested_tree as finder  # noqa: E402

REPO = "owner/repo"
SHA = "main-commit"
TREE = "tree-on-main"


def pulls(*entries):
    return json.dumps([{"merge_commit_sha": merge, "head": {"sha": head}} for merge, head in entries])


def runs(*entries):
    return json.dumps({"workflow_runs": [
        {"id": run_id, "event": "pull_request", "conclusion": conclusion, "html_url": f"https://runs/{run_id}"}
        for run_id, conclusion in entries
    ]})


class FakeGitHub:
    def __init__(self, responses):
        self.responses = responses
        self.calls = []

    def __call__(self, args):
        self.calls.append(args)
        for prefix, response in self.responses.items():
            if args[1].startswith(prefix):
                if isinstance(response, Exception):
                    raise response
                return response
        raise AssertionError(f"unexpected gh call {args}")


class FindTestedTreeTests(unittest.TestCase):
    def find(self, gh, artifacts):
        return finder.find_tested_run(REPO, SHA, TREE, "ci.yml", gh, artifacts.get)

    def test_a_successful_run_that_tested_the_same_tree_is_reused(self):
        gh = FakeGitHub({
            f"repos/{REPO}/commits/{SHA}/pulls": pulls((SHA, "pr-head")),
            f"repos/{REPO}/actions/workflows/ci.yml/runs": runs((7, "success")),
        })
        self.assertEqual(self.find(gh, {7: TREE}), "https://runs/7")
        self.assertIn("head_sha=pr-head", gh.calls[1][1])

    def test_a_run_that_tested_another_tree_is_not_reused(self):
        gh = FakeGitHub({
            f"repos/{REPO}/commits/{SHA}/pulls": pulls((SHA, "pr-head")),
            f"repos/{REPO}/actions/workflows/ci.yml/runs": runs((7, "success")),
        })
        self.assertIsNone(self.find(gh, {7: "an-older-tree"}))

    def test_a_run_without_a_recorded_tree_or_success_is_not_reused(self):
        gh = FakeGitHub({
            f"repos/{REPO}/commits/{SHA}/pulls": pulls((SHA, "pr-head")),
            f"repos/{REPO}/actions/workflows/ci.yml/runs": runs((7, "failure"), (8, "success")),
        })
        self.assertIsNone(self.find(gh, {7: TREE}))

    def test_a_pull_request_that_did_not_produce_this_commit_is_ignored(self):
        gh = FakeGitHub({f"repos/{REPO}/commits/{SHA}/pulls": pulls(("another-merge", "pr-head"))})
        self.assertIsNone(self.find(gh, {}))
        self.assertEqual(len(gh.calls), 1)

    def test_only_the_pull_request_that_produced_this_commit_counts(self):
        gh = FakeGitHub({
            f"repos/{REPO}/commits/{SHA}/pulls": pulls(("another-merge", "other-head"), (SHA, "pr-head")),
            f"repos/{REPO}/actions/workflows/ci.yml/runs": runs((7, "success")),
        })
        self.assertEqual(self.find(gh, {7: TREE}), "https://runs/7")
        self.assertEqual([call[1] for call in gh.calls if "head_sha=" in call[1]][0].split("head_sha=")[1].split("&")[0], "pr-head")

    def test_a_later_run_that_tested_this_tree_is_found_after_others(self):
        gh = FakeGitHub({
            f"repos/{REPO}/commits/{SHA}/pulls": pulls((SHA, "pr-head")),
            f"repos/{REPO}/actions/workflows/ci.yml/runs": runs((7, "failure"), (8, "success"), (9, "success")),
        })
        self.assertEqual(self.find(gh, {7: TREE, 8: "an-older-tree", 9: TREE}), "https://runs/9")

    def test_an_unexpected_response_means_testing_in_full(self):
        gh = FakeGitHub({f"repos/{REPO}/commits/{SHA}/pulls": json.dumps({"message": "Not Found"})})
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            status = finder.main(
                ["--repo", REPO, "--sha", SHA, "--tree", TREE, "--github-output", str(output)],
                gh=gh, read_artifact=lambda _: TREE,
            )
            self.assertEqual(status, 0)
            self.assertIn("tested=false\n", output.read_text())

    def test_an_api_failure_means_testing_in_full(self):
        gh = FakeGitHub({f"repos/{REPO}/commits/{SHA}/pulls": subprocess.CalledProcessError(1, "gh")})
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            status = finder.main(
                ["--repo", REPO, "--sha", SHA, "--tree", TREE, "--github-output", str(output)],
                gh=gh, read_artifact=lambda _: TREE,
            )
            self.assertEqual(status, 0)
            self.assertIn("tested=false\n", output.read_text())

    def test_a_match_is_written_to_the_step_output(self):
        gh = FakeGitHub({
            f"repos/{REPO}/commits/{SHA}/pulls": pulls((SHA, "pr-head")),
            f"repos/{REPO}/actions/workflows/ci.yml/runs": runs((7, "success")),
        })
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            finder.main(
                ["--repo", REPO, "--sha", SHA, "--tree", TREE, "--github-output", str(output)],
                gh=gh, read_artifact={7: TREE}.get,
            )
            self.assertEqual(output.read_text(), "tested=true\nrun_url=https://runs/7\n")


if __name__ == "__main__":
    unittest.main()
