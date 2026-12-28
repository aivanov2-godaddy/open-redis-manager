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
from native_package_online_worker import REQUEST_SHA256, reconcile_recovery, run_prepared
from native_package_verifier import _safe_ancestry
from native_package_worker import WorkerError, _fixed_platform, _rpm_query

STATE_PARENT = '/var/cpanel/orm'
ROLLOUT_DIR = '/etc/orm'
ROLLOUT_MARKER = ROLLOUT_DIR + '/native-install-enabled'
ROLLOUT_CONTENT = b'orm-native-install-v1\n'
STATE_DIR = STATE_PARENT + '/native-install'
UPDATE_DIR = '/var/cpanel/orm/updates'
MAX_UPDATE_JOB_RECORDS = 100
MAX_UPDATE_JOB_BYTES = 8192
UPDATE_JOB_TIMESTAMP = re.compile(r'\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\Z')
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
    else:
        _fsync_directory(os.path.dirname(STATE_PARENT))
    _safe_ancestry(STATE_PARENT)
    try:
        os.mkdir(STATE_DIR, 0o700)
    except FileExistsError:
        pass
    else:
        _fsync_directory(STATE_PARENT)
    _safe_ancestry(STATE_DIR)
    info = os.lstat(STATE_DIR)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o700:
        raise JournalError('unsafe package job directory')


def _fsync_directory(path):
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(path, flags)
    try:
        opened = os.fstat(fd)
        named = os.lstat(path)
        if (not stat.S_ISDIR(opened.st_mode) or opened.st_uid != 0
                or (opened.st_dev, opened.st_ino) != (named.st_dev, named.st_ino)):
            raise JournalError('unsafe package state parent')
        os.fsync(fd)
    finally:
        os.close(fd)


def _no_retained_update_transaction():
    """Fail closed on retained transactions or unresolved update jobs under the lifecycle lock."""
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
        jobs_present = False
        with os.scandir(UPDATE_DIR) as entries:
            for entry in entries:
                if entry.name.startswith('transaction.'):
                    return False
                if entry.name == 'jobs':
                    jobs_present = True
        return not jobs_present or _update_jobs_are_idle(os.path.join(UPDATE_DIR, 'jobs'))
    except OSError:
        return False


def _unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('duplicate JSON key')
        result[key] = value
    return result


def _valid_update_job_version(value):
    """Validate the updater's SemVer shape in linear time."""
    if not isinstance(value, str):
        return False
    core, has_build, build = value.partition('+')
    allowed_identifiers = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-'
    if has_build and (not build or any(not part or any(char not in allowed_identifiers for char in part)
                                      for part in build.split('.'))):
        return False
    release, has_prerelease, prerelease = core.partition('-')
    release_parts = release.split('.')
    if len(release_parts) != 3:
        return False
    if any(not part or not part.isascii() or not part.isdigit()
           or (len(part) > 1 and part.startswith('0')) for part in release_parts):
        return False
    if has_prerelease:
        prerelease_parts = prerelease.split('.')
        if any(not part or any(char not in allowed_identifiers for char in part)
               or (part.isascii() and part.isdigit() and len(part) > 1 and part.startswith('0'))
               for part in prerelease_parts):
            return False
    return True


def _update_job_record_is_terminal(directory_fd, name, expected_id):
    try:
        before = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != 0 or before.st_nlink != 1
                or stat.S_IMODE(before.st_mode) != 0o600 or before.st_size > MAX_UPDATE_JOB_BYTES):
            return False
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK, dir_fd=directory_fd)
        try:
            opened = os.fstat(fd)
            if ((opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino)
                    or not stat.S_ISREG(opened.st_mode) or opened.st_uid != 0 or opened.st_nlink != 1
                    or stat.S_IMODE(opened.st_mode) != 0o600 or opened.st_size > MAX_UPDATE_JOB_BYTES):
                return False
            data = os.read(fd, MAX_UPDATE_JOB_BYTES + 1)
            if len(data) > MAX_UPDATE_JOB_BYTES or len(data) != opened.st_size:
                return False
        finally:
            os.close(fd)
        record = json.loads(data.decode('utf-8'), object_pairs_hook=_unique_json_object)
    except (OSError, UnicodeDecodeError, ValueError, RecursionError, json.JSONDecodeError):
        return False

    if not isinstance(record, dict):
        return False
    required = {'schema', 'id', 'state', 'createdAt', 'installedVersion', 'candidateVersion', 'artifactSha256'}
    allowed = required | {'startedAt', 'finishedAt'}
    if (not required.issubset(record) or not set(record).issubset(allowed)
            or record.get('schema') != 'orm-update-job-v1' or record.get('id') != expected_id
            or not isinstance(record.get('state'), str)
            or record.get('state') not in {'queued', 'running', 'succeeded', 'failed', 'recovery_required', 'interrupted'}
            or not _valid_update_job_version(record.get('installedVersion'))
            or not _valid_update_job_version(record.get('candidateVersion'))
            or not isinstance(record.get('artifactSha256'), str)
            or re.fullmatch(r'[a-f0-9]{64}', record['artifactSha256']) is None
            or not isinstance(record.get('createdAt'), str)
            or UPDATE_JOB_TIMESTAMP.fullmatch(record['createdAt']) is None):
        return False
    for field in ('startedAt', 'finishedAt'):
        if field in record and (not isinstance(record[field], str)
                or UPDATE_JOB_TIMESTAMP.fullmatch(record[field]) is None):
            return False
    return record['state'] in {'succeeded', 'failed', 'interrupted'}


