# Sure for Cloud in a Bottle

This repo is [Sure](https://github.com/we-promise/sure) (the community fork of Maybe Finance, AGPL-3.0) packaged as a
[Cloud in a Bottle](https://github.com/cloud-in-a-bottle/cloud-in-a-bottle) app. Everything outside the paths listed in
[`layer.txt`](layer.txt) is upstream Sure, byte for byte, at the release named in the latest "Merge upstream Sure"
commit. The top-level `README.md` is upstream's.

## What the packaging adds

| Path | What |
|---|---|
| `cloudinabottle.toml` | the app manifest: builds `bottle/Dockerfile`, health check `/up`, 2 GB RAM, persistent and temp data dirs |
| `bottle/Dockerfile` | upstream's build stages, plus a Postgres server, Redis and tini in the runtime image |
| `bottle/start.sh` | supervisor: Postgres (unix socket only), Redis (loopback), Puma on :8080 via upstream's `bin/docker-entrypoint`, then Sidekiq |
| `app/controllers/concerns/bottle_owner_sso.rb`, `config/initializers/bottle.rb` | owner sign-in (below); inert unless `BOTTLE_OWNER_SSO=true`, which only `bottle/Dockerfile` sets |
| `tests/`, `pyproject.toml`, `uv.lock` | integration tests through the real router, using the Cloud in a Bottle test harness |
| `.github/workflows/bottle-ci.yml` | runs those tests; disables upstream's workflows in this repo |
| `bottle/sync-upstream.sh`, `bottle/layer.txt`, `bottle/removed.txt` | upstream sync (below); `removed.txt` lists the few upstream files we delete (`.github/dependabot.yml`) |

### Data

- `$BOTTLE_APP_DATA_DIR/postgres`: the Postgres cluster.
- `$BOTTLE_APP_DATA_DIR/storage`: Active Storage uploads (Sure's `local` service; `/rails/storage` is a symlink to it).
- `$BOTTLE_APP_DATA_DIR/secret_key_base`: generated on first boot. Sure derives its Active Record encryption keys from
  it, so it is as important as the database: lose it and encrypted columns can't be read.
- `$BOTTLE_APP_TEMP_DIR/redis`: Sidekiq queues and the cache. Recreatable.

The Postgres major version is fixed by `PG_MAJOR` in `bottle/Dockerfile`. `start.sh` refuses to start a cluster made
by another major version. To move to a new one: `pg_dumpall` with the old image, clear `postgres/`, deploy the new
image, restore.

### Auth

The router gates the whole app to the instance owner (there are no `public_paths`), and stamps their requests with
`X-OpenHost-Is-Owner: true`, which it strips from client requests. When that header is present and the browser has no
Sure session, `BottleOwnerSso` signs the owner in as the oldest active super admin. On first visit it creates that user
(email `<owner username>@<zone domain>`, no local password, like Sure's own SSO-provisioned users) and their family, and
Sure's onboarding takes over. Signing out of Sure just signs you straight back in.

The router's owner cookie and Sure's login cookie are both named `session_token` (on the zone domain and the app
subdomain respectively), and the router would read Sure's. `config/initializers/bottle.rb` therefore renames Sure's
cookie to `sure_session_token` on the wire, with a Rack middleware in front of everything else.

Users added inside Sure (family members via invitations) can't reach the app, since the router only lets the owner
through. Neither can the Sure mobile app or desktop app, or API clients, for the same reason. Opening them up means
adding `public_paths` (eg `/api/`, `/oauth/`, `/sessions/`, `/assets/`), which exposes Sure's own sign-in and API to the
internet, so think it through and test it before doing so.

## Development

```bash
uv sync                                         # test dependencies
podman build -f bottle/Dockerfile -t sure .     # just the image
uv run pytest                                   # build + deploy through the real router + test (needs podman)
```

When running the harness inside the Claude workbench, unset the workbench's own `OPENHOST_*`/`BOTTLE_*` variables
first (see `~/.claude/CLAUDE.md`).

## Syncing with upstream

Upstream cuts each release on its own `vX-release-branch`, so we track **release tags**, not upstream `main`. Pick the
newest stable release (not a pre-release) that is at least 7 days old, then:

```bash
git checkout -b sync-upstream-<tag> main
bottle/sync-upstream.sh <tag>
git push -u origin HEAD && gh pr create --fill
```

The script makes one merge commit whose tree is exactly upstream's tag plus our layer (minus `removed.txt`), so there are never conflicts to
resolve. It also bumps the minor app version and syncs `RUBY_VERSION` in `bottle/Dockerfile`, and lists upstream
changes to files our packaging mirrors or depends on (`Dockerfile`, `bin/docker-entrypoint`, the database, Puma,
Sidekiq and auth code). Check those diffs against `bottle/Dockerfile`, `bottle/start.sh` and `BottleOwnerSso`, and bump
the major version instead if an install can't take the update unattended.

Merge the PR with a **merge commit**. Squash and rebase merges are turned off in this repo because they would drop
upstream's ancestry.

Rules that keep this working:

- Packaging changes only **add** files, and every added path goes in `layer.txt`. An edit to an upstream file would be
  silently reverted by the next sync, and an unlisted file would be deleted.
- If upstream ever adds a file at one of our paths, the script stops; move ours.
