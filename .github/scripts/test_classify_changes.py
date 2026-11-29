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


def releases(*entries):
    """Release pages, newest last on purpose: the newest dev build is chosen by creation time."""
    return json.dumps([[
        {"tag_name": tag, "prerelease": prerelease, "target_commitish": target, "created_at": created}
        for tag, prerelease, target, created in entries
    ]])


def github(**responses):
    """Answers gh api calls by endpoint prefix and records them."""
    calls = []

    def gh(args):
        calls.append(args)
        endpoint = next(arg for arg in args[1:] if arg.startswith("repos/"))
        for prefix, response in responses.items():
            if endpoint.startswith(f"repos/{REPO}/{prefix}"):
                return response
        raise AssertionError(f"unexpected gh call {args}")

    gh.calls = calls
    return gh


DEV_BUILDS = releases(
    ("v1.5.0", False, "stable-commit", "2026-11-21T09:58:20Z"),
    ("dev-274", True, "older-build", "2026-11-29T05:31:40Z"),
    ("dev-275", True, "last-build", "2026-11-29T05:54:58Z"),
)


class ClassifyChangesTests(unittest.TestCase):
    def classify(self, gh, *args):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            classify.main(["--repo", REPO, *args, "--github-output", str(output)], gh=gh)
            return output.read_text()

    def test_documentation_and_the_website_are_outside_the_app(self):
        self.assertTrue(classify.app_unaffected([
            "README.md", "CONTRIBUTING.zh-Hans.md", "docs/zh-Hans/RELEASING.md", "docs/images/flow.png",
            "Packages/ItoAVIF/README.md", ".github/pull_request_template.md",
            "site/index.html", ".github/scripts/render_install_page.py",
            ".github/scripts/test_render_install_page.py", ".github/scripts/publish_site.sh",
            ".github/workflows/site.yml",
        ]))

    def test_app_code_toolchain_and_packaging_are_app_changes(self):
        self.assertFalse(classify.app_unaffected(["site/index.html", "Ito/Views/Reader/ReaderView.swift"]))
        # Workflows pin the Xcode that builds the app (#220); packaging shapes the IPA.
        self.assertFalse(classify.app_unaffected(["docs/RELEASING.md", ".github/workflows/ci.yml"]))
        self.assertFalse(classify.app_unaffected([".github/workflows/dev-unsigned.yml"]))
        self.assertFalse(classify.app_unaffected([".github/scripts/build_unsigned_ipa.sh"]))
        # The dev feeds publish through gh_pages.sh too.
        self.assertFalse(classify.app_unaffected([".github/scripts/gh_pages.sh"]))
        self.assertFalse(classify.app_unaffected(["LICENSE"]))
        self.assertFalse(classify.app_unaffected([]))

    def test_the_flarestore_change_publishes_no_dev_build(self):
        # #221: website, builds page and docs only.
        gh = github(releases=DEV_BUILDS, compare=compare_files(
            "site/index.html", ".github/scripts/render_install_page.py", ".github/scripts/test_render_install_page.py",
            "README.md", "README.zh-Hans.md", "docs/RELEASING.md", "docs/zh-Hans/RELEASING.md"))
        self.assertEqual(self.classify(gh, "--event", "push", "--sha", "head"), "app=false\n")

    def test_a_documentation_pull_request_skips_the_app(self):
        gh = lambda args: pull_files("README.zh-Hans.md", "docs/zh-Hans/RELEASING.md", pages=2)
        self.assertEqual(self.classify(gh, "--event", "pull_request", "--pr", "209"), "app=false\n")

    def test_a_pull_request_with_code_builds_the_app(self):
        gh = lambda args: pull_files("docs/RELEASING.md", "Ito/PaneNavigator.swift")
        self.assertEqual(self.classify(gh, "--event", "pull_request", "--pr", "7"), "app=true\n")

    def test_a_documentation_push_since_the_last_dev_build_publishes_nothing(self):
        gh = github(releases=DEV_BUILDS, compare=compare_files("README.md", "docs/RELEASING.md"))
        self.assertEqual(self.classify(gh, "--event", "push", "--sha", "head"), "app=false\n")
        self.assertEqual(gh.calls[-1][1], f"repos/{REPO}/compare/last-build...head")

    def test_an_app_change_whose_build_was_cancelled_is_published_by_a_later_documentation_push(self):
        # The previous push changed code but its publication was cancelled, so the last dev build
        # predates it; comparing with that build, not the previous push, keeps the change.
        gh = github(releases=DEV_BUILDS, compare=compare_files("Ito/PaneNavigator.swift", "README.md"))
        self.assertEqual(self.classify(gh, "--event", "push", "--sha", "head"), "app=true\n")

    def test_a_truncated_file_list_builds_the_app(self):
        names = [f"docs/page{i}.md" for i in range(classify.COMPARE_FILE_LIMIT)]
        gh = github(releases=DEV_BUILDS, compare=compare_files(*names))
        self.assertEqual(self.classify(gh, "--event", "push", "--sha", "head"), "app=true\n")

    def test_without_a_dev_build_or_on_a_manual_run_the_app_is_built(self):
        gh = github(releases=releases(("v1.5.0", False, "stable-commit", "2026-11-21T09:58:20Z")))
        self.assertEqual(self.classify(gh, "--event", "push", "--sha", "head"), "app=true\n")
        never = github()
        self.assertEqual(self.classify(never, "--event", "workflow_dispatch"), "app=true\n")
        self.assertEqual(never.calls, [])

    def test_an_api_failure_builds_the_app(self):
        def gh(args):
            raise subprocess.CalledProcessError(1, "gh")

        self.assertEqual(self.classify(gh, "--event", "pull_request", "--pr", "7"), "app=true\n")


if __name__ == "__main__":
    unittest.main()
