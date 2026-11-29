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
- The screenshot is a local browser render of the live sprite and CSS, not a fresh authenticated cPanel home-page capture. The selected test account's launcher was not exposed in the home page during this check; its temporary feature-list assignment was restored to the default and the temporary list was removed.
- No host address, account name, domain, credential, session URL, or private server output is included here.

This verifies the artwork in the generated Jupiter sprite on one test host. It does not establish a supported cPanel/OS matrix or production readiness. See the [compatibility matrix](../compatibility-matrix.md) and [icon registration history](2026-11-20-cpanel-icon-registration.md).

## cPanel reference

- [Jupiter sprite generator source and target directories](https://support.cpanel.net/hc/en-us/articles/4971413409303-Added-feature-images-icons-for-the-Jupiter-theme-aren-t-loading-after-running-sprite_generator)
- [cPanel plugin icon requirements](https://api.docs.cpanel.net/guides/guide-to-cpanel-plugins/guide-to-cpanel-plugins-add-plugins)
