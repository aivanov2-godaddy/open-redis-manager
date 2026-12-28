#!/usr/bin/env python3
"""Exercise the CLI rollout check without importing Linux-only or host modules."""

import ast
import copy
import stat
from pathlib import Path
from types import SimpleNamespace


ROOT = Path(__file__).resolve().parents[1]
TREE = ast.parse((ROOT / 'bin/native_package_cli.py').read_text(encoding='utf-8'))
FUNCTIONS = {node.name: node for node in TREE.body if isinstance(node, ast.FunctionDef)}
ROLLOUT = FUNCTIONS['_rollout_enabled']
SUBMIT = FUNCTIONS['submit']
MARKER = '/etc/orm/native-install-enabled'
CONTENT = b'orm-native-install-v1\n'


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def stats(mode, uid=0, gid=0, size=0, ino=1, nlink=1):
    return SimpleNamespace(st_mode=mode, st_uid=uid, st_gid=gid,
                           st_size=size, st_dev=1, st_ino=ino, st_nlink=nlink)


class FakeOS:
    O_RDONLY = 1
    O_NOFOLLOW = 2
    O_CLOEXEC = 4
    O_NONBLOCK = 8

    def __init__(self):
        self.uid = 0
        self.paths = {
            '/': stats(stat.S_IFDIR | 0o755),
            '/etc': stats(stat.S_IFDIR | 0o755),
            '/etc/orm': stats(stat.S_IFDIR | 0o700),
            MARKER: stats(stat.S_IFREG | 0o600, size=len(CONTENT)),
        }
        self.opened = copy.copy(self.paths[MARKER])
        self.content = CONTENT
        self.open_calls = 0
        self.close_calls = 0

    def geteuid(self):
        return self.uid

    def lstat(self, path):
        if path not in self.paths:
            raise FileNotFoundError(path)
        return self.paths[path]

    def open(self, path, flags):
        require(path == MARKER, 'only the fixed marker may be opened')
        require(flags & self.O_NOFOLLOW, 'the marker must be opened without following links')
        self.open_calls += 1
        return 7

    def fstat(self, fd):
        require(fd == 7, 'unexpected marker descriptor')
        return self.opened

    def read(self, fd, size):
        require(fd == 7 and size == len(CONTENT) + 1, 'marker read must be bounded')
        return self.content

    def close(self, fd):
        require(fd == 7, 'unexpected marker close')
        self.close_calls += 1


namespace = {'os': FakeOS(), 'stat': stat, 'ROLLOUT_DIR': '/etc/orm',
             'ROLLOUT_MARKER': MARKER, 'ROLLOUT_CONTENT': CONTENT}
exec(compile(ast.Module(body=[ROLLOUT], type_ignores=[]), str(ROOT / 'bin/native_package_cli.py'), 'exec'),
     namespace)
check = namespace['_rollout_enabled']
cases = 0


def verify(fake, expected, message):
    global cases
    namespace['os'] = fake
    require(check() is expected, message)
    require(fake.open_calls == fake.close_calls, message + ': descriptor leak')
    cases += 1


verify(FakeOS(), True, 'exact root-only marker permits admission')
for change, message in (
    (lambda x: setattr(x, 'uid', 1000), 'non-root caller'),
    (lambda x: x.paths.pop(MARKER), 'missing marker'),
    (lambda x: setattr(x.paths['/etc/orm'], 'st_mode', stat.S_IFDIR | 0o777), 'unsafe parent mode'),
    (lambda x: setattr(x.paths[MARKER], 'st_mode', stat.S_IFLNK | 0o600), 'symlink marker'),
    (lambda x: setattr(x.paths[MARKER], 'st_uid', 1000), 'non-root marker'),
    (lambda x: setattr(x.paths[MARKER], 'st_mode', stat.S_IFREG | 0o644), 'public marker'),
    (lambda x: setattr(x.paths[MARKER], 'st_nlink', 2), 'linked marker'),
    (lambda x: setattr(x.opened, 'st_ino', 2), 'changed marker inode'),
    (lambda x: setattr(x, 'content', b'other-native-install\n'), 'wrong marker content'),
):
    fake = FakeOS()
    change(fake)
    verify(fake, False, message)


def calls_rollout(node):
    return (isinstance(node, ast.If) and isinstance(node.test, ast.UnaryOp)
            and isinstance(node.test.op, ast.Not) and isinstance(node.test.operand, ast.Call)
            and isinstance(node.test.operand.func, ast.Name)
            and node.test.operand.func.id == '_rollout_enabled')


require(calls_rollout(SUBMIT.body[0]), 'CLI submit must deny before acquiring the lifecycle lock')
require(isinstance(SUBMIT.body[1], ast.With)
        and calls_rollout(SUBMIT.body[1].body[0]),
        'CLI submit must recheck the marker under the lifecycle lock before journal reservation')
cases += 2
print(f'Native rollout gate checks passed: {cases}')
