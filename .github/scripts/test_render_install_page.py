import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "render_install_page.py"
BASE = "https://owner.github.io/Ito"


def feed(version, build, download_url):
    return {"apps": [{"versions": [{"version": version, "buildVersion": build, "downloadURL": download_url}]}]}


class RenderInstallPageTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.pages = Path(self.directory.name)
        self.page = self.pages / "install" / "index.html"

    def tearDown(self):
        self.directory.cleanup()

    def write_feed(self, name, content):
        (self.pages / name).write_text(json.dumps(content), encoding="utf-8")

    def render(self, source_url=BASE):
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--dir", str(self.pages), "--source-url", source_url],
            capture_output=True, text=True,
        )

    def test_both_channels_link_their_own_feed_and_downloads(self):
        self.write_feed("apps.json", feed("1.5.0", "258", "https://downloads/v1.5.0/Ito-1.5.0-unsigned.ipa"))
        self.write_feed("apps-dev.json", feed("1.6.0", "273", "https://downloads/dev-273/Ito-1.6.0-dev.273-unsigned.ipa"))
        self.assertEqual(self.render().returncode, 0)
        page = self.page.read_text(encoding="utf-8")

        self.assertIn("<h2>Stable 1.5.0 (258)</h2>", page)
        self.assertIn("<h2>Dev 1.6.0 (273)</h2>", page)
        self.assertLess(page.index("Stable 1.5.0"), page.index("Dev 1.6.0"))
        self.assertIn(f"<code>{BASE}/apps-dev.json</code>", page)
        self.assertIn('href="altstore://source?url=https%3A%2F%2Fowner.github.io%2FIto%2Fapps-dev.json"', page)
        self.assertIn('href="sidestore://source?url=https%3A%2F%2Fowner.github.io%2FIto%2Fapps.json"', page)
        self.assertIn(f'href="feather://source/{BASE}/apps.json"', page)
        self.assertIn(f'href="flarestore://addRepo={BASE}/apps-dev.json"', page)
        # The .tipa sits next to the .ipa under the same name.
        self.assertIn('href="https://downloads/dev-273/Ito-1.6.0-dev.273-unsigned.tipa"', page)
        self.assertIn(
            'href="apple-magnifier://install?url=https%3A%2F%2Fdownloads%2Fdev-273%2FIto-1.6.0-dev.273-unsigned.tipa"',
            page,
        )
        self.assertIn('href="https://downloads/v1.5.0/Ito-1.5.0-unsigned.ipa"', page)

    def test_a_channel_without_a_feed_is_left_out(self):
        self.write_feed("apps-dev.json", feed("1.6.0", "273", "https://downloads/dev-273/Ito.ipa"))
        self.assertEqual(self.render().returncode, 0)
        page = self.page.read_text(encoding="utf-8")
        self.assertIn("<h2>Dev 1.6.0 (273)</h2>", page)
        self.assertNotIn("<h2>Stable", page)

    def test_a_download_that_is_not_an_ipa_fails_without_writing_a_page(self):
        self.write_feed("apps.json", feed("1.5.0", "258", "https://downloads/v1.5.0/Ito.zip"))
        result = self.render()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not end in .ipa", result.stderr)
        self.assertFalse(self.page.exists())

    def test_a_trailing_slash_on_the_site_url_does_not_double_the_feed_path(self):
        self.write_feed("apps.json", feed("1.5.0", "258", "https://downloads/Ito.ipa"))
        self.assertEqual(self.render(BASE + "/").returncode, 0)
        page = self.page.read_text(encoding="utf-8")
        self.assertIn(f"<code>{BASE}/apps.json</code>", page)
        self.assertNotIn("Ito//apps.json", page)


if __name__ == "__main__":
    unittest.main()
