# Node.js

Use the Unix socket shown for your instance in cPanel. Run this one-shot
connection check as the application user with permission to access that socket.
The check uses database 0 and sends a PING without reading or writing keys.

Install the [redis 5.10.0 npm package](https://www.npmjs.com/package/redis/v/5.10.0)
with `npm install --save-exact redis@5.10.0` in your application directory.
Save the example below as `check-cache.mjs` and run `node check-cache.mjs` using
a supported Node.js release with ES modules.

Set `ORM_REDIS_SOCKET` to the absolute path from cPanel. Configure AUTH in
protected application settings before running the check.

| Instance | `ORM_REDIS_AUTH` | `ORM_REDIS_PASSWORD` |
| --- | --- | --- |
| Direct instance with AUTH disabled | `off` | Ignored, even if set |
| AUTH enabled | `required` | Required before connecting |
| EA Podman Redis or Valkey with unverified AUTH | `unknown` (default) | Used only when supplied |

Check the container configuration with its owner before supplying a password.
ORM cannot determine container AUTH. The generated cPanel example already
contains the account socket and uses the AUTH state shown there.

```js
// ES module for redis@5.10.0
import { createClient } from 'redis';

try {
  const path = process.env.ORM_REDIS_SOCKET;
  if (!path?.startsWith('/')) throw new Error();
  const auth = process.env.ORM_REDIS_AUTH ?? 'unknown';
  if (!['off', 'required', 'unknown'].includes(auth)) throw new Error();
  const password = auth === 'off' ? undefined : process.env.ORM_REDIS_PASSWORD || undefined;
  if (auth === 'required' && !password) throw new Error();

  const client = createClient({
    socket: {
      path,
      connectTimeout: 1500,
      socketTimeout: 1500,
      reconnectStrategy: false,
    },
    database: 0,
    password,
    disableOfflineQueue: true,
    commandOptions: { timeout: 1500 },
  });
  // Handle error events without logging client details. Check the actual reply.
  client.on('error', () => {});
  let timer;
  try {
    const deadline = new Promise((_, reject) => {
      timer = setTimeout(reject, 3000);
    });
    const check = async () => {
      await client.connect();
      return client.ping();
    };
    if (await Promise.race([check(), deadline]) !== 'PONG') throw new Error();
  } finally {
    clearTimeout(timer);
    if (client.isOpen) client.destroy();
  }
} catch {
  console.error('Cache connection or authentication failed.');
  process.exitCode = 1;
}
```

A successful run ends silently with exit code 0. Failure sets exit code 1 and
prints one fixed message. Verify the socket permissions, service state and AUTH
settings in cPanel. Keep credentials and raw client errors out of logs.

The [client settings](https://github.com/redis/node-redis/blob/redis%405.10.0/docs/client-configuration.md)
limit connection and idle waits to 1.5 seconds and disable reconnection and
offline queuing. The [command queue](https://github.com/redis/node-redis/blob/redis%405.10.0/packages/client/lib/client/commands-queue.ts)
limits the wait before a command is sent. The three-second deadline covers
connection, authentication and the PING reply together. The check destroys
the client on completion. [Isolated client checks](../../validation/records/2026-12-30-node-cache-socket.md)
covered Redis and Valkey, authentication failures and a silent socket.
Verify access from your own cPanel Node.js runtime.
