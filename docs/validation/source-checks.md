# Local source checks without GitHub Actions

Run the source suite from a clean checkout of the exact commit being reviewed:

```sh
python -m pip install pre-commit==4.7.0
python scripts/check-source.py
```

The command runs `pre-commit run --all-files`, the release line-ending and
approved cPanel icon checks, the isolated-runner fixture inventory contract,
the detached no-hardlink Git clone contract,
syntax checks for every tracked shell and Perl file, explicitly allowlisted
PHP contracts, and `git diff --check`. It
executes no installer, updater, account, service, or live backend command.
The WHM support-response fixture submits synthetic preview and download requests
to the packaged page's POST guard, authorization, report handler and preview
template in child PHP processes. It exercises the real broker client with an
in-memory exchange and a synthetic administrative ACL. CLI captures the page's
header calls. A sibling `php-cgi` executable also exercises native CGI response
headers when available. The fixture prints which runtimes ran. It starts no
listener and provides no evidence about installed WHM sessions or proxy headers.

The PHP allowlist intentionally excludes scripts that operate on a live host;
the isolated-runner inventory contract checks that direct PHP pre-commit hooks
are included in the source allowlist.
the backup/restore entry runs only its `--self-test` path.
It refuses tracked changes and untracked files before and after the suite, and
prints the exact commit and tree IDs for the passing result.

The result applies only to the tested commit, platform, PHP version, and Perl
runtime. On Windows, POSIX ownership branches can skip, and the Linux broker,
packaging, and systemd suites cannot be considered passed. A green local run
does not replace the former Linux Quality matrix or establish release readiness.

Before merging a control-plane change or publishing a release, record separate
results from a **disposable Linux environment** for the relevant packaging
install/upgrade/rollback fixtures, root-only permissions, broker behavior,
systemd units, and Redis/Valkey runtime matrix. Do not run these privileged
fixtures on a shared cPanel host. An installed cPanel/WHM release gate also
requires its own isolated fixture and authenticated workflow evidence.
The [isolated Linux runner](isolated-linux-quality.md) provides an Actions-free
entry point for the former fixture matrix and reviewed current-feature
fixtures, subject to its guest preflight.

Attach a redacted validation record with the exact source SHA, platform and
runtime versions, commands, results, skips, and untested gates. The repository
currently has no GitHub Actions workflows or automatic PR checks; an empty
GitHub check list is not a passing result. The remaining full Linux validation
gate is tracked in [issue #471](https://github.com/aivanov2-godaddy/open-redis-manager/issues/471).
Follow the [fixture safety rules](fixture-safety.md) for every live or
privileged test.
