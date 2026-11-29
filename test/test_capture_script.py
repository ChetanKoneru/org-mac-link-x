"""Black-box tests for the macOS Quick Action launcher."""

import os
import base64
import json
import pathlib
import subprocess
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "org-mac-link-capture"


class CaptureScriptTest(unittest.TestCase):
    def test_native_jxa_script_arguments(self):
        """Check native argument parsing without touching apps or clipboard."""
        with tempfile.TemporaryDirectory() as directory:
            fixture = pathlib.Path(directory) / "argv.js"
            fixture.write_text("function run(argv) { return JSON.stringify(argv); }\n")
            args = ["example.id", 'Tøgether "quoted"']
            result = subprocess.run(
                ["/usr/bin/osascript", "-l", "JavaScript", "--", str(fixture), *args],
                text=True, capture_output=True, timeout=5,
            )
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual(args, json.loads(result.stdout))

    def run_script(self, mode="default", status="ok", fail="", front="Safari", bundle="com.apple.Safari", source_name="Safari", transport_message="mock socket failed", selection='{"status":"none","text":"","html":null}'):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory)
            calls, counter = path / "calls", path / "counter"
            osa, client = path / "osascript", path / "emacsclient"
            if fail == "selection":
                selection = '{"status":"unavailable","text":"","html":null}'
            packet = "\n".join((bundle, base64.b64encode(source_name.encode()).decode(),
                                base64.b64encode(selection.encode()).decode()))
            osa.write_text(textwrap.dedent("""\
                #!/bin/sh
                echo "$*" >> "$MOCK_CALLS"
                case "$*" in
                  *display\\ notification*) [ "$MOCK_FAIL" = notifier ] && exit 1; exit 0 ;;
                  *org-mac-link-selection.js*)
                    [ "$MOCK_FAIL" = bundle ] && exit 1
                    [ "$MOCK_FAIL" = selection ] && echo 'selection unavailable' >&2
                    printf '%s\\n' "$MOCK_SNAPSHOT" ;;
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
                                "MOCK_TRANSPORT_MESSAGE": transport_message, "MOCK_SELECTION": selection,
                                "MOCK_SNAPSHOT": packet}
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
                self.assertIn("--snapshot --activate", calls)
                self.assertNotIn('application "Emacs"', calls)
                self.assertEqual(2, len(calls.splitlines()))  # One osascript, one emacsclient.
                encoded_name = base64.b64encode("Safari".encode()).decode()
                self.assertIn(f'(org-mac-link-capture-app "{bundle}" (decode-coding-string (base64-decode-string "{encoded_name}")', calls)

    def test_auto_rejects_missing_or_malicious_bundle_before_client(self):
        for bundle, name, text in (("", "", "identifying metadata"),
                                   ("com.apple.Safari\") (message \"oops", "Safari", "valid bundle"),
                                   ("com.apple.Safari\nextra", "Safari", "encoding was invalid"),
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
                emacs_call = next(line for line in calls.splitlines() if line.startswith("emacsclient"))
                self.assertNotIn(name, emacs_call)
                encoded_name = base64.b64encode(name.encode()).decode()
                self.assertIn(encoded_name, emacs_call)

    def test_auto_selection_is_encoded_before_focus(self):
        selection = '{"status":"selected","text":"héllo \\\"quoted\\\"","html":"<b>héllo</b>"}'
        result, calls = self.run_script("auto", selection=selection)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, calls.count("org-mac-link-selection.js"))
        self.assertIn("-l JavaScript --", calls)
        self.assertIn(base64.b64encode(selection.encode()).decode(), calls)
        self.assertNotIn('héllo "quoted"', calls)
        self.assertNotIn("keystroke", calls)

    def test_auto_selection_none_unavailable_and_probe_failure(self):
        for selection, failure in (('{"status":"none","text":"","html":null}', ""),
                                   ('{"status":"unavailable","text":"","html":null}', ""),
                                   ('{"status":"unavailable","text":"","html":null}', "selection")):
            with self.subTest(failure=failure, selection=selection):
                result, calls = self.run_script("auto", selection=selection, fail=failure)
                self.assertEqual(0, result.returncode, result.stderr)
                payload = ('{"status":"unavailable","text":"","html":null}' if failure else selection)
                self.assertIn(base64.b64encode(payload.encode()).decode(), calls)
                self.assertNotIn("keystroke", calls)

    def test_auto_bundle_discovery_failure_notifies(self):
        result, calls = self.run_script("auto", fail="bundle")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("Could not capture", result.stderr)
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
