#!/usr/bin/env bash
# shellcheck disable=SC2329  # stage/run fns are invoked indirectly via "$fn"
# =============================================================================
# demogenetrix v2  —  create a Lagoon demo sandbox, end to end
# -----------------------------------------------------------------------------
# What it does:
#   clone base template -> rename -> create GitHub repo -> push ->
#   create Lagoon project -> wire deploy key + webhook -> add users ->
#   deploy -> (Drupal) seed canonical install + sync down to local +
#   enable config workflow -> print a receipt.
#
# Design principles:
#   * Local tools do the work: git, gh, lagoon, lagoon-sync, docker, pygmy.
#   * gh replaces raw GitHub API calls (no tokens to paste/expire).
#   * Every stage is idempotent — re-run to resume after any hiccup.
#   * bash 3.2 compatible (macOS system bash).
#
# Usage:
#   ./new-demo.sh                 interactive wizard, then build
#   ./new-demo.sh --dry-run       show the plan without changing anything
#   ./new-demo.sh --teardown [P]  delete a sandbox (Lagoon + GitHub + local dir)
#   ./new-demo.sh --no-gum        force plain prompts (no gum)
#   ./new-demo.sh --help
# =============================================================================

set -uo pipefail

# --- Locate + source config --------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.sh
if [ -f "$SCRIPT_DIR/config.sh" ]; then
  . "$SCRIPT_DIR/config.sh"
else
  echo "FATAL: config.sh not found next to new-demo.sh" >&2
  exit 1
fi

# --- Global state (init everything so set -u never bites) --------------------
DRY_RUN=false
NO_GUM="${NO_GUM:-0}"
DO_TEARDOWN=false
TEARDOWN_PROJECT=""
PROJECT=""
STACK=""
LAGOON_CTX="$DEFAULT_LAGOON"
ORG="$DEFAULT_ORG"
CLUSTER="$DEFAULT_CLUSTER"
BRANCHES="$DEFAULT_BRANCHES"
PROD_ENV="$DEFAULT_PROD_ENV"
PULLREQUESTS="$DEFAULT_PULLREQUESTS"
BASE_REPO=""
GIT_URL=""
GIT_URL_HTTPS=""
USES_DB="no"
CLI_SERVICE=""
PROFILE="$DEFAULT_DRUPAL_PROFILE"
DO_LOCAL="yes"
DO_PHASE2="no"
PROJECT_DIR=""
USERS=()
STAGE_NAMES=()
STAGE_STATUS=()
LIVE_ROUTE=""

# --- Colors (only if stdout is a tty) ----------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GRN=""; C_YEL=""
fi

# --- Logging -----------------------------------------------------------------
LOG_DIR="$SANDBOX_ROOT/.demogenetrix-logs"
mkdir -p "$LOG_DIR" 2>/dev/null || true
LOG_FILE="$LOG_DIR/run-$(date +%Y%m%d-%H%M%S).log"
if ! : >"$LOG_FILE" 2>/dev/null; then LOG_FILE="/tmp/demogenetrix-$(date +%s).log"; : >"$LOG_FILE"; fi

hr()     { printf '%s────────────────────────────────────────────────────────%s\n' "$C_DIM" "$C_RESET"; }
header() { printf '\n%s%s%s\n' "$C_BOLD" "$1" "$C_RESET"; }
log()    { printf '  %s\n' "$1"; printf '%s\n' "$1" >>"$LOG_FILE" 2>/dev/null || true; }
dim()    { printf '  %s%s%s\n' "$C_DIM" "$1" "$C_RESET"; }
ok()     { printf '  %s✓ %s%s\n' "$C_GRN" "$1" "$C_RESET"; }
warn()   { printf '  %s! %s%s\n' "$C_YEL" "$1" "$C_RESET" >&2; printf 'WARN: %s\n' "$1" >>"$LOG_FILE" 2>/dev/null || true; }
err()    { printf '  %s✗ %s%s\n' "$C_RED" "$1" "$C_RESET" >&2; printf 'ERR:  %s\n' "$1" >>"$LOG_FILE" 2>/dev/null || true; }
die()    { err "$1"; exit 1; }

# --- Command runner: logs, honors --dry-run, reports failures ----------------
run() {
  # run "Human description" cmd args...
  local desc="$1"; shift
  dim "→ $desc"
  printf '$ %s\n' "$*" >>"$LOG_FILE" 2>/dev/null || true
  if $DRY_RUN; then printf '    %s[dry-run] skipped%s\n' "$C_YEL" "$C_RESET"; return 0; fi
  if "$@" >>"$LOG_FILE" 2>&1; then
    return 0
  else
    local rc=$?
    err "$desc — failed (rc=$rc). Tail of log:"
    tail -n 6 "$LOG_FILE" | sed 's/^/      /' >&2
    return "$rc"
  fi
}

