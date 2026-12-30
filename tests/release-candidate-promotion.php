<?php
declare(strict_types=1);

use Orm\Update\LocalReleaseDiscovery;

require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';

$check = static function (bool $condition, string $message): void {
    if (!$condition) {
        throw new RuntimeException($message);
    }
};
foreach (['', '../staged', str_repeat('A', 64), str_repeat('a', 63)] as $id) {
    $check(!LocalReleaseDiscovery::promoteCandidate($id)['ok'], 'Invalid candidate accepted');
}
$copy = new ReflectionMethod(LocalReleaseDiscovery::class, 'copyPromotionBytes');
$bytes = str_repeat('release-data', 100000);
$digest = hash('sha256', $bytes);
foreach ([[$bytes, strlen($bytes), $digest, true], [$bytes, strlen($bytes) + 1, $digest, false],
    [$bytes, strlen($bytes) - 1, $digest, false], [$bytes, strlen($bytes), str_repeat('0', 64), false],
    [$bytes, 0, $digest, false], [$bytes, 134217729, $digest, false]] as [$input, $size, $hash, $expected]) {
    $source = fopen('php://temp', 'w+b');
    $target = fopen('php://temp', 'w+b');
    fwrite($source, $input);
    rewind($source);
    $check($copy->invoke(null, $source, $target, $size, $hash) === $expected, 'Stream copy contract failed');
    if ($expected) {
        rewind($target);
        $check(stream_get_contents($target) === $bytes, 'Copied archive differs');
    }
    fclose($source);
    fclose($target);
}
$ready = new ReflectionMethod(LocalReleaseDiscovery::class, 'promotionRootReady');
$check(!$ready->invoke(null, sys_get_temp_dir()), 'Arbitrary promotion root accepted');

// Test the real no-replace primitive only on Linux with the required syscall header.
$canRename = PHP_OS_FAMILY === 'Linux' && is_executable('/usr/bin/perl') && is_executable('/usr/bin/timeout');
if ($canRename) {
    exec('/usr/bin/perl -e \'require "syscall.ph"; exit(defined(&SYS_renameat2) ? 0 : 1)\' 2>/dev/null', $unused, $status);
    $canRename = $status === 0;
}
if ($canRename) {
    $root = sys_get_temp_dir() . '/orm-promotion-test-' . bin2hex(random_bytes(16));
    mkdir($root, 0700);
    mkdir($root . '/source', 0700);
    mkdir($root . '/existing', 0700);
    try {
        $rename = new ReflectionMethod(LocalReleaseDiscovery::class, 'renameDirectoryNoReplace');
        $check(!$rename->invoke(null, $root . '/source', $root . '/existing'), 'Existing directory replaced');
        $check(is_dir($root . '/source') && is_dir($root . '/existing'), 'Failed rename changed directories');
        $check($rename->invoke(null, $root . '/source', $root . '/published'), 'No-replace publication failed');
        $check(is_dir($root . '/published') && !file_exists($root . '/source'), 'Publication did not move directory');
    } finally {
        foreach (['source', 'existing', 'published'] as $name) {
            if (is_dir($root . '/' . $name)) {
                rmdir($root . '/' . $name);
            }
        }
        rmdir($root);
    }
}
echo 'Candidate promotion contracts passed. Linux no-replace syscall '
    . ($canRename ? 'tested.' : 'not available on this test runtime.') . "\n";
