#!/usr/bin/env bash
# Checks the backup of remote/deploy.sh with real Docker and PostgreSQL, using
# examples/compose.yml. CI runs it; it needs Docker and a free project name.
# There is no real app image, so registry, migrate and "up" are stand-ins.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export APP=deploy-kit-ci
REAL_DOCKER="$(command -v docker)"
export REAL_DOCKER
tmp="$(mktemp -d)"
dir="$tmp/$APP"
image="ghcr.io/example-owner/example-app@sha256:$(printf 'b%.0s' {1..64})"

db_compose() { (cd "$dir" && APP_IMAGE="$image" docker compose -p "$APP" -f compose.yml "$@"); }

mkdir -p "$dir" "$tmp/bin"
cp "$here/../examples/compose.yml" "$dir/compose.yml"
printf 'POSTGRES_USER=app\nPOSTGRES_PASSWORD=ci-only\nPOSTGRES_DB=app_db\n' >"$dir/.env"
trap 'db_compose down -v >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

cat >"$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  login*) cat >/dev/null ;;
  pull* | logout* | image*) ;;
  compose*" run --rm migrate") echo "stand-in: migrate" ;;
  compose*" up "*) echo "stand-in: up" ;;
  *) exec "$REAL_DOCKER" "$@" ;;
esac
STUB
chmod +x "$tmp/bin/docker"

db_compose up -d --wait db
db_compose exec -T db psql -U app -d app_db -c 'CREATE TABLE backup_marker (id int)'

printf token | env -u APP_IMAGE PATH="$tmp/bin:$PATH" APPS_ROOT="$tmp" GHCR_USER=ci \
  bash "$here/../remote/deploy.sh" "$APP" "$image" | tee "$tmp/log"

grep -q 'stand-in: migrate' "$tmp/log" || { echo "FAIL - migrate did not run" >&2; exit 1; }
dumps=("$dir"/backups/*.dump)
db_compose exec -T db pg_restore -l <"${dumps[0]}" >"$tmp/list"
grep -q backup_marker "$tmp/list" || { echo "FAIL - the dump has no backup_marker table" >&2; exit 1; }
echo "ok   - the dump of examples/compose.yml can be read and holds the table"
