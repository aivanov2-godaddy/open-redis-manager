#!/usr/local/cpanel/3rdparty/bin/php
<?php
declare(strict_types=1);

require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/PodmanCacheDiscovery.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/PodmanLifecycleManager.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/BrokerClient.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/PodmanInstallJob.php';

use Orm\Cpanel\PodmanInstallJob;

if (PHP_SAPI !== 'cli' || $argc !== 2) {
    fwrite(STDERR, "This worker is for internal use.\n");
    exit(2);
}
exit(PodmanInstallJob::run($argv[1]));
