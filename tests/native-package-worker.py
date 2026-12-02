#!/usr/bin/env python3
"""Exercise offline command construction and fail-closed worker outcomes."""

import os
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
import native_package_worker as worker
from native_package_journal import NativePackageJournal

if os.geteuid() != 0:
    raise SystemExit('This fixture requires root to exercise the trusted directory ancestry.')


def check_rpm_query():
    def run_result(returncode, stdout, stderr=b''):
        def fake_run(argv, **kwargs):
            assert argv == ['/usr/bin/rpm', '-q', '--qf', '%{NAME}\\n', 'valkey']
            assert kwargs['env']['LC_ALL'] == 'C'
            return subprocess.CompletedProcess(argv, returncode, stdout=stdout, stderr=stderr)
        return fake_run

    with patch.object(worker.subprocess, 'run', side_effect=run_result(0, b'valkey\n')):
        assert worker._rpm_query('valkey') is True
    with patch.object(worker.subprocess, 'run', side_effect=run_result(1, b'package valkey is not installed\n')):
        assert worker._rpm_query('valkey') is False

    failures = (
        (1, b'', b'rpmdb error'),
        (1, b'package valkey is not installed\n', b'warning'),
        (2, b'', b''),
        (0, b'other-package\n', b''),
        (0, b'valkey\n', b'warning'),
        (0, b'valkey\n' + b'x' * 1025, b''),
    )
    for returncode, stdout, stderr in failures:
        with patch.object(worker.subprocess, 'run', side_effect=run_result(returncode, stdout, stderr)):
            try:
                worker._rpm_query('valkey')
                raise AssertionError('ambiguous RPM query result was accepted')
            except worker.WorkerError:
                pass


check_rpm_query()

for timed_out in (False, True):
    with tempfile.TemporaryDirectory(prefix='orm-native-worker-', dir='/root') as root:
        calls = []

        def fake_run(argv, **kwargs):
            calls.append(argv)
            if timed_out:
                raise subprocess.TimeoutExpired(argv, 600)
            return subprocess.CompletedProcess(argv, 0)

        with patch.object(worker, '_fixed_platform', return_value=True), \
                patch.object(worker, '_rpm_query', side_effect=lambda name: name == 'logrotate'), \
                patch.object(worker, 'initialize_keyring'), \
                patch.object(worker, 'verify_rpm', return_value='valkey'), \
                patch.object(worker.subprocess, 'run', side_effect=fake_run):
            result = worker.run_offline(root, 'a' * 32, 'b' * 64)
            assert result == {'state': 'recovery_required', 'dnf_exit': None if timed_out else 0}
            assert calls == [[
                '/usr/bin/dnf', '-y', '--disablerepo=*', '--disableplugin=*',
                '--setopt=gpgcheck=1', '--setopt=localpkg_gpgcheck=1',
                '--setopt=install_weak_deps=False', 'install', os.path.join(root, 'valkey.rpm'),
            ]]
            try:
                worker.run_offline(root, 'c' * 32, 'd' * 64)
                raise AssertionError('recovery-required transaction was retried')
            except worker.WorkerError:
                pass
        with NativePackageJournal(root) as journal:
            assert journal.read()['state'] == 'recovery_required'

print('Offline worker command and recovery checks passed.')
