# miner-downloads

Cloudflare Worker for `miner.glyphq.org`. It resolves Glyph Pool miner
release assets from the public `glyph-pool/miner` GitHub Releases API, serves
channel manifests, redirects downloads, and hosts the install/update scripts.

No secrets live in this repository. `GITHUB_TOKEN` is optional and is set with
`wrangler secret put`.

## Routes

| Route | Behavior |
|---|---|
| `GET /` | No-JS HTML index: latest stable, direct links, channel list, install commands |
| `GET /channels/{stable,beta,nightly}.json` | Channel manifest with `channel`, `version`, `tag`, `published_at`, and `assets` keyed by `<platform>-<variant>` (`url`, `sha256`, `size`, `filename`) |
| `GET /{channel}/{platform}/{variant?}` | 302 to the exact release asset; variant defaults to `cpu` |
| `GET /{version}/{platform}/{variant?}` | 302 to a pinned release asset |
| `GET /{version}/SHA256SUMS` | 302 to the release checksum file (pinned installs) |
| `GET /install.sh`, `/install.ps1` | Embedded installers served directly by the Worker |
| `GET /update.sh`, `/update.ps1` | Embedded updater wrappers |
| `GET /health` | `{"status":"ok"}` |

`platform` is `linux-x86_64` or `windows-x86_64`; `variant` is `cpu` or `cuda`.
`HEAD` is supported on every route and `OPTIONS` returns CORS preflight headers.
Unknown routes return a JSON 404.

Channel rules:

- `stable`: tags `vX.Y.Z`
- `beta`: newest of `vX.Y.Z-beta.N` and stable
- `nightly`: newest of `vX.Y.Z-nightly.*`, beta and stable

Manifests are cached at the edge for 180 seconds (120 in the browser). When the
GitHub API rate-limits the Worker, the last cached release list is served stale
for a short window with `Warning: 110`. On a cold cache the Worker falls back to
the repository's releases Atom feed (not rate-limited) and derives asset URLs
from the tag, verifying every hash against the release `SHA256SUMS`.

## One-time setup

```bash
cd abysspool/infra/miner-downloads
npm ci
npx wrangler login          # or export CLOUDFLARE_API_TOKEN=... (never commit it)
```

Create an API token with, at minimum:

- Account · Workers Scripts · Edit
- Zone · Workers Routes · Edit
- Zone · DNS · Edit (Wrangler creates the custom-domain DNS record)
- Zone · Zone · Read

Set the optional GitHub token, which raises the Releases API rate limit:

```bash
npx wrangler secret put GITHUB_TOKEN
```

## Deploy

```bash
npm test
npx tsc --noEmit
npx wrangler deploy --dry-run
npx wrangler deploy
```

`wrangler.jsonc` declares `miner.glyphq.org` as a Workers custom domain.
Wrangler creates the proxied DNS record; do **not** create a separate CNAME for
the same hostname, and do not add it to the pool tunnel ingress. The existing
`pool.glyphq.org` tunnel and Caddy routes are unrelated and must not be changed.

Verify:

```bash
curl -fsS https://miner.glyphq.org/channels/stable.json | head
curl -sSI https://miner.glyphq.org/stable/linux-x86_64/cpu
curl -fsS https://miner.glyphq.org/install.sh | head
```

The asset redirect only resolves after a release built by the miner release
workflow exists: asset names are
`glyph-pool-miner-<tag>-<platform>-<variant>[.exe]`.

If the custom domain cannot be attached automatically, use the Cloudflare
dashboard (Workers & Pages → miner-downloads → Settings → Domains & Routes →
Add custom domain). The Worker is not served on a `workers.dev` subdomain.

The production account may deploy with `cf deploy` and a `cloudflare.config.ts`
entrypoint; either path must keep `domains: ["miner.glyphq.org"]` and must not
touch the `pool.glyphq.org` tunnel or Caddy routes.

## Installer scripts

The canonical scripts are in `abysspool/miner/packaging/`:

- `install.sh`, `install.ps1`
- `update.sh`, `update.ps1`

They are copied into `src/installers.generated.ts` so the Worker serves them
directly and the install commands never redirect. After editing a script:

```bash
npm run sync:installers
npm test
```

The generated module records the SHA-256 of each embedded script.

## Local development and tests

```bash
npm test           # vitest, GitHub API is mocked; no network
npm run dry-run    # wrangler bundle check
npx wrangler dev   # local worker on http://localhost:8787
```

`GITHUB_API_BASE` and `GITHUB_WEB_BASE` are test-only environment overrides for
pointing the Worker at a mock GitHub API/web origin during local end-to-end
install tests. Production leaves them unset.
