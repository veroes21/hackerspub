Hackers' Pub
============

> [!NOTE]
> Hackers' Pub is currently heavily under development, and it is invite-only.
> If you want to sign up, check the
> [invitation tree] to find someone you know who
> can invite you.

Hackers' Pub is an ActivityPub-enabled social network for hackers.
You can think of it as a federated version of DEV Community (또는 연합판
velog, または連合できるQiita) with a Mastodon-like timeline.

It focuses on the following features:[^1]

 -  Federated via ActivityPub: You can follow and interact with users on other
    servers that support ActivityPub, such as Mastodon, Misskey, and Akkoma.

 -  Markdown with extensions: You can write posts and comments in Markdown with
    extensions, such as tables, footnotes, callouts, diagrams, math, and more.

 -  Powerful code blocks: You can write code blocks with syntax highlighting,
    highlighting lines, focusing lines, diff highlighting, and more.

 -  Multilingual: You can write posts in many languages, not just English.
    You don't speak Chinese or Spanish? No problem! Hackers' Pub supports
    automatic translation of posts and comments.

 -  Algorithmic timeline: You can see posts from users you follow in a
    timeline. The timeline is sorted by the relevance of the posts by default,
    but you can change the sorting order to the latest if you want.

Hackers' Pub is open source.  The source code is available under the AGPL-3.0.

[^1]: Of course, these features are not implemented yet. This is just a plan.

[invitation tree]: https://hackers.pub/tree


Development
-----------

See [Application architecture](ARCHITECTURE.md) for the package dependency
direction and composition rules, [Contribution guide](CONTRIBUTING.md) for
setting up a local environment, and [Deployment](DEPLOYMENT.md) for the roles,
cutover, and rollback procedure.


Altare single-container image (fork)
====================================

