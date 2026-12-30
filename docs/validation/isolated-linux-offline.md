# Preparing an offline QEMU guest for the Linux quality gate

Use this alongside the [Linux gate](isolated-linux-quality.md) when the VM has
no outbound access. Provision dependencies before attestation. The runner
creates an empty hook cache and a private home for `nobody` on every run.
A pre-existing user cache or a successful root invocation cannot prove that
the private clone can install hooks.

## Prepare the inputs outside the VM

Start with the exact source under review. Check its `.pre-commit-config.yaml`
against these instructions before downloading anything. The only external hook
repository at this revision is `pre-commit/pre-commit-hooks`. The reviewed
`v6.0.0` commit is `3e8a8703264a2f4a69428a0aa4dcb512790b2c8c`. Stop and review
the dependency list again if the URL or revision changes.

Use a separate empty staging directory. In a POSIX shell with Git and pip,
create a tag-only bundle and a wheelhouse targeting the guest's Linux
x86-64 CPython 3.12. Keep the complete dependency list and package hashes
with the image build record. Resolve packages from your approved index and
review them against that record before reusing a kit.

```sh
set -eu
git clone --bare --single-branch --branch v6.0.0 \
  https://github.com/pre-commit/pre-commit-hooks upstream.git
test "$(git -C upstream.git rev-parse 'v6.0.0^{commit}')" = 3e8a8703264a2f4a69428a0aa4dcb512790b2c8c
git -C upstream.git bundle create ../hooks.bundle refs/tags/v6.0.0
python -m pip download --only-binary=:all: --implementation cp --abi cp312 \
  --python-version 3.12 --platform manylinux_2_17_x86_64 --platform manylinux2014_x86_64 \
  --dest wheels pre-commit==4.7.0 setuptools wheel packaging ruamel.yaml
sha256sum hooks.bundle wheels/*.whl > SHA256SUMS
```

Transfer the bundle and wheels as regular files to the disposable VM. Verify
the checksum list against the independently recorded build hashes. Keep all
inputs outside the plugin checkout. Also transfer the exact reviewed source,
Python runtime, and both Docker images required by the gate. The guest needs
an executable temporary filesystem and a local Docker daemon even offline.

Verify both digest references after transport. Some image archive tools only
preserve a tag. A local image ID by itself cannot satisfy an exact digest probe.
These inspections use the guest-local Docker daemon before attestation.

```sh
set -eu
docker image inspect 'redis:6.2.24@sha256:3ca11d45e3d9521690938b1d708ff1ab2caaeffe0bef5f7848a9f20ad0f166e5' >/dev/null
docker image inspect 'valkey/valkey:7.2.16@sha256:ccf99b64e9913e1624f89e7103b46fb2a0e68adcfd309d4b0f15517b64e14360' >/dev/null
```

## Prepare a fresh, empty VM

These steps apply only to a disposable Debian guest with no existing system
Git or pip settings. They change guest-wide settings. Use a unique staging
directory on the guest filesystem. The following example assumes the verified
inputs are in the current directory, Python 3.12 is already on PATH as both
Python commands, pip is available for that interpreter, and the unused system
identity `www-data` has a login-disabled
shell. The VM must have no web server or other service running as this identity.
For an externally managed distribution Python, provision a root-owned 3.12
virtual environment in an executable location under `/opt` and put its
`bin` directory first on the system PATH for both root and `nobody`. Use a
fresh environment with globally readable runtime files and no user packages.