# --- Interactive helpers (gum if present, else plain; prompts -> stderr) ------
have_gum() { [ "$NO_GUM" != "1" ] && command -v gum >/dev/null 2>&1; }

ask() { # ask "Prompt:" "default"  -> value on stdout
  local p="$1" d="${2:-}"
  if have_gum; then
    gum input --prompt "$p " --value "$d"
  else
    if [ -n "$d" ]; then printf '%s [%s] ' "$p" "$d" >&2; else printf '%s ' "$p" >&2; fi
    local v; read -r v || true
    printf '%s' "${v:-$d}"
  fi
}

choose() { # choose "Prompt:" opt1 opt2 ...  -> chosen on stdout
  local p="$1"; shift
  if have_gum; then
    printf '%s\n' "$@" | gum choose --header "$p"
    return
  fi
  local i=1 opt
  for opt in "$@"; do printf '  %d) %s\n' "$i" "$opt" >&2; i=$((i+1)); done
  printf '%s ' "$p" >&2
  local ans; read -r ans || true
  if printf '%s' "$ans" | grep -qE '^[0-9]+$' && [ "$ans" -ge 1 ] && [ "$ans" -le "$#" ]; then
    printf '%s' "${@:$ans:1}"
  else
    printf '%s' "$ans"
  fi
}

confirm() { # confirm "Prompt?"  -> exit status
  local p="$1"
  if have_gum; then
    gum confirm "$p"
  else
    printf '%s [y/N] ' "$p" >&2
    local a; read -r a || true
    case "$a" in [Yy]*) return 0 ;; *) return 1 ;; esac
  fi
}

slugify() { # kebab-case a string
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-' \
    | sed -e 's/--*/-/g' -e 's/^-//' -e 's/-$//'
}

# --- Stage tracking ----------------------------------------------------------
record() { STAGE_NAMES+=("$1"); STAGE_STATUS+=("$2"); }

stage() { # stage "Name" fn   (add "|| finish" at call site for critical stages)
  local name="$1" fn="$2"
  hr
  if $DRY_RUN; then
    printf '%s▸ %s%s  %s[dry-run — would execute]%s\n' "$C_BOLD" "$name" "$C_RESET" "$C_YEL" "$C_RESET"
    record "$name" "dry"; return 0
  fi
  printf '%s▸ %s%s\n' "$C_BOLD" "$name" "$C_RESET"
  if "$fn"; then
    record "$name" "ok"; ok "$name"; return 0
  else
    record "$name" "fail"; err "$name"
    return 1
  fi
}

# =============================================================================
# PREFLIGHT
# =============================================================================
preflight() {
  header "Preflight"
  local miss=0 c
  for c in git gh lagoon docker; do
    if command -v "$c" >/dev/null 2>&1; then dim "$c ✓"; else err "missing required tool: $c"; miss=1; fi
  done
  command -v docker-compose >/dev/null 2>&1 || warn "docker-compose not found (needed for local build)"
  command -v lagoon-sync   >/dev/null 2>&1 || warn "lagoon-sync not found (needed for Drupal sync-down)"
  command -v pygmy         >/dev/null 2>&1 || warn "pygmy not found (needed for local routing)"
  if have_gum; then dim "gum ✓ (pretty prompts)"; else dim "gum not in use (plain prompts)"; fi
  [ "$miss" -eq 0 ] || die "Install the missing tools and re-run."
  if gh auth status >/dev/null 2>&1; then dim "gh authenticated ✓"; else die "gh not authenticated — run: gh auth login"; fi
  if docker info >/dev/null 2>&1; then dim "docker daemon ✓"; else warn "docker daemon not running — start Docker Desktop before a local build"; fi
}

