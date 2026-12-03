"""Durable transaction journal for the native package queue.

This module does not authorize or execute package-manager commands.  Callers
must separately enforce authorization, package trust, and serialization.
"""

import fcntl
import json
import os
import re
import stat


class JournalError(RuntimeError):
    pass


class NativePackageJournal:
    """One exclusive, root-owned transaction with fail-closed crash handling."""

    def __init__(self, directory, expected_uid=0):
        self.directory = directory
        self.expected_uid = expected_uid
        self.dirfd = None
        self.lockfd = None

    def __enter__(self):
        if not os.path.isabs(self.directory) or os.path.normpath(self.directory) != self.directory:
            raise JournalError('invalid journal directory path')
        current = '/'
        for component in self.directory.strip('/').split('/'):
            current = os.path.join(current, component)
            info = os.lstat(current)
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
                    or stat.S_IMODE(info.st_mode) & 0o022):
                raise JournalError('unsafe journal directory ancestry')
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
        self.dirfd = os.open(self.directory, flags)
        info = os.fstat(self.dirfd)
        if info.st_uid != self.expected_uid or stat.S_IMODE(info.st_mode) != 0o700:
            self.close()
            raise JournalError('unsafe journal directory')
        try:
            self.lockfd = os.open('lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC,
                                  0o600, dir_fd=self.dirfd)
        except OSError:
            self.close()
            raise
        info = os.fstat(self.lockfd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.expected_uid
                or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600):
            self.close()
            raise JournalError('unsafe journal lock')
        try:
            fcntl.flock(self.lockfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            self.close()
            raise JournalError('another transaction is active') from exc
        return self

    def close(self):
        if self.lockfd is not None:
            os.close(self.lockfd)
            self.lockfd = None
        if self.dirfd is not None:
            os.close(self.dirfd)
            self.dirfd = None

    def __exit__(self, *_):
        self.close()

    @classmethod
    def read_status(cls, directory, expected_uid=0):
        """Read an existing journal without creating files or taking a writer lock."""
        if not os.path.isabs(directory) or os.path.normpath(directory) != directory:
            raise JournalError('invalid journal directory path')
        current = '/'
        for component in directory.strip('/').split('/'):
            current = os.path.join(current, component)
            info = os.lstat(current)
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != expected_uid
                    or stat.S_IMODE(info.st_mode) & 0o022):
                raise JournalError('unsafe journal directory ancestry')
        dirfd = None
        lockfd = None
        try:
            dirfd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
            opened_dir = os.fstat(dirfd)
            named_dir = os.lstat(directory)
            if (not stat.S_ISDIR(opened_dir.st_mode) or opened_dir.st_uid != expected_uid
                    or stat.S_IMODE(opened_dir.st_mode) != 0o700
                    or (opened_dir.st_dev, opened_dir.st_ino) != (named_dir.st_dev, named_dir.st_ino)):
                raise JournalError('unsafe journal directory')
            names = set(os.listdir(dirfd))
            if names != {'lock', 'state.json'}:
                raise JournalError('journal contents are incomplete or unexpected')
            lock_before = os.stat('lock', dir_fd=dirfd, follow_symlinks=False)
            if (not stat.S_ISREG(lock_before.st_mode) or lock_before.st_uid != expected_uid
                    or lock_before.st_nlink != 1 or stat.S_IMODE(lock_before.st_mode) != 0o600):
                raise JournalError('unsafe journal lock')
            lockfd = os.open('lock', os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK,
                             dir_fd=dirfd)
            lock_opened = os.fstat(lockfd)
            lock_named = os.stat('lock', dir_fd=dirfd, follow_symlinks=False)
            if ((lock_opened.st_dev, lock_opened.st_ino) != (lock_before.st_dev, lock_before.st_ino)
                    or (lock_named.st_dev, lock_named.st_ino) != (lock_before.st_dev, lock_before.st_ino)
                    or not stat.S_ISREG(lock_opened.st_mode) or lock_opened.st_uid != expected_uid
                    or lock_opened.st_nlink != 1 or stat.S_IMODE(lock_opened.st_mode) != 0o600):
                raise JournalError('unsafe journal lock')
            try:
                fcntl.flock(lockfd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise JournalError('journal is being updated') from exc
            journal = cls(directory, expected_uid)
            journal.dirfd = dirfd
            record = journal.read()
            if record is None:
                raise JournalError('journal state is missing')
            return record
        finally:
            if lockfd is not None:
                os.close(lockfd)
            if dirfd is not None:
                os.close(dirfd)

    def read(self):
        try:
            fd = os.open('state.json', os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=self.dirfd)
        except FileNotFoundError:
            return None
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.expected_uid
                    or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 2048):
                raise JournalError('unsafe journal record')
            raw = os.read(fd, 2049)
            if len(raw) > 2048:
                raise JournalError('oversized journal record')
            try:
                def unique_object(pairs):
                    result = {}
                    for key, value in pairs:
                        if key in result:
                            raise ValueError('duplicate key')
                        result[key] = value
                    return result

                record = json.loads(raw, object_pairs_hook=unique_object)
            except (ValueError, UnicodeDecodeError) as exc:
                raise JournalError('invalid journal record') from exc
            if (not isinstance(record, dict) or set(record) != {'schema', 'id', 'state', 'manifest_sha256'}
                    or type(record['schema']) is not int or record['schema'] != 1 or not isinstance(record['id'], str)
                    or re.fullmatch(r'[0-9a-f]{32}', record['id']) is None
                    or not isinstance(record['manifest_sha256'], str)
                    or re.fullmatch(r'[0-9a-f]{64}', record['manifest_sha256']) is None
                    or record['state'] not in ('prepared', 'running', 'succeeded', 'recovery_required')):
                raise JournalError('invalid journal record')
            return record
        finally:
            os.close(fd)

    def _write(self, record):
        data = (json.dumps(record, sort_keys=True, separators=(',', ':')) + '\n').encode()
        name = '.state-' + os.urandom(16).hex()
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                     0o600, dir_fd=self.dirfd)
        try:
            with os.fdopen(fd, 'wb') as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(name, 'state.json', src_dir_fd=self.dirfd, dst_dir_fd=self.dirfd)
            os.fsync(self.dirfd)
        finally:
            try:
                os.unlink(name, dir_fd=self.dirfd)
            except FileNotFoundError:
                pass

    def prepare(self, transaction_id, manifest_sha256):
        if self.read() is not None:
            raise JournalError('existing transaction requires review')
        if (not isinstance(transaction_id, str) or re.fullmatch(r'[0-9a-f]{32}', transaction_id) is None
                or not isinstance(manifest_sha256, str) or re.fullmatch(r'[0-9a-f]{64}', manifest_sha256) is None):
            raise JournalError('invalid transaction identity')
        self._write({'schema': 1, 'id': transaction_id, 'state': 'prepared', 'manifest_sha256': manifest_sha256})

    def mark_running(self, transaction_id):
        record = self.read()
        if record is None or record['id'] != transaction_id or record['state'] != 'prepared':
            raise JournalError('transaction is not prepared')
        record['state'] = 'running'
        self._write(record)

    def mark_succeeded(self, transaction_id):
        record = self.read()
        if record is None or record['id'] != transaction_id or record['state'] != 'running':
            raise JournalError('transaction is not running')
        record['state'] = 'succeeded'
        self._write(record)

    def reconcile_succeeded(self, transaction_id):
        """Publish success only after an operator-triggered verified readback."""
        record = self.read()
        if (record is None or record['id'] != transaction_id
                or record['state'] != 'recovery_required'):
            raise JournalError('transaction is not awaiting reconciliation')
        record['state'] = 'succeeded'
        self._write(record)

    def mark_recovery_required(self, transaction_id):
        record = self.read()
        if record is None or record['id'] != transaction_id or record['state'] not in ('prepared', 'running'):
            raise JournalError('transaction cannot enter recovery')
        record['state'] = 'recovery_required'
        self._write(record)

    def reconcile_interrupted(self):
        record = self.read()
        if record is not None and record['state'] in ('prepared', 'running'):
            record['state'] = 'recovery_required'
            self._write(record)
        return record