```sh
set -eu
test "$(id -u)" -eq 0
test "$(systemd-detect-virt --vm)" = qemu
test -z "$(ls -A /home)"
test ! -e /usr/local/cpanel
test ! -e /var/cpanel
test ! -e /etc/orm-instances
test ! -e /var/lib/orm-instances
test ! -e /etc/gitconfig
test ! -e /etc/gitconfig.lock
test ! -e /etc/pip.conf.lock
test ! -e /etc/pip.conf
test ! -e /opt/orm-offline
test "$(python -c 'import sys; print(sys.version_info[:2])')" = "(3, 12)"
test "$(python3.12 -c 'import sys; print(sys.version_info[:2])')" = "(3, 12)"
test "$(id -u www-data)" -gt 0
test "$(id -u www-data)" -lt 1000
test "$(id -u www-data)" -ne "$(id -u nobody)"
test "$(getent passwd www-data | cut -d: -f7)" = /usr/sbin/nologin
if pgrep -u www-data >/dev/null; then exit 1; fi
sha256sum --check SHA256SUMS
install -d -m 0755 /opt/orm-offline
install -d -m 0755 /opt/orm-offline/wheels
install -m 0644 wheels/*.whl /opt/orm-offline/wheels/
python3.12 -m pip install --no-index --find-links=/opt/orm-offline/wheels pre-commit==4.7.0
test "$(runuser -u nobody -- env PATH="$PATH" pre-commit --version)" = 'pre-commit 4.7.0'
git init --bare /opt/orm-offline/hooks.git
git -C /opt/orm-offline/hooks.git fetch "$PWD/hooks.bundle" refs/tags/v6.0.0:refs/tags/v6.0.0
cd /opt/orm-offline
git -C hooks.git fsck --strict
test "$(git -C hooks.git rev-parse 'v6.0.0^{commit}')" = 3e8a8703264a2f4a69428a0aa4dcb512790b2c8c
tag_object=$(git -C hooks.git rev-parse refs/tags/v6.0.0)
touch hooks.git/git-daemon-export-ok
chown -R www-data:www-data hooks.git
git daemon --detach --user=www-data --group=www-data --listen=127.0.0.1 \
  --port=29419 --base-path=/opt/orm-offline --strict-paths /opt/orm-offline/hooks.git
upstream=https://github.com/pre-commit/pre-commit-hooks
mirror=git://127.0.0.1:29419/hooks.git
git config --system "url.$mirror.insteadOf" "$upstream"
test "$(git ls-remote --get-url "$upstream")" = "$mirror"
attempt=0
until runuser -u nobody -- git ls-remote "$upstream" refs/tags/v6.0.0 > tag-result; do
    attempt=$((attempt + 1))
    test "$attempt" -lt 5
    sleep 1
done
test "$(cat tag-result)" = "$(printf '%s\trefs/tags/v6.0.0' "$tag_object")"
printf '%s\n' '[global]' 'no-index = true' 'find-links = file:///opt/orm-offline/wheels' > /etc/pip.conf
```

Check the listener with `ss -ltn` in the guest. The address must be
loopback and the daemon must export only the reviewed bare hook repository.
Keep the VM isolated from outbound network access. The service and settings
disappear with the VM.
The mirror serves one tag. Its local tag object must match the one advertised
to the unprivileged user.

## Check the private installation before attesting

From the exact clean checkout, run this optional dependency check. This uses a
new temporary Git repository and reads only the reviewed hook configuration.
The user must have permission to traverse the directory containing the source.
Keep the scratch directory on the disposable disk until the VM is discarded.

```sh
set -eu
test "$(systemd-detect-virt --vm)" = qemu
test -f .pre-commit-config.yaml
runuser -u nobody -- env -i PATH="$PATH" sh -eu -c '
    HOME=$(mktemp -d /tmp/orm-hook-probe.XXXXXXXX)
    export HOME TMPDIR="$HOME" PRE_COMMIT_HOME="$HOME/pc" XDG_CACHE_HOME="$HOME/cache"
    git init -q "$HOME/probe"
    cp .pre-commit-config.yaml "$HOME/probe/"
    cd "$HOME/probe"
    python --version
    pre-commit --version
    pre-commit install-hooks
'
```

A direct file mirror owned by root can fail Git's ownership check inside the
private clone. The loopback transport above keeps the hook mirror separate
from the checkout and needs no additional safe-directory exceptions. The
runner discards inherited Git configuration overrides. Keep the private
cache empty and run the [documented gate](isolated-linux-quality.md#run-and-read-back)
with all hooks enabled. Record the tested source commit, tree and per-group
counts separately. A successful hook installation alone covers no packaging,
service, installed-host or backend behavior.
