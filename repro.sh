#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mode=${1:-bug}
settings="--async_insert=1 --wait_for_async_insert=1 --distributed_foreground_insert=1"
case $mode in
    bug) seconds=140 ;;
    fix-sync-receiver) seconds=40 ;;
    fix-no-wait) seconds=40; settings=${settings/wait_for_async_insert=1/wait_for_async_insert=0} ;;
    fix-background) seconds=40; settings=${settings/distributed_foreground_insert=1/distributed_foreground_insert=0} ;;
    *) echo "Usage: $0 [bug|fix-sync-receiver|fix-no-wait|fix-background]" >&2; exit 2 ;;
esac
image=${IMAGE:-clickhouse/clickhouse-server:26.8.51.4}
run="aidd_$(date -u +%Y%m%dT%H%M%SZ)_$$"
results="results/$run"
mkdir -p "$results"
exec > >(trap '' INT TERM; exec tee "$results/run.log") 2>&1
q() { docker exec "${run}_$1" clickhouse-client -q "$2"; }
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    for node in ch1 ch2; do
        docker cp "${run}_$node:/tmp/benchmark.log" "$results/$node.log" >/dev/null 2>&1 || true
    done
    docker rm -fv "${run}_ch1" "${run}_ch2" >/dev/null 2>&1 || true
    docker network rm "$run" >/dev/null 2>&1 || true
    echo "Logs: $results"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

docker network create --internal "$run" >/dev/null
for node in ch1 ch2; do
    docker create --name "${run}_$node" --network "$run" --network-alias "$node" \
        -e CLICKHOUSE_SKIP_USER_SETUP=1 "$image" >/dev/null
    docker cp config.xml "${run}_$node:/etc/clickhouse-server/config.d/repro.xml" >/dev/null
    if [[ $mode == fix-sync-receiver ]]; then
        docker cp users-async_insert_0.xml "${run}_$node:/etc/clickhouse-server/users.d/repro.xml" >/dev/null
    fi
    docker start "${run}_$node" >/dev/null
    for ((attempt=0; attempt<60; attempt++)); do
        if q "$node" 'SELECT 1' >/dev/null 2>&1; then break; fi
        sleep 1
    done
    q "$node" "SELECT version(), value AS async_insert_default FROM system.settings WHERE name='async_insert'"
    q "$node" 'CREATE TABLE t_local (k UInt64) ENGINE = MergeTree ORDER BY k'
    q "$node" 'CREATE TABLE t AS t_local ENGINE = Distributed(c, default, t_local, k)'
done
# Two clients per shard repeat the same INSERT; keys 0 and 1 reach both shards.
for node in ch1 ch2; do
    docker exec -d "${run}_$node" sh -c "echo 'INSERT INTO t VALUES (0),(1)' | clickhouse-benchmark --continue_on_errors -c 2 -t $seconds $settings > /tmp/benchmark.log 2>&1"
done
for ((elapsed=0; elapsed<seconds; elapsed+=10)); do
    sleep 10
    echo "After $((elapsed + 10)) seconds:"
    for node in ch1 ch2; do
        echo "$node"
        q "$node" "SELECT
          (SELECT value FROM system.metrics WHERE metric='AsynchronousInsertThreadsActive') AS busy_flush_workers,
          (SELECT count() FROM t_local) AS rows_written FORMAT PrettyCompact"
    done
done
for node in ch1 ch2; do
    echo "--- $node benchmark ($settings)"
    docker exec "${run}_$node" tail -5 /tmp/benchmark.log
done
