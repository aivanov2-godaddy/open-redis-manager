# Contributing

Thanks for helping improve Open Redis Manager (ORM).

## Before opening an issue or pull request

- Check whether the report is already tracked in GitHub.
- Never include credentials, customer data, private logs, or server-specific secrets.
- Describe which feature is implemented versus still mocked; the current `index.php` screens are demonstration-only.
- For control-plane work, state the supported cPanel/WHM and operating-system environment and include safe, redacted validation evidence.

## Validation safety boundary

ORM validation that can create, change, restart, remove, or restore services or
accounts must run only against a disposable fixture whose ownership and scope
are verified immediately before the action. A host being described as a test
host is not enough when it also contains customer or production data.

- Do not use customer accounts, production domains, shared databases, or shared
  Redis/Valkey instances as fixtures.
- Before any destructive step, record the exact disposable fixture identity and
  confirm that the target is isolated from unrelated accounts and services.
- If isolation cannot be proven, keep the gate unverified and use a mocked or
  containerized fixture instead. Do not guess, broaden the target, or clean up
  an account to make the test pass.
- Validation evidence must be redacted and must not contain credentials,
  private hostnames, account names, socket paths, or customer data.

## Pull requests

Keep each change focused and update the relevant docs. Privileged service actions need explicit authorization checks, input validation, CSRF protection, secret redaction, and a recovery path. Do not add shell command interpolation to request handlers. Do not claim production readiness based on the visual prototype.

Run the repository checks before opening or updating a pull request:

```sh
python -m pip install pre-commit==4.7.0
pre-commit install
pre-commit run --all-files
bash -n packaging/install.sh packaging/uninstall.sh packaging/lib.sh
```

The pre-commit checks validate whitespace, YAML/JSON, PHP syntax and the cPanel account-context checks. GitHub Actions runs the same hooks plus shell syntax validation on pushes and pull requests.

## Security reports

Please follow [`SECURITY.md`](SECURITY.md) for vulnerabilities. Avoid public disclosure of exploitable details before maintainers have a chance to respond.
