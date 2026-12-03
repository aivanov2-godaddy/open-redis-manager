# Native installer: isolated WHM form validation

## Scope

On an owner-designated cPanel test host, a temporary root-only WHM AppConfig route served a snapshot of the candidate native installer page and its PHP bridge. The bridge was loaded from a temporary root-owned path. Other page dependencies came from the existing ORM installation.

A PHP test runner was injected into the bridge call. It returned synthetic `none` and `prepared` responses and wrote only to a private fixture directory. The injection bypassed the production helper and toolchain execution checks; it did not invoke the Python queue, systemd worker, DNF, or RPM. No package installation was attempted, and installed ORM plugin files were not replaced.

## Results

- An authenticated root WHM session rendered the candidate page.
- A status request displayed the empty-job state and the confirmation form.
- Install requests missing confirmation or containing an unexpected field were rejected without changing fixture state.
- An explicitly confirmed fixture request produced the prepared state. A subsequent status request displayed the pending-or-interrupted explanation and hid the install button.
- The temporary AppConfig, CGI file, and fixture directory were removed. Checks found no matching fixture paths afterward, and the cPanel service was active. The service received a reload signal after registration and after removal.

Fresh root SSO sessions were used for the requests. Their tokens were not retained, and explicit session revocation was not verified; session expiration is governed by cPanel policy.

## Limits

This verifies the authenticated WHM route and PHP request handling only for the substituted fixture described above. It does not validate the packaged artifact, production helper and path-trust checks, Python queue, lifecycle interlocks, SELinux policy, actual DNF transaction, package trust, or behavior on other hosts. No screenshot was captured.
