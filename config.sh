#!/usr/bin/env bash
# shellcheck disable=SC2034  # vars/functions here are consumed by new-demo.sh (sourced)
# =============================================================================
# demogenetrix config
# -----------------------------------------------------------------------------
# This is the ONE place to edit when things drift (a base repo moves, a cluster
# id changes, you add a new stack, etc). new-demo.sh sources this file.
#
# Portable to bash 3.2 (macOS system bash): no associative arrays, no mapfile.
# =============================================================================

# --- Local paths -------------------------------------------------------------
# Where sandboxes get created locally. Override with:  SANDBOX_ROOT=/path ./new-demo.sh
SANDBOX_ROOT="${SANDBOX_ROOT:-/Users/bree/Sandbox}"

# --- GitHub ------------------------------------------------------------------
GITHUB_ORG="amazeeio-demos"                       # where demo repos are created
WEBHOOK_URL="https://hooks.lagoon.amazeeio.cloud" # Lagoon build webhook

# --- Lagoon defaults ---------------------------------------------------------
DEFAULT_LAGOON="amazeeio"                # lagoon cli context (see: lagoon config list)
DEFAULT_ORG="aio-sales"                  # organization demos live in
DEFAULT_CLUSTER="126"                    # deploy target id (126=us2, 175=jp1)
DEFAULT_BRANCHES='^(main|dev|feature.*)$'
DEFAULT_PROD_ENV="main"
DEFAULT_PULLREQUESTS="true"

# --- Drupal defaults ---------------------------------------------------------
DEFAULT_DRUPAL_PROFILE="demo_umami"      # install profile for the canonical seed

# --- Deploy target id -> friendly name (display only). Extend as needed. -----
cluster_name() {
  case "$1" in
    126) echo "us2 (AWS US-East, Virginia)" ;;
    175) echo "jp1 (AWS Japan)" ;;
    127) echo "dh1 (AWS Sydney)" ;;
    *)   echo "deploytarget $1" ;;
  esac
}

# --- Stack registry ----------------------------------------------------------
# Canonical base repos come from lagoon-examples (Lagoon-team maintained).
# Known exceptions live in amazeeio-demos. Add a case + list it in SUPPORTED_STACKS.
SUPPORTED_STACKS="drupal node"

stack_base_repo() {
  case "$1" in
    drupal) echo "git@github.com:lagoon-examples/drupal-base.git" ;;
    node)   echo "git@github.com:amazeeio-demos/demo-node-simple.git" ;;
    # --- Not wired up yet, but here are the canonical bases for later: --------
    # wordpress) echo "git@github.com:lagoon-examples/wordpress-base.git" ;;
    # laravel)   echo "git@github.com:lagoon-examples/laravel-example-simple.git" ;;
    # python)    echo "git@github.com:amazeeio-demos/demo-python-simple-flask.git" ;;
    # craft)     echo "git@github.com:amazeeio-demos/demo-craft-simple.git" ;;
    *) echo "" ;;
  esac
}

# Does this stack keep its content in a database (needs seed + sync)?  yes|no
stack_uses_db() {
  case "$1" in
    drupal) echo "yes" ;;
    *)      echo "no" ;;
  esac
}

# The docker-compose service that runs drush/composer for a stack (local build).
stack_cli_service() {
  case "$1" in
    drupal) echo "cli" ;;
    *)      echo "" ;;
  esac
}

# --- Phase 2 .lagoon.yml (Drupal) --------------------------------------------
# Proven structure taken from a finished demo. Enables the config-management
# workflow: sync-from-main for non-main envs + drush cim (config import).
# __PROJECT__ is substituted with the real project name at build time.
# NOTE: runtime $ inside the heredoc is escaped (\$) so it lands literally in
# the file; ${project} IS expanded here.
phase2_lagoon_yml() {
  local project="$1"
  cat <<YML
docker-compose-yaml: docker-compose.yml

project: ${project}

tasks:
  pre-rollout:
    # - run:
    #     name: drush sql-dump
    #     command: mkdir -p /app/web/sites/default/files/private/ && drush sql-dump --ordered-dump --gzip --result-file=/app/web/sites/default/files/private/pre-deploy-dump.sql.gz || true
    #     service: cli
    #     when: LAGOON_ENVIRONMENT_TYPE=="production"

  post-rollout:
    - run:
        name: IF no Drupal installed and we are not main branch, sync from main branch
        command: |
          if tables=\$(drush sqlq 'show tables;') && [ -z "\$tables" ] && [[ "\$LAGOON_GIT_BRANCH" != "main" ]]; then
              drush -y sql-sync @lagoon.${project}-main @self
              drush -y rsync @lagoon.${project}-main:%files @self:%files
              drush -y cr
          fi
        service: cli
        shell: bash
    - run:
        name: drush updb
        command: |
          if [[ \$(drush status --field=Database) == "Connected" ]]; then drush -y updb; fi
        service: cli
        shell: bash
    - run:
        name: drush cim
        command: drush -y cim
        service: cli
        shell: bash
    - run:
        name: drush cr
        command: |
          if [[ \$(drush status --field=Database) == "Connected" ]]; then drush -y cr; fi
        service: cli
        shell: bash

environments:
  main:
    cronjobs:
      - name: drush hourly cron
        schedule: "M * * * *"
        command: drush cron
        service: cli
YML
}
