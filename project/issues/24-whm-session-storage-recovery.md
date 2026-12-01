# Add bounded WHM session-storage scan and repair

## Goal

Implement the reference product's WHM recovery workflow for account-scoped plugin session-storage permission problems, without exposing session data or changing healthy accounts.

## Evidence and current gap

The public reference documentation says WHM Recovery Tools can scan account plugin session storage, identify affected accounts, and repair permissions for selected affected accounts. It specifically calls out root-owned parent directories, preserving ACLs/immutable attributes, and avoiding a global reset. See [reference feature inventory](../../docs/reference-site/features.md) and the [public WHM Recovery Tools section](https://cpanelredismanager.com/documentation.php).

ORM currently has root-only scan/repair for its own managed Redis instance files. It does not scan or repair cPanel/plugin session-storage paths. The public documentation does not identify the exact session path, the expected owner/group/mode for each component, or the supported cPanel/PHP/CageFS layouts. Do not guess those values or apply recursive `chmod`/`chown`.

Platform research confirms that cPanel's **global EasyApache 4 PHP session store** defaults to `/var/cpanel/php/sessions`, with a subdirectory for each installed PHP version; cPanel documents mode `1733` for a configured session directory that it manages. PHP's files handler creates session files as mode `0600` by default. See the [cPanel MultiPHP INI Editor documentation](https://docs.cpanel.net/whm/software/multiphp-ini-editor/) and the [PHP session configuration reference](https://www.php.net/manual/en/session.configuration.php). These generic defaults do not establish the reference product's account-scoped plugin session path or repair policy. The global PHP session tree must not be treated as the target without further product-specific evidence.
### Live host metadata observation (2026-11-30)

A read-only inventory on the owner-designated cPanel 138.0 build 29 test host observed the global EA4 session root at 0711 root:root and its per-version directories at 1733 root:root. The separate cPanel authentication-session root and immediate directories were 0700 root:root. The inspected directories had no extended ACL entries or immutable flags. Explicit EA4 session.save_path configuration entries pointed into the documented global tree. No session filenames or contents were read and no state was changed. This does not identify either global store as the reference plugin's target. See the [sanitized inventory](../../docs/validation/records/2026-11-30-cpanel-session-store-inventory.md).

### Reference documentation and installed-product inventory (2026-12-01)

The current public documentation (v2.6.11) further describes leaving healthy accounts alone, correcting parent directories owned by root, retaining existing `.cpanel` permission and filesystem-protection settings, logging repairs, and detecting CloudLinux-related isolation and PHP environments. It still does not publish the session path or expected metadata for each path component. The updated paraphrased [reference feature inventory](../../docs/reference-site/features.md) records those claims.

A read-only inventory of standard cPanel/WHM plugin registrations, installed package names, and a bounded filename search across system and account-home filesystems found ORM and Redis/Valkey runtime components, but no separately installed reference Redis Manager product. The filename matches were ORM's own installation/source assets and generic framework `RedisManager.php` files. Session stores, logs, and temporary directories were excluded; file contents were not searched, so a renamed or differently named product is not ruled out. The vendor's install guide requires a valid license and says the deployment command is supplied after activation; no license-specific command or reference package was available for inspection. No reference session paths or contents were inspected or changed. See the [sanitized reference-runtime inventory](../../docs/validation/records/2026-12-01-reference-session-recovery-inventory.md).

## Acceptance criteria

- Verify the exact session-storage path and expected metadata on supported cPanel/WHM hosts before implementing repair.
- Scan is read-only and bounded; report affected account identifiers and fixed reason codes, never session filenames, contents, tokens, or raw paths.
- Resolve account UID/GID and home directory from trusted cPanel account metadata; reject path traversal, symlinks, hard links, special files, cross-device paths, and excessive depth/count.
- Offer repairs only for selected accounts the scan marked affected; never reset all accounts or touch healthy accounts.
- Repair only the verified directory components and permission metadata; preserve file bytes, existing POSIX ACLs, and immutable attributes unless exact supported behavior proves a safe update.
- Re-validate identity and filesystem state under a per-account lock immediately before mutation; make partial failures explicit and attempt bounded rollback.
- Enforce root WHM ACL, cpsess/POST guard, CSRF, per-account/global rate limits, metadata-only audit, and no-store responses.
- Cover owner/group/mode drift, root-owned parents, ACL/immutable preservation, symlink/race/path escape, missing accounts, partial failures, limits, CageFS variants, and cleanup using disposable fixture trees.
- Add one sanitized source-matched live record only after the supported path and permission policy are independently verified.

## Non-goals

- Reading, listing, copying, deleting, or repairing session file contents.
- Changing global cPanel PHP/session configuration or running a broad all-user reset.
- Claiming production support from one host result.
