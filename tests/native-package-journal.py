#!/usr/bin/env python3
"""Linux-only adversarial tests for the unintegrated native-install journal."""

import multiprocessing
import os
import signal
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
from native_package_journal import JournalError, NativePackageJournal


def acquire_while_locked(directory, queue):
    try:
        with NativePackageJournal(directory, os.getuid()):
            queue.put('unexpected success')
    except JournalError:
        queue.put('blocked')


def killed_worker(directory, queue):
    with NativePackageJournal(directory, os.getuid()) as journal:
        journal.prepare('a' * 32, 'b' * 64)
        journal.mark_running('a' * 32)
        queue.put('running')
        signal.pause()


def run(context):
    if os.geteuid() != 0:
        raise SystemExit('This fixture requires root to exercise the trusted directory ancestry.')

    with tempfile.TemporaryDirectory(prefix='orm-native-journal-', dir='/root') as root:
        uid = os.getuid()
        queue = context.Queue()
        with NativePackageJournal(root, uid) as journal:
            contender = context.Process(target=acquire_while_locked, args=(root, queue))
            contender.start()
            assert queue.get(timeout=5) == 'blocked'
            contender.join(5)
            assert contender.exitcode == 0
        worker = context.Process(target=killed_worker, args=(root, queue))
        worker.start()
        assert queue.get(timeout=5) == 'running'
        os.kill(worker.pid, signal.SIGKILL)
        worker.join(5)
        assert worker.exitcode == -signal.SIGKILL
        with NativePackageJournal(root, uid) as journal:
            record = journal.reconcile_interrupted()
            assert record['state'] == 'recovery_required'
            try:
                journal.prepare('c' * 32, 'd' * 64)
                raise AssertionError('recovery-required transaction was replaced')
            except JournalError:
                pass
            try:
                journal.mark_succeeded('a' * 32)
                raise AssertionError('interrupted transaction was declared successful')
            except JournalError:
                pass
        os.unlink(os.path.join(root, 'state.json'))
        os.symlink('/dev/null', os.path.join(root, 'state.json'))
        with NativePackageJournal(root, uid) as journal:
            try:
                journal.read()
                raise AssertionError('symlink record was accepted')
            except OSError:
                pass

    print('Native package journal crash and contention checks passed.')


def main():
    for method in ('spawn', 'forkserver'):
        if method in multiprocessing.get_all_start_methods():
            run(multiprocessing.get_context(method))


if __name__ == '__main__':
    main()
