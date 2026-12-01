<?php
declare(strict_types=1);

/** @return array<string,string>|null */
function ormReportBrokerSourceMap(string $sourceRoot): ?array
{
    $lines = @file($sourceRoot . '/packaging/release-install-map.txt', FILE_IGNORE_NEW_LINES);
    if (!is_array($lines)) {
        return null;
    }
    $expected = [];
    foreach ($lines as $line) {
        $parts = explode('|', $line);
        if (!isset($parts[1]) || !str_starts_with($parts[1], 'src/Orm/Broker/')) {
            continue;
        }
        if (count($parts) !== 4
            || preg_match('~\Asrc/Orm/Broker/([A-Za-z][A-Za-z0-9]*\.pm)\z~D', $parts[1], $match) !== 1
            || $parts[2] !== '/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/' . $match[1]
            || isset($expected[$parts[1]])) {
            return null;
        }
        $expected[$parts[1]] = $parts[2];
    }
    $actual = glob($sourceRoot . '/src/Orm/Broker/*.pm');
    if ($expected === [] || !is_array($actual)) {
        return null;
    }
    $actual = array_map(static fn (string $path): string => 'src/Orm/Broker/' . basename($path), $actual);
    sort($actual, SORT_STRING);
    $expectedPaths = array_keys($expected);
    sort($expectedPaths, SORT_STRING);
    return $actual === $expectedPaths ? $expected : null;
}
