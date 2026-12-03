# ORM development safety

- Treat every existing cPanel account and its data as production unless the account is explicitly verified as an isolated, disposable ORM fixture.
- Destructive host validation and cleanup may target only fixtures whose exact identity, ownership, and scope have been verified immediately before the action. Never infer that an account is disposable from its name, domain, screenshot, or earlier test use.
- Do not delete, restore, reset, or alter customer accounts, files, databases, Redis or Valkey state, permissions, cron, or services during ORM development or test cleanup.
- Keep server identifiers, account identities, credentials, and private operational evidence out of the public repository, issues, pull requests, test output, and shared Ruflo memory.
- Run repository fixtures locally or in isolated disposable environments. A live cPanel result is evidence only for the exact build and environment tested.