# =============================================================================
# WIZARD
# =============================================================================
run_wizard() {
  header "New Lagoon demo sandbox — tell me about it"

  local client
  client="$(slugify "$(ask 'Client / demo name (e.g. acme):' '')")"
  [ -n "$client" ] || die "A client/demo name is required."

  # shellcheck disable=SC2086  # intentional: split stack list into separate menu options
  STACK="$(choose 'Which stack?' $SUPPORTED_STACKS)"
  [ -n "$STACK" ] || die "A stack is required."
  BASE_REPO="$(stack_base_repo "$STACK")"
  USES_DB="$(stack_uses_db "$STACK")"
  CLI_SERVICE="$(stack_cli_service "$STACK")"
  [ -n "$BASE_REPO" ] || die "No base repo configured for stack '$STACK' (edit config.sh)."

  PROJECT="$(slugify "$(ask 'Project name:' "demo-${client}-${STACK}")")"
  PROJECT_DIR="$SANDBOX_ROOT/$PROJECT"
  GIT_URL="git@github.com:${GITHUB_ORG}/${PROJECT}.git"
  GIT_URL_HTTPS="https://github.com/${GITHUB_ORG}/${PROJECT}"

  local ctxs
  # strip "(default)"/"(current)" decorations the CLI adds to context names
  ctxs="$(lagoon config list --output-json 2>/dev/null | jq -r '.data[]?.name' 2>/dev/null | sed -e 's/([^)]*)//g' -e 's/[[:space:]]*$//')"
  [ -n "$ctxs" ] || ctxs="amazeeio test6"
  # shellcheck disable=SC2086  # intentional: split context list into separate menu options
  LAGOON_CTX="$(choose 'Lagoon instance:' $ctxs)"
  [ -n "$LAGOON_CTX" ] || LAGOON_CTX="$DEFAULT_LAGOON"

  ORG="$(ask 'Organization:' "$DEFAULT_ORG")"
  CLUSTER="$(ask 'Deploy target id (126=us2, 175=jp1):' "$DEFAULT_CLUSTER")"
  BASE_REPO="$(ask 'Base template repo:' "$BASE_REPO")"

  if [ "$USES_DB" = "yes" ]; then
    PROFILE="$(ask 'Drupal install profile:' "$DEFAULT_DRUPAL_PROFILE")"
  fi

  if confirm 'Build the local site now?'; then DO_LOCAL="yes"; else DO_LOCAL="no"; fi

  DO_PHASE2="no"
  if [ "$USES_DB" = "yes" ] && [ "$DO_LOCAL" = "yes" ]; then
    if confirm 'Enable Drupal config workflow (drush cex/cim + sync-from-main)?'; then DO_PHASE2="yes"; fi
  fi

  USERS=()
  if confirm 'Add customer user(s) to the project?'; then
    while true; do
      local e f l r
      e="$(ask '  user email (blank to stop):' '')"
      [ -n "$e" ] || break
      f="$(ask '  first name:' '')"
      l="$(ask '  last name:' '')"
      r="$(ask '  role (owner/maintainer/developer/reporter/guest):' 'owner')"
      USERS+=("${e}|${f}|${l}|${r}")
      confirm '  add another user?' || break
    done
  fi
}

confirm_plan() {
  header "Review"
  printf '  %-18s %s\n' "Project:"     "$PROJECT"
  printf '  %-18s %s\n' "Stack:"       "$STACK"
  printf '  %-18s %s\n' "Base repo:"   "$BASE_REPO"
  printf '  %-18s %s\n' "Local dir:"   "$PROJECT_DIR"
  printf '  %-18s %s\n' "GitHub repo:" "$GITHUB_ORG/$PROJECT"
  printf '  %-18s %s\n' "Lagoon:"      "$LAGOON_CTX"
  printf '  %-18s %s\n' "Organization:" "$ORG"
  printf '  %-18s %s (%s)\n' "Deploy target:" "$CLUSTER" "$(cluster_name "$CLUSTER")"
  printf '  %-18s %s\n' "Branches:"    "$BRANCHES"
  printf '  %-18s %s\n' "Prod env:"    "$PROD_ENV"
  [ "$USES_DB" = "yes" ] && printf '  %-18s %s\n' "Seed profile:" "$PROFILE"
  printf '  %-18s %s\n' "Build local:" "$DO_LOCAL"
  [ "$USES_DB" = "yes" ] && printf '  %-18s %s\n' "Config workflow:" "$DO_PHASE2"
  if [ "${#USERS[@]}" -gt 0 ]; then
    printf '  %-18s %s\n' "Users:" "${#USERS[@]}"
    local u; for u in ${USERS[@]+"${USERS[@]}"}; do printf '      - %s\n' "$u"; done
  fi
  $DRY_RUN && printf '\n  %s[DRY RUN — nothing will be changed]%s\n' "$C_YEL" "$C_RESET"
  echo
  confirm "Proceed?" || die "Aborted by user."
}

# =============================================================================
# STAGES
# =============================================================================

st_scaffold() {
  if [ -d "$PROJECT_DIR/.git" ]; then
    log "Local repo already exists at $PROJECT_DIR — skipping clone"
  else
    run "Cloning $BASE_REPO" git clone "$BASE_REPO" "$PROJECT_DIR" || return 1
  fi
  local search nodash files count
  search="$(basename "$BASE_REPO" .git)"
  nodash="$(printf '%s' "$search" | tr -d '[:space:]-')"
  files="$(cd "$PROJECT_DIR" && grep -rlI -e "$search" -e "$nodash" . \
            --exclude-dir=.git --exclude-dir=vendor --exclude-dir=node_modules 2>/dev/null || true)"
  if [ -n "$files" ]; then
    ( cd "$PROJECT_DIR" && printf '%s\n' "$files" | while IFS= read -r f; do
        [ -n "$f" ] || continue
        LC_ALL=C sed -i '' -e "s/${search}/${PROJECT}/g" -e "s/${nodash}/${PROJECT}/g" "$f" 2>/dev/null || true
      done )
    count="$(printf '%s\n' "$files" | grep -c .)"
    log "Renamed '$search' / '$nodash' → '$PROJECT' across $count file(s)"
  else
    log "No base-name references to rename (already done, or none present)"
  fi
  return 0
}

