"""Fixed-repository native install worker for the root-authorized queue.

DNF resolves current dependencies at execution time; no earlier preview is
treated as a binding transaction plan.
"""

import hashlib
import os
import re
import sqlite3
import subprocess
import tempfile

from native_package_journal import NativePackageJournal
from native_package_verifier import ENV, KEY_FINGERPRINT, KEY_PATH, _run, _safe_ancestry, _safe_file
from native_package_worker import WorkerError, _fixed_platform, _rpm_query

REQUEST_IDENTITY = b'orm-native-online-v1:almalinux-10.3:x86_64:appstream,baseos:valkey'
REQUEST_SHA256 = hashlib.sha256(REQUEST_IDENTITY).hexdigest()


def fixed_dnf_argv(transaction_id):
    if re.fullmatch(r'[0-9a-f]{32}', transaction_id or '') is None:
        raise WorkerError('invalid transaction identity')
    return ['/usr/bin/dnf', '-y', '--disablerepo=*', '--enablerepo=baseos',
            '--enablerepo=appstream', '--setopt=gpgcheck=1',
            '--setopt=baseos.gpgcheck=1', '--setopt=appstream.gpgcheck=1',
            '--setopt=baseos.gpgkey=', '--setopt=appstream.gpgkey=',
            '--setopt=localpkg_gpgcheck=1', '--setopt=install_weak_deps=False',
            '--comment=orm-native-' + transaction_id, 'install', 'valkey']


def _verify_dnf_policy():
    # Preserve operator plugin and RPM policy; unsupported transaction flags
    # fail closed instead of silently overriding host configuration.
    flags = _run(['/usr/bin/python3', '-I', '-c',
                  'import dnf; b=dnf.Base(); b.conf.read(); print(",".join(b.conf.tsflags))']).strip()
    if flags:
        raise WorkerError('configured RPM transaction flags require administrator review')


def _rpmdb_cookie():
    result = _run(['/usr/bin/python3', '-I', '-c',
                   'import rpm; t=rpm.TransactionSet(); next(iter(t.dbMatch()),None); print(t.dbCookie() or "")']).strip()
    return result if re.fullmatch(r'[0-9a-f]{64}', result) else None


def _transaction_receipt(transaction_id):
    """Check the latest DNF history record and matching current RPMDB cookie."""
    history = '/var/lib/dnf/history.sqlite'
    _safe_ancestry('/var/lib/dnf')
    # SQLite uses indexed/bounded queries below; history can legitimately grow
    # far beyond the size limit applied to a staged RPM artifact.
    fd = _safe_file(history, max_size=None)
    os.close(fd)
    before = _rpmdb_cookie()
    if before is None:
        return False
    try:
        with sqlite3.connect('file:' + history + '?mode=ro', uri=True, timeout=2) as db:
            # Bound a corrupt or unexpectedly large history scan.
            remaining = [1000]
            def progress():
                remaining[0] -= 1
                return remaining[0] <= 0
            db.set_progress_handler(progress, 1000)
            trans = db.execute('SELECT id,state,user_id,dt_end,persistence,comment,rpmdb_version_end '
                               'FROM trans ORDER BY id DESC LIMIT 1').fetchone()
            # DNF stores the audit login UID, not necessarily the effective UID;
            # systemd services can legitimately report -1. Root authorization
            # is checked independently by the queue and worker.
            if (trans is None or trans[1] != 1 or trans[2] not in (0, -1) or trans[3] is None or trans[4] != 1
                    or trans[5] != 'orm-native-' + transaction_id or trans[6] != before):
                return False
            rows = db.execute('SELECT r.name,r.arch,i.action,i.state,p.repoid FROM trans_item i '
                              'JOIN rpm r ON r.item_id=i.item_id JOIN repo p ON p.id=i.repo_id '
                              'WHERE i.trans_id=? AND r.name=? LIMIT 2', (trans[0], 'valkey')).fetchall()
            if rows != [('valkey', 'x86_64', 1, 1, 'appstream')]:
                return False
    except (sqlite3.Error, OSError):
        return False
    return _rpmdb_cookie() == before


