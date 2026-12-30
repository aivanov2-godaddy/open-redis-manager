# Security policy

ORM is an early prototype. It is not ready for installation as a privileged cPanel/WHM plugin.

Run the local credential scan before publishing changes. The repository's
Gitleaks configuration extends the default rules with a check for committed SSH
destinations, since test hostnames are environment-specific. No GitHub Actions
secret-scanning workflow is included in this repository.

Install Gitleaks (tested with 8.30.1), then run

```sh
python scripts/check-secrets.py
python scripts/check-secrets.py --history
```

The first command scans staged and unstaged tracked changes. Add new files to
the Git index before scanning them. The second scans commits reachable from
HEAD, including their history. The wrapper suppresses scanner output and writes
no report. Exit 0 means no findings, 1 means potential credentials, and 2 means
the scan could not complete. Review findings privately before publishing. Do not
paste raw scanner output into issues or pull requests. The scan does not replace
review of screenshots, binary files, or other material outside its scope.

## Reporting a vulnerability

Do not publish exploit details, credentials, customer data, or an unredacted server capture in a public issue. Contact the repository maintainers privately through the GitHub security advisory/reporting feature when available. Include the affected revision, product surface, impact and a minimal reproduction with secrets removed.

## Supported versions

There are no production-supported releases yet. Security fixes will be tracked against the active development branch until the first release is declared.
