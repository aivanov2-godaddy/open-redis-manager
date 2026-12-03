#!/usr/bin/env python3
"""Linux fixture for the unintegrated online worker state transitions."""

import os
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
import native_package_online_worker as online
from native_package_journal import NativePackageJournal
from native_package_worker import WorkerError

if os.geteuid() != 0:
    raise SystemExit('This fixture requires root to exercise the trusted directory ancestry.')

for dnf_code, postcheck, receipt, expected in ((0, True, True, 'succeeded'),
        (1, True, True, 'recovery_required'), (0, False, True, 'recovery_required'),
        (0, True, False, 'recovery_required')):
    with tempfile.TemporaryDirectory(prefix='orm-online-worker-', dir='/root') as root:
        with NativePackageJournal(root) as journal:
            journal.prepare('a' * 32, online.REQUEST_SHA256)
        calls = []

        def fake_run(argv, **kwargs):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, dnf_code)

        with patch.object(online, '_fixed_platform', return_value=True), \
                patch.object(online, '_rpm_query', return_value=False), \
                patch.object(online, '_verify_distro_key'), \
                patch.object(online, '_verify_dnf_policy'), \
                patch.object(online, '_transaction_receipt', return_value=receipt), \
                patch.object(online, '_postcheck', return_value=postcheck), \
                patch.object(online.subprocess, 'run', side_effect=fake_run):
            try:
                result = online.run_prepared(root, 'a' * 32)
                assert result == 'succeeded' and expected == 'succeeded'
            except WorkerError:
                assert expected == 'recovery_required'
            assert calls == [online.fixed_dnf_argv('a' * 32)]
            assert calls[0][-2:] == ['install', 'valkey']
            assert '--disablerepo=*' in calls[0] and '--setopt=gpgcheck=1' in calls[0]
            assert '--setopt=baseos.gpgkey=' in calls[0] and '--setopt=appstream.gpgkey=' in calls[0]
            assert '--disableplugin=*' not in calls[0] and '--setopt=tsflags=' not in calls[0]
            try:
                online.run_prepared(root, 'a' * 32)
                raise AssertionError('terminal job was retried')
            except WorkerError:
                pass
        with NativePackageJournal(root) as journal:
            assert journal.read()['state'] == expected

with tempfile.TemporaryDirectory(prefix='orm-online-history-', dir='/root') as root:
    history = os.path.join(root, 'history.sqlite')
    with sqlite3.connect(history) as db:
        db.executescript('''
            CREATE TABLE trans(id INTEGER, state INTEGER, user_id INTEGER, dt_end INTEGER,
                               persistence INTEGER, comment TEXT, rpmdb_version_end TEXT);
            CREATE TABLE trans_item(trans_id INTEGER, item_id INTEGER, repo_id INTEGER, action INTEGER, state INTEGER);
            CREATE TABLE rpm(item_id INTEGER, name TEXT, arch TEXT);
            CREATE TABLE repo(id INTEGER, repoid TEXT);
        ''')
        db.execute('INSERT INTO trans VALUES(1,1,0,100,1,?,?)', ('orm-native-' + 'a' * 32, 'f' * 64))
        db.execute('INSERT INTO trans_item VALUES(1,1,1,1,1)')
        db.execute('INSERT INTO rpm VALUES(1,?,?)', ('valkey', 'x86_64'))
        db.execute('INSERT INTO repo VALUES(1,?)', ('appstream',))
    real_connect = sqlite3.connect
    with patch.object(online, '_safe_ancestry'), \
            patch.object(online, '_safe_file', side_effect=lambda _, **kwargs: os.open(history, os.O_RDONLY)), \
            patch.object(online.sqlite3, 'connect', side_effect=lambda *a, **k: real_connect(history)), \
            patch.object(online, '_rpmdb_cookie', return_value='f' * 64):
        assert online._transaction_receipt('a' * 32)
        assert not online._transaction_receipt('b' * 32)  # unrelated or no-op transaction
        with real_connect(history) as db:
            db.execute('UPDATE trans SET user_id=-1')
        assert online._transaction_receipt('a' * 32)  # systemd's unset audit login UID
        with real_connect(history) as db:
            db.execute('UPDATE trans SET user_id=1000')
        assert not online._transaction_receipt('a' * 32)
        with real_connect(history) as db:
            db.execute('UPDATE trans SET user_id=0')
            db.execute('UPDATE trans SET rpmdb_version_end=?', ('e' * 64,))
        assert not online._transaction_receipt('a' * 32)  # external RPMDB change

for receipt, postcheck, expected in ((True, True, 'succeeded'), (False, True, 'recovery_required'),
                                     (True, False, 'recovery_required')):
    with tempfile.TemporaryDirectory(prefix='orm-online-reconcile-', dir='/root') as root:
        with NativePackageJournal(root) as journal:
            journal.prepare('a' * 32, online.REQUEST_SHA256)
            journal.mark_running('a' * 32)
            journal.mark_recovery_required('a' * 32)
        with patch.object(online, '_fixed_platform', return_value=True), \
                patch.object(online, '_rpm_query', return_value=True), \
                patch.object(online, '_transaction_receipt', return_value=receipt), \
                patch.object(online, '_postcheck', return_value=postcheck):
            assert online.reconcile_recovery(root) == expected
        with NativePackageJournal(root) as journal:
            assert journal.read()['state'] == expected

probe = subprocess.run(['/usr/bin/python3', '-I', '-c', 'import dnf, rpm'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
if probe.returncode == 0:
    with tempfile.TemporaryDirectory(prefix='orm-hostile-import-', dir='/root') as root:
        marker = os.path.join(root, 'executed')
        for module in ('dnf', 'rpm'):
            Path(root, module + '.py').write_text('open(' + repr(marker) + ', "w").write("bad")\n', encoding='utf-8')
        previous = os.getcwd()
        try:
            os.chdir(root)
            online._verify_dnf_policy()
            assert online._rpmdb_cookie() is not None
            assert not os.path.exists(marker), 'a module from the working directory was imported'
        finally:
            os.chdir(previous)
else:
    print('Hostile import fixture skipped: distribution DNF/RPM Python modules unavailable.')

print('Online worker fixed-command and failure-state checks passed.')
