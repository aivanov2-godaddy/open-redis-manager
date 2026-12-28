<?php
declare(strict_types=1);

require_once __DIR__ . '/../src/Orm/Backend/NativeInstall.php';

if (PHP_OS_FAMILY !== 'Linux' || !function_exists('posix_geteuid') || posix_geteuid() !== 0) {
    echo "Native install trust fixture requires Linux root; skipped.\n";
    exit(0);
}

$root = sys_get_temp_dir() . '/orm-native-trust-' . bin2hex(random_bytes(8));
mkdir($root, 0700);
mkdir($root . '/bin', 0700);
$files = [
    'native_install_cli' => ['native_package_cli.py', '755'],
    'native_install_journal' => ['native_package_journal.py', '644'],
    'native_install_online_worker' => ['native_package_online_worker.py', '644'],
    'native_install_verifier' => ['native_package_verifier.py', '644'],
    'native_install_worker' => ['native_package_worker.py', '644'],
];
$method = new ReflectionMethod(Orm\Backend\NativeInstall::class, 'trustedManifestModules');
$check = static function (bool $expected, string $case) use ($method, $root): void {
    clearstatcache(true);
    if ($method->invoke(null, $root) !== $expected) {
        throw new RuntimeException("Native install trust fixture failed: $case");
    }
};
try {
    $manifest = "orm-install-manifest-v3\nversion|1.0.0\n";
    foreach ($files as $key => [$name, $mode]) {
        $path = $root . '/bin/' . $name;
        file_put_contents($path, "fixture $name\n");
        chmod($path, octdec($mode));
        $manifest .= "$key|$mode|" . hash_file('sha256', $path) . "|$path\n";
    }
    $path = $root . '/install-manifest';
    file_put_contents($path, $manifest);
    chmod($path, 0600);
    $check(true, 'complete matching manifest');
    chmod($path, 0644);
    $check(false, 'unsafe manifest mode');
    chmod($path, 0600);
    file_put_contents($root . '/bin/native_package_cli.py', "drift\n");
    $check(false, 'modified helper');
    file_put_contents($root . '/bin/native_package_cli.py', "fixture native_package_cli.py\n");
    chmod($root . '/bin/native_package_cli.py', 0777);
    $check(false, 'unsafe helper mode');
    chmod($root . '/bin/native_package_cli.py', 0755);
    file_put_contents($path, $manifest . explode("\n", $manifest)[2] . "\n");
    $check(false, 'duplicate record');
    file_put_contents($path, str_replace('orm-install-manifest-v3', 'orm-install-manifest-v2', $manifest));
    $check(false, 'old manifest');
    unlink($root . '/bin/native_package_worker.py');
    file_put_contents($path, $manifest);
    $check(false, 'missing helper');
    symlink($root . '/bin/native_package_verifier.py', $root . '/bin/native_package_worker.py');
    $check(false, 'symlink helper');
    unlink($root . '/bin/native_package_worker.py');
    file_put_contents($root . '/bin/native_package_worker.py', "fixture native_package_worker.py\n");
    chmod($root . '/bin/native_package_worker.py', 0644);
    link($root . '/bin/native_package_worker.py', $root . '/hardlink');
    $check(false, 'hard-linked helper');
    unlink($root . '/hardlink');
    unlink($path);
    $check(false, 'missing manifest');
    symlink($root . '/bin/native_package_worker.py', $path);
    $check(false, 'symlink manifest');
    $lockMethod = new ReflectionMethod(Orm\Backend\NativeInstall::class, 'openLifecycleLock');
    $lockPath = $root . '/lifecycle.lock';
    $lock = $lockMethod->invoke(null, $lockPath);
    clearstatcache(true);
    if (!is_resource($lock) || (fileperms($lockPath) & 0777) !== 0600) {
        throw new RuntimeException('Fresh lifecycle lock creation failed');
    }
    fclose($lock);
    $lock = $lockMethod->invoke(null, $lockPath);
    if (!is_resource($lock)) {
        throw new RuntimeException('Existing lifecycle lock rejected');
    }
    fclose($lock);
    chown($lockPath, 65534);
    clearstatcache(true);
    if ($lockMethod->invoke(null, $lockPath) !== false) {
        throw new RuntimeException('Non-root lifecycle lock accepted');
    }
    unlink($lockPath);
    symlink($root . '/bin/native_package_verifier.py', $lockPath);
    clearstatcache(true);
    if ($lockMethod->invoke(null, $lockPath) !== false) {
        throw new RuntimeException('Symlink lifecycle lock accepted');
    }
    unlink($lockPath);
    if (function_exists('posix_mkfifo')) {
        posix_mkfifo($lockPath, 0600);
        clearstatcache(true);
        if ($lockMethod->invoke(null, $lockPath) !== false) {
            throw new RuntimeException('FIFO lifecycle lock accepted');
        }
    }
    echo "Native install manifest trust checks passed.\n";
} finally {
    @unlink($root . '/hardlink');
    @unlink($root . '/lifecycle.lock');
    foreach ($files as [$name]) {
        @unlink($root . '/bin/' . $name);
    }
    @unlink($root . '/install-manifest');
    @rmdir($root . '/bin');
    @rmdir($root);
}
