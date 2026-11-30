#!/bin/bash
# Start/stop the local FreeLLMAPI router on 127.0.0.1 with every phone-home off.
# usage: bin/router.sh start|stop|status|restart
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor/freellmapi"
CONF_DIR="$HOME/.config/free-llm"
DATA_DIR="$HOME/.local/share/free-llm"
PID_FILE="$DATA_DIR/router.pid"
LOG_FILE="$ROOT/logs/router.log"
PORT="${FLH_PORT:-3001}"

is_up() { curl -s -o /dev/null -m 2 "http://127.0.0.1:$PORT/v1/models" -w '%{http_code}' | grep -qE '^(200|401)$'; }

start() {
  if is_up; then echo "router already up on 127.0.0.1:$PORT"; return 0; fi
  [ -f "$VENDOR/server/dist/index.js" ] || { echo "build missing: run bin/setup.sh" >&2; exit 1; }
  (cd "$ROOT" && .venv/bin/python -m harness.gen_config >/dev/null)
  mkdir -p "$DATA_DIR" "$ROOT/logs"
  (
    set -a
    # shellcheck disable=SC1091
    source "$CONF_DIR/freellmapi.env"
    set +a
    unset ADMIN_EMAIL ADMIN_PASSWORD
    export NODE_ENV=production HOST=127.0.0.1 PORT="$PORT" ALLOWED_HOSTS="localhost,127.0.0.1"
    export FREEAPI_ENV_PATH=/dev/null                 # never read vendor/.env
    export FREEAPI_CONFIG_PATH="$CONF_DIR/freellmapi.config.json"
    export FREEAPI_DB_PATH="$DATA_DIR/freellmapi.db"
    export CATALOG_SYNC_DISABLED=1                    # no freellmapi.co catalog/licence calls
    export FREELLMAPI_UPDATE_CHECK=off                # no GitHub release checks
    export CLOUDFLARE_NEURON_ANALYTICS=0              # token has Workers AI only
    export HEALTH_CHECK_INTERVAL_MS=1800000           # key probes every 30 min, not 5
    export REQUEST_ANALYTICS_LOG_CLIENT=false
    export PROXY_RATE_LIMIT_RPM=0                     # local single user; provider caps still apply
    cd "$VENDOR/server"
    nohup node dist/index.js >>"$LOG_FILE" 2>&1 &
    echo $! > "$PID_FILE"
  )
  for _ in $(seq 1 60); do
    if is_up; then
      (cd "$ROOT" && .venv/bin/python -m harness.router_api) || echo "warning: profile chain sync failed" >&2
      echo "router up on 127.0.0.1:$PORT (pid $(cat "$PID_FILE"))"; return 0
    fi
    sleep 0.5
  done
  echo "router did not come up; see $LOG_FILE" >&2
  exit 1
}

stop() {
  if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    kill "$(cat "$PID_FILE")"; rm -f "$PID_FILE"; echo stopped
  else
    echo "not running"
  fi
}

case "${1:-status}" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  status) if is_up; then echo "up on 127.0.0.1:$PORT"; else echo down; exit 1; fi ;;
  *) echo "usage: $0 start|stop|status|restart" >&2; exit 2 ;;
esac
