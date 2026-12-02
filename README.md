# ClickHouse Distributed async-insert deadlock

## Showing the bug

On **ClickHouse 26.8.51.4** and **26.11.7.10** (latest at the time of writing),
async inserts into Distributed tables can make both shards' flush workers wait
for each other.

A worker sends rows to the other shard and waits for that INSERT to finish.
The receiving shard buffers those rows as another async insert, which needs a
free flush worker. If both workers are already waiting, neither can flush the
incoming rows.

### Reproduce

Requires Docker with a running daemon and Bash.

```bash
git clone https://github.com/alexvanolst/clickhouse-async-insert-distributed-deadlock-reproduction.git
cd clickhouse-async-insert-distributed-deadlock-reproduction
./repro.sh bug
```

The script starts **two shards**, each with **one flush worker**, **one
Distributed table**, and **two clients** repeating this two-row INSERT:

```sql
INSERT INTO t SETTINGS
    async_insert = 1,
    wait_for_async_insert = 1,
    distributed_foreground_insert = 1
VALUES (0), (1);
```

Both wait settings matter: `distributed_foreground_insert=1` makes the sending
worker wait for the destination INSERT; `wait_for_async_insert=1` makes an async
INSERT wait for its buffered data to flush before acknowledging it. The
receiving user also defaults to `async_insert=1` in this version.

**Expected:** inserts keep completing and `rows_written` keeps increasing.

**Observed:** both flush workers stay busy, writes stall, and clients report
`Wait for async insert timeout (120000 ms) exceeded`. Some rows can flush when
a timeout breaks a wait, followed by another stall. The run lasts 140 seconds
to capture the timeout. No artificial delays or timeout overrides are used.

The script uses 26.8.51.4 by default. To test another version, set `IMAGE`:

```bash
IMAGE=clickhouse/clickhouse-server:26.11.7.10 ./repro.sh bug
```

## Avoiding the deadlock

Breaking any link in the cycle avoids it. Each option below is a 40-second
control run where inserts keep completing and `rows_written` keeps increasing.

| Command | Change | Effect |
|---|---|---|
| `./repro.sh fix-sync-receiver` | Receiving user profile defaults to `async_insert=0`; client settings unchanged | Incoming shard-to-shard inserts write directly to the local table instead of queueing for a flush worker. |
| `./repro.sh fix-no-wait` | Client sets `wait_for_async_insert=0` | The setting is forwarded to the shard-to-shard insert, so the receiving shard acknowledges once rows are buffered and the sending worker does not wait for a flush. Clients no longer get confirmation that their rows were written. |
| `./repro.sh fix-background` | Client sets `distributed_foreground_insert=0` (the default) | The Distributed table queues rows for background sending, so the flush worker does not block on the remote shard. The client is acknowledged before rows reach the remote shard. |

Note that `async_insert=1` and `wait_for_async_insert=1` are already the defaults
in this version, so a client that sets only `distributed_foreground_insert=1`
hits the deadlock.

All commands clean up their containers and network. Logs are saved in `results/`.
