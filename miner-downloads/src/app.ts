import { INSTALLERS } from './installers.generated';

export interface Env {
  /** Optional fine-grained GitHub token; raises the Releases API rate limit. */
  GITHUB_TOKEN?: string;
  /** Test-only override of the GitHub API origin. */
  GITHUB_API_BASE?: string;
  /** Test-only override of the GitHub web origin (Atom feed and asset URLs). */
  GITHUB_WEB_BASE?: string;
}

export interface CacheLike {
  match(request: Request): Promise<Response | undefined>;
  put(request: Request, response: Response): Promise<void>;
}

export interface Deps {
  fetch: (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;
  now: () => number;
  cache?: CacheLike;
}

const SITE = 'https://miner.glyphq.org';
const REPO = 'glyph-pool/miner';
const PLATFORMS = ['linux-x86_64', 'windows-x86_64'] as const;
const VARIANTS = ['cpu', 'cuda'] as const;
const CHANNELS = ['stable', 'beta', 'nightly'] as const;

const FRESH_MS = 180_000;
const STORE_SECONDS = 3600;
const SUMS_SECONDS = 300;

type Platform = (typeof PLATFORMS)[number];
type Variant = (typeof VARIANTS)[number];
type Channel = (typeof CHANNELS)[number];

export interface GitHubAsset {
  name: string;
  size: number;
  browser_download_url: string;
  digest?: string | null;
}

export interface GitHubRelease {
  tag_name: string;
  name?: string | null;
  draft?: boolean;
  prerelease?: boolean;
  published_at?: string | null;
  created_at?: string | null;
  assets?: GitHubAsset[];
}

export interface ReleaseInfo {
  tag: string;
  version: string;
  publishedAt: string;
  assets: GitHubAsset[];
}

export interface AssetEntry {
  url: string;
  sha256: string;
  size: number;
  filename: string;
}

interface StoredReleases {
  fetchedAt: number;
  releases: ReleaseInfo[];
}

interface ParsedTag {
  major: number;
  minor: number;
  patch: number;
  prerelease: string[];
  channel: Channel;
}

const CHANNEL_FALLBACKS: Record<Channel, Channel[]> = {
  stable: ['stable'],
  beta: ['beta', 'stable'],
  nightly: ['nightly', 'beta', 'stable'],
};

const TEXT_HEADERS = {
  'Content-Type': 'text/plain; charset=utf-8',
  'X-Content-Type-Options': 'nosniff',
  'Access-Control-Allow-Origin': '*',
};

const JSON_HEADERS = {
  'Content-Type': 'application/json; charset=utf-8',
  'X-Content-Type-Options': 'nosniff',
  'Access-Control-Allow-Origin': '*',
};

export function defaultDeps(ctx: ExecutionContext): Deps {
  return {
    fetch: (input, init) => fetch(input, init),
    now: () => Date.now(),
    cache: typeof caches === 'undefined' ? undefined : caches.default,
  };
}

export async function handle(request: Request, env: Env, deps: Deps): Promise<Response> {
  if (request.method === 'OPTIONS') {
    return new Response(null, {
      status: 204,
      headers: {
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Methods': 'GET, HEAD, OPTIONS',
        'Access-Control-Allow-Headers': 'Accept, Content-Type',
        'Access-Control-Max-Age': '86400',
      },
    });
  }
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    return jsonResponse(request, { error: 'method_not_allowed' }, 405, {
      Allow: 'GET, HEAD, OPTIONS',
      'Cache-Control': 'no-store',
    });
  }

  let url: URL;
  try {
    url = new URL(request.url);
  } catch {
    return jsonResponse(request, { error: 'bad_request' }, 400);
  }

  let segments: string[];
  try {
    segments = url.pathname.split('/').filter(Boolean).map(decodeURIComponent);
  } catch {
    return notFound(request, 'malformed path');
  }

