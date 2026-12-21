#!/usr/bin/env bash
# Runs the C server and the web gateway; stops the container if either one exits.
set -u
trap 'kill $(jobs -p) 2>/dev/null; wait; exit 0' TERM INT

TCP_PORT="${TCP_PORT:-5500}"
./bin/server "$TCP_PORT" &
# The gateway must reach the server at startup so it reserves the admin account.
for _ in $(seq 1 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$TCP_PORT") 2>/dev/null && break
    sleep 0.1
done
TCP_PORT="$TCP_PORT" WEB_HOST=0.0.0.0 WEB_PORT="${PORT:-8080}" python3 web/gateway.py &

wait -n
echo "A process exited, stopping the container" >&2
kill $(jobs -p) 2>/dev/null
exit 1
