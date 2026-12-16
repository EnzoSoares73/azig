#!/usr/bin/env bash
# Benchmarks the server with wrk across worker configurations and scenarios.
#
# Usage: bench/wrk.sh [variant...]
#   variant: <label>:<reuse_port>:<num_workers>:<threads>, e.g. proc4x2:true:4:2 (default: a preset list)
# Env: SCENARIOS (all: "empty json headers large upload sleep"; see scenario_args),
#      DURATION (10s, per scenario), CONNECTIONS (512), WRK_THREADS (4), SERVER_CPUS (0-7), WRK_CPUS (8-11),
#      URL (http://127.0.0.1:2500, without a path), WRK_ARGS (extra wrk arguments, shell-quoted, e.g. "-H 'Connection: close'").
#      Set SERVER_CPUS= and WRK_CPUS= to disable pinning.
set -euo pipefail

cd "$(dirname "$0")/.."
command -v wrk >/dev/null || { echo "wrk is not installed" >&2; exit 1; }

SCENARIOS=${SCENARIOS:-empty json headers large upload sleep}
DURATION=${DURATION:-10s}
CONNECTIONS=${CONNECTIONS:-512}
WRK_THREADS=${WRK_THREADS:-4}
SERVER_CPUS=${SERVER_CPUS-0-7}
WRK_CPUS=${WRK_CPUS-8-11}
URL=${URL:-http://127.0.0.1:2500}
URL=${URL%/}
eval "wrk_args=(${WRK_ARGS:-})"
OUT=$(mktemp -d)

variants=("$@")
[ ${#variants[@]} -eq 0 ] && variants=(single:true:0:1 threads8:true:0:8 proc8:true:8:1 proc4x2:true:4:2 proc8_shared:false:8:1)

# Sets `path` and `args` (extra wrk arguments) for a scenario.
scenario_args() {
    args=()
    case "$1" in
        empty) path=/ ;;
        json) path=/json ;;
        # What a browser sends.
        headers) path=/ args=(
            -H 'User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
            -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8'
            -H 'Accept-Language: en-US,en;q=0.9'
            -H 'Accept-Encoding: gzip, deflate, br, zstd'
            -H 'Connection: keep-alive'
            -H 'Cache-Control: max-age=0'
            -H 'Cookie: session=4f1c8a7be2d94b0f9a6d3e5c7b8a9f01; theme=dark'
            -H 'Sec-Fetch-Dest: document'
            -H 'Sec-Fetch-Mode: navigate'
            -H 'Sec-Fetch-Site: same-origin'
            -H 'Upgrade-Insecure-Requests: 1'
        ) ;;
        large) path=/bytes/1048576 ;;
        upload) path=/upload args=(-s bench/upload.lua) ;;
        # Handlers waiting on something slow, like a database.
        sleep) path=/sleep/10 ;;
        *) echo "unknown scenario: $1" >&2; exit 1 ;;
    esac
}
for scenario in $SCENARIOS; do scenario_args "$scenario"; done

# Server CPU time in seconds, worker processes included. ps prints [[DD-]HH:]MM:SS.
cpu_time() {
    ps -o time= -p "$pid" --ppid "$pid" | awk -F'[-:]' '{ t = 0; for (i = 1; i <= NF; i++) t = t * 60 + $i; s += t } END { print s }'
}

# Not a shell function: a backgrounded function is a subshell, which ignores SIGINT.
server_cmd=(./zig-out/bin/azig-bench)
[ -n "$SERVER_CPUS" ] && server_cmd=(taskset -c "$SERVER_CPUS" "${server_cmd[@]}")
wrk_cmd=(wrk)
[ -n "$WRK_CPUS" ] && wrk_cmd=(taskset -c "$WRK_CPUS" wrk)

for variant in "${variants[@]}"; do
    IFS=: read -r label reuse workers threads <<<"$variant"
    # The config is comptime, so each variant is a rebuild (see bench/server.zig).
    zig build bench -Doptimize=ReleaseFast -Dbench-reuse-port="$reuse" -Dbench-workers="$workers" -Dbench-threads="$threads"

    "${server_cmd[@]}" >"$OUT/server-$label.log" 2>&1 &
    pid=$!
    for _ in $(seq 50); do curl -s -o /dev/null "$URL" && break; sleep 0.1; done

    echo "== $label (reuse_port=$reuse, num_workers=$workers, threads=$threads)"
    for scenario in $SCENARIOS; do
        scenario_args "$scenario"
        out="$OUT/wrk-$label-$scenario.txt"
        cpu_before=$(cpu_time)
        "${wrk_cmd[@]}" -t"$WRK_THREADS" -c"$CONNECTIONS" -d"$DURATION" --latency ${args[@]+"${args[@]}"} ${wrk_args[@]+"${wrk_args[@]}"} "$URL$path" >"$out"
        echo "-- $scenario (server cpu time $(($(cpu_time) - cpu_before))s)"
        grep -E "Requests/sec|Transfer/sec|  (50|90|99)%|Non-2xx|Socket errors" "$out"
    done

    kill -INT "$pid"
    wait "$pid" || true
done
echo "Raw output: $OUT"
