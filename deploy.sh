#!/usr/bin/env bash
# One command to deploy the GRN receiving system on Docker (Docker Desktop on Windows: run it in Git Bash).
#
#   ./deploy.sh                  build and start; asks for the Cloudflare tunnel token the first time
#   ./deploy.sh --token <token>  same, with the token given here (saved in .env)
#   ./deploy.sh --quick          temporary https://<random>.trycloudflare.com address, no Cloudflare account
#   ./deploy.sh --local          no tunnel: http://localhost:5090 on this PC only
#   ./deploy.sh --no-build       start without rebuilding the images (faster when the code has not changed)
#
# Safe to run again: existing keys and token in .env are kept; containers are updated in place.
set -euo pipefail
cd "$(dirname "$0")"

MODE=""
TOKEN=""
BUILD="--build"
while [ $# -gt 0 ]; do
  case "$1" in
    --token) TOKEN="${2:-}"; MODE="tunnel"; shift 2 ;;
    --quick) MODE="quick"; shift ;;
    --local) MODE="local"; shift ;;
    --no-build) BUILD=""; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)"; exit 1 ;;
  esac
done

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
fail() { printf '\n\033[31mError: %s\033[0m\n' "$*" >&2; exit 1; }

# --- 1. Docker ---------------------------------------------------------------
command -v docker >/dev/null || fail "Docker is not installed. Install Docker Desktop: https://www.docker.com/products/docker-desktop/"
docker info >/dev/null 2>&1 || fail "Docker is not running. Start Docker Desktop, wait until it says 'Engine running', then run this again."
docker compose version >/dev/null 2>&1 || fail "'docker compose' is missing. Update Docker Desktop."

# --- 2. .env with access keys ---------------------------------------------------
new_key() {
  if command -v openssl >/dev/null; then openssl rand -base64 32; else head -c 32 /dev/urandom | base64; fi \
    | tr '+/' '-_' | tr -d '=\n'
}
get_env() { grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- || true; }
set_env() {  # set_env NAME VALUE (value: letters, digits and - _ . = only)
  if grep -qE "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else printf '%s=%s\n' "$1" "$2" >> .env; fi
}

if [ ! -f .env ]; then
  cp .env.example .env
  say "Created .env with new access keys"
fi
[ -n "$(get_env DEVICE_KEY)" ] || set_env DEVICE_KEY "$(new_key)"
[ -n "$(get_env SUPERVISOR_KEY)" ] || set_env SUPERVISOR_KEY "$(new_key)"

# --- 3. Tunnel -------------------------------------------------------------------
if [ -n "$TOKEN" ]; then
  printf '%s' "$TOKEN" | grep -qE '^[A-Za-z0-9+/=_.-]+$' || fail "That does not look like a tunnel token."
  set_env CLOUDFLARE_TUNNEL_TOKEN "$TOKEN"
fi
if [ -z "$MODE" ]; then
  if [ -n "$(get_env CLOUDFLARE_TUNNEL_TOKEN)" ]; then
    MODE="tunnel"
  elif [ -t 0 ]; then
    echo
    echo "Cloudflare tunnel token (Cloudflare > Networking > Tunnels > your tunnel)."
    echo "Paste it and press Enter, or just press Enter for a temporary trycloudflare.com address:"
    read -r TOKEN
    if [ -n "$TOKEN" ]; then
      printf '%s' "$TOKEN" | grep -qE '^[A-Za-z0-9+/=_.-]+$' || fail "That does not look like a tunnel token."
      set_env CLOUDFLARE_TUNNEL_TOKEN "$TOKEN"
      MODE="tunnel"
    else
      MODE="quick"
    fi
  else
    MODE="quick"
  fi
fi

case "$MODE" in
  tunnel) PROFILE="--profile tunnel"; STOP_OTHER="cloudflared-quick" ;;
  quick) PROFILE="--profile quick-tunnel"; STOP_OTHER="cloudflared" ;;
  local) PROFILE=""; STOP_OTHER="cloudflared cloudflared-quick" ;;
esac

# --- 4. Build and start -----------------------------------------------------------
say "Building and starting (the first build takes 10-20 minutes and downloads about 3 GB)..."
# Stop a tunnel left over from another mode.
docker compose --profile tunnel --profile quick-tunnel rm -sf $STOP_OTHER >/dev/null 2>&1 || true
# shellcheck disable=SC2086
docker compose $PROFILE up -d $BUILD

say "Waiting for the server..."
for i in $(seq 1 90); do
  if curl -s -o /dev/null http://localhost:5090/ 2>/dev/null; then break; fi
  [ "$i" = 90 ] && { docker compose logs --tail 40 gateway ocr; fail "The server did not start. See the logs above."; }
  sleep 2
done
echo "Server is up."

ADDRESS="http://localhost:5090 (this PC only)"
if [ "$MODE" = quick ]; then
  for i in $(seq 1 30); do
    URL=$(docker compose --profile quick-tunnel logs cloudflared-quick 2>&1 \
      | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | grep -v '^https://api\.' | tail -1 || true)
    [ -n "$URL" ] && break
    sleep 2
  done
  [ -n "${URL:-}" ] || fail "No trycloudflare.com address yet. Check: docker compose --profile quick-tunnel logs cloudflared-quick"
  ADDRESS="$URL (temporary: changes on every restart)"
elif [ "$MODE" = tunnel ]; then
  sleep 3
  if docker compose --profile tunnel logs cloudflared 2>&1 | grep -qiE "Registered tunnel connection"; then
    ADDRESS="the hostname you set in Cloudflare for this tunnel (service http://gateway:8080)"
  else
    docker compose --profile tunnel logs --tail 20 cloudflared
    fail "The tunnel did not connect. Check the token in .env (CLOUDFLARE_TUNNEL_TOKEN) and the logs above."
  fi
fi

# --- 5. Summary ---------------------------------------------------------------------
say "Done"
echo "Server address for the phones: $ADDRESS"
echo "Access key for the phones:     $(get_env DEVICE_KEY)"
echo "Supervisor key:                in .env (SUPERVISOR_KEY): keep it to supervisors"
echo
echo "Status:   docker compose ps"
echo "Logs:     docker compose logs -f gateway"
echo "Stop:     docker compose --profile tunnel --profile quick-tunnel down   (data is kept)"