def _update_jobs_are_idle(path):
    directory_fd = None
    try:
        directory_fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        directory = os.fstat(directory_fd)
        named_directory = os.lstat(path)
        if (not stat.S_ISDIR(directory.st_mode) or directory.st_uid != 0
                or stat.S_IMODE(directory.st_mode) != 0o700
                or (directory.st_dev, directory.st_ino) != (named_directory.st_dev, named_directory.st_ino)):
            return False
        lock_before = os.stat('queue.lock', dir_fd=directory_fd, follow_symlinks=False)
        if (not stat.S_ISREG(lock_before.st_mode) or lock_before.st_uid != 0 or lock_before.st_nlink != 1
                or stat.S_IMODE(lock_before.st_mode) != 0o600):
            return False
        lock_fd = os.open('queue.lock', os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK,
                          dir_fd=directory_fd)
        try:
            lock_opened = os.fstat(lock_fd)
            lock_named = os.stat('queue.lock', dir_fd=directory_fd, follow_symlinks=False)
            if ((lock_opened.st_dev, lock_opened.st_ino) != (lock_before.st_dev, lock_before.st_ino)
                    or (lock_named.st_dev, lock_named.st_ino) != (lock_before.st_dev, lock_before.st_ino)
                    or not stat.S_ISREG(lock_opened.st_mode) or lock_opened.st_uid != 0
                    or lock_opened.st_nlink != 1 or stat.S_IMODE(lock_opened.st_mode) != 0o600):
                return False
            fcntl.flock(lock_fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            with os.scandir(directory_fd) as entries:
                names = [entry.name for entry in entries]
            if len(names) > MAX_UPDATE_JOB_RECORDS + 1 or 'queue.lock' not in names:
                return False
            seen = set()
            for name in names:
                if name == 'queue.lock':
                    continue
                match = re.fullmatch(r'([a-f0-9]{32})\.json', name)
                if match is None or name in seen:
                    return False
                seen.add(name)
                if not _update_job_record_is_terminal(directory_fd, name, match.group(1)):
                    return False
            return True
        finally:
            os.close(lock_fd)
    except OSError:
        return False
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def _eligibility_state():
    """Report whether the fixed native package can be requested safely."""
    if not _fixed_platform():
        return {'state': 'unavailable'}
    try:
        installed = _rpm_query('valkey')
    except WorkerError:
        return {'state': 'running_or_unknown'}
    return {'state': 'already_installed' if installed else 'none'}


def _rollout_enabled():
    """Fail closed unless root opted into this exact experimental installer."""
    if os.geteuid() != 0:
        return False
    try:
        for directory in ('/', '/etc', ROLLOUT_DIR):
            info = os.lstat(directory)
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
                    or info.st_mode & 0o022):
                return False
            if directory == ROLLOUT_DIR and stat.S_IMODE(info.st_mode) != 0o700:
                return False
        before = os.lstat(ROLLOUT_MARKER)
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != 0 or before.st_gid != 0
                or stat.S_IMODE(before.st_mode) != 0o600 or before.st_nlink != 1
                or before.st_size != len(ROLLOUT_CONTENT)):
            return False
        fd = os.open(ROLLOUT_MARKER, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
        try:
            opened = os.fstat(fd)
            if ((opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino)
                    or not stat.S_ISREG(opened.st_mode) or opened.st_uid != 0 or opened.st_gid != 0
                    or stat.S_IMODE(opened.st_mode) != 0o600 or opened.st_nlink != 1
                    or opened.st_size != len(ROLLOUT_CONTENT)):
                return False
            return os.read(fd, len(ROLLOUT_CONTENT) + 1) == ROLLOUT_CONTENT
        finally:
            os.close(fd)
    except OSError:
        return False


def status():
    try:
        _safe_ancestry(os.path.dirname(STATE_PARENT))
        if not os.path.lexists(STATE_PARENT):
            return _eligibility_state()
        _safe_ancestry(STATE_PARENT)
        if not os.path.lexists(STATE_DIR):
            return _eligibility_state()
        record = NativePackageJournal.read_status(STATE_DIR)
        return _eligibility_state() if record is None else {'state': record['state']}
    except (OSError, JournalError):
        # A live worker holds the journal lock; an unsafe lock is also unknown.
        return {'state': 'running_or_unknown'}


def submit():
    if not _rollout_enabled():
        return {'state': 'unavailable'}
    with _lifecycle_lock():
        if not _rollout_enabled():
            return {'state': 'unavailable'}
        # Inspect any existing journal before package detection so an installed
        # RPM never hides an unresolved earlier transaction.
        current = status()['state']
        if current == 'already_installed' or current == 'unavailable':
            return {'state': current}
        if current != 'none':
            raise JournalError('existing native package job requires review')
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


def reconcile():
    """Run the explicit operator reconciliation readback under the lifecycle lock."""
    with _lifecycle_lock():
        if not _fixed_platform():
            return {'state': 'unavailable'}
        if not os.path.lexists(STATE_DIR):
            return _eligibility_state()
        try:
            return {'state': reconcile_recovery(STATE_DIR)}
        except (OSError, JournalError, WorkerError):
            return {'state': 'recovery_required'}


def main(argv):
    if os.geteuid() != 0:
        return 1
    is_worker = len(argv) == 2 and argv[0] == 'worker'
    try:
        if argv == ['status']:
            result = status()
        elif argv == ['submit']:
            result = submit()
        elif argv == ['reconcile']:
            result = reconcile()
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