This public fork of [hackers-pub/hackerspub](https://github.com/hackers-pub/hackerspub)
(AGPL-3.0) adds one Docker image for
[Altare](https://altare.io/): one always-on container, one exposed port
(`8001`), and a managed PostgreSQL 17 database. The image is published as
`ghcr.io/veroes21/hackerspub:latest` (`linux/amd64` only).

### How this fork differs from upstream

Upstream files changed:

 -  `Dockerfile`: the runtime stage adds Redis 8 (binaries copied from
    `docker.io/library/redis:8-trixie`), Caddy 2.10 (binary copied from
    `docker.io/library/caddy:2.10-alpine`), `docker-entrypoint.sh`, and
    `Caddyfile.altare`. It exposes port `8001`, declares `VOLUME /data`, and
    uses the entrypoint as `ENTRYPOINT`. The builder stages and the build
    commands are unchanged. `ffmpeg` is still installed for media.
 -  `README.md`: this section.

New files:

 -  `docker-entrypoint.sh`: runs migrations, Redis, the ledger, the four
    roles, and Caddy in one container. No secrets are in the image.
 -  `Caddyfile.altare`: path routing for the single origin (below).
 -  `.github/workflows/altare.yml`: builds and pushes
    `ghcr.io/veroes21/hackerspub:latest` on each push to `main`.
    Upstream `.github/workflows/main.yml` is not changed.
 -  `.github/workflows/sync-upstream.yml`: daily sync with upstream (below).

All other files are from upstream. To update, merge
`hackers-pub/hackerspub` `main` into this fork and keep the files above.

Because the image is a modified AGPL-3.0 work, this public fork is the source
of the image. The image labels record the source repository and commit.

### One origin, path routing

All federation and web traffic for the instance uses one origin (one domain).
Caddy listens on `0.0.0.0:8001` and routes in this order (the same order as
upstream `Caddyfile.dev` and `DEPLOYMENT.md`):

| Path | Goes to |
| ---- | ------- |
| `/health` | Caddy returns 404 (internal) |
| exact `/.well-known/assetlinks.json`, exact `/.well-known/apple-app-site-association` | interactive API (`:8080`) |
| `/.well-known/*`, `/ap/*`, `/nodeinfo/*` | protocol HTTP (`:8081`): WebFinger, host-meta, NodeInfo, actors, inbox, outbox, ActivityPub objects |
| `/graphql`, `/graphql/*`, exact `/medium-uploads`, `/medium-uploads/*`, `/media/*` | interactive API (`:8080`) |
| everything else | web UI (`:3000`) |

The exact association files must come before `/.well-known/*`. The proxy has
no TLS of its own: Altare terminates TLS in front of port 8001. Caddy sends
`X-Forwarded-For` and `X-Forwarded-Proto: https` upstream, and the image runs
with `BEHIND_PROXY=true`.

### What the entrypoint does

On every start, in this order, with one log line per role:

 1.  `mise run migrate` (database migrations). A failure stops the container.
     `migrate:media` is not run; it is only for installs upgraded from the old
     Fresh application with file media.
 2.  Starts Redis 8 on `127.0.0.1:6379` (AOF in `/data/redis`, no eviction).
 3.  Creates the anonymous-read admission ledger in Redis when that hash is
     missing (the API refuses to start without it; see `DEPLOYMENT.md`).
 4.  Starts the worker `prod:graphql-worker` (one copy, no port).
 5.  Starts the interactive GraphQL API `prod:graphql` (`HTTP_ROLE=interactive`,
     `:8080`).
 6.  Starts the protocol HTTP role `prod:protocol` (`:8081`).
 7.  Starts the web UI `prod:web-next` (`:3000`).
 8.  Starts Caddy on `:8001`.

If any role exits, the entrypoint stops all other roles and exits non-zero, so
the container stops as a whole. On `SIGTERM` it stops the roles in reverse
order (proxy, web, protocol, API, worker) and stops Redis last.

The image sets these values itself: `KV_URL=redis://127.0.0.1:6379/0`,
`API_URL=http://127.0.0.1:8080/graphql`, `HTTP_HOST=0.0.0.0`,
`MISE_NO_ENV=1`, `BEHIND_PROXY=true` (default), `DRIVE_DISK=s3` (default),
`MODE=production` (default). Do not set `KV_URL` or `API_URL` on Altare; the
entrypoint overwrites them.

### Environment variables to set on Altare

Required:

| Name | Value |
| ---- | ----- |
| `ORIGIN` | Public URL, for example `https://pub.example.com` (no trailing slash) |
| `SECRET_KEY` | Random secret: `openssl rand -hex 32` |
| `INSTANCE_ACTOR_KEY` | JWK RSA private key from `mise run keygen` (one line) |
| `DATABASE_URL` | Managed PostgreSQL URL from Altare |
| `EMAIL_FROM` | Sender address, for example `noreply@example.com` |
| `MAILEROO_KEY` | Maileroo sending key for that domain. Required in production. |

S3 driver (Cloudflare R2). `DRIVE_DISK=s3` is the default:

| Name | Value |
| ---- | ----- |
| `AWS_ACCESS_KEY_ID` | R2 access key ID |
| `AWS_SECRET_ACCESS_KEY` | R2 secret access key |
| `AWS_REGION` | `auto` |
| `S3_BUCKET` | R2 bucket name |
| `S3_ENDPOINT` | `https://<ACCOUNT_ID>.r2.cloudflarestorage.com` |
| `S3_CDN_URL` | Optional public bucket URL (custom domain or `r2.dev`) |

Optional:

| Name | Default | Meaning |
| ---- | ------- | ------- |
| `MODE` | `production` | App mode |
| `BEHIND_PROXY` | `true` | Trust `X-Forwarded-*` from the proxy |
| `DRIVE_DISK` | `s3` | Storage driver (`s3` or `fs`) |
| `ANONYMOUS_READ_GLOBAL_LIMIT` | `8` | Guest query limit stored in the Redis ledger |
| `SENTRY_DSN`, AI keys | unset | Same as upstream `.env.sample` |

Notes:

 -  The first account is created with an email signup link:
    `docker exec -it <container> mise run addaccount you@example.com`.
    Use the printed link with a working mailer or copy the link.
 -  If you change `ORIGIN` or `ANONYMOUS_READ_GLOBAL_LIMIT` for a container
    whose Redis data already has a ledger, the API refuses to start with a
    ledger mismatch message. Wipe `/data/redis` (or the whole `/data` volume)
    while no API process runs, then start again to create a new ledger.
 -  The default database pools are 20 connections (API), 4 (protocol), and 20
    plus one `LISTEN` connection (worker). Lower them with
    `DATABASE_MAX_CONNECTIONS` if the managed database is small.

### Build and trigger

Push to `main` (or run the workflow by hand from the Actions tab) to build and
push `ghcr.io/veroes21/hackerspub:latest`. On a fork, enable Actions once in
the GitHub Actions tab before the first run. GitHub-hosted `ubuntu-latest`
builds this image; it takes a while (dependency install, codegen, web build).
The fork does not run upstream `main.yml` (it needs upstream self-hosted
runners and Sentry secrets).

Not verified by the author: a full image build in GitHub Actions and a real
run on Altare need to happen in CI and on the host.

### Following upstream

`.github/workflows/sync-upstream.yml` runs every day at 03:17 UTC (and on
manual `workflow_dispatch`). It adds the `upstream` remote
(`https://github.com/hackers-pub/hackerspub.git`), fetches upstream `main`, and:

 -  does nothing when upstream `main` is already part of our `main`;
 -  when the merge is clean, merges upstream `main` into our `main`, pushes it,
    and then the `rebuild` job calls `altare.yml` as a reusable workflow
    (`uses: ./.github/workflows/altare.yml`) so the image is rebuilt. A push
    made with the default `GITHUB_TOKEN` does not start other workflows, so a
    workflow call is used;
 -  when the merge conflicts, aborts the merge, leaves our `main` unchanged,
    and opens (or updates) an open issue titled
    "Upstream sync needs a manual merge" with the conflicting files and the
    upstream commit.

The inherited upstream workflows (`main.yml`, `chromatic.yml`) are disabled in
this fork because they need the upstream `namespace-profile-*` self-hosted
runners. Only `altare.yml` and `sync-upstream.yml` run here. The workflow uses
only the default `GITHUB_TOKEN` (`contents: write`, `issues: write`,
`packages: write`); no personal tokens are stored.