st_github() {
  local repo="$GITHUB_ORG/$PROJECT"
  # ensure at least one commit
  if ! ( cd "$PROJECT_DIR" && git rev-parse HEAD >/dev/null 2>&1 ); then
    ( cd "$PROJECT_DIR" && git add -A && git commit -m "Project init (demogenetrix)" ) >>"$LOG_FILE" 2>&1 \
      || { err "initial commit failed"; return 1; }
  fi
  # point origin at the new repo
  ( cd "$PROJECT_DIR" && git remote remove origin >/dev/null 2>&1 || true )
  if gh repo view "$repo" >/dev/null 2>&1; then
    log "GitHub repo $repo already exists — reusing"
    ( cd "$PROJECT_DIR" && git remote add origin "$GIT_URL" >/dev/null 2>&1 || true )
  else
    run "Creating private repo $repo" \
      gh repo create "$repo" --private --source "$PROJECT_DIR" --remote origin \
        --description "Lagoon demo sandbox ($STACK) — created by demogenetrix" || return 1
  fi
  ( cd "$PROJECT_DIR" && git branch -M main ) >>"$LOG_FILE" 2>&1 || true
  run "Pushing main to $repo" git -C "$PROJECT_DIR" push -u origin main || return 1
  return 0
}

st_lagoon_project() {
  if lagoon -l "$LAGOON_CTX" list projects --output-json 2>/dev/null \
       | jq -e --arg p "$PROJECT" '.data[]? | select(.projectname==$p or .name==$p)' >/dev/null 2>&1; then
    log "Lagoon project $PROJECT already exists on $LAGOON_CTX — skipping create"
    return 0
  fi
  run "Creating Lagoon project $PROJECT (org $ORG, cluster $CLUSTER)" \
    lagoon -l "$LAGOON_CTX" add project --force \
      -p "$PROJECT" -O "$ORG" \
      -b "$BRANCHES" -g "$GIT_URL" -S "$CLUSTER" \
      -m "$PULLREQUESTS" -E "$PROD_ENV" --owner || return 1
  return 0
}

st_wire() {
  # ---- Deploy key ----
  local raw key blob
  raw="$(lagoon -l "$LAGOON_CTX" get project-key -p "$PROJECT" 2>/dev/null | tr -d '\r')"
  key="$(printf '%s' "$raw" | grep -oE 'ssh-[a-z0-9-]+[[:space:]]+[A-Za-z0-9+/=]+' | head -1)"
  if [ -z "$key" ]; then err "could not read deploy key from lagoon"; return 1; fi
  blob="$(printf '%s' "$key" | awk '{print $2}')"
  if gh api "repos/$GITHUB_ORG/$PROJECT/keys" --jq '.[].key' 2>/dev/null | grep -qF "$blob"; then
    log "Deploy key already present — skipping"
  else
    local kf; kf="$(mktemp)"; printf '%s\n' "$key" >"$kf"
    if run "Adding Lagoon deploy key" gh repo deploy-key add "$kf" -R "$GITHUB_ORG/$PROJECT" -t "Lagoon Deploy Key"; then
      rm -f "$kf"
    else
      rm -f "$kf"; return 1
    fi
  fi
  # ---- Webhook ----
  if gh api "repos/$GITHUB_ORG/$PROJECT/hooks" --jq '.[].config.url' 2>/dev/null | grep -qF "$WEBHOOK_URL"; then
    log "Webhook already present — skipping"
  else
    run "Adding Lagoon webhook (push + pull_request)" \
      gh api "repos/$GITHUB_ORG/$PROJECT/hooks" \
        -f "name=web" -F "active=true" \
        -f "events[]=push" -f "events[]=pull_request" \
        -f "config[url]=$WEBHOOK_URL" -f "config[content_type]=json" || return 1
  fi
  return 0
}

st_users() {
  if [ "${#USERS[@]}" -eq 0 ]; then log "No users to add"; return 0; fi
  local u email first last role rest rc=0
  for u in ${USERS[@]+"${USERS[@]}"}; do
    email="${u%%|*}"; rest="${u#*|}"
    first="${rest%%|*}"; rest="${rest#*|}"
    last="${rest%%|*}"; role="${rest##*|}"
    # create the user (harmless if they already exist)
    lagoon -l "$LAGOON_CTX" add user --force -E "$email" -F "$first" -L "$last" >>"$LOG_FILE" 2>&1 || true
    if run "Adding $email to group project-$PROJECT as $role" \
        lagoon -l "$LAGOON_CTX" add user-group --force -E "$email" -N "project-$PROJECT" -R "$role"; then :; else rc=1; fi
  done
  return "$rc"
}

