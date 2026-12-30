# Optional WHMCS event adapter

The separately packaged `integrations/whmcs/modules/addons/orm_events/` module receives ORM's signed provider events and shows selected event types as **account-neutral operator activity** in a WHMCS admin addon page. It is disabled by default and is not installed with the cPanel/WHM plugin. ORM cache provisioning, lifecycle, backups, and policy decisions do not depend on WHMCS.

This is a repository implementation with deterministic receiver tests. It has **not** been installed or validated against a disposable WHMCS instance, so no WHMCS version is declared supported. It does not update customers, services, invoices, subscriptions, or billing status.

![Synthetic administrator activity preview with sample data](../../screenshots/whmcs-adapter.png)

## Why activity is account-neutral

The [provider event v1 contract](provider-events.md) deliberately sends no account, customer, service, domain, or server identifier. The adapter can therefore map each allowlisted event type only to `Ignore` or `Record` in its own admin activity table. A `Record` entry contains a fixed event type, UTC receipt time, and action; it does not claim which customer or service was affected. Per-service automation requires a separately reviewed correlation contract and its own privacy and compatibility review.

## Install and configure

1. Copy the `orm_events` directory into a **disposable** WHMCS installation's `modules/addons/` directory. Do not copy it into the ORM cPanel package. [WHMCS's addon guide](https://developers.whmcs.com/addon-modules/getting-started) describes this layout.
2. In WHMCS **Configuration → System Settings → Addon Modules**, activate **Open Redis Manager Events** and grant access only to intended administrator roles. The module creates a receipt table and a small serialization table; the admin activity view reads the receipts. Activation refuses pre-existing tables rather than overwriting them.
3. Configure the signing key as exactly 64 lowercase hexadecimal characters. Obtain the ORM provider-event key through your approved secret-management channel from the root-owned ORM configuration; never put it in this repository, a URL, a ticket, a screenshot, or an activity log. The WHMCS field uses its `password` setting type, but operators must verify their own WHMCS backup and database access controls. The adapter never renders the key.
4. Choose `Ignore` or `Record` for each of the eight v1 event types. All mappings default to `Ignore`. Set **Accept ORM events** only after the key and mappings are reviewed.
5. In root WHM, configure ORM's provider-event destination as `https://<public-whmcs-host>/modules/addons/orm_events/receiver.php` and enable delivery. ORM permits only validated public HTTPS destinations on port 443. Ensure the WHMCS web server sets `HTTPS=on` (or `1`) for this endpoint; the receiver never trusts client-supplied forwarding headers as proof of TLS. See the [provider event guide](provider-events.md).

No WHMCS API credential is used or stored in ORM. The webhook authenticates with the shared HMAC key. Do not route it through a proxy that exposes the signing headers or lets HTTP clients reach the PHP endpoint without a trusted TLS boundary.

## Verification and failure behavior

The receiver accepts only POSTed canonical UTF-8 JSON up to 16 KiB, schema v1, exact fixed envelope and metadata fields, matching ID/timestamp headers, a valid HMAC-SHA-256 of the **original body bytes**, and an occurrence time no older than 24 hours or more than 60 seconds in the future. Signature comparison is constant-time. A database-backed unique event ID makes repeated deliveries idempotent. Only verified events reach the receipt table. The table stores no payload, signature, key, account, customer, or service data; it is capped at 10,000 receipts and purges records older than roughly 24 hours on the next verified delivery. The admin view shows at most 50 recent `Record` entries.

Malformed or unauthenticated requests receive fixed 4xx responses. Disabled, misconfigured, or unavailable storage returns 503 without leaking internal errors. ORM's separate worker provides its documented bounded retry and terminal-failure retention; this addon does not introduce another queue or send mail. A `2xx` response means the account-neutral receipt was durably stored or was already seen. Inspect the WHM provider-event queue for rejected or exhausted deliveries; the WHMCS page shows accepted activity, not sender-side dead letters.

The addon has no customer correlation and no billing side effects. It deliberately does not infer a customer from the sending host, source address, event ID, or Redis backend.

## Disable and remove

Disable delivery in root WHM first. Queued ORM events remain in its outbox until retention expires and are not sent while disabled. Disable **Accept ORM events** in WHMCS. Deactivating the addon drops its two module tables, including replay receipts and displayed activity; rotate the signing key before any later reactivation so previously accepted IDs cannot be replayed into an empty table. Remove the addon directory only after deactivation and review of the WHMCS backup policy.

## Source and validation limits

The structure follows WHMCS's [addon module guide](https://developers.whmcs.com/addon-modules), [configuration fields](https://developers.whmcs.com/addon-modules/configuration), [activation and deactivation](https://developers.whmcs.com/addon-modules/installation-uninstallation), and [Capsule database API](https://developers.whmcs.com/advanced/db-interaction). WHMCS documents a public addon webhook path for its own [E-Invoicing addon](https://docs.whmcs.com/9-0/troubleshooting/troubleshoot-addon-modules/e-invoicing/e-invoicing-status-update-errors/); this does not establish ORM adapter compatibility. Validate endpoint bootstrap, setting decryption, schema creation, concurrent deduplication, admin ACL, TLS configuration, and disable/uninstall behavior on a disposable WHMCS installation before enabling a real receiver.

## Future service correlation

The [proposed service-correlation design](../design/whmcs-service-correlation.md) describes a separate opt-in contract for future review. It does not enable service actions or change v1 delivery.
