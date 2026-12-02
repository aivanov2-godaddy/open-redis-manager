"""Unintegrated offline Valkey transaction prototype.

No CLI or WHM endpoint invokes this module. It intentionally retains a
recovery-required record even after DNF exits successfully: this prototype
does not yet bind a dependency plan to RPM's transaction lock.
"""

import os
import platform
import subprocess

from native_package_journal import NativePackageJournal
from native_package_verifier import initialize_keyring, verify_rpm

ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C', 'LANG': 'C'}


class WorkerError(RuntimeError):
    pass


def offline_argv(artifact):
    return ['/usr/bin/dnf', '-y', '--disablerepo=*', '--disableplugin=*',
            '--setopt=gpgcheck=1', '--setopt=localpkg_gpgcheck=1',
            '--setopt=install_weak_deps=False', 'install', artifact]


def _fixed_platform():
    if os.geteuid() != 0 or platform.machine() != 'x86_64':
        return False
    try:
        with open('/etc/os-release', encoding='utf-8') as stream:
            lines = stream.read(16385)
    except OSError:
        return False
    if len(lines) > 16384:
        return False
    fields = {}
    for line in lines.splitlines():
        if '=' in line:
            key, value = line.split('=', 1)
            if key in ('ID', 'VERSION_ID'):
                if key in fields:
                    return False
                fields[key] = value.strip('"')
    return fields == {'ID': 'almalinux', 'VERSION_ID': '10.3'}


def _rpm_query(package):
    try:
        result = subprocess.run(['/usr/bin/rpm', '-q', '--qf', '%{NAME}\\n', package],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=ENV, cwd='/', timeout=30, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise WorkerError('could not inspect installed packages') from exc
    if (not isinstance(result.stdout, bytes) or not isinstance(result.stderr, bytes)
            or len(result.stdout) > 1024 or len(result.stderr) > 1024):
        raise WorkerError('installed package state is unknown')
    try:
        stdout = result.stdout.decode('utf-8', 'strict')
        stderr = result.stderr.decode('utf-8', 'strict')
    except UnicodeDecodeError as exc:
        raise WorkerError('installed package state is unknown') from exc
    if result.returncode == 0 and stdout == package + chr(10) and stderr == '':
        return True
    if result.returncode == 1 and stdout == f'package {package} is not installed' + chr(10) and stderr == '':
        return False
    raise WorkerError('installed package state is unknown')


def run_offline(directory, transaction_id, artifact_sha256):
    """Install the pinned RPM; retain durable recovery status on every outcome.

    The private directory must already contain a root-owned ``valkey.rpm`` and
    an empty root-owned mode-0700 ``keydb``. This function is not a public API.
    """
    if not _fixed_platform():
        raise WorkerError('unsupported platform or privilege')
    with NativePackageJournal(directory) as journal:
        if journal.read() is not None:
            raise WorkerError('existing transaction requires review')
        if _rpm_query('valkey') or not _rpm_query('logrotate'):
            raise WorkerError('package preconditions are not satisfied')
        artifact = os.path.join(directory, 'valkey.rpm')
        keydb = os.path.join(directory, 'keydb')
        initialize_keyring(keydb)
        if verify_rpm(artifact, artifact_sha256, keydb) != 'valkey':
            raise WorkerError('unexpected artifact')
        journal.prepare(transaction_id, artifact_sha256)
        journal.mark_running(transaction_id)
        try:
            result = subprocess.run(offline_argv(artifact), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    env=ENV, cwd='/', timeout=600, check=False)
            exit_code = result.returncode
        except (OSError, subprocess.TimeoutExpired):
            exit_code = None
        # A DNF child, RPM scriptlet, or another package manager may still be
        # active, and the complete dependency solution was not bound under the
        # package-manager lock. Never convert exit status into final success.
        journal.mark_recovery_required(transaction_id)
        return {'state': 'recovery_required', 'dnf_exit': exit_code}