st_deploy() {
  # Capture the specific build name so we can poll IT (not guess by timestamp).
  # --returndata prints "Result: <colour>lagoon-build-xxxx<colour>", so grep the
  # bare build name out of the prefix + ANSI codes.
  local build
  build="$(lagoon -l "$LAGOON_CTX" deploy branch --force --returndata -p "$PROJECT" -b "$PROD_ENV" 2>>"$LOG_FILE" | grep -oE 'lagoon-build-[a-z0-9]+' | tail -1)"
  if [ -z "$build" ]; then err "deploy trigger failed"; return 1; fi
  log "Triggered build: $build"
  # Drupal must wait for the build to actually finish before seeding (the cli
  # service pod doesn't exist until the deploy completes).
  if [ "$USES_DB" = "yes" ]; then
    wait_for_build "$build" || warn "Build not confirmed complete — seed/sync stages can be re-run once it's green"
  fi
  return 0
}

wait_for_build() {
  # Poll the named build until complete/failed. This is the real readiness
  # signal — 'lagoon ssh -C true' returns 0 even when no cli pod exists.
  local build="$1" i=0 max=100 status   # ~25 min at 15s intervals
  printf '  waiting for %s to complete' "$build"
  while [ "$i" -lt "$max" ]; do
    status="$(lagoon -l "$LAGOON_CTX" list deployments -p "$PROJECT" -e "$PROD_ENV" --output-json 2>/dev/null \
      | jq -r --arg b "$build" '.data[]? | select(.name==$b) | .status' 2>/dev/null | tail -1)"
    case "$status" in
      complete)               printf ' complete\n'; return 0 ;;
      failed|cancelled|error) printf ' %s\n' "$status"; return 1 ;;
    esac
    printf '.'; sleep 15; i=$((i+1))
  done
  printf ' timeout\n'; return 1
}

st_seed() {
  if seed_bootstrapped; then
    log "Drupal already installed on $PROD_ENV — skipping site install (keeps the canonical UUID)"
    return 0
  fi
  run "Installing Drupal ($PROFILE) on $PROD_ENV — establishes the canonical site UUID" \
    lagoon -l "$LAGOON_CTX" ssh -p "$PROJECT" -e "$PROD_ENV" -C "drush si $PROFILE -y" || return 1
  # Verify it actually installed — 'drush si' can print "unknown service cli"
  # and still exit 0 if the env wasn't ready, which would silently no-op.
  if seed_bootstrapped; then
    return 0
  else
    err "seed ran but $PROD_ENV is not bootstrapped (env not ready?). Re-run once the build is complete."
    return 1
  fi
}

seed_bootstrapped() {
  lagoon -l "$LAGOON_CTX" ssh -p "$PROJECT" -e "$PROD_ENV" -C 'drush status --field=bootstrap' 2>/dev/null \
    | tr -d '\r' | grep -qi "Successful"
}

st_local_drupal() {
  run "pygmy up" pygmy up || true
  if ! ( cd "$PROJECT_DIR" && docker-compose up -d --build ) >>"$LOG_FILE" 2>&1; then
    err "docker-compose up failed — see log"; return 1
  fi
  # composer install occasionally fails transiently (a package fails to extract,
  # leaving vendor/autoload.php unbuilt -> every later drush call dies cryptically).
  # Retry a few times, then verify the autoloader before we depend on drush.
  local attempt
  for attempt in 1 2 3; do
    ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" composer install --no-interaction ) >>"$LOG_FILE" 2>&1 && break
    warn "composer install attempt $attempt failed — retrying"
  done
  if ! ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" test -f /app/vendor/autoload.php ) >>"$LOG_FILE" 2>&1; then
    err "composer install did not build vendor/autoload.php (drush can't run). Re-run this command to retry."
    return 1
  fi

  # --- DB: pull prod -> local so local shares prod's site UUID --------------
  # NOTE: lagoon-sync v0.9.0 is broken here (rsync "empty remote host" + panics
  # on --use-ssh-portal), so we dump over the proven `lagoon ssh` path instead.
  # --no-tablespaces avoids the PROCESS-privilege error on the Lagoon DB user.
  local dump; dump="$(mktemp -t dgdump).sql"
  if ! lagoon -l "$LAGOON_CTX" ssh -p "$PROJECT" -e "$PROD_ENV" \
        -C "drush sql:dump --extra-dump=--no-tablespaces" > "$dump" 2>>"$LOG_FILE"; then
    rm -f "$dump"; err "remote DB dump failed (is $PROD_ENV deployed + seeded?)"; return 1
  fi
  if ! grep -q "CREATE TABLE" "$dump"; then
    rm -f "$dump"; err "remote DB dump is empty — $PROD_ENV may not be seeded yet"; return 1
  fi
  if ! ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" drush sql-cli ) < "$dump" >>"$LOG_FILE" 2>&1; then
    rm -f "$dump"; err "local DB import failed — see log"; return 1
  fi
  rm -f "$dump"
  ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" drush cr ) >>"$LOG_FILE" 2>&1 || true

  # --- Files: pull umami images via tar over lagoon ssh (base64 = binary-safe).
  #     IMPORTANT: extract INTO the cli container. Lagoon mounts the files dir as
  #     a named volume, so anything written to the host path is NOT seen by the
  #     running site (images 404). Best-effort; never fails the stage.
  if lagoon -l "$LAGOON_CTX" ssh -p "$PROJECT" -e "$PROD_ENV" \
       -C "cd /app/web/sites/default/files 2>/dev/null && tar cz . 2>/dev/null | base64" 2>>"$LOG_FILE" \
       | base64 -d 2>>"$LOG_FILE" \
       | ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" tar xz -C /app/web/sites/default/files ) >>"$LOG_FILE" 2>&1; then
    log "Pulled prod files into the container's files volume"
    ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" drush cr ) >>"$LOG_FILE" 2>&1 || true
  else
    warn "files pull skipped (non-fatal) — DB/UUID synced; some images may 404 locally"
  fi

  # --- Verify the whole point: local + prod share one UUID ------------------
  local luid ruid
  luid="$( ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" drush cget system.site uuid --format=string ) 2>/dev/null | tr -d '\r' | tail -1)"
  ruid="$(lagoon -l "$LAGOON_CTX" ssh -p "$PROJECT" -e "$PROD_ENV" -C 'drush cget system.site uuid --format=string' 2>/dev/null | tr -d '\r' | tail -1)"
  if [ -n "$luid" ] && [ "$luid" = "$ruid" ]; then
    log "Local <-> prod site UUID match ($luid) — config management ready"
  else
    warn "Local/prod UUID differ (local='$luid' prod='$ruid') — config import may fail"
  fi
  return 0
}

