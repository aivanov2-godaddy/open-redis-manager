"""Experimental AlmaLinux 10 RPM verification; not a package installer.

This verifies individual artifacts only. It does not bind or serialize the
dependency transaction and must not be used to authorize a package action.
"""

import hashlib
import os
import re
import stat
import subprocess
import tempfile

KEY_FINGERPRINT = 'EE6DB7B98F5BF5EDD9DA0DE5DEE5C11CC2A1E572'  # gitleaks:allow -- public distro key fingerprint
KEY_ID = 'c2a1e572'
KEY_PATH = '/etc/pki/rpm-gpg/RPM-GPG-KEY-AlmaLinux-10'
ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C', 'LANG': 'C'}
ALLOWED = {'valkey': '8.1.10-2.el10_3.x86_64', 'logrotate': '3.22.0-5.el10.x86_64'}  # gitleaks:allow -- public RPM versions


class VerificationError(RuntimeError):
    pass


def _run(args, env=ENV):
    try:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, env=env, cwd='/', timeout=30, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise VerificationError('verification tool unavailable') from exc
    if result.returncode != 0 or len(result.stdout) > 32768:
        raise VerificationError('verification command failed')
    return result.stdout.decode('utf-8', 'strict')


def _safe_file(path, max_size=64 * 1024 * 1024):
    _safe_ancestry(os.path.dirname(path))
    fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
    info = os.fstat(fd)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1
            or info.st_mode & 0o022 or (max_size is not None and info.st_size > max_size)):
        os.close(fd)
        raise VerificationError('unsafe artifact')
    return fd


def _safe_ancestry(directory):
    if not os.path.isabs(directory) or os.path.normpath(directory) != directory:
        raise VerificationError('invalid directory path')
    current = '/'
    for component in directory.strip('/').split('/'):
        current = os.path.join(current, component)
        info = os.lstat(current)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise VerificationError('unsafe directory ancestry')


def initialize_keyring(keydb):
    """Initialize an empty private RPM database with the pinned OS key only."""
    fd = _safe_file(KEY_PATH)
    os.close(fd)
    _safe_ancestry(keydb)
    info = os.lstat(keydb)
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
            or stat.S_IMODE(info.st_mode) != 0o700 or os.listdir(keydb)):
        raise VerificationError('unsafe or nonempty key database')
    with tempfile.TemporaryDirectory(prefix='.gpg-', dir=keydb) as gnupg_home:
        key_info = _run(['/usr/bin/gpg', '--batch', '--no-options', '--show-keys', '--with-colons', KEY_PATH],
                        env={**ENV, 'GNUPGHOME': gnupg_home})
    fingerprints = [line.split(':')[9] for line in key_info.splitlines() if line.startswith('fpr:')]
    if fingerprints != [KEY_FINGERPRINT]:
        raise VerificationError('OS key does not match the pinned fingerprint')
    _run(['/usr/bin/rpm', '--dbpath', keydb, '--initdb'])
    _run(['/usr/bin/rpmkeys', '--dbpath', keydb, '--import', KEY_PATH])


def verify_rpm(path, expected_sha256, keydb):
    _safe_ancestry(keydb)
    if re.fullmatch(r'[0-9a-f]{64}', expected_sha256 or '') is None:
        raise VerificationError('invalid artifact digest')
    fd = _safe_file(path)
    try:
        with os.fdopen(fd, 'rb', closefd=False) as artifact:
            digest = hashlib.file_digest(artifact, 'sha256').hexdigest()
        if digest != expected_sha256:
            raise VerificationError('artifact digest changed')
        # /proc preserves the opened file identity for the subprocesses, but
        # pass_fds is required because the secure open uses close-on-exec.
        proc_path = '/proc/self/fd/' + str(fd)
        def verify_command(args):
            try:
                result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL, env=ENV, cwd='/', timeout=30,
                                        pass_fds=(fd,), check=False)
            except (OSError, subprocess.TimeoutExpired) as exc:
                raise VerificationError('verification tool unavailable') from exc
            if result.returncode != 0 or len(result.stdout) > 32768:
                raise VerificationError('artifact verification failed')
            return result.stdout.decode('utf-8', 'strict')
        signature = verify_command(['/usr/bin/rpmkeys', '--dbpath', keydb, '--checksig', '--verbose', proc_path])
        header = rf'^\s*Header V4 RSA/SHA256 Signature, key ID {KEY_ID}: OK$'
        payload = rf'^\s*V4 RSA/SHA256 Signature, key ID {KEY_ID}: OK$'
        if not re.search(header, signature, re.MULTILINE) or not re.search(payload, signature, re.MULTILINE):
            raise VerificationError('artifact lacks an accepted full signature')
        nevra = verify_command(['/usr/bin/rpm', '-qp', '--qf', '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n', proc_path]).strip()
        parts = nevra.split(' ')
        if len(parts) != 2 or ALLOWED.get(parts[0]) != parts[1]:
            raise VerificationError('artifact is not an allowed fixed package')
        return parts[0]
    finally:
        os.close(fd)
