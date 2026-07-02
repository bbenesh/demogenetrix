# demogenetrix

Create a Lagoon demo sandbox — local site **and** deployed Lagoon site — from one command.

You answer a few questions, it does the rest: clones a base template, renames it, creates the
GitHub repo, pushes, creates the Lagoon project, wires up the deploy key + webhook, adds users,
deploys, seeds content, brings your local up in sync, and hands you a receipt with every URL.

> **v2 rewrite (2026-07):** replaced the fragile raw-GitHub-API calls with the `gh` CLI (no more
> pasted tokens or webhooks silently losing events), made every step idempotent, added a Drupal
> config-management workflow, multi-Lagoon support, a dry-run mode, and an end-of-run receipt.

---

## Requirements

Local tools (all free / open source):

| Tool | Why | Install |
|------|-----|---------|
| `gh` | GitHub repo, deploy key, webhook | `brew install gh` then `gh auth login` |
| `lagoon` | Lagoon project + deploy | `brew install uselagoon/lagoon/lagoon` |
| `lagoon-sync` *(optional)* | Drupal **files** sync down (DB uses drush directly) | `brew install uselagoon/lagoon-sync/lagoon-sync` |
| `git`, `docker`, `docker-compose`, `pygmy` | clone, build, run local | — |
| `jq` | parse CLI JSON | `brew install jq` |
| `gum` *(optional)* | prettier prompts | `brew install gum` |

Check everything is wired up: `gh auth status` and `lagoon config list` should both work.

---

## Usage

```bash
cd /Users/bree/Sandbox
bash demogenetrix/new-demo.sh            # interactive wizard, then build
bash demogenetrix/new-demo.sh --dry-run  # show the plan, change nothing
bash demogenetrix/new-demo.sh --no-gum   # plain prompts instead of gum
bash demogenetrix/new-demo.sh --help
```

The wizard asks: **client name → stack → project name → Lagoon instance → org → deploy target →
base repo → (Drupal) install profile → build local now? → (Drupal) enable config workflow? → users.**
Then it shows a review screen and waits for you to confirm before doing anything.

---

## What it does (stages)

Every stage is **idempotent** — if something fails halfway (network, GitHub hiccup, etc.), just run
it again and completed stages skip themselves.

1. **Scaffold** — clone the base template into `/Users/bree/Sandbox/<project>` and rename references.
2. **GitHub** — `gh repo create` in `amazeeio-demos`, push `main`.
3. **Lagoon project** — `lagoon add project` (org-aware, right cluster/instance).
4. **Wire** — add the Lagoon deploy key + the build webhook (`push` + `pull_request`) via `gh`.
5. **Users** — add customer users to the `project-<name>` group.
6. **Deploy** — trigger the first build and wait for the environment to be reachable.
7. **Seed** *(Drupal)* — `drush si <profile>` once on `main` → establishes the canonical site UUID.
8. **Local + sync down** *(Drupal)* — `pygmy up`, build, then pull the prod DB down and import it
   locally so both sides share one site UUID (via `drush sql:dump` over `lagoon ssh` — lagoon-sync
   v0.9.0 is broken for DB, so it's used best-effort for files only). (Node: just brings local up.)
9. **Config workflow** *(Drupal, optional)* — `drush cex` the canonical config, swap `.lagoon.yml`
   to the Phase 2 template (enables `drush cim` + sync-from-main), commit, push, redeploy.
10. **Receipt** — prints repo URL, dashboard URL, live URL, local URL, per-stage pass/fail, and a
    demo cheat-sheet; also writes `<project>/SANDBOX-INFO.md`.

### Why the Drupal flow is "seed once, sync down"

Two separate `drush si` runs produce two different site UUIDs, which breaks config management
(`drush cim` rejects a mismatched UUID). So we install **once** on Lagoon `main`, then pull that
DB down to local (via `drush sql:dump` over the proven `lagoon ssh` path). Local and prod share a
UUID, so the config-change demo — enable
a module locally → `drush cex` → commit → push → Lagoon imports it — works end to end.

---

## Configuration

All defaults, the stack→base-repo map, and the Phase 2 `.lagoon.yml` template live in
**`config.sh`**. When a base repo moves or a cluster id changes, edit that one file.

- Base templates default to **`lagoon-examples`** (Lagoon-team maintained). Known exceptions
  (`demo-node-simple`, `demo-python-simple-flask`) come from `amazeeio-demos`.
- Add a stack: add a `case` to `stack_base_repo` / `stack_uses_db` and list it in `SUPPORTED_STACKS`.
- Change the sandbox location: `SANDBOX_ROOT=/some/path bash demogenetrix/new-demo.sh`.

Currently wired stacks: **drupal**, **node**. (WordPress, Laravel, Python, Craft, NextDrupal are
stubbed in `config.sh` for later.)

---

## Logs

Every run writes a full log to `/Users/bree/Sandbox/.demogenetrix-logs/run-<timestamp>.log`.
The receipt points at it. If a stage fails, the tail of the log is printed inline.

---

## Development

```bash
shellcheck -x new-demo.sh config.sh   # lint (0.11+)
bash -n new-demo.sh                    # syntax check
```

Written for bash 3.2 (macOS system bash): no associative arrays, no `mapfile`, no `${x^^}`.