st_local_node() {
  run "pygmy up" pygmy up || true
  if ! ( cd "$PROJECT_DIR" && docker-compose up -d --build ) >>"$LOG_FILE" 2>&1; then
    err "docker-compose up failed — see log"; return 1
  fi
  return 0
}

st_phase2() {
  # Export the canonical config locally (carries the site UUID from prod's install).
  if ! ( cd "$PROJECT_DIR" && docker-compose exec -T "$CLI_SERVICE" drush cex -y ) >>"$LOG_FILE" 2>&1; then
    err "drush cex failed — local site must be up + synced first"; return 1
  fi
  # Swap in the Phase 2 .lagoon.yml (enables cim + sync-from-main).
  phase2_lagoon_yml "$PROJECT" > "$PROJECT_DIR/.lagoon.yml" || { err "could not write .lagoon.yml"; return 1; }
  if ( cd "$PROJECT_DIR" && git add -A && git commit -m "Enable config management + sync-from-main (demo workflow)" ) >>"$LOG_FILE" 2>&1; then
    run "Pushing Phase 2 (config workflow) to main" git -C "$PROJECT_DIR" push origin main || return 1
    run "Redeploy with config import enabled" \
      lagoon -l "$LAGOON_CTX" deploy branch --force -p "$PROJECT" -b "$PROD_ENV" || warn "redeploy trigger failed (push webhook may cover it)"
  else
    log "Nothing new to commit for Phase 2 (already enabled?)"
  fi
  return 0
}

# =============================================================================
# RECEIPT
# =============================================================================
lookup_route() {
  $DRY_RUN && { LIVE_ROUTE=""; return; }
  LIVE_ROUTE="$(lagoon -l "$LAGOON_CTX" get environment -p "$PROJECT" -e "$PROD_ENV" --output-json 2>/dev/null \
    | jq -r '.data[0].route // empty' 2>/dev/null)"
}

dashboard_url() {
  case "$LAGOON_CTX" in
    amazeeio) printf 'https://dashboard.amazeeio.cloud/projects/%s/%s-%s/deployments' "$PROJECT" "$PROJECT" "$PROD_ENV" ;;
    *)        printf '(open the %s Lagoon UI and find project %s)' "$LAGOON_CTX" "$PROJECT" ;;
  esac
}

local_url() { printf 'http://%s.docker.amazee.io' "$PROJECT"; }

# Copy/paste commands that mint a one-time admin login link (no stored secret).
login_local_cmd()  { printf 'cd %s && docker-compose exec cli drush uli' "$PROJECT_DIR"; }
login_lagoon_cmd() { printf 'lagoon -l %s ssh -p %s -e %s -C "drush uli"' "$LAGOON_CTX" "$PROJECT" "$PROD_ENV"; }

demo_cheatsheet() {
  if [ "$STACK" = "drupal" ]; then
    cat <<TXT
  Demo the deploy cascade (config workflow):
    1. Local: enable a module        docker-compose exec cli drush en <module> -y
    2. Export config                 docker-compose exec cli drush cex -y
    3. Commit + push                 git add . && git commit -m "enable <module>" && git push
    4. Watch Lagoon auto-deploy and run drush cim (config imports on prod)
TXT
  else
    cat <<TXT
  Demo the deploy cascade:
    1. Local: edit a file            (e.g. figlet -f defleppard "hello" > src/words.txt)
    2. Commit + push                 git add . && git commit -m "update" && git push
    3. Watch Lagoon auto-deploy the change
TXT
  fi
}

