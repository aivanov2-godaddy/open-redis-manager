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
