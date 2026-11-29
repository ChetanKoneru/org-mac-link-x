"""Black-box tests for the macOS Quick Action launcher."""

import os
import base64
import pathlib
import subprocess
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "org-mac-link-capture"


class CaptureScriptTest(unittest.TestCase):
    def run_script(self, mode="default", status="ok", fail="", front="Safari", bundle="com.apple.Safari", source_name="Safari", transport_message="mock socket failed"):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory)
            calls, counter = path / "calls", path / "counter"
            osa, client = path / "osascript", path / "emacsclient"
            osa.write_text(textwrap.dedent("""\
                #!/bin/sh
                echo "$*" >> "$MOCK_CALLS"
                case "$*" in
                  *display\\ notification*) [ "$MOCK_FAIL" = notifier ] && exit 1; exit 0 ;;
                  *bundleIdentifier*)
                    [ "$MOCK_FAIL" = bundle ] && exit 1; printf '%s\\n%s\\n' "$MOCK_BUNDLE" "$MOCK_SOURCE_NAME" ;;
                  *frontmost*) [ "$MOCK_FAIL" = front ] && exit 1; echo "$MOCK_FRONT" ;;
                  *changeCount*)
                    [ "$MOCK_FAIL" = pasteboard ] && exit 1
                    n=$(cat "$MOCK_COUNTER" 2>/dev/null || echo 0); echo $((n + 1)) > "$MOCK_COUNTER"
                    [ "$MOCK_FAIL" = pasteboard-second ] && [ "$n" != 0 ] && exit 1
                    [ "$MOCK_FAIL" = unchanged ] && echo 7 || echo "$n" ;;
                  *keystroke*) [ "$MOCK_FAIL" = copy ] && exit 1; exit 0 ;;
                  *application*Emacs*) [ "$MOCK_FAIL" = focus ] && exit 1; exit 0 ;;
                esac
            """))
            client.write_text(textwrap.dedent("""\
                #!/bin/sh
                echo "emacsclient $*" >> "$MOCK_CALLS"
                case "$MOCK_STATUS" in
                  transport) printf '%s\\n' "$MOCK_TRANSPORT_MESSAGE" >&2; exit 1 ;;
                  load) echo '(org-mac-link-capture-load-error "mock org-mac-link-capture-ok")' ;;
                  capture) echo '(org-mac-link-capture-capture-error "mock capture error")' ;;
                  unknown) echo unexpected-status ;;
                  warning) echo 'mock warning' >&2; echo '(org-mac-link-capture-ok)' ;;
                  *) echo '(org-mac-link-capture-ok)' ;;
                esac
            """))
            osa.chmod(0o755); client.chmod(0o755)
            env = os.environ | {"ORG_MAC_LINK_OSASCRIPT": str(osa), "ORG_MAC_LINK_EMACSCLIENT": str(client),
                                "MOCK_CALLS": str(calls), "MOCK_COUNTER": str(counter), "MOCK_STATUS": status,
                                "MOCK_FAIL": fail, "MOCK_FRONT": front, "MOCK_BUNDLE": bundle, "MOCK_SOURCE_NAME": source_name,
                                "MOCK_TRANSPORT_MESSAGE": transport_message}
            args = ["zsh", str(SCRIPT)] + ([] if mode is None else [mode])
            result = subprocess.run(args, text=True, capture_output=True, env=env, timeout=5)
            return result, calls.read_text() if calls.exists() else ""

    def test_happy_modes_are_synchronous(self):
        for mode in ("default", "safari-url", "edge-url", "safari-selection", "edge-selection"):
            with self.subTest(mode=mode):
                result, calls = self.run_script(mode, front="Microsoft Edge" if mode.startswith("edge") else "Safari")
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn("emacsclient --eval", calls)
                self.assertNotIn("--no-wait", calls)
                self.assertIn("org-mac-link-capture-dispatch", calls)
                self.assertLess(calls.index('application "Emacs"'), calls.index("emacsclient --eval"))
                if mode.endswith("selection"):
                    self.assertLess(calls.index("keystroke"), calls.index('application "Emacs"'))

    def test_auto_uses_retained_bundle_before_focus(self):
        for mode, bundle in ((None, "com.apple.Safari"), ("auto", "com.microsoft.edgemac"),
                             ("auto", "net.Example_App-1"), ("auto", "net.example.Unknown-App_1")):
            with self.subTest(mode=mode):
                result, calls = self.run_script(mode, bundle=bundle)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertLess(calls.index("bundleIdentifier"), calls.index('application "Emacs"'))
                encoded_name = base64.b64encode("Safari".encode()).decode()
                self.assertIn(f'(org-mac-link-capture-app "{bundle}" (decode-coding-string (base64-decode-string "{encoded_name}")', calls)

    def test_auto_rejects_missing_or_malicious_bundle_before_client(self):
        for bundle, name, text in (("", "", "metadata was incomplete"),
                                   ("com.apple.Safari\") (message \"oops", "Safari", "valid bundle"),
                                   ("com.apple.Safari\nextra", "Safari", "metadata was incomplete"),
                                   ("com.apple Safari", "Safari", "valid bundle"),
                                   ("com.apple\\Safari", "Safari", "valid bundle"),
                                   ("com.apple;Safari", "Safari", "valid bundle")):
            with self.subTest(bundle=bundle):
                result, calls = self.run_script("auto", bundle=bundle, source_name=name)
                self.assertNotEqual(0, result.returncode)
                self.assertIn(text, result.stderr)
                self.assertNotIn("emacsclient", calls)

    def test_auto_uses_name_fallback_without_raw_name_interpolation(self):
        for bundle, name in (("com.generic.Browser", "Together"), ("net.example.Unknown", "qutebrowser"),
                             ("", 'Tøgether "quoted"')):
            with self.subTest(name=name):
                result, calls = self.run_script("auto", bundle=bundle, source_name=name)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertNotIn(name, calls)
                encoded_name = base64.b64encode(name.encode()).decode()
                self.assertIn(encoded_name, calls)

    def test_auto_bundle_discovery_failure_notifies(self):
        result, calls = self.run_script("auto", fail="bundle")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("Could not determine", result.stderr)
        self.assertNotIn("emacsclient", calls)
        self.assertIn("display notification", calls)

    def test_invalid_mode(self):
        result, calls = self.run_script("bad")
        self.assertEqual(64, result.returncode)
        self.assertIn("org-mac-link capture:", result.stderr)
        self.assertFalse(calls)

    def test_selection_clipboard_unchanged_notifies(self):
        result, calls = self.run_script("safari-selection", fail="unchanged")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("Clipboard did not change", result.stderr)
        self.assertIn("display notification", calls)

    def test_wrong_front_application_notifies(self):
        result, calls = self.run_script("safari-selection", front="Microsoft Edge")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("Bring Safari", result.stderr)
        self.assertIn("display notification", calls)

    def test_emacs_failures_are_distinct(self):
        for status, text in (("transport", "Could not contact"), ("load", "could not load"), ("capture", "could not start"), ("unknown", "unexpected")):
            with self.subTest(status=status):
                result, calls = self.run_script(status=status)
                self.assertNotEqual(0, result.returncode)
                self.assertIn(text, result.stderr)
                self.assertIn("display notification", calls)
                if status == "transport":
                    self.assertIn("mock socket failed", result.stderr)

    def test_emacs_warning_does_not_corrupt_protocol(self):
        result, _ = self.run_script(status="warning")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("mock warning", result.stderr)

    def test_notification_uses_static_applescript_with_quoted_diagnostics(self):
        message = 'socket "quoted" \\ path'
        result, calls = self.run_script(status="transport", transport_message=message)
        self.assertNotEqual(0, result.returncode)
        self.assertIn(message, result.stderr)
        self.assertIn("on run argv", calls)
        self.assertNotIn('display notification "socket', calls)

    def test_osascript_failures_notify(self):
        for failure, mode in (("front", "safari-selection"), ("pasteboard", "safari-selection"), ("pasteboard-second", "safari-selection"), ("copy", "safari-selection"), ("focus", "default")):
            with self.subTest(failure=failure):
                result, calls = self.run_script(mode, fail=failure)
                self.assertNotEqual(0, result.returncode)
                self.assertIn("org-mac-link capture:", result.stderr)
                self.assertIn("display notification", calls)

    def test_notifier_failure_has_stderr_fallback(self):
        result, _ = self.run_script(status="transport", fail="notifier")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("notification failed", result.stderr)


if __name__ == "__main__":
    unittest.main()
