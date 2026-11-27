#!/bin/sh
set -eu
umask 077

server_dir="$HOME/pomme.us/pomme"
server_python="$HOME/.venvs/pomme/bin/python"
bots_dir="$HOME/bots/pomme-bots"
log_dir="$HOME/.local/state/pomme"

session_ids() {
    screen -ls | awk -v name="$1" '
        $1 ~ /^[0-9]+\./ && substr($1, index($1, ".") + 1) == name { print $1 }
    '
}

has_session() {
    [ -n "$(session_ids "$1")" ]
}

stop_session() {
    for session_id in $(session_ids "$1"); do
        pid_file="$log_dir/$1.pid"
        if [ -r "$pid_file" ] && read -r recorded_session child_pid < "$pid_file" &&
            [ "$recorded_session" = "$session_id" ]; then
            kill -TERM "$child_pid" 2>/dev/null || :
        else
            screen -S "$session_id" -X quit
        fi
    done
    attempts=0
    while has_session "$1"; do
        if [ "$attempts" -ge 10 ]; then
            printf 'Screen session %s did not stop.\n' "$1" >&2
            return 1
        fi
        sleep 1
        attempts=$((attempts + 1))
    done
}

start_session() {
    session_name=$1
    shift
    screen -dmS "$session_name" sh -c '
        log_file=$1
        pid_file=$2
        shift 2
        printf "%s %s\n" "$STY" "$$" >"$pid_file" || exit 1
        exec "$@" >>"$log_file" 2>&1
    ' sh "$log_dir/$session_name.log" "$log_dir/$session_name.pid" "$@"
}

check_port() {
    "$server_python" - "$1" <<'PY'
import http.client
import socket
import ssl
import sys
import time

import config

host = config.SERVER_HOST or "127.0.0.1"
host = {"0.0.0.0": "127.0.0.1", "::": "::1"}.get(host, host)
address = (host, config.SERVER_PORT)

if sys.argv[1] == "closed":
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(address, timeout=1):
                pass
        except ConnectionRefusedError:
            sys.exit(0)
        time.sleep(0.5)
    raise SystemExit(f"Port {config.SERVER_PORT} is still in use. Stop the existing Pomme process and retry.")

hostname = "pomme.us"
context = ssl.create_default_context()
deadline = time.monotonic() + 60

while time.monotonic() < deadline:
    try:
        with socket.create_connection(address, timeout=2) as connection:
            with context.wrap_socket(connection, server_hostname=hostname) as tls:
                tls.sendall(b"GET / HTTP/1.0\r\nHost: pomme.us\r\n\r\n")
                with http.client.HTTPResponse(tls) as response:
                    response.begin()
                    if response.status != 200:
                        raise OSError(f"HTTP status {response.status}")
        break
    except ssl.SSLCertVerificationError as error:
        raise SystemExit(f"Pomme HTTPS certificate check failed: {error.verify_message}")
    except (OSError, http.client.HTTPException) as error:
        last_error = error
        time.sleep(1)
else:
    raise SystemExit(f"Pomme did not respond over HTTPS within 60 seconds: {last_error}")
PY
}

command -v screen >/dev/null
if [ ! -x "$server_python" ]; then
    printf 'Pomme interpreter is missing: %s\n' "$server_python" >&2
    exit 1
fi
mkdir -p "$log_dir"
cd "$server_dir"
stop_session pomme-server
check_port closed
printf 'Starting Pomme. Log: %s/pomme-server.log\n' "$log_dir"
start_session pomme-server "$server_python" -u pomme_server.py

if ! check_port ready; then
    printf 'See %s/pomme-server.log for server output.\n' "$log_dir" >&2
    exit 1
fi

if ! has_session pomme-server; then
    printf 'Pomme Screen session exited. Check %s/pomme-server.log and the existing listener.\n' "$log_dir" >&2
    exit 1
fi

cd "$bots_dir"
for bot in casper cowboy; do
    stop_session "bot-$bot"
    start_session "bot-$bot" python3 -u bot.py "$bot" --verbose=True
done

screen -ls || :