  try {
    if (segments.length === 0) {
      return await serveIndex(request, env, deps);
    }

    if (segments.length === 1) {
      const only = segments[0];
      if (only === 'health' || only === 'healthz') {
        return jsonResponse(request, { status: 'ok' }, 200, {
          'Cache-Control': 'no-store',
        });
      }
      if (only === 'install.sh' || only === 'install.ps1' || only === 'update.sh' || only === 'update.ps1') {
        return serveInstaller(request, only);
      }
    }

    if (segments[0] === 'channels' && segments.length === 2 && segments[1].endsWith('.json')) {
      const name = segments[1].slice(0, -'.json'.length);
      if (!isChannel(name)) return notFound(request, `unknown channel '${name}'`);
      return await serveManifest(request, env, deps, name);
    }

    // /<tag>/SHA256SUMS -> the release's checksum file (used by pinned installs).
    if (segments.length === 2 && segments[1] === 'SHA256SUMS' && segments[0].startsWith('v')) {
      return await serveChecksumRedirect(request, env, deps, segments[0]);
    }

    if (segments.length >= 2 && segments.length <= 3) {
      const [selector, platformRaw, variantRaw = 'cpu'] = segments;
      if (!isPlatform(platformRaw)) {
        return notFound(request, `unknown platform '${platformRaw}'`);
      }
      if (!isVariant(variantRaw)) {
        return notFound(request, `unknown variant '${variantRaw}'`);
      }
      if (isChannel(selector)) {
        return await serveChannelRedirect(request, env, deps, selector, platformRaw, variantRaw);
      }
      if (selector.startsWith('v')) {
        return await servePinnedRedirect(request, env, deps, selector, platformRaw, variantRaw);
      }
    }

    return notFound(request, 'no such route');
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    return jsonResponse(
      request,
      {
        error: 'upstream_unavailable',
        message: `release metadata unavailable: ${message}`,
      },
      503,
      { 'Cache-Control': 'no-store', 'Retry-After': '60' },
    );
  }
}

function isChannel(value: string): value is Channel {
  return (CHANNELS as readonly string[]).includes(value);
}

function isPlatform(value: string): value is Platform {
  return (PLATFORMS as readonly string[]).includes(value);
}

function isVariant(value: string): value is Variant {
  return (VARIANTS as readonly string[]).includes(value);
}

function isStableTag(tag: string): boolean {
  return /^v\d+\.\d+\.\d+$/.test(tag);
}

