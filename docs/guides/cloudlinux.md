# CloudLinux and PHP runtime integration

Redis server installation and Redis client availability inside a customer's PHP runtime are separate layers. The cPanel plugin manages the service; CloudLinux PHP Selector controls which extensions a PHP runtime can load.

## Planned support checklist

- Detect CloudLinux and its PHP Selector features without assuming all servers use the same runtime.
- Tell the user/admin which PHP versions need the Redis extension enabled.
- Where the platform uses CageFS, validate whether the newly enabled extension is visible in the account's isolated runtime and perform only a supported targeted refresh.
- On EasyApache systems, identify the extension package matching each enabled PHP version.
- Report extension state and useful next steps without exposing root-only paths to an account user.

The exact commands and OS matrix must be verified against current cPanel and CloudLinux releases before production implementation. The local prototype does not change runtime configuration.

CloudLinux documents a special PHP Selector setup without CageFS for a single-user server. Its setup changes link traversal protection and CageFS service state. ORM has not validated that mode and does not enable it. See the [disposable CloudLinux/CageFS validation plan](../validation/cloudlinux-cagefs-plan.md) before considering any support row or refresh action.
