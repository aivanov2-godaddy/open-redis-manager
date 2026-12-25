# Installation and compatibility

## Prototype

The repository currently contains a standalone PHP UI demonstration. It needs only PHP 8.1+ and a browser:

```sh
php -S 127.0.0.1:8080
```

This does not install a cPanel plugin, create a Redis service, or expose WHM controls.

## Current installer stage

The repository contains cPanel and WHM entry points, a manual development installer, explicit WHM backend selection, root-only report-only/warn/enforce package and reseller policy, Simple/Developer/Advanced cPanel exposure, and account-scoped provisioning/lifecycle through a root broker and systemd template. The authenticated cPanel first-run wizard guides a user to a native service or cPanel EA Podman cache; it does not let the cPanel account install host packages or bypass the WHM-selected native backend. EA Podman package installation is guided with fixed account-scoped commands and followed by owner/socket verification. The broker derives the account, package and reseller OWNER from trusted account metadata; reseller usage is counted from trusted managed-instance manifests, including stopped instances. Exposure changes page visibility without changing broker authorization. The installer is not a production installer. Lifecycle and quota behavior remain unvalidated across a supported disposable cPanel host matrix. Use only on a disposable cPanel & WHM server.

## Backend selection and migration

The broker has a Redis-compatible backend interface for discovery, lifecycle, configuration, metrics, snapshots and migration. New instances use the administrator's explicit Redis or Valkey selection. A guarded version-2 Auto-detect policy can be read but cannot provision until a trusted host/package probe and reviewed compatibility row are available; see the [backend behavior guide](guides/redis-valkey.md#new-installs-and-upgrades). WHM supports signed releases for an exact v3 install manifest; v1/v2 manifests must first be adopted only when their complete installed files exactly match the current checkout. The separate identity-v1 compatibility bridge is restricted to its committed baseline. Redis-to-Valkey migration is per account, snapshot-backed and explicitly initiated, and remains experimental until live validation passes. See the [update lifecycle guide](guides/update-lifecycle.md) before applying a release.

## Runtime compatibility checklist

- Redis or Valkey server package/service supported on the target OS.
- Compatible PHP extension/client library enabled for each PHP runtime that needs it.
- cPanel user and WHM administrator entry points registered under the supported themes/API surface.
- CloudLinux PHP Selector and CageFS behavior documented and validated when present.
- Resource ceilings account for total system memory, not only per-instance values.
- Uninstall removes project-owned files and registrations while preserving user data unless the administrator explicitly chooses otherwise.

See the [vendor host-install and ORM validation matrix](validation/compatibility-matrix.md), [unreleased release notes](release-notes.md), and [live cPanel smoke test](validation/cpanel-smoke.md). cPanel vendor eligibility is separate from ORM support; no production-supported ORM host matrix has been established.
