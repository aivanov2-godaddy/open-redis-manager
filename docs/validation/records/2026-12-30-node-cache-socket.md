# Node.js connection checks with Redis and Valkey

The generated Node module and the standalone guide from `e2e10d249d58d1abb87dc4d424f13faef92d73e9`
(tree `36e8ac606b8b7bb1250137f009766b0359632ca7`) were exercised with Node.js 22.24.0 and the npm package
`redis` 5.10.0. The dependency kit used a lock file, disabled install scripts,
and a Linux x86-64 Node binary checked against its distributor checksum.
The VM ran the modules as a non-root identity without supplementary groups.
The server images used the Redis and Valkey digests in the reviewed revision
of `scripts/check-isolated-linux.py`. PHP 8.1, 8.4 and 8.5 each passed 183
connection detail assertions.

## Test procedure

Use a separate empty disposable Linux guest with a guest-local Docker daemon
and a synthetic Unix identity. The source must match the commit above.
Render the client once per authentication mode with
`ConnectionDetails::forSocket`. For the direct example, replace only the
account socket literal with the fixture's temporary socket path. For unknown
container AUTH, render the full synthetic container path directly. Extract the
JavaScript block from the guide and supply the same socket through its
environment setting. Run each module as a fresh process in the isolated
client directory. Start with an empty environment and pass only the private
fixture settings. Give each invocation an independent outer process deadline.

For each engine, start a fresh test server with AUTH disabled and a separate
one with a randomly generated throwaway credential. Disable networking and
TCP listeners. Use a read-only container filesystem with one private writable
socket directory and persistence disabled. Stop each uniquely identified
container and verify that the disposable guest has no remaining containers.

| Per engine | Successful probes | Refusals |
| --- | ---: | ---: |
| AUTH disabled, managed and container snippets and guide with explicit and unknown settings | 4 | 0 |
| Explicitly disabled AUTH with an unused environment credential, managed example and guide | 2 | 0 |
| Different Unix identity and nonexistent socket | 0 | 2 |
| AUTH required, managed and container snippets and guide with explicit and unknown settings | 4 | 0 |
| Unknown guide mode without a credential and invalid guide mode | 0 | 2 |
| Wrong and absent credentials on each of the three client forms | 0 | 6 |

The 40 Redis and Valkey cases required a PONG for status zero. Each refusal
exited with status one, empty stdout and exactly one fixed message on stderr.
No raw socket location, user, credential or driver detail appeared there.
No key commands were sent.

A separate synthetic Unix listener accepted connections without sending a
response. Both the generated managed example and the standalone guide failed
with one accepted connection each. The known-required credentials guard in
both modules and the invalid mode check in the guide failed before opening a
socket. These five checks bring the total to 45. Client startup time under
emulation is separate from the in-module deadline.

This evidence covers the CLI client against temporary sockets in an empty
Linux VM. Installed cPanel application runners, account namespaces, EA Podman
lifecycle behavior, multiple databases and other Node versions are outside
the tested scope.