write_receipt_file() {
  [ -d "$PROJECT_DIR" ] || return 0
  $DRY_RUN && return 0
  local f="$PROJECT_DIR/SANDBOX-INFO.md" i
  {
    printf '# Sandbox: %s\n\n' "$PROJECT"
    printf '_Created %s by demogenetrix._\n\n' "$(date '+%Y-%m-%d %H:%M')"
    printf '| Field | Value |\n|---|---|\n'
    printf '| Stack | %s |\n' "$STACK"
    printf '| Lagoon | %s |\n' "$LAGOON_CTX"
    printf '| Organization | %s |\n' "$ORG"
    printf '| Deploy target | %s (%s) |\n' "$CLUSTER" "$(cluster_name "$CLUSTER")"
    printf '| GitHub repo | %s |\n' "$GIT_URL_HTTPS"
    printf '| Lagoon dashboard | %s |\n' "$(dashboard_url)"
    [ -n "$LIVE_ROUTE" ] && printf '| Live URL | %s |\n' "$LIVE_ROUTE"
    printf '| Local URL | %s |\n' "$(local_url)"
    printf '\n## Stages\n\n'
    i=0
    while [ "$i" -lt "${#STAGE_NAMES[@]}" ]; do
      printf -- '- %s: %s\n' "${STAGE_NAMES[$i]}" "${STAGE_STATUS[$i]}"; i=$((i+1))
    done
    if [ "${#USERS[@]}" -gt 0 ]; then
      printf '\n## Users\n\n'
      local u; for u in ${USERS[@]+"${USERS[@]}"}; do printf -- '- %s\n' "$u"; done
    fi
    printf '\n## Run the demo\n\n'
    demo_cheatsheet
    if [ "$STACK" = "drupal" ]; then
      local fence='```'
      printf '\n## Log in\n\n'
      printf 'Mint a one-time admin login link (no password needed) — copy/paste, then click the URL it prints:\n\n'
      printf 'Local:\n\n%ssh\n%s\n%s\n\n' "$fence" "$(login_local_cmd)" "$fence"
      printf 'Lagoon (prod):\n\n%ssh\n%s\n%s\n' "$fence" "$(login_lagoon_cmd)" "$fence"
    fi
    printf '\n_Full log: %s_\n' "$LOG_FILE"
  } > "$f" 2>/dev/null || true
  log "Wrote $f"
}

finish() {
  lookup_route
  write_receipt_file
  header "═══ Sandbox receipt ═══"
  local i any_fail=0
  i=0
  while [ "$i" -lt "${#STAGE_NAMES[@]}" ]; do
    case "${STAGE_STATUS[$i]}" in
      ok)   printf '  %s✓%s %s\n' "$C_GRN" "$C_RESET" "${STAGE_NAMES[$i]}" ;;
      fail) printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "${STAGE_NAMES[$i]}"; any_fail=1 ;;
      dry)  printf '  %s•%s %s (dry-run)\n' "$C_YEL" "$C_RESET" "${STAGE_NAMES[$i]}" ;;
      *)    printf '  - %s (%s)\n' "${STAGE_NAMES[$i]}" "${STAGE_STATUS[$i]}" ;;
    esac
    i=$((i+1))
  done
  echo
  printf '  %sProject%s      %s\n' "$C_BOLD" "$C_RESET" "$PROJECT"
  printf '  %sGitHub%s       %s\n' "$C_BOLD" "$C_RESET" "$GIT_URL_HTTPS"
  printf '  %sDashboard%s    %s\n' "$C_BOLD" "$C_RESET" "$(dashboard_url)"
  [ -n "$LIVE_ROUTE" ] && printf '  %sLive URL%s     %s\n' "$C_BOLD" "$C_RESET" "$LIVE_ROUTE"
  [ "$DO_LOCAL" = "yes" ] && printf '  %sLocal URL%s    %s\n' "$C_BOLD" "$C_RESET" "$(local_url)"
  printf '  %sLog%s          %s\n' "$C_BOLD" "$C_RESET" "$LOG_FILE"
  echo
  demo_cheatsheet
  if [ "$STACK" = "drupal" ]; then
    echo
    printf '  %sLog in (one-time link, no password):%s\n' "$C_BOLD" "$C_RESET"
    printf '    Local:   %s\n' "$(login_local_cmd)"
    printf '    Lagoon:  %s\n' "$(login_lagoon_cmd)"
  fi
  echo
  if $DRY_RUN; then
    dim "Dry run complete — nothing was changed."
  elif [ "$any_fail" -eq 1 ]; then
    warn "Finished with some failures. Fix the cause and re-run — completed stages will skip."
  else
    ok "Done. Local + Lagoon sandbox ready."
  fi
  exit "$any_fail"
}

