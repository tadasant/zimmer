"""Tests for the universal-link hosts `ios/bin/testflight` signs in, and those it refuses.

    python3 -m unittest discover -s ios/tools

The script runs for real against a stand-in `xcodebuild` that keeps a copy of the entitlements
file it is handed and then stops the run, so no case costs an archive. The refusals happen
before the first Mac-only tool and run anywhere. The entitlements are written with PlistBuddy,
so what they contain is checked on a Mac, which is where the `ios` CI job runs this.
"""

from __future__ import annotations

import os
import plistlib
import subprocess
import tempfile
import unittest

IOS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(IOS, "bin", "testflight")
DOMAINS = "com.apple.developer.associated-domains"
CARPLAY = "com.apple.developer.carplay-voice-based-conversation"
EXTRA = "ZIMMER_IOS_EXTRA_UNIVERSAL_LINK_HOSTS"

XCODEBUILD = """#!/bin/sh
if [ "$1" = -version ]; then echo "Xcode stand-in"; exit 0; fi
for arg in "$@"; do
  case "$arg" in CODE_SIGN_ENTITLEMENTS=*) cp "${arg#*=}" "$CAPTURED_ENTITLEMENTS" ;; esac
done
exit 1
"""


class LinkHostsTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.captured = os.path.join(tmp.name, "captured.entitlements")
        stub = os.path.join(tmp.name, "xcodebuild")
        with open(stub, "w") as f:
            f.write(XCODEBUILD)
        os.chmod(stub, 0o755)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("ZIMMER_")}
        self.env.update(
            PATH=tmp.name + os.pathsep + os.environ["PATH"],
            RUNNER_TEMP=tmp.name,
            CAPTURED_ENTITLEMENTS=self.captured,
        )

    def check(self, **settings: str) -> subprocess.CompletedProcess:
        env = {
            **self.env,
            "ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED": "1",
            "ZIMMER_IOS_WEB_BASE_URL": "https://zimmer.example.com",
            **settings,
        }
        return subprocess.run([SCRIPT, "check"], env=env, capture_output=True, text=True)

    def entitlements(self, **settings: str) -> dict:
        # Cleared first, so a refused run cannot pass on the previous run's file.
        if os.path.exists(self.captured):
            os.remove(self.captured)
        result = self.check(**settings)
        self.assertTrue(os.path.exists(self.captured), result.stdout + result.stderr)
        with open(self.captured, "rb") as f:
            return plistlib.load(f)

    def assert_refused(self, result: subprocess.CompletedProcess, setting: str, host: str) -> None:
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"{setting} names '{host}'; universal links need a bare host", result.stderr)
        self.assertNotIn("archiving", result.stdout)

    def test_an_extra_host_that_is_not_bare_is_refused(self) -> None:
        for host in (
            "https://zimmer.example.org",
            "zimmer.example.org:8443",
            "zimmer.example.org/sessions",
            "*.example.org",
            "*",
            "applinks:zimmer.example.org",
            "user@zimmer.example.org",
            "zimmer.example.org?mode=developer",
            "zimmer..example.org",
            "-zimmer.example.org",
            "zimmer.example.org</string>",
        ):
            with self.subTest(host=host):
                self.assert_refused(self.check(**{EXTRA: host}), EXTRA, host)

    def test_every_extra_host_is_checked_not_only_the_first(self) -> None:
        result = self.check(**{EXTRA: "zimmer.example.org, zimmer.example.net:8443"})
        self.assert_refused(result, EXTRA, "zimmer.example.net:8443")

    def test_the_web_host_is_held_to_the_same_rule(self) -> None:
        result = self.check(ZIMMER_IOS_WEB_BASE_URL="https://zimmer.example.com:8443")
        self.assert_refused(result, "ZIMMER_IOS_WEB_BASE_URL", "zimmer.example.com:8443")

    def test_extra_hosts_still_need_a_web_host(self) -> None:
        result = self.check(ZIMMER_IOS_WEB_BASE_URL="", **{EXTRA: "zimmer.example.org"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("needs ZIMMER_IOS_WEB_BASE_URL", result.stderr)

    @unittest.skipUnless(os.path.exists("/usr/libexec/PlistBuddy"), "needs a Mac's PlistBuddy")
    def test_the_entitlements_name_each_host_once(self) -> None:
        web = "applinks:zimmer.example.com"
        org = "applinks:zimmer.example.org"
        net = "applinks:zimmer.example.net"
        for extra, domains in (
            (None, [web]),
            ("", [web]),
            (" ,\n", [web]),
            ("zimmer.example.org", [web, org]),
            ("zimmer.example.org,zimmer.example.net", [web, org, net]),
            ("zimmer.example.org\r\n\tzimmer.example.net\n", [web, org, net]),
            ("Zimmer.Example.com zimmer.example.org zimmer.example.org", [web, org]),
        ):
            with self.subTest(extra=extra):
                settings = {} if extra is None else {EXTRA: extra}
                self.assertEqual(self.entitlements(**settings), {CARPLAY: True, DOMAINS: domains})

    @unittest.skipUnless(os.path.exists("/usr/libexec/PlistBuddy"), "needs a Mac's PlistBuddy")
    def test_extra_hosts_sign_nothing_in_while_universal_links_are_off(self) -> None:
        settings = {"ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED": "", EXTRA: "zimmer.example.org"}
        self.assertEqual(self.entitlements(**settings), {CARPLAY: True})
        self.assertIn(f"{EXTRA} is not used", self.check(**settings).stdout)


if __name__ == "__main__":
    unittest.main()
