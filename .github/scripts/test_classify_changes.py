import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import classify_changes as classify  # noqa: E402

REPO = "owner/repo"


def pull_files(*names, pages=1):
    entries = [{"filename": name} for name in names]
    size = max(1, -(-len(entries) // pages))
    return json.dumps([entries[i:i + size] for i in range(0, len(entries), size)] or [[]])


def compare_files(*names):
    return json.dumps({"files": [{"filename": name} for name in names]})


class ClassifyChangesTests(unittest.TestCase):
    def classify(self, gh, *args):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            classify.main(["--repo", REPO, *args, "--github-output", str(output)], gh=gh)
            return output.read_text()

    def test_markdown_anywhere_and_the_docs_directory_are_documentation(self):
        self.assertTrue(classify.documentation_only([
            "README.md", "CONTRIBUTING.zh-Hans.md", "docs/zh-Hans/RELEASING.md", "docs/images/flow.png",
            "Packages/ItoAVIF/README.md", ".github/pull_request_template.md",
        ]))

    def test_any_other_file_makes_it_an_app_change(self):
        self.assertFalse(classify.documentation_only(["README.md", "Ito/Views/Reader/ReaderView.swift"]))
        self.assertFalse(classify.documentation_only(["docs/RELEASING.md", ".github/workflows/ci.yml"]))
        self.assertFalse(classify.documentation_only(["LICENSE"]))
        self.assertFalse(classify.documentation_only([]))

    def test_a_documentation_pull_request_skips_the_app(self):
        gh = lambda args: pull_files("README.zh-Hans.md", "docs/zh-Hans/RELEASING.md", pages=2)
        self.assertEqual(self.classify(gh, "--event", "pull_request", "--pr", "209"), "app=false\n")

    def test_a_pull_request_with_code_builds_the_app(self):
        gh = lambda args: pull_files("docs/RELEASING.md", "Ito/PaneNavigator.swift")
        self.assertEqual(self.classify(gh, "--event", "pull_request", "--pr", "7"), "app=true\n")

    def test_a_documentation_push_skips_the_app(self):
        calls = []

        def gh(args):
            calls.append(args)
            return compare_files("README.md")

        self.assertEqual(self.classify(gh, "--event", "push", "--before", "aaa", "--sha", "bbb"), "app=false\n")
        self.assertEqual(calls[0][1], f"repos/{REPO}/compare/aaa...bbb")

    def test_a_truncated_file_list_builds_the_app(self):
        names = [f"docs/page{i}.md" for i in range(classify.COMPARE_FILE_LIMIT)]
        gh = lambda args: compare_files(*names)
        self.assertEqual(self.classify(gh, "--event", "push", "--before", "aaa", "--sha", "bbb"), "app=true\n")

    def test_a_new_branch_or_a_manual_run_builds_the_app(self):
        gh = lambda args: self.fail(f"unexpected gh call {args}")
        self.assertEqual(self.classify(gh, "--event", "push", "--before", "0" * 40, "--sha", "bbb"), "app=true\n")
        self.assertEqual(self.classify(gh, "--event", "workflow_dispatch"), "app=true\n")

    def test_an_api_failure_builds_the_app(self):
        def gh(args):
            raise subprocess.CalledProcessError(1, "gh")

        self.assertEqual(self.classify(gh, "--event", "pull_request", "--pr", "7"), "app=true\n")


if __name__ == "__main__":
    unittest.main()
