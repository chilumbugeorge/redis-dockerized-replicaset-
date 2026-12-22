# Redis Sentinel lab

Three containers, each running `redis-server` (6379) and `redis-sentinel` (26379).

| Container     | IP             | Starts as |
|---------------|----------------|-----------|
| `redis-lab-1` | `172.28.0.211` | primary   |
| `redis-lab-2` | `172.28.0.212` | replica   |
| `redis-lab-3` | `172.28.0.213` | replica   |

```
.
├── Dockerfile
├── docker-compose.yml
├── entrypoint.sh
├── config/
│   ├── redis.conf        # template
│   └── sentinel.conf     # template
├── .env.example          # optional password override
├── .dockerignore
├── .gitignore
└── README.md
```

## Start

```bash
docker compose up -d --build
docker compose ps          # all three should become "healthy"
```

If you see `Pool overlaps with other one on this address space`, another Docker
network already uses part of `172.28.0.0/24`. List the ranges in use:

```bash
docker network ls -q | xargs docker network inspect \
  -f '{{.Name}} {{range .IPAM.Config}}{{.Subnet}}{{end}}'
```

Then pick a free range and replace every `172.28.0.` in `docker-compose.yml` with it.
If the lab has run before, also run `docker compose down -v`, because each node
stores its addresses in its data volume. This deletes the lab's data.

The lab password is `redispass`. To change it, copy `.env.example` to `.env`
and edit it before the first start. The commands below read the password from your shell:

```bash
export REDISCLI_AUTH=redispass
```

## 1. Check replication

```bash
docker exec -e REDISCLI_AUTH redis-lab-1 redis-cli info replication
```

Expect `role:master`, `connected_slaves:2`, and both replicas with `state=online`.

```bash
docker exec -e REDISCLI_AUTH redis-lab-1 redis-cli set hello world
docker exec -e REDISCLI_AUTH redis-lab-3 redis-cli get hello      # "world"
docker exec -e REDISCLI_AUTH redis-lab-3 redis-cli set hello x    # READONLY error
```

## 2. Check Sentinel

```bash
docker exec redis-lab-1 redis-cli -p 26379 sentinel ckquorum mymaster
# OK 3 usable Sentinels. Quorum and failover authorization can be reached

docker exec redis-lab-1 redis-cli -p 26379 sentinel get-master-addr-by-name mymaster
# 172.28.0.211, 6379

docker exec redis-lab-1 redis-cli -p 26379 sentinel replicas mymaster
docker exec redis-lab-1 redis-cli -p 26379 sentinel sentinels mymaster
```

## 3. Test a failover

Wait until the lab has been up for at least 20 seconds. Sentinel looks for replicas
every 10 seconds, and it can't promote one that it hasn't found yet. If you stop the
primary too early, the failover is retried every 20 seconds and can take up to a minute.
Each Sentinel should report 2 replicas:

```bash
for n in 1 2 3; do
  docker exec redis-lab-$n redis-cli -p 26379 sentinel master mymaster | grep -A1 num-slaves
done
```

Watch the Sentinel events in a second terminal:

```bash
docker compose logs -f redis-lab-2 redis-lab-3 | grep -E '\+sdown|\+odown|\+vote|\+switch-master'
```

Stop the primary and wait about 10 seconds:

```bash
docker stop redis-lab-1
sleep 10
docker exec redis-lab-2 redis-cli -p 26379 sentinel get-master-addr-by-name mymaster
```

The address is now `172.28.0.212` or `172.28.0.213`. Confirm the roles:

```bash
for n in 2 3; do
  echo "redis-lab-$n: $(docker exec -e REDISCLI_AUTH redis-lab-$n redis-cli info replication | grep ^role)"
done
```

Bring the old primary back. It rejoins as a replica of the new one:

```bash
docker start redis-lab-1
sleep 10
docker exec -e REDISCLI_AUTH redis-lab-1 redis-cli info replication | grep -E '^(role|master_host|master_link_status)'
# role:slave, master_host:<new primary>, master_link_status:up
```

To move the primary again without stopping anything:

```bash
docker exec redis-lab-1 redis-cli -p 26379 sentinel failover mymaster
```

## Stop and reset

```bash
docker compose down        # keeps data, roles and rendered configs
docker compose down -v     # deletes them; the next start has redis-lab-1 as primary
```

## Good to know

- **Template or password changes need a reset.** Templates are rendered into each
  node's `/data` volume on first start only, because Redis and Sentinel then rewrite
  those copies. Run `docker compose down -v` for a change to take effect. This
  deletes the data.
- **Writes need a live replica.** `min-replicas-to-write 1` makes the primary refuse
  writes (`NOREPLICAS`) when no replica is connected. This includes the first few
  seconds after startup. Remove it from `config/redis.conf` if you don't want that.
- **One node can fail, not two.** With two nodes down, the last Sentinel has no
  majority, so no failover happens.
- **Nothing is published to the host.** On a Mac, the `172.28.0.x` addresses are
  reachable only from containers. Run clients on the `redis-lab-net` network.
- **Sentinel itself has no password.** Any container on `redis-lab-net` can send it
  commands. Add authentication before using this outside a lab.
