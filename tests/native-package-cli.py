#!/usr/bin/env python3
"""Exercise the unintegrated queue without launching systemd or DNF."""

import contextlib
import fcntl
import json
import multiprocessing
import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
import native_package_cli as cli
from native_package_journal import JournalError, NativePackageJournal

def compete_for_lifecycle(path, queue):
    with patch.object(cli, 'LIFECYCLE_LOCK', path):
        try:
            with cli._lifecycle_lock():
                queue.put('unexpected success')
        except BlockingIOError:
            queue.put('blocked')


def check_contention(context):
    with tempfile.TemporaryDirectory(prefix='orm-native-lifecycle-', dir='/root') as root:
        lock_path = os.path.join(root, 'lock')
        queue = context.Queue()
        with patch.object(cli, 'LIFECYCLE_LOCK', lock_path), cli._lifecycle_lock():
            contender = context.Process(target=compete_for_lifecycle, args=(lock_path, queue))
            contender.start()
            assert queue.get(timeout=5) == 'blocked'
            contender.join(5)
            assert contender.exitcode == 0


def check_update_interlock():
    with tempfile.TemporaryDirectory(prefix='orm-update-gate-', dir='/root') as root:
        updates = os.path.join(root, 'updates')
        state = os.path.join(root, 'native-install')
        lock_path = os.path.join(root, 'lifecycle.lock')
        with patch.object(cli, 'UPDATE_DIR', updates), patch.object(cli, 'STATE_PARENT', root), \
                patch.object(cli, 'STATE_DIR', state), patch.object(cli, 'LIFECYCLE_LOCK', lock_path), \
                patch.object(cli, '_fixed_platform', return_value=True), \
                patch.object(cli, '_rpm_query', return_value=False), \
                patch.object(cli.subprocess, 'run') as launch:
            assert cli._no_retained_update_transaction()
            os.mkdir(updates, 0o700)
            assert cli._no_retained_update_transaction()
            with patch.object(cli.os, 'scandir', side_effect=PermissionError):
                assert not cli._no_retained_update_transaction()
            with open(os.path.join(updates, 'update-audit.jsonl'), 'w', encoding='utf-8'):
                pass
            assert cli._no_retained_update_transaction()

            jobs = os.path.join(updates, 'jobs')
            os.mkdir(jobs, 0o700)
            queue_lock = os.path.join(jobs, 'queue.lock')
            with open(queue_lock, 'x+b'):
                pass
            os.chmod(queue_lock, 0o600)
            job_id = 'a' * 32
            job_path = os.path.join(jobs, job_id + '.json')
            record = {
                'schema': 'orm-update-job-v1', 'id': job_id, 'state': 'succeeded',
                'createdAt': '2026-12-01T10:00:00Z', 'installedVersion': '0.1.0',
                'candidateVersion': '0.2.0', 'artifactSha256': 'b' * 64,
            }
            with open(job_path, 'x', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            assert cli._no_retained_update_transaction(), 'verified terminal update history is safe'
            record['state'] = 'queued'
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            assert not cli._no_retained_update_transaction(), 'queued update job must fence native install'
            try:
                cli.submit()
                raise AssertionError('queued update job allowed native install')
            except JournalError:
                pass
            assert not os.path.exists(state), 'blocked native install must not create its journal'
            launch.assert_not_called()
            record['state'] = 'running'
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            assert not cli._no_retained_update_transaction(), 'running update job must fence native install'
            record['state'] = 'recovery_required'
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            assert not cli._no_retained_update_transaction(), 'recovery-required update must fence native install'
            record['state'] = 'succeeded'
            with open(job_path, 'w', encoding='utf-8') as stream:
                stream.write('{"schema":"orm-update-job-v1","id":"' + job_id
                             + '","id":"' + job_id + '","state":"succeeded"}')
            os.chmod(job_path, 0o600)
            assert not cli._no_retained_update_transaction(), 'duplicate JSON keys must fail closed'
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            record['state'] = []
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            assert not cli._no_retained_update_transaction(), 'malformed state type must fail closed'
            record['state'] = 'succeeded'
            record['candidateVersion'] = '0.0.0-0.' + '--.' * 400
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            assert not cli._no_retained_update_transaction(), 'malformed long version must fail closed'
            record['candidateVersion'] = '0.2.0'
            with open(job_path, 'w', encoding='utf-8') as stream:
                json.dump(record, stream, separators=(',', ':'))
                stream.write('\n')
            os.chmod(job_path, 0o600)
            with open(queue_lock, 'rb') as stream:
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                assert not cli._no_retained_update_transaction(), 'busy update queue must fence native install'
                fcntl.flock(stream.fileno(), fcntl.LOCK_UN)
            os.unlink(job_path)
            os.symlink('/dev/null', job_path)
            assert not cli._no_retained_update_transaction(), 'symlinked update record must fail closed'
            os.unlink(job_path)
            os.unlink(queue_lock)
            os.rmdir(jobs)

            transaction = os.path.join(updates, 'transaction.fixture')
            os.mkdir(transaction)
            assert not cli._no_retained_update_transaction()
            try:
                cli.submit()
                raise AssertionError('retained update allowed native submit')
            except JournalError:
                pass
            assert not os.path.exists(state), 'blocked submit created a job'
            launch.assert_not_called()
            os.rmdir(transaction)
            os.symlink('/dev/null', transaction)
            assert not cli._no_retained_update_transaction()
            os.unlink(transaction)
            os.chmod(updates, 0o777)
            assert not cli._no_retained_update_transaction()
            os.chmod(updates, 0o700)
            os.rename(updates, updates + '.real')
            os.symlink(updates + '.real', updates)
            assert not cli._no_retained_update_transaction()
            os.unlink(updates)
            os.chmod(root, 0o1777)
            assert not cli._no_retained_update_transaction()
            os.chmod(root, 0o700)


def check_state_directory_durability():
    with tempfile.TemporaryDirectory(prefix='orm-native-state-fsync-', dir='/root') as root:
        parent = os.path.join(root, 'var', 'cpanel')
        os.makedirs(parent, mode=0o700)
        state_parent = os.path.join(parent, 'orm')
        state_dir = os.path.join(state_parent, 'native-install')
        synced = set()
        real_fsync = os.fsync

        def capture_fsync(fd):
            info = os.fstat(fd)
            synced.add((info.st_dev, info.st_ino))
            return real_fsync(fd)

        with patch.object(cli, 'STATE_PARENT', state_parent), patch.object(cli, 'STATE_DIR', state_dir), \
                patch.object(cli.os, 'fsync', side_effect=capture_fsync):
            cli._ensure_state_dir()

        parent_info = os.stat(parent)
        state_parent_info = os.stat(state_parent)
        assert (parent_info.st_dev, parent_info.st_ino) in synced, 'persist the new state-parent entry'
        assert (state_parent_info.st_dev, state_parent_info.st_ino) in synced, 'persist the new journal-directory entry'


def run_fixture_checks(boundary_paths):
    check_state_directory_durability()
    for method in ('spawn', 'forkserver'):
        if method in multiprocessing.get_all_start_methods():
            check_contention(multiprocessing.get_context(method))
    check_update_interlock()

    with tempfile.TemporaryDirectory(prefix='orm-native-missing-lock-', dir='/root') as root:
        state = os.path.join(root, 'native-install')
        os.mkdir(state, 0o700)
        with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                patch.object(cli, '_fixed_platform', return_value=True), \
                patch.object(cli, '_rpm_query', return_value=False), \
                patch.object(cli, '_no_retained_update_transaction', return_value=True), \
                patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
                patch.object(cli.subprocess, 'run') as launch:
            assert cli.status() == {'state': 'running_or_unknown'}, 'a journal without its lock is unknown'
            try:
                cli.submit()
                raise AssertionError('submit accepted a journal directory without its lock')
            except JournalError:
                pass
            assert os.listdir(state) == [], 'unknown status or blocked submit created a lock'
            launch.assert_not_called()

    with tempfile.TemporaryDirectory(prefix='orm-native-missing-state-', dir='/root') as root:
        state = os.path.join(root, 'native-install')
        os.mkdir(state, 0o700)
        with NativePackageJournal(state):
            pass
        launches = []
        with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                patch.object(cli, '_fixed_platform', return_value=True), \
                patch.object(cli, '_rpm_query', return_value=False), \
                patch.object(cli, '_no_retained_update_transaction', return_value=True), \
                patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
                patch.object(cli.subprocess, 'run', side_effect=lambda argv, **kwargs: launches.append(argv)):
            assert cli.status() == {'state': 'running_or_unknown'}, 'an incomplete existing journal must be unknown'
            try:
                cli.submit()
                raise AssertionError('submit accepted a journal directory without state.json')
            except JournalError:
                pass
            assert os.listdir(state) == ['lock'], 'status and submit must not repair or mutate an incomplete journal'
            assert launches == [], 'an incomplete journal must not launch another package job'

    with tempfile.TemporaryDirectory(prefix='orm-native-recovery-installed-', dir='/root') as root:
        state = os.path.join(root, 'native-install')
        os.mkdir(state, 0o700)
        with NativePackageJournal(state) as journal:
            journal.prepare('a' * 32, 'b' * 64)
            journal.mark_running('a' * 32)
            journal.mark_recovery_required('a' * 32)
        launches = []
        with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                patch.object(cli, '_fixed_platform', return_value=True), \
                patch.object(cli, '_rpm_query', return_value=True), \
                patch.object(cli, '_no_retained_update_transaction', return_value=True), \
                patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
                patch.object(cli.subprocess, 'run', side_effect=lambda argv, **kwargs: launches.append(argv)):
            assert cli.status() == {'state': 'recovery_required'}, 'installed RPM must not mask recovery state'
            try:
                cli.submit()
                raise AssertionError('installed RPM masked an unresolved transaction')
            except JournalError:
                pass
            assert cli.status() == {'state': 'recovery_required'}
            assert launches == [], 'unresolved recovery state must not launch another package job'
            with patch.object(cli, 'reconcile_recovery', return_value='succeeded'):
                assert cli.reconcile() == {'state': 'succeeded'}, 'explicit reconciliation must use the verified helper result'

    with tempfile.TemporaryDirectory(prefix='orm-native-preflight-', dir='/root') as root:
        state = os.path.join(root, 'native-install')
        launches = []
        with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                patch.object(cli, '_fixed_platform', return_value=True), \
                patch.object(cli, '_rpm_query', return_value=False) as rpm_query, \
                patch.object(cli, '_no_retained_update_transaction', return_value=True), \
                patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
                patch.object(cli.subprocess, 'run', side_effect=lambda argv, **kwargs: launches.append(argv)):
            assert cli.status() == {'state': 'none'}, 'supported host with an absent package is installable'
            rpm_query.return_value = True
            assert cli.status() == {'state': 'already_installed'}, 'status detects an installed Valkey package'
            assert cli.submit() == {'state': 'already_installed'}, 'stale install confirmation is rejected'
            assert not os.path.exists(state), 'already-installed preflight must not persist a job'
            assert launches == [], 'already-installed preflight must not launch a worker'

    with tempfile.TemporaryDirectory(prefix='orm-native-unknown-', dir='/root') as root:
        state = os.path.join(root, 'native-install')
        with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                patch.object(cli, '_fixed_platform', return_value=True), \
                patch.object(cli, '_rpm_query', side_effect=cli.WorkerError('unknown package state')), \
                patch.object(cli, '_no_retained_update_transaction', return_value=True), \
                patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
                patch.object(cli.subprocess, 'run') as launch:
            assert cli.status() == {'state': 'running_or_unknown'}, 'unknown RPM query fails closed'
            try:
                cli.submit()
                raise AssertionError('unknown RPM state must block submission')
            except JournalError:
                pass
            assert not os.path.exists(state), 'unknown package state must not create a durable job'
            launch.assert_not_called()

    with tempfile.TemporaryDirectory(prefix='orm-native-unsupported-', dir='/root') as root:
        state = os.path.join(root, 'native-install')
        with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                patch.object(cli, '_fixed_platform', return_value=False), \
                patch.object(cli.subprocess, 'run') as launch:
            assert cli.LIFECYCLE_LOCK == boundary_paths['LIFECYCLE_LOCK'] \
                and cli.UPDATE_DIR == boundary_paths['UPDATE_DIR'], \
                'unsupported-host case escaped the private lock or update root'
            assert cli.status() == {'state': 'unavailable'}, 'unsupported hosts cannot be offered this installer'
            assert cli.submit() == {'state': 'unavailable'}, 'unsupported hosts cannot create a package job'
            assert not os.path.exists(state), 'unsupported host must not create a durable job'
            launch.assert_not_called()

    for fail in (False, True):
        with tempfile.TemporaryDirectory(prefix='orm-native-queue-', dir='/root') as root:
            state = os.path.join(root, 'native-install')
            launches = []

            def fake_run(argv, **kwargs):
                launches.append(argv)
                with NativePackageJournal(state) as journal:
                    assert journal.read()['state'] == 'prepared'  # durable before dispatch
                if fail:
                    raise subprocess.TimeoutExpired(argv, 15)
                return subprocess.CompletedProcess(argv, 0)

            with patch.object(cli, 'STATE_PARENT', root), patch.object(cli, 'STATE_DIR', state), \
                    patch.object(cli, '_fixed_platform', return_value=True), \
                    patch.object(cli, '_rpm_query', return_value=False), \
                    patch.object(cli, '_no_retained_update_transaction', return_value=True), \
                    patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
                    patch.object(cli.secrets, 'token_hex', return_value='a' * 32), \
                    patch.object(cli.subprocess, 'run', side_effect=fake_run):
                assert cli.status() == {'state': 'none'}
                assert not os.path.exists(state), 'status must not create persistent state'
                result = cli.submit()
                assert result == {'state': 'running_or_unknown' if fail else 'prepared'}
                assert launches[0][-2:] == ['worker', 'a' * 32]
                assert all('valkey' not in arg for arg in launches[0])
                assert '--property=TimeoutStartSec=0' not in launches[0]
                try:
                    cli.submit()
                    raise AssertionError('duplicate transaction was accepted')
                except JournalError:
                    pass
                assert len(launches) == 1
                assert cli.status() == {'state': 'prepared'}

    with patch.object(cli, '_lifecycle_lock', side_effect=contextlib.nullcontext), \
            patch.object(cli, 'run_prepared', side_effect=RuntimeError('worker failed')):
        assert cli.main(['worker', 'a' * 32]) == 1, 'failed worker must exit nonzero'

    print('Native package queue persistence and ambiguous-launch checks passed.')


def main():
    if os.geteuid() != 0:
        raise SystemExit('This fixture requires root to exercise the trusted directory ancestry.')
    with patch.object(cli, '_rollout_enabled', return_value=False), \
            patch.object(cli, '_lifecycle_lock') as lock:
        assert cli.submit() == {'state': 'unavailable'}, 'disabled rollout must deny submission'
        lock.assert_not_called()
    parent = os.lstat('/root')
    parent_mode = stat.S_IMODE(parent.st_mode)
    # cPanel may use 0550 for /root. The fixture boundary below is always 0700.
    if (not stat.S_ISDIR(parent.st_mode) or parent.st_uid != 0 or parent.st_gid != 0
            or parent_mode & 0o027 or parent_mode & 0o500 != 0o500):
        raise SystemExit('This fixture requires a root-owned, non-public root directory.')

    # Every unpatched CLI default is fixture-local. A failed assertion must not
    # fall through to the host lock, update journal, package manager or worker.
    with tempfile.TemporaryDirectory(prefix='orm-native-boundary-', dir='/root') as boundary:
        info = os.lstat(boundary)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o700:
            raise SystemExit('Native fixture boundary is not private.')
        paths = {
            'LIFECYCLE_LOCK': os.path.join(boundary, 'lifecycle.lock'),
            'STATE_PARENT': os.path.join(boundary, 'state'),
            'STATE_DIR': os.path.join(boundary, 'state', 'native-install'),
            'UPDATE_DIR': os.path.join(boundary, 'updates'),
        }

        def deny_external_command(*_args, **_kwargs):
            raise AssertionError('Native fixture attempted an unmocked external command.')

        with patch.object(cli, 'LIFECYCLE_LOCK', paths['LIFECYCLE_LOCK']), \
                patch.object(cli, 'STATE_PARENT', paths['STATE_PARENT']), \
                patch.object(cli, 'STATE_DIR', paths['STATE_DIR']), \
                patch.object(cli, 'UPDATE_DIR', paths['UPDATE_DIR']), \
                patch.object(cli, '_rpm_query', side_effect=deny_external_command), \
                patch.object(cli, '_rollout_enabled', return_value=True), \
                patch.object(cli, 'run_prepared', side_effect=deny_external_command), \
                patch.object(cli, 'reconcile_recovery', side_effect=deny_external_command), \
                patch.object(cli.subprocess, 'run', side_effect=deny_external_command):
            assert all(getattr(cli, name) == path and path.startswith(boundary + os.sep)
                       for name, path in paths.items()), 'native fixture defaults escaped their private root'
            run_fixture_checks(paths)
            assert all(getattr(cli, name) == path for name, path in paths.items()), \
                'native fixture did not restore its private defaults'


if __name__ == '__main__':
    main()
