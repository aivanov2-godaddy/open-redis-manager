<?php
declare(strict_types=1);

if (PHP_OS_FAMILY !== 'Linux') {
    echo "Native install descriptor fixture requires Linux; skipped.\n";
    exit(0);
}
$path = tempnam(sys_get_temp_dir(), 'orm-lock-');
$lock = fopen($path, 'r+');
try {
    if (!is_resource($lock) || !flock($lock, LOCK_EX | LOCK_NB)) {
        throw new RuntimeException('Cannot acquire fixture lock');
    }
    $script = <<<'PY'
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    raise SystemExit('contender unexpectedly acquired the lock')
except BlockingIOError:
    pass
fcntl.flock(3, fcntl.LOCK_EX | fcntl.LOCK_NB)
fcntl.flock(3, fcntl.LOCK_UN)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
os.close(fd)
print('Inherited lock contention and release passed.')
PY;
    $p = proc_open(['/usr/bin/timeout', '10s', '/usr/bin/python3', '-I', '-B', '-c', $script, $path],
        [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w'], 3 => $lock], $pipes);
    if (!is_resource($p)) {
        throw new RuntimeException('Cannot start lock fixture');
    }
    $out = stream_get_contents($pipes[1]);
    $err = stream_get_contents($pipes[2]);
    fclose($pipes[1]);
    fclose($pipes[2]);
    if (proc_close($p) !== 0 || $out !== "Inherited lock contention and release passed.\n") {
        throw new RuntimeException('Inherited lock fixture failed: ' . $err);
    }
    if (!flock($lock, LOCK_EX | LOCK_NB)) {
        throw new RuntimeException('Cannot reacquire fixture lock');
    }
    $script = <<<'PY'
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(0)
sys.exit(1)
PY;
    $p = proc_open(['/usr/bin/timeout', '10s', '/usr/bin/python3', '-I', '-B', '-c', $script, $path],
        [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']], $pipes);
    if (!is_resource($p) || proc_close($p) !== 0) {
        throw new RuntimeException('Missing-descriptor contender did not fail closed');
    }
    $p = proc_open(['/usr/bin/timeout', '--signal=KILL', '0.1s', '/usr/bin/python3', '-I', '-B', '-c',
        'import time; time.sleep(0.3)'],
        [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'],
            2 => ['file', '/dev/null', 'w'], 3 => $lock], $pipes);
    if (!is_resource($p) || proc_close($p) === 0) {
        throw new RuntimeException('Timeout fixture did not terminate child');
    }
    fclose($lock);
    // timeout may exit before its killed child closes the inherited handle.
    // Wait for this bounded fixture child before asserting eventual release.
    usleep(600000);
    $lock = fopen($path, 'r+');
    if (!is_resource($lock) || !flock($lock, LOCK_EX | LOCK_NB)) {
        throw new RuntimeException('Lock survived termination and parent close');
    }
    echo $out;
} finally {
    if (is_resource($lock)) {
        fclose($lock);
    }
    @unlink($path);
}
