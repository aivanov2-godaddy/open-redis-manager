#!/usr/bin/python3
"""Root-only queue for the fixed native package installation workflow."""

import fcntl
import contextlib
import json
import os
import re
import secrets
import stat
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from native_package_journal import JournalError, NativePackageJournal
from native_package_online_worker import REQUEST_SHA256, run_prepared
from native_package_verifier import _safe_ancestry
from native_package_worker import _fixed_platform

STATE_PARENT = '/var/cpanel/orm'
STATE_DIR = STATE_PARENT + '/native-install'
UPDATE_DIR = '/var/cpanel/orm/updates'
WORKER_PATH = '/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py'
UNIT = 'orm-native-backend-install'
ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C', 'LANG': 'C'}
LIFECYCLE_LOCK = '/run/lock/orm-lifecycle.lock'


@contextlib.contextmanager
def _lifecycle_lock():
    # Match the existing package lock. The sticky root-owned parent prevents
    # unprivileged replacement of the root-owned file after validation.
    parent_path = os.path.dirname(LIFECYCLE_LOCK)
    _safe_ancestry(os.path.dirname(parent_path))
    parent = os.lstat(parent_path)
    if (not stat.S_ISDIR(parent.st_mode) or parent.st_uid != 0
            or (parent.st_mode & 0o022 and not parent.st_mode & stat.S_ISVTX)):
        raise JournalError('unsafe package lock directory')
    # The WHM bridge may pass its already locked open file description as fd 3.
    # That lock spans Python imports and manifest verification. Workers launched
    # by systemd have no such descriptor and acquire their own lock.
    inherited = False
    try:
        candidate = os.fstat(3)
        named = os.lstat(LIFECYCLE_LOCK)
        inherited = (candidate.st_dev, candidate.st_ino) == (named.st_dev, named.st_ino)
    except OSError:
        pass
    fd = 3 if inherited else os.open(LIFECYCLE_LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600)
    try:
        info = os.fstat(fd)
        named = os.lstat(LIFECYCLE_LOCK)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1
                or info.st_mode & 0o022 or (info.st_dev, info.st_ino) != (named.st_dev, named.st_ino)):
            raise JournalError('unsafe package lock')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        if inherited:
            # The prepared journal now fences packaging; release the shared
            # description before launching the transient worker.
            fcntl.flock(fd, fcntl.LOCK_UN)
        else:
            os.close(fd)


def _ensure_state_dir():
    _safe_ancestry(os.path.dirname(STATE_PARENT))
    try:
        os.mkdir(STATE_PARENT, 0o700)
    except FileExistsError:
        pass
    _safe_ancestry(STATE_PARENT)
    try:
        os.mkdir(STATE_DIR, 0o700)
    except FileExistsError:
        pass
    _safe_ancestry(STATE_DIR)
    info = os.lstat(STATE_DIR)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o700:
        raise JournalError('unsafe package job directory')


def _no_retained_update_transaction():
    """Fail closed on retained or unverifiable updater state under the lifecycle lock."""
    if not os.path.isabs(UPDATE_DIR) or os.path.normpath(UPDATE_DIR) != UPDATE_DIR:
        return False
    current = '/'
    parent_mode = 0o755
    try:
        for component in UPDATE_DIR.strip('/').split('/'):
            current = os.path.join(current, component)
            try:
                info = os.lstat(current)
            except FileNotFoundError:
                return not (parent_mode & 0o022)
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
                    or (info.st_mode & 0o022 and not info.st_mode & stat.S_ISVTX)):
                return False
            parent_mode = info.st_mode
        if stat.S_IMODE(parent_mode) != 0o700:
            return False
        with os.scandir(UPDATE_DIR) as entries:
            return not any(entry.name.startswith('transaction.') for entry in entries)
    except OSError:
        return False


def status():
    try:
        _safe_ancestry(os.path.dirname(STATE_PARENT))
        if not os.path.lexists(STATE_PARENT):
            return {'state': 'none'}
        _safe_ancestry(STATE_PARENT)
        if not os.path.lexists(STATE_DIR):
            return {'state': 'none'}
        with NativePackageJournal(STATE_DIR) as journal:
            record = journal.read()
            return {'state': 'none' if record is None else record['state']}
    except (OSError, JournalError):
        # A live worker holds the journal lock; an unsafe lock is also unknown.
        return {'state': 'running_or_unknown'}


def submit():
    if not _fixed_platform():
        return {'state': 'unavailable'}
    with _lifecycle_lock():
        if not _no_retained_update_transaction():
            raise JournalError('retained or unverifiable signed update transaction')
        _ensure_state_dir()
        transaction_id = secrets.token_hex(16)
        with NativePackageJournal(STATE_DIR) as journal:
            journal.prepare(transaction_id, REQUEST_SHA256)
    argv = ['/usr/bin/systemd-run', '--quiet', '--no-block', '--collect', '--unit=' + UNIT,
            '--property=Type=exec',
            '--property=StandardOutput=null', '--property=StandardError=null',
            '/usr/bin/python3', '-I', '-B', WORKER_PATH, 'worker', transaction_id]
    try:
        started = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, env=ENV, cwd='/', timeout=15, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return {'state': 'running_or_unknown'}
    if started.returncode != 0:
        # systemd-run failure does not prove that no job was accepted.
        return {'state': 'running_or_unknown'}
    return {'state': 'prepared'}


def main(argv):
    if os.geteuid() != 0:
        return 1
    is_worker = len(argv) == 2 and argv[0] == 'worker'
    try:
        if argv == ['status']:
            result = status()
        elif argv == ['submit']:
            result = submit()
        elif len(argv) == 2 and argv[0] == 'worker' and re.fullmatch(r'[0-9a-f]{32}', argv[1]):
            with _lifecycle_lock():
                run_prepared(STATE_DIR, argv[1])
            return 0
        else:
            return 1
    except Exception:
        if is_worker:
            return 1
        result = {'state': 'running_or_unknown'}
    print(json.dumps(result, sort_keys=True, separators=(',', ':')))
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))
