#!/usr/bin/env bash
# The steps of deploy.yml that are the same in every repository. An app has a copy of this file as
# .github/deploy-steps.sh. Settings come from environment variables. An app on Cloudflare Pages sets
# PAGES_PROJECT, and any other one sets WORKER. For Pages a version is a deployment of the project.
#
#   check     refuses inputs that are not in their own form, a commit that is not on main, and a run
#             for which LIVE is no longer the live version
#   pending   prints the migrations the database has not run, and writes count= for the workflow. It
#             also names those that the database has run and this commit lacks
#   fits      refuses a COMMIT that lacks a migration the database has run
#   rollback  gives the version VERSION all traffic, or makes the Pages deployment VERSION live again
set -uo pipefail

die() { printf '%s\n' "$*" >&2; exit 1; }

# need NAME...: stops unless each of these variables has a value.
need() {
  local name
  for name in "$@"; do
    [ -n "${!name:-}" ] || die "$name is not set"
  done
}

# What every request to Cloudflare uses.
CREDENTIALS=(CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_TOKEN)

check() {
  [[ "$ACTION" =~ ^(deploy|rollback)$ ]] || die "ACTION is not deploy or rollback: $ACTION"
  [[ "$ENVIRONMENT" =~ ^(dev|prod)$ ]] || die "ENVIRONMENT is not dev or prod: $ENVIRONMENT"
  # The server finds its run by REQUEST. A merge, or a person on the Actions page, gives none.
  [[ "$REQUEST" =~ ^([0-9a-f]{16})?$ ]] || die "REQUEST is not 16 hexadecimal characters: $REQUEST"
  # Only the server gives LIVE.
  [[ "${LIVE:-}" =~ ^([0-9a-f-]{36})?$ ]] || die "LIVE is not a version id: $LIVE"
  if [ "$ACTION" = rollback ]; then
    [[ "$VERSION" =~ ^[0-9a-f-]{36}$ ]] || die "VERSION is not a version id: $VERSION"
  else
    [ -z "$VERSION" ] || die "VERSION is only for a rollback: $VERSION"
  fi
  # Only the migration check needs the commit of a rollback.
  if [ "$ACTION" = deploy ] || [ -n "$COMMIT" ] || [ "$IGNORE_MIGRATIONS" != true ]; then
    [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "COMMIT is not a full commit: $COMMIT"
    # Only what main itself pointed to: nobody reviewed or tested a commit from inside a merged branch.
    # grep counts, because one that stops at the first match ends git with an error.
    [ "$(git rev-list --first-parent origin/main | grep -cxF -- "$COMMIT")" = 1 ] || die "COMMIT is not on main: $COMMIT"
  fi
  [ -z "${LIVE:-}" ] || still_live
}

# still_live: stops unless LIVE is still the live version. A run can wait for another one, so what the
# server saw can be old. Of a split deployment the larger part counts, as on the server. After a
# rollback of a Pages project the canonical deployment is live, and not the newest one.
still_live() {
  local answer version path live
  if [ -n "${PAGES_PROJECT:-}" ]; then
    path="pages/projects/$PAGES_PROJECT" live='.result.canonical_deployment.id'
  else
    need WORKER
    path="workers/scripts/$WORKER/deployments" live='.result.deployments[0].versions | sort_by(-.percentage)[0].version_id'
  fi
  need "${CREDENTIALS[@]}"
  answer="$(cloudflare "$path")" || die "could not reach Cloudflare"
  succeeded "$answer" || refused "$answer" "to say what is live"
  version="$(jq -r "$live // empty" <<< "$answer" 2> /dev/null)"
  [ -n "$version" ] || die "Cloudflare's answer does not say what is live"
  [ "$version" = "$LIVE" ] || die "$version is live now, and not $LIVE as when this run was asked for, so nothing was changed"
}

# cloudflare PATH [JSON]: asks for something under the account, or posts JSON there. An empty JSON
# posts without a body. Prints the answer, also one that refuses. The token reaches curl through a file
# descriptor, so it is never in an argument list.
cloudflare() {
  local body=()
  [ $# -lt 2 ] || body=(-X POST)
  [ -z "${2:-}" ] || body=(-H 'Content-Type: application/json' --data-binary "$2")
  curl -sS --max-time 30 \
    -H @<(printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN") \
    "${body[@]}" \
    "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/$1"
}

# says ANSWER FILTER: whether the filter gives true. It compares the output, because `jq -e` of some
# versions succeeds on an empty answer.
says() { [ "$(jq -r "$2" <<< "$1" 2> /dev/null)" = true ]; }
succeeded() { says "$1" '.success == true'; }

# refused ANSWER WHAT: stops with Cloudflare's reasons.
refused() {
  local reason
  reason="$(jq -r '[.errors[]?.message] | join("; ")' <<< "$1" 2> /dev/null)"
  die "Cloudflare refused $2: ${reason:-it gave no reason}"
}

# applied: prints the names of the migrations the database has run.
applied() {
  local answer
  answer="$(cloudflare "d1/database/$D1_DATABASE_ID/query" '{"sql":"SELECT name FROM d1_migrations"}')" ||
    die "could not reach Cloudflare"
  if succeeded "$answer"; then
    jq -r '.result[0].results[].name' <<< "$answer" || die "cannot read Cloudflare's answer"
  # A database that never ran a migration has no table of them.
  elif ! says "$answer" 'any(.errors[]?; .message | contains("no such table: d1_migrations"))'; then
    refused "$answer" "the query"
  fi
}

pending() {
  local ran file name count=0 lacking=()
  need MIGRATIONS_DIR D1_DATABASE_ID GITHUB_OUTPUT "${CREDENTIALS[@]}"
  # None found means a wrong directory or a nested layout, and would pass as nothing pending.
  compgen -G "$MIGRATIONS_DIR/*.sql" > /dev/null || die "there is no .sql file in $MIGRATIONS_DIR"
  ran="$(applied)" || exit 1
  for file in "$MIGRATIONS_DIR"/*.sql; do
    name="${file##*/}"
    ! grep -qxF -- "$name" <<< "$ran" || continue
    printf '%s\n' "$name"
    count=$((count + 1))
  done
  # Deploying an older commit on purpose is allowed. Migrate does not undo anything.
  while IFS= read -r name; do
    [ -z "$name" ] || [ -e "$MIGRATIONS_DIR/$name" ] || lacking+=("$name")
  done <<< "$ran"
  [ ${#lacking[@]} -eq 0 ] ||
    echo "This code is older than the database, which has run migrations that it lacks: ${lacking[*]}"
  echo "count=$count" >> "$GITHUB_OUTPUT"
}

fits() {
  local ran files name missing=()
  need COMMIT MIGRATIONS_DIR D1_DATABASE_ID "${CREDENTIALS[@]}"
  files="$(git ls-tree --name-only "$COMMIT" "$MIGRATIONS_DIR/")" || die "cannot list the migrations of $COMMIT"
  grep -q '\.sql$' <<< "$files" || die "there is no .sql file in $MIGRATIONS_DIR of $COMMIT"
  ran="$(applied)" || exit 1
  while IFS= read -r name; do
    [ -z "$name" ] || grep -qxF -- "$MIGRATIONS_DIR/$name" <<< "$files" || missing+=("$name")
  done <<< "$ran"
  [ ${#missing[@]} -eq 0 ] || die "the database has run migrations that $COMMIT lacks: ${missing[*]}"
}

rollback() {
  local json='' answer path
  [ -n "${PAGES_PROJECT:-}" ] || need WORKER
  need VERSION "${CREDENTIALS[@]}"
  if [ -n "${PAGES_PROJECT:-}" ]; then path="pages/projects/$PAGES_PROJECT/deployments/$VERSION/rollback"
  else
    path="workers/scripts/$WORKER/deployments"
    json="$(jq -nc --arg version "$VERSION" \
      '{strategy: "percentage", versions: [{version_id: $version, percentage: 100}]}')" || exit 1
  fi
  answer="$(cloudflare "$path" "$json")" || die "could not reach Cloudflare"
  succeeded "$answer" || refused "$answer" "the rollback"
}

case "${1:-}" in
  check | pending | fits | rollback) "$1" ;;
  *) die "usage: deploy-steps.sh check|pending|fits|rollback" ;;
esac
