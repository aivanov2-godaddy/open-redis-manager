#!/usr/bin/env python3
"""Exercise the local scanner wrapper without invoking Gitleaks or reading secrets."""

import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("check_secrets", Path(__file__).resolve().parents[1] / "scripts/check-secrets.py")
scanner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scanner)


class SecretScanTests(unittest.TestCase):
    def run_scan(self, codes, arguments=()):
        output, errors = io.StringIO(), io.StringIO()
        results = [subprocess.CompletedProcess([], code) for code in codes]
        with patch.object(scanner.shutil, "which", return_value="gitleaks"), \
             patch.object(scanner.subprocess, "run", side_effect=results) as run, \
             patch("sys.argv", ["check-secrets", *arguments]), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            code = scanner.main()
        return code, output.getvalue() + errors.getvalue(), run.call_args_list

    def test_scopes_and_redaction(self):
        code, output, calls = self.run_scan([0, 0])
        self.assertEqual(code, 0)
        self.assertIn("passed", output)
        self.assertEqual(len(calls), 2)
        self.assertIn("--staged", calls[0].args[0])
        self.assertIn("--pre-commit", calls[1].args[0])
        for call in calls:
            self.assertIn("--redact=100", call.args[0])
            self.assertIn(str(scanner.ROOT / ".gitleaks.toml"), call.args[0])
            self.assertEqual(call.kwargs["stdout"], subprocess.DEVNULL)
            self.assertEqual(call.kwargs["stderr"], subprocess.DEVNULL)
            self.assertNotIn("GITLEAKS_CONFIG", call.kwargs["env"])

    def test_history_and_findings(self):
        code, output, calls = self.run_scan([10], ["--history"])
        self.assertEqual(code, 1)
        self.assertIn("potential credentials", output)
        self.assertIn("--log-opts=HEAD", calls[0].args[0])
        self.assertEqual(len(calls), 1)

    def test_errors_fail_closed(self):
        code, output, calls = self.run_scan([1])
        self.assertEqual(code, 2)
        self.assertIn("failed", output)
        self.assertEqual(len(calls), 1)
        with patch.object(scanner.shutil, "which", return_value=None), \
             patch("sys.argv", ["check-secrets"]), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(scanner.main(), 2)


if __name__ == "__main__":
    unittest.main()
