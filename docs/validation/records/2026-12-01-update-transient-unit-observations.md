# Update transient-unit observations

On an owner-authorized Linux test host, two bounded systemd probes used uniquely named disposable transient units. They did not change manager configuration or installed ORM services.

- A short-lived unit launched with `--no-block --collect` initially returned `active` with exit code 0. After collection, `systemctl is-active` returned `inactive` with exit code 4; `systemctl show` reported `LoadState=not-found`, `ActiveState=inactive`, and an empty job field.
- A second service was ordered after a short-running oneshot dependency. While its start job was waiting, `systemctl is-active` returned `inactive` with exit code 3. `systemctl show` reported `LoadState=loaded`, `ActiveState=inactive`, and a job identifier; `systemctl list-jobs` reported the start job as waiting.

The probe units were stopped or collected, and no matching units or jobs remained afterward. These observations demonstrate that `is-active` alone does not establish that update work cannot begin or continue. They do not prove a general reconciliation barrier, exercise manager restart, or validate cPanel update recovery end to end.