# =============================================================================
# TEARDOWN  (--teardown [project])
# =============================================================================
run_teardown() {
  local project="$1"
  header "Teardown a sandbox"
  if [ -z "$project" ]; then
    project="$(slugify "$(ask 'Project to tear down:' '')")"
  fi
  [ -n "$project" ] || die "A project name is required."

  local ctxs ctx
  ctxs="$(lagoon config list --output-json 2>/dev/null | jq -r '.data[]?.name' 2>/dev/null | sed -e 's/([^)]*)//g' -e 's/[[:space:]]*$//')"
  [ -n "$ctxs" ] || ctxs="amazeeio test6"
  # shellcheck disable=SC2086  # intentional word-split into menu options
  ctx="$(choose 'Lagoon instance:' $ctxs)"
  [ -n "$ctx" ] || ctx="$DEFAULT_LAGOON"

  local dir="$SANDBOX_ROOT/$project" repo="$GITHUB_ORG/$project"
  printf '\n  Will attempt to DELETE (irreversible):\n'
  printf '    - Lagoon project + all environments:  %s  (on %s)\n' "$project" "$ctx"
  printf '    - GitHub repo:                        %s\n' "$repo"
  printf '    - Local directory:                    %s\n' "$dir"
  echo
  if $DRY_RUN; then dim "[dry-run] nothing will be deleted."; exit 0; fi
  confirm "Tear this down?" || die "Aborted."

  # 1. Local containers
  if [ -d "$dir" ]; then
    run "Stopping local containers" bash -c "cd '$dir' && docker-compose down -v" || true
  fi

  # 2. Lagoon: if the project exists, delete its environments then the project
  if lagoon -l "$ctx" list projects --output-json 2>/dev/null \
       | jq -e --arg p "$project" '.data[]? | select(.projectname==$p or .name==$p)' >/dev/null 2>&1; then
    local envs e
    envs="$(lagoon -l "$ctx" list environments -p "$project" --output-json 2>/dev/null | jq -r '.data[]?.name // empty' 2>/dev/null)"
    for e in $envs; do
      [ -n "$e" ] && [ "$e" != "null" ] || continue
      run "Deleting Lagoon environment $e" lagoon -l "$ctx" delete environment -p "$project" -e "$e" --force || warn "env $e delete issue"
    done
    [ -n "$envs" ] && sleep 5   # environment removal is async
    run "Deleting Lagoon project $project" lagoon -l "$ctx" delete project -p "$project" --force \
      || warn "Project delete failed (envs may still be removing) — re-run --teardown in a few minutes."
  else
    log "No Lagoon project '$project' on $ctx (already gone)"
  fi

  # 3. GitHub repo (needs delete_repo scope)
  if gh repo view "$repo" >/dev/null 2>&1; then
    if gh repo delete "$repo" --yes >>"$LOG_FILE" 2>&1; then
      ok "Deleted GitHub repo $repo"
    else
      warn "Couldn't delete $repo — grant scope once: gh auth refresh -h github.com -s delete_repo  (or delete at https://github.com/$repo/settings)"
    fi
  else
    log "No GitHub repo $repo (already gone)"
  fi

  # 4. Local directory
  if [ -d "$dir" ]; then
    if confirm "Remove local directory $dir?"; then rm -rf "$dir" && ok "Removed $dir"; fi
  fi

  echo
  ok "Teardown complete for $project"
  exit 0
}

# =============================================================================
# MAIN
# =============================================================================
usage() {
  sed -n '4,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=true ;;
      --no-gum)  NO_GUM=1 ;;
      --teardown)
        DO_TEARDOWN=true
        if [ -n "${2:-}" ] && [ "${2#-}" = "$2" ]; then TEARDOWN_PROJECT="$2"; shift; fi
        ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1 (try --help)" ;;
    esac
    shift
  done

  header "demogenetrix v2"
  dim "log: $LOG_FILE"
  preflight
  if $DO_TEARDOWN; then run_teardown "$TEARDOWN_PROJECT"; fi
  run_wizard
  confirm_plan

  # --- Build pipeline (each stage idempotent; criticals abort to receipt) ---
  stage "Scaffold local project"    st_scaffold        || finish
  stage "Create GitHub repo & push" st_github          || finish
  stage "Create Lagoon project"     st_lagoon_project  || finish
  stage "Wire repo <-> Lagoon"      st_wire            || finish
  stage "Add users"                 st_users
  stage "Trigger first deploy"      st_deploy          || finish

  if [ "$USES_DB" = "yes" ]; then
    stage "Seed canonical install"  st_seed
    if [ "$DO_LOCAL" = "yes" ]; then
      stage "Local up + sync down"  st_local_drupal
      [ "$DO_PHASE2" = "yes" ] && stage "Enable config workflow" st_phase2
    fi
  else
    [ "$DO_LOCAL" = "yes" ] && stage "Local up" st_local_node
  fi

  finish
}

main "$@"
