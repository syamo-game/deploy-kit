#!/usr/bin/env bash
# Runs remote/deploy.sh from start to end with a stand-in for docker.
# Run anywhere with bash:  bash tests/test_deploy_flow.sh

set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fails=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

expect_eq() {
  local name="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then
    echo "ok   - $name"
  else
    echo "FAIL - $name"
    printf '       want: %s\n       got:  %s\n' "${want//$'\n'/|}" "${got//$'\n'/|}"
    fails=$((fails + 1))
  fi
}

# Like the real one, the stand-in rejects compose.yml while APP_IMAGE is
# unset and writes the service names one at a time.
mkdir "$tmp/bin"
cat >"$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  info*) echo / ;;
  login*) cat >/dev/null ;;
  compose*" config --services")
    [[ -n "${APP_IMAGE:-}" && -z "${CONFIG_FAILS:-}" ]] || { echo "invalid compose project" >&2; exit 1; }
    [[ "$*" == *"--profile ops"* ]] || SERVICES="${SERVICES/migrate/}"
    for s in $SERVICES; do echo "$s"; sleep 0.02; done ;;
  compose*" ps -q db") [[ -z "${PS_FAILS:-}" ]] || exit 1; echo "${DB_ID-abc}" ;;
  compose*" exec -T db "*) echo dump >>"$CALLS"; [[ -n "${DUMP_EMPTY:-}" ]] || echo data; [[ -z "${DUMP_FAILS:-}" ]] ;;
  compose*" run --rm migrate") echo migrate >>"$CALLS"; [[ -z "${MIGRATE_FAILS:-}" ]] ;;
  compose*" up "*) echo "up ${APP_IMAGE: -4}" >>"$CALLS"; [[ -z "${UP_FAILS:-}" || "$APP_IMAGE" != *bbbb ]] ;;
esac
STUB
chmod +x "$tmp/bin/docker"

R="ghcr.io/example-owner/example-app"
OLD="$R@sha256:$(printf 'a%.0s' {1..64})"
NEW="$R@sha256:$(printf 'b%.0s' {1..64})"
OLD_DUMPS=$'20261101T010000Z-aaaaaaa.dump\n20261102T010000Z-aaaaaaa.dump\n20261103T010000Z-aaaaaaa.dump'

# deploy CASE [VAR=value...]: a fresh app folder with three old dumps.
# Sets status, calls, output and dumps (the old dumps that are left).
deploy() {
  local dir="$tmp/$1/example-app" f
  export CALLS="$tmp/$1/calls"
  shift
  mkdir -p "$dir/.deploy" "$dir/backups"
  : >"$CALLS"
  : >"$dir/compose.yml"
  [[ -n "${FIRST:-}" ]] || echo "$OLD" >"$dir/.deploy/history"
  while IFS= read -r f; do echo old >"$dir/backups/$f"; done <<<"$OLD_DUMPS"
  output="$(printf token | env -u APP_IMAGE PATH="$tmp/bin:$PATH" APPS_ROOT="${dir%/*}" \
    GHCR_USER=ci MIN_FREE_MB=0 SERVICES="db migrate web" "$@" \
    bash "$here/../remote/deploy.sh" example-app "$NEW" 2>&1)"
  status=$?
  calls="$(cat "$CALLS")"
  dumps="$(cd "$dir/backups" && grep -lx old -- *.dump)"
  new_dumps="$(cd "$dir/backups" && grep -lx data -- *.dump | wc -l)"
}

deploy ok
expect_eq "a deploy succeeds" 0 "$status"
expect_eq "it dumps the db, migrates, then starts the new image" $'dump\nmigrate\nup bbbb' "$calls"
expect_eq "it keeps the new dump" 1 "$new_dumps"
expect_eq "it then removes the oldest dump" "${OLD_DUMPS#*$'\n'}" "$dumps"

deploy migrate-fails MIGRATE_FAILS=1
expect_eq "a failed migration fails the deploy" 1 "$status"
expect_eq "it goes back to the previous image" $'dump\nmigrate\nup aaaa' "$calls"
expect_eq "a failed deploy removes no dump" "$OLD_DUMPS" "$dumps"

deploy config-fails CONFIG_FAILS=1
expect_eq "a compose file that does not load stops the deploy" 1 "$status"
expect_eq "nothing is migrated or started then" "" "$calls"

deploy ps-fails PS_FAILS=1
expect_eq "an unknown db state stops the deploy" 1 "$status"
expect_eq "nothing is migrated or started without a dump" "" "$calls"

deploy dump-fails DUMP_FAILS=1
expect_eq "a failed dump stops the deploy" 1 "$status"
expect_eq "nothing is migrated or started after a failed dump" "dump" "$calls"
expect_eq "the broken dump is not kept" 0 "$new_dumps"

deploy dump-empty DUMP_EMPTY=1
expect_eq "an empty dump stops the deploy" "1 dump" "$status $calls"

deploy up-fails UP_FAILS=1
expect_eq "an unhealthy new image goes back to the previous one" "1 dump|migrate|up bbbb|up aaaa" "$status ${calls//$'\n'/|}"
expect_eq "its dumps are all kept" "$OLD_DUMPS" "$dumps"

FIRST=1 deploy up-fails-first UP_FAILS=1
expect_eq "without a previous image there is nothing to go back to" "1 dump|migrate|up bbbb" "$status ${calls//$'\n'/|}"

deploy first DB_ID=
expect_eq "the first deploy, with no db running yet, goes on without a dump" "0 migrate|up bbbb" "$status ${calls//$'\n'/|}"

deploy no-db SERVICES="web"
expect_eq "a service without a db or migrations deploys" "0 up bbbb" "$status $calls"

echo
if ((fails > 0)); then
  echo "$fails test(s) failed"
  printf 'last output:\n%s\n' "$output"
  exit 1
fi
echo "all tests passed"
