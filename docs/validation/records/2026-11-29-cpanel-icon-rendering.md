# Jupiter icon source and sprite verification — 2026-11-29

## Finding

The owner reported that the cPanel group and launcher appeared as solid red blocks. The package registered the correct icon filenames, but the Jupiter `assets/application_icons` source directory did not contain ORM's SVG/PNG source files. The cache helper also called `sprite_generator` with only `--theme jupiter`, without the explicit source and target directories cPanel documents for Jupiter. The resulting sprite/cache state therefore did not prove that the actual mark was rendered.

## Repair

- Added the group SVG, feature SVG, and feature PNG to the managed package file map at Jupiter's `assets/application_icons` source directory.
- Moved sprite refresh after package files are placed during install and upgrade.
- Updated the refresh helper to validate the installed icon sources and call cPanel's sprite generator with explicit Jupiter source and target directories, then set the stylesheet URL key to the exact generated SVG hash.
- Updated release-map compatibility so existing installs can add these three managed icon files safely.
- On the disposable test system, copied the current package artwork into the documented source directory, ran the Jupiter sprite generator with explicit source/target paths, and synchronized the CSS key. No Redis/Valkey service, ORM broker, cache data, or unrelated account data was changed.

## Verification

- Host version: cPanel & WHM 138.0 build 29; installed ORM package: 0.1.0-rc.17.
- Confirmed the live sprite contains view entries for both ORM icons and renders them using the exact live stylesheet rules. The sanitized [sprite capture](../../../screenshots/validation/cpanel-jupiter-live-sprite-icons-2026-11-29.png) shows the red tile and white cube in both the group and launcher sizes.
- Confirmed the CSS sprite cache key matches the generated SVG hash after regeneration.
- The 2026-11-29 capture was a local browser render of the live sprite and CSS, not a fresh authenticated cPanel home-page capture. At that time the selected test account's launcher was not exposed in Tools.
- No host address, account name, domain, credential, session URL, or private server output is included here.

This verifies the artwork in the generated Jupiter sprite on one test host. It does not establish a supported cPanel/OS matrix or production readiness. See the [compatibility matrix](../compatibility-matrix.md) and [icon registration history](2026-11-20-cpanel-icon-registration.md).

## Follow-up: authenticated launcher verification — 2026-11-30

The missing launcher was traced to the cPanel registration files being created with mode `0600`. ORM's lifecycle lock sets `umask 077`, and `install_plugin` inherited that umask when it wrote the dynamicui entries and Feature Manager description. cPanel logged a permission error while reading the feature description as the account user.

The test host's three ORM registration files were corrected to root-owned mode `0644`, and the plugin was re-registered with `umask 022`. After refreshing the cPanel service and opening a new account session, the Open Redis Manager group and launcher appeared at the bottom of Tools with the red tile and white ORM mark. The fresh, sanitized [authenticated Tools capture](../../../screenshots/validation/cpanel-jupiter-live-icon.png) shows the live result. The account's feature check returned enabled.

The installer fix scopes `umask 022` to plugin registration for installs, upgrades, and rollback restoration. It does not change the lifecycle script's restrictive umask for other files. The test host's credentials, address, account name, and session URL are not included in this record.

The full pre-commit suite, shell syntax checks, and root-only packaging install and upgrade integrity suites passed. The packaging suites used an executable temporary directory on the host.

## cPanel reference

- [Jupiter sprite generator source and target directories](https://support.cpanel.net/hc/en-us/articles/4971413409303-Added-feature-images-icons-for-the-Jupiter-theme-aren-t-loading-after-running-sprite_generator)
- [cPanel plugin icon requirements](https://api.docs.cpanel.net/guides/guide-to-cpanel-plugins/guide-to-cpanel-plugins-add-plugins)

## Follow-up: stale sprite cache key — 2026-11-30

After a later red-only rendering report, a read-only check found the repository-matched v4 group SVG, launcher SVG, and PNG in Jupiter's icon source directory, while the stylesheet's sprite URL hash no longer matched the generated sprite. The cPanel sprite generator was rerun with the explicit Jupiter source and target directories, and the stylesheet cache key was synchronized to the resulting sprite SHA-256. A hard reload of the authenticated Tools page then rendered the white ORM mark in both the group and launcher. The sanitized [authenticated Tools capture](../../../screenshots/validation/cpanel-jupiter-live-icon.png) shows the same rendered result. No ORM service, instance data, or account configuration was changed.

This confirms a stale cPanel sprite cache key on one test system and its repair. It does not establish a broader cPanel theme/version support matrix.
