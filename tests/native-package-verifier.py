#!/usr/bin/env python3
"""Exercise the experimental verifier with actual signed RPM test vectors."""

import hashlib
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bin'))
from native_package_verifier import VerificationError, initialize_keyring, verify_rpm

if len(sys.argv) != 5:
    raise SystemExit('usage: native-package-verifier.py KEYDB SIGNED UNSIGNED TAMPERED')
keydb, signed, unsigned, tampered = sys.argv[1:]
initialize_keyring(keydb)


def digest(path):
    with open(path, 'rb') as artifact:
        return hashlib.file_digest(artifact, 'sha256').hexdigest()


assert verify_rpm(signed, digest(signed), keydb) == 'valkey'
for path in (unsigned, tampered):
    try:
        verify_rpm(path, digest(path), keydb)
        raise AssertionError('unsafe RPM was accepted')
    except VerificationError:
        pass
try:
    verify_rpm(signed, '0' * 64, keydb)
    raise AssertionError('mismatched transaction digest was accepted')
except VerificationError:
    pass
print('Native package signed, unsigned, tampered, and digest checks passed.')