export function parseTag(tag: string): ParsedTag | null {
  const match = /^v(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/.exec(tag);
  if (!match) return null;
  const prerelease = match[4] ? match[4].split('.') : [];
  let channel: Channel;
  if (prerelease.length === 0) {
    channel = 'stable';
  } else if (/^beta\.\d+$/.test(match[4]!)) {
    channel = 'beta';
  } else if (/^nightly\..+$/.test(match[4]!)) {
    channel = 'nightly';
  } else {
    // Unknown prerelease naming (for example -rc.1) is not a supported channel.
    return null;
  }
  return {
    major: Number(match[1]),
    minor: Number(match[2]),
    patch: Number(match[3]),
    prerelease,
    channel,
  };
}

function comparePrerelease(a: string[], b: string[]): number {
  if (a.length === 0 && b.length === 0) return 0;
  if (a.length === 0) return 1;
  if (b.length === 0) return -1;
  const length = Math.max(a.length, b.length);
  for (let index = 0; index < length; index += 1) {
    const left = a[index];
    const right = b[index];
    if (left === undefined) return -1;
    if (right === undefined) return 1;
    const leftNumeric = /^\d+$/.test(left);
    const rightNumeric = /^\d+$/.test(right);
    if (leftNumeric && rightNumeric) {
      const difference = Number(left) - Number(right);
      if (difference !== 0) return difference;
    } else if (leftNumeric) {
      return -1;
    } else if (rightNumeric) {
      return 1;
    } else if (left !== right) {
      return left < right ? -1 : 1;
    }
  }
  return 0;
}

export function compareTags(a: string, b: string): number {
  const left = parseTag(a);
  const right = parseTag(b);
  if (!left || !right) return a.localeCompare(b);
  if (left.major !== right.major) return left.major - right.major;
  if (left.minor !== right.minor) return left.minor - right.minor;
  if (left.patch !== right.patch) return left.patch - right.patch;
  return comparePrerelease(left.prerelease, right.prerelease);
}

export function selectChannelRelease(releases: ReleaseInfo[], channel: Channel): ReleaseInfo | null {
  const allowed = new Set<string>(CHANNEL_FALLBACKS[channel]);
  const candidates = releases.filter((release) => {
    const parsed = parseTag(release.tag);
    return parsed !== null && allowed.has(parsed.channel);
  });
  if (candidates.length === 0) return null;
  return candidates.reduce((best, candidate) =>
    compareTags(candidate.tag, best.tag) > 0 ? candidate : best,
  );
}

function normalizeRelease(raw: GitHubRelease): ReleaseInfo | null {
  if (raw.draft) return null;
  const parsed = parseTag(raw.tag_name);
  if (!parsed) return null;
  return {
    tag: raw.tag_name,
    version: raw.tag_name.replace(/^v/, ''),
    publishedAt: raw.published_at ?? raw.created_at ?? '',
    assets: Array.isArray(raw.assets) ? raw.assets : [],
  };
}

function apiBase(env: Env): string {
  return (env.GITHUB_API_BASE ?? 'https://api.github.com').replace(/\/+$/, '');
}

function webBase(env: Env): string {
  return (env.GITHUB_WEB_BASE ?? 'https://github.com').replace(/\/+$/, '');
}

function githubHeaders(env: Env): Record<string, string> {
  const headers: Record<string, string> = {
    Accept: 'application/vnd.github+json',
    'X-GitHub-Api-Version': '2022-11-28',
    'User-Agent': 'glyph-pool-miner-downloads',
  };
  if (env.GITHUB_TOKEN?.trim()) {
    headers.Authorization = `Bearer ${env.GITHUB_TOKEN.trim()}`;
  }
  return headers;
}

function cacheRequest(path: string): Request {
  return new Request(`https://miner-downloads.internal/${path}`);
}

async function readStored(deps: Deps, path: string): Promise<StoredReleases | null> {
  if (!deps.cache) return null;
  const cached = await deps.cache.match(cacheRequest(path));
  if (!cached) return null;
  try {
    const stored = (await cached.json()) as StoredReleases;
    if (!Array.isArray(stored.releases)) return null;
    return stored;
  } catch {
    return null;
  }
}

export async function getReleases(env: Env, deps: Deps): Promise<{ releases: ReleaseInfo[]; stale: boolean }> {
  const stored = await readStored(deps, 'github/releases.json');
  if (stored && deps.now() - stored.fetchedAt < FRESH_MS) {
    return { releases: stored.releases, stale: false };
  }

  try {
    const response = await deps.fetch(`${apiBase(env)}/repos/${REPO}/releases?per_page=50`, {
      headers: githubHeaders(env),
      signal: AbortSignal.timeout(8000),
    });
    if (!response.ok) {
      throw new Error(`GitHub API returned ${response.status}`);
    }
    const raw = (await response.json()) as GitHubRelease[];
    if (!Array.isArray(raw)) throw new Error('GitHub API returned a non-array release list');
    const releases = raw
      .map(normalizeRelease)
      .filter((release): release is ReleaseInfo => release !== null);
    if (deps.cache) {
      const payload: StoredReleases = { fetchedAt: deps.now(), releases };
      try {
        await deps.cache.put(
          cacheRequest('github/releases.json'),
          new Response(JSON.stringify(payload), {
            headers: {
              'Content-Type': 'application/json',
              'Cache-Control': `max-age=${STORE_SECONDS}`,
            },
          }),
        );
      } catch {
        // An edge-cache write failure must not fail the release lookup.
      }
    }
    return { releases, stale: false };
  } catch (error) {
    if (stored) {
      return { releases: stored.releases, stale: true };
    }
    // The unauthenticated Releases API is rate-limited per egress IP. The
    // releases Atom feed is not, so use it to keep channel manifests working
    // on a cold cache. Asset names are derived from the tag and verified
    // against the release's SHA256SUMS below.
    const atom = await fetchAtomReleases(env, deps);
    if (atom.length > 0) {
      if (deps.cache) {
        try {
          await deps.cache.put(
            cacheRequest('github/releases.json'),
            new Response(JSON.stringify({ fetchedAt: deps.now(), releases: atom }), {
              headers: {
                'Content-Type': 'application/json',
                'Cache-Control': `max-age=${STORE_SECONDS}`,
              },
            }),
          );
        } catch {
          // Cache is optional.
        }
      }
      return { releases: atom, stale: false };
    }
    throw error;
  }
}

async function fetchAtomReleases(env: Env, deps: Deps): Promise<ReleaseInfo[]> {
  let response: Response;
  try {
    response = await deps.fetch(`${webBase(env)}/${REPO}/releases.atom`, {
      headers: { 'User-Agent': 'glyph-pool-miner-downloads' },
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    return [];
  }
  if (!response.ok) return [];
  const xml = await response.text();
  const releases: ReleaseInfo[] = [];
  for (const entry of xml.split('<entry>').slice(1)) {
    const href = /<link[^>]+href="([^"]+)"/.exec(entry)?.[1];
    const tagMatch = href ? /\/releases\/tag\/([^"]+)$/.exec(href) : null;
    if (!tagMatch) continue;
    const tag = decodeURIComponent(tagMatch[1]);
    if (!parseTag(tag)) continue;
    const publishedAt = /<updated>([^<]+)<\/updated>/.exec(entry)?.[1] ?? '';
    releases.push({ tag, version: tag.replace(/^v/, ''), publishedAt, assets: [] });
  }
  return releases;
}

async function getReleaseByTag(env: Env, deps: Deps, tag: string): Promise<ReleaseInfo | null> {
  const listed = await getReleases(env, deps)
    .then((list) => list.releases.find((release) => release.tag === tag) ?? null)
    .catch(() => null);
  if (listed) return listed;

  try {
    const response = await deps.fetch(`${apiBase(env)}/repos/${REPO}/releases/tags/${encodeURIComponent(tag)}`, {
      headers: githubHeaders(env),
      signal: AbortSignal.timeout(8000),
    });
    if (response.status === 404) return null;
    if (!response.ok) throw new Error(`GitHub API returned ${response.status}`);
    const raw = (await response.json()) as GitHubRelease;
    return normalizeRelease(raw);
  } catch (error) {
    // Pinned installs can still resolve from the tag and SHA256SUMS.
    if (parseTag(tag)) {
      return { tag, version: tag.replace(/^v/, ''), publishedAt: '', assets: [] };
    }
    throw error;
  }
}

async function getChecksums(env: Env, deps: Deps, release: ReleaseInfo): Promise<Map<string, string>> {
  const sums = new Map<string, string>();
  const sumsAsset = release.assets.find((asset) => asset.name === 'SHA256SUMS');
  const sumsUrl =
    sumsAsset?.browser_download_url ??
    `${webBase(env)}/${REPO}/releases/download/${release.tag}/SHA256SUMS`;

  const path = `github/sums/${release.tag}.txt`;
  if (deps.cache) {
    const cached = await deps.cache.match(cacheRequest(path));
    if (cached) {
      for (const [name, hash] of parseChecksums(await cached.text())) {
        sums.set(name, hash);
      }
      return sums;
    }
  }

  let response: Response;
  try {
    response = await deps.fetch(sumsUrl, {
      headers: { 'User-Agent': 'glyph-pool-miner-downloads' },
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    return sums;
  }
  if (!response.ok) return sums;
  const text = await response.text();
  for (const [name, hash] of parseChecksums(text)) {
    sums.set(name, hash);
  }
  if (deps.cache) {
    await deps.cache.put(
      cacheRequest(path),
      new Response(text, {
        headers: {
          'Content-Type': 'text/plain; charset=utf-8',
          'Cache-Control': `max-age=${SUMS_SECONDS}`,
        },
      }),
    );
  }
  return sums;
}

export function parseChecksums(text: string): Map<string, string> {
  const sums = new Map<string, string>();
  for (const line of text.split(/\r?\n/)) {
    const match = /^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$/.exec(line);
    if (match) {
      sums.set(match[2], match[1].toLowerCase());
    }
  }
  return sums;
}

export function buildAssets(release: ReleaseInfo, sums: Map<string, string>): Record<string, AssetEntry> {
  const assets: Record<string, AssetEntry> = {};
  for (const platform of PLATFORMS) {
    for (const variant of VARIANTS) {
      const extension = platform === 'windows-x86_64' ? '.exe' : '';
      const filename = `glyph-pool-miner-${release.tag}-${platform}-${variant}${extension}`;
      const asset = release.assets.find((candidate) => candidate.name === filename);
      if (!asset) continue;
      const digest = asset.digest?.startsWith('sha256:') ? asset.digest.slice('sha256:'.length) : undefined;
      const sha256 = sums.get(filename) ?? digest;
      if (!sha256 || !/^[0-9a-f]{64}$/.test(sha256)) continue;
      assets[`${platform}-${variant}`] = {
        url: asset.browser_download_url,
        sha256,
        size: asset.size,
        filename,
      };
    }
  }
  return assets;
}

async function releaseAssets(
  env: Env,
  deps: Deps,
  release: ReleaseInfo,
): Promise<Record<string, AssetEntry>> {
  const sums = await getChecksums(env, deps, release);
  const assets = buildAssets(release, sums);
  if (release.assets.length > 0) return assets;

  // Release discovered through the Atom feed: construct the canonical raw
  // asset URLs and take hashes from SHA256SUMS. A missing hash means the asset
  // was not published, so it is omitted rather than invented.
  for (const platform of PLATFORMS) {
    for (const variant of VARIANTS) {
      const extension = platform === 'windows-x86_64' ? '.exe' : '';
      const filename = `glyph-pool-miner-${release.tag}-${platform}-${variant}${extension}`;
      const sha256 = sums.get(filename);
      if (!sha256) continue;
      const url = `${webBase(env)}/${REPO}/releases/download/${release.tag}/${filename}`;
      assets[`${platform}-${variant}`] = {
        url,
        sha256,
        size: await assetSize(deps, release.tag, filename, url),
        filename,
      };
    }
  }
  return assets;
}

async function assetSize(deps: Deps, tag: string, filename: string, url: string): Promise<number> {
  const path = `github/size/${tag}/${filename}`;
  if (deps.cache) {
    const cached = await deps.cache.match(cacheRequest(path));
    if (cached) {
      const size = Number(await cached.text());
      if (Number.isFinite(size) && size > 0) return size;
    }
  }
  try {
    const response = await deps.fetch(url, {
      method: 'HEAD',
      redirect: 'follow',
      headers: { 'User-Agent': 'glyph-pool-miner-downloads' },
      signal: AbortSignal.timeout(8000),
    });
    if (!response.ok) return 0;
    const size = Number(response.headers.get('content-length') ?? '0');
    if (!Number.isFinite(size) || size <= 0) return 0;
    if (deps.cache) {
      await deps.cache.put(
        cacheRequest(path),
        new Response(String(size), {
          headers: { 'Cache-Control': `max-age=${SUMS_SECONDS}` },
        }),
      );
    }
    return size;
  } catch {
    return 0;
  }
}

function isStaleHeader(stale: boolean): Record<string, string> {
  return stale ? { Warning: '110 - "Response is stale"' } : {};
}

async function serveManifest(
  request: Request,
  env: Env,
  deps: Deps,
  channel: Channel,
): Promise<Response> {
  const { releases, stale } = await getReleases(env, deps);
  const release = selectChannelRelease(releases, channel);
  if (!release) {
    return notFound(request, `no release is published for the ${channel} channel yet`);
  }
  const assets = await releaseAssets(env, deps, release);
  const manifest = {
    channel,
    version: release.version,
    tag: release.tag,
    published_at: release.publishedAt,
    assets,
  };
  return jsonResponse(request, manifest, 200, {
    ...JSON_HEADERS,
    ...isStaleHeader(stale),
    'Cache-Control': stale
      ? 'public, max-age=30, s-maxage=30'
      : 'public, max-age=120, s-maxage=180',
  });
}

async function serveChannelRedirect(
  request: Request,
  env: Env,
  deps: Deps,
  channel: Channel,
  platform: Platform,
  variant: Variant,
): Promise<Response> {
  const { releases, stale } = await getReleases(env, deps);
  const release = selectChannelRelease(releases, channel);
  if (!release) return notFound(request, `no release is published for the ${channel} channel yet`);
  const assets = await releaseAssets(env, deps, release);
  const asset = assets[`${platform}-${variant}`];
  if (!asset) {
    return notFound(request, `release ${release.tag} has no ${platform}-${variant} asset`);
  }
  return redirectResponse(request, asset.url, {
    ...isStaleHeader(stale),
    'Cache-Control': 'public, max-age=60, s-maxage=120',
  });
}

async function servePinnedRedirect(
  request: Request,
  env: Env,
  deps: Deps,
  tag: string,
  platform: Platform,
  variant: Variant,
): Promise<Response> {
  const release = await getReleaseByTag(env, deps, tag);
  if (!release) return notFound(request, `unknown release '${tag}'`);
  const assets = await releaseAssets(env, deps, release);
  const asset = assets[`${platform}-${variant}`];
  if (!asset) {
    return notFound(request, `release ${release.tag} has no ${platform}-${variant} asset`);
  }
  return redirectResponse(request, asset.url, {
    'Cache-Control': 'public, max-age=300, s-maxage=600',
  });
}

async function serveChecksumRedirect(
  request: Request,
  env: Env,
  deps: Deps,
  tag: string,
): Promise<Response> {
  const release = await getReleaseByTag(env, deps, tag);
  if (!release) return notFound(request, `unknown release '${tag}'`);
  const sums = release.assets.find((asset) => asset.name === 'SHA256SUMS');
  if (!sums) return notFound(request, `release ${release.tag} has no SHA256SUMS asset`);
  return redirectResponse(request, sums.browser_download_url, {
    'Cache-Control': 'public, max-age=300, s-maxage=600',
  });
}

function serveInstaller(request: Request, name: string): Response {
  const body = INSTALLERS[`/${name}` as keyof typeof INSTALLERS];
  if (!body) return notFound(request, 'unknown installer');
  const headers: Record<string, string> = {
    ...TEXT_HEADERS,
    'Cache-Control': 'public, max-age=300, s-maxage=600',
  };
  if (request.method === 'HEAD') {
    headers['Content-Length'] = String(new TextEncoder().encode(body).length);
    return new Response(null, { status: 200, headers });
  }
  return new Response(body, { status: 200, headers });
}

async function serveIndex(request: Request, env: Env, deps: Deps): Promise<Response> {
  let releases: ReleaseInfo[] = [];
  let stale = false;
  let error: string | null = null;
  try {
    const loaded = await getReleases(env, deps);
    releases = loaded.releases;
    stale = loaded.stale;
  } catch (caught) {
    error = caught instanceof Error ? caught.message : String(caught);
  }

  const rows = CHANNELS.map((channel) => {
    const release = selectChannelRelease(releases, channel);
    return {
      channel,
      tag: release?.tag ?? null,
      version: release?.version ?? null,
    };
  });

  const stable = selectChannelRelease(releases, 'stable');
  let stableAssets: Record<string, AssetEntry> = {};
  if (stable) {
    try {
      stableAssets = await releaseAssets(env, deps, stable);
    } catch {
      stableAssets = buildAssets(stable, new Map());
    }
  }
  const assetRows = stable
    ? PLATFORMS.map((platform) => ({
        platform,
        cpu: stableAssets[`${platform}-cpu`] ?? null,
        cuda: stableAssets[`${platform}-cuda`] ?? null,
      }))
    : [];

  const html = renderIndex({ rows, stable, assetRows, stale, error });
  const headers: Record<string, string> = {
    'Content-Type': 'text/html; charset=utf-8',
    'X-Content-Type-Options': 'nosniff',
    'Content-Security-Policy':
      "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    'Cache-Control': 'public, max-age=60, s-maxage=120',
  };
  if (request.method === 'HEAD') {
    headers['Content-Length'] = String(new TextEncoder().encode(html).length);
    return new Response(null, { status: 200, headers });
  }
  return new Response(html, { status: 200, headers });
}

interface IndexAssetRow {
  platform: Platform;
  cpu: AssetEntry | null;
  cuda: AssetEntry | null;
}

function renderIndex(options: {
  rows: { channel: Channel; tag: string | null; version: string | null }[];
  stable: ReleaseInfo | null;
  assetRows: IndexAssetRow[];
  stale: boolean;
  error: string | null;
}): string {
  const { rows, stable, assetRows, stale, error } = options;
  const channelRows = rows
    .map(
      (row) =>
        `<tr><td><a href="/channels/${row.channel}.json">${row.channel}</a></td><td>${
          row.tag ? escapeHtml(row.tag) : 'no release yet'
        }</td></tr>`,
    )
    .join('\n');

  const assets = assetRows
    .flatMap((row) =>
      (['cpu', 'cuda'] as const).map((variant) => {
        const entry = row[variant];
        const name = `${row.platform}-${variant}`;
        const value = entry
          ? `<a href="/stable/${row.platform}/${variant}">download</a> <span class="dim">${escapeHtml(
              String(entry.size),
            )} bytes</span>`
          : '<span class="dim">not published</span>';
        return `<tr><td>${escapeHtml(name)}</td><td>${value}</td></tr>`;
      }),
    )
    .join('\n');

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Glyph Pool miner downloads</title>
<style>
:root { color-scheme: light dark; }
body { font: 14px/1.6 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
       max-width: 900px; margin: 40px auto; padding: 0 20px; }
h1 { font-size: 18px; font-weight: 600; }
h2 { font-size: 15px; font-weight: 600; margin-top: 32px; }
a { color: inherit; text-underline-offset: 3px; }
table { border-collapse: collapse; width: 100%; }
td, th { text-align: left; padding: 3px 16px 3px 0; vertical-align: top; }
th { font-weight: 600; }
pre { border: 1px solid currentColor; padding: 10px 12px; overflow-x: auto; }
.dim { opacity: 0.6; }
@media (prefers-color-scheme: dark) { body { background:#111; color:#eee; } }
</style>
</head>
<body>
<h1>Glyph Pool miner downloads</h1>
<p class="dim">Raw executables for Linux x86_64 and Windows x86_64. Stable channel${stable ? `: ${escapeHtml(stable.tag)}` : ': no release yet'}.${stale ? ' Release metadata is temporarily stale.' : ''}</p>

<h2>Install</h2>
<pre>curl -fsSL ${SITE}/install.sh | sh</pre>
<pre>irm ${SITE}/install.ps1 | iex</pre>
<p class="dim">Flags: --channel stable|beta|nightly, --variant cpu|cuda|auto, --device auto|cpu|gpu|both, --version vX.Y.Z.
Every binary is verified against the release SHA-256 before installation.</p>

<h2>Stable assets</h2>
<table>
<thead><tr><th>asset</th><th>link</th></tr></thead>
<tbody>
${assets || '<tr><td colspan="2" class="dim">No stable release assets are published yet.</td></tr>'}
</tbody>
</table>

<h2>Channels</h2>
<table>
<thead><tr><th>channel</th><th>latest</th></tr></thead>
<tbody>
${channelRows}
</tbody>
</table>
<p><a href="/stable/linux-x86_64/cuda">stable/linux-x86_64/cuda</a> ·
<a href="/stable/windows-x86_64/cuda">stable/windows-x86_64/cuda</a> ·
<a href="/channels/stable.json">stable manifest</a></p>

<h2>Update</h2>
<pre>curl -fsSL ${SITE}/update.sh | sh</pre>
<pre>irm ${SITE}/update.ps1 | iex</pre>
<p class="dim">Updates reuse the channel recorded in install.json. Pass --channel (or -Channel) to switch channels explicitly.</p>

${error ? `<p class="dim">Release metadata error: ${escapeHtml(error)}</p>` : ''}
</body>
</html>`;
}

function escapeHtml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function redirectResponse(request: Request, location: string, headers: Record<string, string> = {}): Response {
  const allHeaders: Record<string, string> = {
    Location: location,
    'Access-Control-Allow-Origin': '*',
    'X-Content-Type-Options': 'nosniff',
    ...headers,
  };
  return new Response(null, { status: 302, headers: allHeaders });
}

function jsonResponse(
  request: Request,
  value: unknown,
  status = 200,
  headers: Record<string, string> = {},
): Response {
  const body = JSON.stringify(value);
  const allHeaders: Record<string, string> = {
    ...JSON_HEADERS,
    ...headers,
  };
  if (request.method === 'HEAD') {
    allHeaders['Content-Length'] = String(new TextEncoder().encode(body).length);
    return new Response(null, { status, headers: allHeaders });
  }
  return new Response(body, { status, headers: allHeaders });
}

function notFound(request: Request, message: string): Response {
  return jsonResponse(request, { error: 'not_found', message }, 404, {
    'Cache-Control': 'no-store',
  });
}
