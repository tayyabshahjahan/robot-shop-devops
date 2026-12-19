// Redis client factory shared by cart and user (kept as a copy in each
// service, since each service is its own build context).
//
// Two modes, chosen by the environment:
//
//   Sentinel (Kubernetes, HA):
//     REDIS_SENTINELS        comma-separated host:port list, e.g.
//                            "redis-node-0.redis-headless:26379,redis-node-1.redis-headless:26379"
//     REDIS_MASTER_NAME      sentinel master set name (default: mymaster)
//     REDIS_SENTINEL_PASSWORD  if sentinels require auth
//   The client asks the sentinels which node is the current master and
//   switches to the new one when Sentinel announces a failover.
//
//   Single node (local compose):
//     REDIS_HOST (default: redis), REDIS_PORT (default: 6379)
//
//   Both: REDIS_PASSWORD if Redis requires auth.
//
// ioredis replaces the old `redis` v2 client, which has no Sentinel support.
// It keeps the same node-style callback API (get/setex/del/incr), so the
// request handlers did not need to change.
const Redis = require('ioredis');

function redisOptions() {
    const common = {
        password: process.env.REDIS_PASSWORD || undefined,
        // Fail a command after a few reconnect attempts instead of queueing it
        // for a long time while Redis is unavailable.
        maxRetriesPerRequest: 3,
        // A master that dies with its node (or is partitioned) never closes
        // its TCP connections: no RST arrives, so without these a command
        // waits forever and the request hangs.
        //   commandTimeout  fails the request after 2s;
        //   socketTimeout   declares the socket dead when a sent command gets
        //                   no reply, destroys it and reconnects, which asks
        //                   Sentinel for the master again. A graceful close is
        //                   not enough: it waits for the dead peer to answer.
        commandTimeout: 2000,
        socketTimeout: 2500,
        connectTimeout: 5000,
        keepAlive: 10000
    };

    const sentinels = (process.env.REDIS_SENTINELS || '').trim();
    if (sentinels) {
        return Object.assign(common, {
            sentinels: sentinels.split(',').map((entry) => {
                const [host, port] = entry.trim().split(':');
                return { host: host, port: parseInt(port || '26379', 10) };
            }),
            name: process.env.REDIS_MASTER_NAME || 'mymaster',
            sentinelPassword: process.env.REDIS_SENTINEL_PASSWORD || undefined,
            // Subscribe to the Sentinels' +switch-master event so the client
            // moves to the new master as soon as a failover completes, even if
            // the old one is still reachable (e.g. demoted after a partition).
            failoverDetector: true
        });
    }

    return Object.assign(common, {
        host: process.env.REDIS_HOST || 'redis',
        port: parseInt(process.env.REDIS_PORT || '6379', 10)
    });
}

function createRedisClient(logger) {
    const opts = redisOptions();
    if (opts.sentinels) {
        logger.info({ sentinels: opts.sentinels, master: opts.name }, 'Redis via Sentinel');
    } else {
        logger.info({ host: opts.host, port: opts.port }, 'Redis single node');
    }
    return new Redis(opts);
}

module.exports = { createRedisClient };
