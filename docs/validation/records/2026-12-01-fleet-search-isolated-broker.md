# Isolated fleet-search broker validation — 2026-12-01

## Scope

On an owner-designated cPanel test host, a root-only fixture ran the PHP `BrokerClient` and Perl broker from source commit `6ea217ccaa6462f59254ae98271729052029b5e2`. A private mount namespace replaced only the fixture process's view of the account database, cPanel account metadata, ORM instance directories and broker socket. Its five synthetic identities had no Redis instances. The installed ORM files, production broker socket and account directories were not replaced.

## Results

- The real client and broker returned the first four matching identities and the fifth identity on the next page, in order.
- A name query found the fifth identity independently of its original page. An unmatched directory was counted as unverified. A running-state filter retained entries whose state was unverifiable. The PHP client rejected an invalid query before sending it to the broker.
- A separate unprivileged peer sent a valid search frame and received `not_authorized`.
- The fixture rejected an attacker-owned directory, a symlinked log or input, a FIFO, a hard-linked file, a direct same-namespace invocation, and shared mount propagation. The symlink target remained intact. After the run, its temporary directories were absent and the installed broker remained active.

Run the same bounded fixture from this checkout on an owner-authorized cPanel test host with `sudo bash tests/fleet-live-broker-fixture.sh`. It requires the existing cPanel and ORM directory mount points, a PHP CLI, Perl, `unshare`, `mount`, `findmnt`, `setpriv` and root. Before binding anything, it checks root ownership, modes and inventory of the private fixture tree and confirms private mount propagation at each target. It creates no cPanel accounts. Its private broker reads only synthetic account and instance roots. An uncatchable interruption may leave the broker process and its mount namespace alive, even if the outer cleanup removed the backing directory, and may also leave a temporary directory. Inspect and clean up those resources after an interruption; do not assume normal cleanup ran.

Run the isolated adversarial fixture checks with `sudo bash tests/fleet-live-broker-guards.sh`. These checks create temporary directories and change propagation only inside their own new mount namespace; they do not start a broker.

## Limits

This was a source-matched broker and PHP-client fixture, not a signed package upgrade or an authenticated WHM page test. Synthetic account metadata does not establish cPanel's live account-resolution behavior or other supported operating-system versions. The current installed broker is older than this source. The authenticated WHM interaction and sanitized screenshot remain open under [issue #369](https://github.com/aivanov2-godaddy/open-redis-manager/issues/369).