def _verify_distro_key(directory):
    fd = _safe_file(KEY_PATH)
    os.close(fd)
    with tempfile.TemporaryDirectory(prefix='.gpg-', dir=directory) as gnupg_home:
        output = _run(['/usr/bin/gpg', '--batch', '--no-options', '--show-keys',
                       '--with-colons', KEY_PATH], env={**ENV, 'GNUPGHOME': gnupg_home})
    fingerprints = [line.split(':')[9] for line in output.splitlines() if line.startswith('fpr:')]
    if fingerprints != [KEY_FINGERPRINT]:
        raise WorkerError('distribution signing key could not be verified')


def _postcheck():
    # Do not accept a missing binary, an unrecognizable package version, or a
    # package whose installed files fail RPM verification.
    query = _run(['/usr/bin/rpm', '-q', '--qf', '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n', 'valkey']).strip()
    if re.fullmatch(r'valkey [0-9][A-Za-z0-9._+~-]*\.x86_64', query) is None:
        return False
    _run(['/usr/bin/rpm', '-V', 'valkey'])
    for path in ('/usr/bin/valkey-server', '/usr/bin/valkey-cli'):
        if not os.path.isfile(path) or not os.access(path, os.X_OK):
            return False
    for unit in ('valkey.service', 'valkey-sentinel.service'):
        output = _run(['/usr/bin/systemctl', 'show', unit, '-p', 'LoadState', '-p', 'ActiveState',
                       '-p', 'UnitFileState'])
        properties = dict(line.split('=', 1) for line in output.splitlines() if '=' in line)
        if (properties.get('LoadState') != 'loaded'
                or properties.get('ActiveState') not in ('active', 'inactive')
                or properties.get('UnitFileState') not in ('enabled', 'enabled-runtime', 'disabled', 'static', 'indirect')):
            return False
    return True


def run_prepared(directory, transaction_id):
    """Run a previously persisted, explicitly confirmed transaction.

    Callers must hold the required root/CSRF checks when creating the journal
    record. This worker independently checks its scope and durable identity.
    """
    with NativePackageJournal(directory) as journal:
        record = journal.read()
        if (record is None or record['id'] != transaction_id or record['state'] != 'prepared'
                or record['manifest_sha256'] != REQUEST_SHA256):
            raise WorkerError('transaction is not a confirmed native install')
        try:
            if not _fixed_platform() or _rpm_query('valkey'):
                raise WorkerError('platform or existing package check failed')
            _verify_distro_key(directory)
            _verify_dnf_policy()
            journal.mark_running(transaction_id)
            # No timeout: terminating the DNF parent cannot prove that RPM
            # scriptlets or children stopped. The supervising unit must report
            # interruption as unknown and must not retry automatically.
            result = subprocess.run(fixed_dnf_argv(transaction_id), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    env=ENV, cwd='/', check=False)
            if (result.returncode != 0 or not _transaction_receipt(transaction_id)
                    or not _postcheck() or not _transaction_receipt(transaction_id)):
                raise WorkerError('package transaction or postcheck was not verified')
            journal.mark_succeeded(transaction_id)
            return 'succeeded'
        except Exception:
            current = journal.read()
            if current is not None and current['state'] in ('prepared', 'running'):
                journal.mark_recovery_required(transaction_id)
            raise


def reconcile_recovery(directory):
    """Resolve recovery-required only from an independently verified success receipt."""
    with NativePackageJournal(directory) as journal:
        record = journal.read()
        if record is None:
            raise WorkerError('native install journal is missing')
        if record['state'] == 'succeeded':
            return 'succeeded'
        if record['state'] != 'recovery_required':
            return 'running_or_unknown'
        transaction_id = record['id']
        try:
            if (not _fixed_platform() or not _rpm_query('valkey')
                    or not _transaction_receipt(transaction_id) or not _postcheck()
                    or not _transaction_receipt(transaction_id)):
                return 'recovery_required'
            journal.reconcile_succeeded(transaction_id)
            return 'succeeded'
        except Exception:
            # Reconciliation never changes an unresolved record on incomplete,
            # malformed, or ambiguous evidence.
            return 'recovery_required'
