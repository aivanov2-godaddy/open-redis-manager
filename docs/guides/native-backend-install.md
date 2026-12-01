# Root WHM native package installation

When a native backend is missing, the root WHM administrator can request the fixed Valkey package installation from the native backend section. This path is restricted to AlmaLinux 10.3 on x86_64 and requires that Valkey is not already installed. An account user cannot install host packages. After installation, select the backend and configure provider policy before provisioning an account instance.

The form requires explicit confirmation. ORM submits a fixed DNF request for `valkey` using BaseOS and AppStream and does not provide a binding transaction preview. DNF resolves the current dependencies when it runs; enabled DNF plugins and RPM scriptlets can affect the transaction and host services. The installed package can create system users and systemd units. Review the host repositories, package policies, backups, and service implications before confirming.

ORM requests signature checking and no repository signing-key import for the selected repositories. DNF accepts signatures from the host RPM trust database; the check does not limit trust to only the distribution key. Existing DNF plugins and RPM policy remain in effect, and configured transaction flags cause this workflow to refuse the operation. Repository changes or other package-manager activity can cause verification to fail or the result to require review.

ORM records a job before launch. A `prepared`, `running`, or `recovery_required` result may mean work is still in progress or was interrupted. Do not retry merely because the page or worker stopped. An administrator must first verify that the systemd job, DNF, RPM, and their descendants have stopped, then inspect DNF history, the RPM database, and service state. Preserve the journal and use a host snapshot or qualified administrator recovery when the result is uncertain. ORM does not automatically retry or clear an ambiguous job.

The installer checks for retained or unverifiable signed-update workspaces under the lifecycle lock and refuses a new package job if one is found. Do not start a package job while an ORM update or its recovery is running. An interrupted update's lock supervisor may exit while its child work continues; the lock and workspace check alone do not establish that update work has stopped. Follow the [update recovery guidance](update-recovery.md) before proceeding.

A `succeeded` result records that the package and service checks passed at completion; it does not guarantee their later state. Recheck backend discovery before use. Native installation does not configure or install the separate cPanel EA Podman backend.

See the [isolated WHM fixture record](../validation/records/2026-12-01-native-installer-isolated-whm.md) for its limits. A full production cPanel package-install transaction has not been validated by that fixture.
