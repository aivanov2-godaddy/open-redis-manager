# Node.js

ORM connection details provide an account-private Unix socket for direct and EA Podman Redis/Valkey instances. Copy the socket path shown in your cPanel account into the application's protected `ORM_REDIS_SOCKET` environment setting. The application must run with permission to access that socket. ORM-managed instances do not expose a TCP port.

Install the `redis` npm package through the application's normal package workflow:

```js
import { createClient } from 'redis';

const socketPath = process.env.ORM_REDIS_SOCKET;
if (!socketPath) {
  throw new Error('ORM_REDIS_SOCKET is required');
}

const client = createClient({
  socket: { path: socketPath },
  database: Number(process.env.ORM_REDIS_DATABASE ?? 0),
  ...(process.env.ORM_REDIS_PASSWORD
    ? { password: process.env.ORM_REDIS_PASSWORD }
    : {}),
});

client.on('error', (error) => {
  console.error('Redis connection error', error.name);
});

await client.connect();
await client.set('example:key', 'value', { EX: 60 });
const value = await client.get('example:key');
await client.quit();
```

Set `ORM_REDIS_PASSWORD` only when the cPanel connection details report authentication as configured. Keep it in protected application settings and do not log client configuration or connection URLs. Ensure the application's runtime supports ES modules, or adapt the import to its module format.

See the [node-redis client configuration guide](https://github.com/redis/node-redis/blob/master/docs/client-configuration.md) for client options. This example has not yet been validated across cPanel Node.js runtime configurations.
