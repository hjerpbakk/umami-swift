#!/bin/bash
# Only synthetic data and a new loopback endpoint. No external website credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
site=$(uuidgen | tr '[:upper:]' '[:lower:]')
network="umami-test-$site"
db="$network-db"
app="$network-app"
docker network create "$network" >/dev/null
cleanup() {
    docker rm -fv "$app" "$db" >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null
}
trap cleanup EXIT
# Generate disposable credentials in memory. Docker receives names only.
export POSTGRES_PASSWORD="$(openssl rand -hex 32)"
export APP_SECRET="$(openssl rand -hex 32)"
export TWO_FACTOR_ENCRYPTION_KEY="$(openssl rand -hex 32)"
export DATABASE_URL="postgresql://postgres:$POSTGRES_PASSWORD@database:5432/umami"
docker run -d --name "$db" --network "$network" --network-alias database \
    -e POSTGRES_PASSWORD -e POSTGRES_DB=umami postgres:18-alpine@sha256:160c9d77c84f677c94b26bd4756374f9e5a482a2d225b727776e4d8ad864bf58 >/dev/null
for i in {1..60}; do
    if docker exec "$db" pg_isready -h 127.0.0.1 -U postgres >/dev/null; then break; fi
    sleep 1
done
docker exec "$db" pg_isready -h 127.0.0.1 -U postgres >/dev/null
docker run -d --name "$app" --network "$network" -p 127.0.0.1::3000/tcp \
    -e DATABASE_URL -e APP_SECRET -e TWO_FACTOR_ENCRYPTION_KEY -e DISABLE_TELEMETRY=1 \
    ghcr.io/umami-software/umami:3.5.1@sha256:3a7d6bc4a873db874c0674fd38cddb2507d416dc7beccacd19e2d196d02222a0 >/dev/null
port=$(docker port "$app" 3000/tcp | awk -F: '/^127[.]0[.]0[.]1:/ {print $NF}')
test -n "$port"
for i in {1..60}; do
    if curl --max-time 3 --noproxy '*' -fs "http://127.0.0.1:$port/api/heartbeat" >/dev/null; then break; fi
    sleep 1
done
curl --max-time 3 --noproxy '*' -fsS "http://127.0.0.1:$port/api/heartbeat" >/dev/null
sql() { docker exec "$db" psql -U postgres -d umami -Atq -v ON_ERROR_STOP=1 -c "$1"; }
sql "INSERT INTO website (website_id, name, domain, user_id)
     SELECT '$site', 'Fixture', 'app.test', user_id FROM \"user\" LIMIT 1"
UMAMI_TEST_PORT="$port" UMAMI_TEST_SITE="$site" swift test --filter LocalIngestionTests
actual=$(sql "SELECT count(*), count(DISTINCT session_id),
    count(*) FILTER (WHERE event_name IS NULL AND url_path='/fixture'),
    count(*) FILTER (WHERE event_name='first'), count(*) FILTER (WHERE event_name='second')
    FROM website_event WHERE website_id='$site'")
echo "events|sessions|pageviews|first|second = $actual"
test "$actual" = '3|1|1|1|1'
