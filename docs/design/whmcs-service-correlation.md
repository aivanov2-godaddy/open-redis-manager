# WHMCS service correlation and action design

## Status

This is a proposal for a future opt-in integration. Provider event v1 and the
existing WHMCS addon remain unchanged. The addon stays disabled by default.
No service action or customer lookup is implemented by this design. A reviewed
implementation and disposable WHMCS validation are required before enabling it.

## Boundary

The [v1 event contract](../guides/provider-events.md) contains no account or
service identifier. The [current addon](../guides/whmcs-adapter.md) can record
account-neutral activity only. An event ID, source address, backend name, or
hostname cannot establish ownership of a WHMCS service.

A future contract may carry a random, opaque binding ID for a single verified
ORM instance and WHMCS service. It must not carry a customer ID, username,
domain, socket path, Redis key or value, password, command output, raw error,
or session data. Even an opaque binding is potentially identifying data.
Treat it as private operational data and restrict access accordingly.

## Enrollment and authorization

1. A root ORM operator and an authorized WHMCS administrator explicitly
   enroll one managed direct instance and one existing WHMCS service. Verify
   both identities out of band. Do not infer the association from names,
   domains, addresses, or event metadata.
2. Generate a cryptographically random 128-bit binding ID for that enrollment.
   Store the ORM-side binding in root-owned protected state, tied to the
   verified instance identity and its lifecycle generation. Store the
   corresponding WHMCS service ID only in a protected addon mapping. Keep
   installation-specific mappings out of source control, audit payloads, and
   support exports. Enrollment must be auditable using metadata only.
3. Require a unique active mapping on each side. Reject duplicate, revoked,
   unknown, or mismatched bindings. Deletion, reprovisioning, service transfer,
   and account or instance identity changes revoke the binding. A reused
   account name or service ID must not inherit an old binding. Re-enrollment
   generates a new ID and requires both administrators to verify ownership.
4. The receiver checks the intended integration audience and active binding
   after signature verification. It rechecks the WHMCS service and its
   current ownership and status before any action. Mapping changes invalidate
   pending actions. No reseller or cPanel user can enroll a binding or choose
   a WHMCS action through an event.

The first supported scope should be verified ORM-managed direct instances.
EA Podman and multi-server correlation require separate evidence and review.

## Proposed wire contract

Use a distinct version and explicitly enabled endpoint configuration. Keep v1
serialization, signing, keys, and receiver behavior intact. Never fall back
from a rejected v2 event to v1 processing. Provision a separate signing key
for the new integration through an approved secret-management channel.

The proposed v2 envelope contains only the existing event ID, UTC occurrence
time, event type and its allowlisted v1 metadata, plus the schema version,
random binding ID, and a random integration audience ID. The audience identifies
the configured integration, not the server hostname. Define and test exact
canonical UTF-8 bytes before implementation. Reject unknown or duplicate fields,
unsupported types, noncanonical encoding, invalid IDs, and oversized bodies.
Keep the existing 16 KiB limit as a maximum.

Use HMAC-SHA-256 over the exact canonical body, with version, event ID and UTC
timestamp headers matching the signed body. Compare signatures in constant
time. Reject unknown audiences, inactive keys, events older than 24 hours, and
timestamps more than 60 seconds in the future. Keys are never included in
events or logs. Key rotation must explicitly retire the old key and account
for pending deliveries before any new key is enabled.

## Action policy

Default every event type to ignore. An administrator may separately enable a
reviewed, fixed action for a specific event type and binding. Start with
account-neutral operator notification or a pending review entry. A service
state change needs a separate reviewed mapping and explicit authorization in
WHMCS. Never translate an event directly into an invoice, charge, cancellation,
or suspension. Do not accept API method names, service IDs, free-form command
arguments, or action instructions from the sender.

For any future service action, use the supported WHMCS extension point and
least-privilege authorization. Revalidate service identity, current state,
binding generation, and the configured action immediately before execution.
An action must be safe to repeat or have a supported idempotency mechanism.
Prevent feedback loops between WHMCS actions and ORM lifecycle events. Do not
change Redis or Valkey state as a side effect of receiving a notification.

## Durable acceptance and recovery

Serialize acceptance for the integration and enforce a unique
`(audience_id, event_id)` key. Persist the verified event identity, binding
generation, selected fixed action, and bounded processing state in the same
transaction. A duplicate with the same signed-body digest is a successful
no-op. A reused ID with different bytes is rejected and audited without the
payload. Return success only after durable acceptance. Ignored events also
need replay receipts.

Run actions separately from the receiver. Claim a pending record under a
transactional lock and recheck authorization. Track pending, running,
completed, rejected, and uncertain outcomes. A crash after an external side
effect but before recording completion cannot be treated as a safe retry.
Use the external system's idempotency key if supported, otherwise mark the
outcome uncertain and require an operator to reconcile it before retrying.
Never claim exactly-once execution across independent systems.

For the proposed initial limits, cap the sender outbox at 256 events and
1 MiB, and each event at 16 KiB. Expire delivery after 24 hours and allow at
most eight attempts with capped exponential backoff and jitter. Retry
connection failures and HTTP 408, 425, 429, and 5xx responses only. Reject
redirects and other 4xx responses. A receiver must return 2xx only after durable
acceptance, including for a matching duplicate.

Cap receiver receipts at 10,000 and pending actions at 256. Reject new
acceptance with a temporary failure when capacity is exhausted. Never evict
an unexpired replay receipt to make room. Retain receipts for at least 24 hours
and 60 seconds after acceptance, and keep pending or uncertain actions until
reviewed. Purge expired terminal receipts in bounded batches. Revisit these
limits during disposable integration testing.

Retry action execution only for a known transient failure that occurred
before any side effect. Use the same eight-attempt and 24-hour bounds.
Permanent rejection, exhausted attempts, revoked mappings, and uncertain
outcomes go to an operator-visible terminal or review state. Do not retry an
uncertain mutation automatically.

## Privacy and compatibility

Store only IDs and fixed state needed to authenticate, deduplicate, and
reconcile. Keep the service mapping separate from the event receipt. Do not
store raw event bodies, signatures, keys, free-form responses, or customer
details. Restrict mappings and status to authorized WHMCS administrators.
Expose only counts, fixed outcomes, age, and attempt counts in ordinary
diagnostics. Define deletion and key rotation procedures for both sides.

The sender must emit v2 only for explicitly enrolled bindings. Events
without a verified binding continue through v1 or are omitted from v2.
Unknown versions fail closed. Keep v1 and v2 queues and key contexts separate
so upgrades and rollback cannot reinterpret messages. Disable v2 delivery
before removing mappings or the addon. Pending actions require review before
disabling or re-enabling a mapping.

## Required verification

- Reject invalid signatures, mismatched headers, unknown fields, oversized
  bodies, stale or future timestamps, wrong audiences, and unknown bindings.
- Exercise duplicate and conflicting event IDs, concurrent deliveries,
  capacity exhaustion, expiry, rotation, and v1/v2 downgrade attempts.
- Reject cross-service mappings, revoked or reused bindings, changed service
  ownership, stale generations, and unauthorized configuration changes.
- Test crashes before acceptance, after acceptance, during execution, and
  after the side effect but before completion. Verify uncertain outcomes
  never retry automatically.
- Test bounded transient retries, permanent failures, disabled delivery,
  mapping changes while queued, retention, and operator reconciliation.
- Inspect logs and reports for secrets and identifiers. Validate endpoint
  bootstrap, administrator ACL, database locking, supported WHMCS versions,
  and disable/uninstall behavior on a disposable WHMCS installation.
