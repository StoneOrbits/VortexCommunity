#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PG_CONTAINER="vortex-postgres"
PG_VOLUME="vortex-postgres-data"
WIKI_DIR="$SCRIPT_DIR/lightshow.lol/VortexEngineDocs"
WIKI_IMAGE="vortex-docs"
WIKI_CONTAINER="vortex-docs-local"

cleanup() {
  echo "Shutting down lightshow.lol dev server..."
  kill "$LIGHTSHOW_PID" 2>/dev/null || true
  wait "$LIGHTSHOW_PID" 2>/dev/null || true
  echo "Shutting down wiki..."
  docker rm -f "$WIKI_CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Start PostgreSQL via Docker
if ! docker ps --format '{{.Names}}' | grep -q "^${PG_CONTAINER}$"; then
  # If the container was stopped (e.g. reboot), just start it back up
  if docker ps -a --format '{{.Names}}' | grep -q "^${PG_CONTAINER}$"; then
    echo "Starting existing PostgreSQL container..."
    docker start "$PG_CONTAINER"
  else
    echo "Creating PostgreSQL container with persistent volume..."
    docker run -d --name "$PG_CONTAINER" -p 5432:5432 \
      -v "$PG_VOLUME":/var/lib/postgresql/data \
      -e POSTGRES_PASSWORD=vortex \
      -e POSTGRES_DB=vortexcommunity \
      postgres:14
  fi
  echo "Waiting for PostgreSQL to be ready..."
  until docker exec "$PG_CONTAINER" pg_isready -U postgres 2>/dev/null; do
    sleep 1
  done
  echo "PostgreSQL is ready."
else
  echo "PostgreSQL container already running."
fi

echo "Running database migrations..."
bash "$SCRIPT_DIR/scripts/db-migrate.sh"

# Seed from dump if database is empty
DUMP_FILE="$SCRIPT_DIR/vortexcommunity.dump"
if [ -f "$DUMP_FILE" ]; then
  USER_COUNT=$(docker exec "$PG_CONTAINER" psql -U postgres -d vortexcommunity -t -A -c "SELECT COUNT(*) FROM users;" 2>/dev/null || echo "0")
  if [ "$USER_COUNT" = "0" ]; then
    echo "Database is empty — restoring from $DUMP_FILE..."
    cat "$DUMP_FILE" | docker exec -i "$PG_CONTAINER" pg_restore -U postgres -d vortexcommunity --clean --no-owner --no-acl 2>/dev/null || \
    cat "$DUMP_FILE" | docker exec -i "$PG_CONTAINER" psql -U postgres -d vortexcommunity 2>/dev/null || true
    echo "Database restored."
  else
    echo "Database already has data ($USER_COUNT users) — skipping restore."
  fi
else
  echo "No dump file found at $DUMP_FILE — skipping seed."
fi

echo "Starting lightshow.lol dev server on http://localhost:8000..."
(cd lightshow.lol && python -m http.server) &
LIGHTSHOW_PID=$!
sleep 1

# Start the wiki (Jekyll in Docker) on port 4000
if [ -d "$WIKI_DIR/docs" ]; then
  if ! docker image inspect "$WIKI_IMAGE" >/dev/null 2>&1; then
    echo "Building wiki Docker image ($WIKI_IMAGE)..."
    docker build -t "$WIKI_IMAGE" "$WIKI_DIR"
  fi
  docker rm -f "$WIKI_CONTAINER" >/dev/null 2>&1 || true
  echo "Starting wiki on http://127.0.0.1:4000/wiki/ (logs: docker logs -f $WIKI_CONTAINER)..."
  # Built with baseurl /wiki to match production (lightshow.lol/wiki)
  docker run -d --name "$WIKI_CONTAINER" -p 4000:4000 -p 35729:35729 \
    -v "$WIKI_DIR/docs:/srv/jekyll" "$WIKI_IMAGE" \
    bundle exec jekyll serve --host 0.0.0.0 --livereload --baseurl /wiki >/dev/null
  # Jekyll takes ~10s+ to build; wait so the wiki is up before the sites are
  echo "Waiting for wiki to finish building..."
  for _ in $(seq 1 120); do
    if curl -s -o /dev/null -f http://127.0.0.1:4000/wiki/; then
      echo "Wiki is ready at http://127.0.0.1:4000/wiki/ (also served by Express at http://localhost:3000/wiki/)"
      break
    fi
    if ! docker ps --format '{{.Names}}' | grep -q "^${WIKI_CONTAINER}$"; then
      echo "Wiki container exited unexpectedly:"
      docker logs "$WIKI_CONTAINER" 2>&1 | tail -30
      break
    fi
    sleep 1
  done
else
  echo "No wiki found at $WIKI_DIR — skipping."
fi

# bundle the css
bash ./scripts/bundle_css.sh

# Point Express at the locally built wiki and link to the local wiki server
export WIKI_DIR="$WIKI_DIR/docs/_site"
export WIKI_URL="http://127.0.0.1:4000/wiki"

echo "Starting Vortex Community server on http://localhost:3000 (community at /community)..."
npm start
