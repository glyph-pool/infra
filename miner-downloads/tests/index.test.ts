import { describe, expect, it } from 'vitest';
import {
  type CacheLike,
  type Deps,
  type Env,
  type GitHubRelease,
  buildAssets,
  handle,
  parseChecksums,
  parseTag,
  selectChannelRelease,
  type ReleaseInfo,
} from '../src/app';

const SHA_A = 'a'.repeat(64);
const SHA_B = 'b'.repeat(64);

class MemoryCache implements CacheLike {
  private store = new Map<string, string>();

  async match(request: Request): Promise<Response | undefined> {
    const body = this.store.get(request.url);
    return body === undefined ? undefined : new Response(body);
  }

  async put(request: Request, response: Response): Promise<void> {
    this.store.set(request.url, await response.text());
  }
}

interface FixtureOptions {
  cuda?: boolean;
  sums?: boolean;
  digest?: boolean;
  size?: number;
}

function releaseFixture(tag: string, options: FixtureOptions = {}): GitHubRelease {
  const { cuda = true, sums = true, digest = false, size = 7_500_000 } = options;
  const variants = cuda ? ['cpu', 'cuda'] : ['cpu'];
  const assets = [];
  for (const platform of ['linux-x86_64', 'windows-x86_64']) {
    for (const variant of variants) {
      const extension = platform === 'windows-x86_64' ? '.exe' : '';
      assets.push({
        name: `glyph-pool-miner-${tag}-${platform}-${variant}${extension}`,
        size,
        browser_download_url: `https://github.com/glyph-pool/miner/releases/download/${tag}/glyph-pool-miner-${tag}-${platform}-${variant}${extension}`,
        digest: digest ? `sha256:${SHA_A}` : null,
      });
    }
  }
  assets.push({
    name: 'SHA256SUMS',
    size: 600,
    browser_download_url: `https://github.com/glyph-pool/miner/releases/download/${tag}/SHA256SUMS`,
    digest: null,
  });
  return {
    tag_name: tag,
    draft: false,
    prerelease: !/^v\d+\.\d+\.\d+$/.test(tag),
    published_at: '2026-12-05T10:00:00Z',
    assets,
  };
}

function sumsFor(tag: string): string {
  const lines = [];
  for (const platform of ['linux-x86_64', 'windows-x86_64']) {
    for (const variant of ['cpu', 'cuda']) {
      const extension = platform === 'windows-x86_64' ? '.exe' : '';
      const name = `glyph-pool-miner-${tag}-${platform}-${variant}${extension}`;
      lines.push(`${variant === 'cpu' ? SHA_A : SHA_B}  ${name}`);
    }
  }
  return `${lines.join('\n')}\n`;
}

interface Harness {
  deps: Deps;
  env: Env;
  now: { value: number };
  calls: string[];
  failFetch: { value: boolean };
  failApi: { value: boolean };
}

interface HarnessOptions {
  atom?: string;
  failApi?: boolean;
  assetSize?: number;
}

function harness(
  releases: GitHubRelease[],
  sums = new Map<string, string>(),
  options: HarnessOptions = {},
): Harness {
  const now = { value: 1_000_000 };
  const calls: string[] = [];
  const failFetch = { value: false };
  const failApi = { value: options.failApi ?? false };
  const cache = new MemoryCache();
  const deps: Deps = {
    now: () => now.value,
    cache,
    fetch: async (input) => {
      const url = String(input instanceof Request ? input.url : input);
      calls.push(url);
      if (url.includes('releases.atom')) {
        return options.atom
          ? new Response(options.atom, { status: 200, headers: { 'Content-Type': 'application/atom+xml' } })
          : new Response('missing', { status: 404 });
      }
      if (failFetch.value) throw new Error('rate limited');
      if (failApi.value && url.includes('/releases?')) {
        return new Response('{"message":"API rate limit exceeded"}', { status: 403 });
      }
      if (url.includes('/releases?')) {
        return new Response(JSON.stringify(releases), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      const tagMatch = /\/releases\/tags\/([^/?]+)$/.exec(url);
      if (tagMatch) {
        const release = releases.find((candidate) => candidate.tag_name === decodeURIComponent(tagMatch[1]));
        if (!release) return new Response('{}', { status: 404 });
        return new Response(JSON.stringify(release), { status: 200 });
      }
      if (url.endsWith('/SHA256SUMS')) {
        const tag = decodeURIComponent(/\/download\/([^/]+)\/SHA256SUMS$/.exec(url)?.[1] ?? '');
        return new Response(sums.get(tag) ?? sumsFor(tag), { status: 200 });
      }
      if (url.includes('/releases/download/')) {
        return new Response(null, {
          status: 200,
          headers: { 'Content-Length': String(options.assetSize ?? 1234) },
        });
      }
      return new Response('not found', { status: 404 });
    },
  };
  return { deps, env: { GITHUB_API_BASE: 'https://api.github.com' }, now, calls, failFetch, failApi };
}

function request(path: string, method = 'GET'): Request {
  return new Request(`https://miner.glyphq.org${path}`, { method });
}

async function manifest(harnessValue: Harness, channel = 'stable') {
  const response = await handle(request(`/channels/${channel}.json`), harnessValue.env, harnessValue.deps);
  return { response, body: await response.json() as Record<string, unknown> };
}

describe('tag parsing and channel selection', () => {
  it('classifies supported channel tags and ignores unknown prereleases', () => {
    expect(parseTag('v1.2.3')?.channel).toBe('stable');
    expect(parseTag('v1.2.3-beta.4')?.channel).toBe('beta');
    expect(parseTag('v1.2.3-nightly.20261205')?.channel).toBe('nightly');
    expect(parseTag('v1.2.3-rc.1')).toBeNull();
    expect(parseTag('not-a-version')).toBeNull();
  });

  it('picks the newest stable, beta and nightly candidates', () => {
    const releases = [
      releaseFixture('v1.1.0'),
      releaseFixture('v1.0.0'),
      releaseFixture('v1.2.0-beta.1'),
      releaseFixture('v2.0.0-nightly.20261201'),
    ].map((raw) => ({
      tag: raw.tag_name,
      version: raw.tag_name.slice(1),
      publishedAt: raw.published_at ?? '',
      assets: raw.assets ?? [],
    })) as ReleaseInfo[];
    expect(selectChannelRelease(releases, 'stable')?.tag).toBe('v1.1.0');
    expect(selectChannelRelease(releases, 'beta')?.tag).toBe('v1.2.0-beta.1');
    expect(selectChannelRelease(releases, 'nightly')?.tag).toBe('v2.0.0-nightly.20261201');
  });

  it('falls back beta and nightly to the newest stable release', () => {
    const releases = [
      {
        tag: 'v1.1.0',
        version: '1.1.0',
        publishedAt: '2026-12-05T10:00:00Z',
        assets: [],
      },
    ];
    expect(selectChannelRelease(releases, 'beta')?.tag).toBe('v1.1.0');
    expect(selectChannelRelease(releases, 'nightly')?.tag).toBe('v1.1.0');
  });
});

describe('checksum parsing', () => {
  it('reads sha256sum output including binary-mode markers', () => {
    const sums = parseChecksums(`${SHA_A}  file-one\n${SHA_B} *file-two\nbad line\n`);
    expect(sums.get('file-one')).toBe(SHA_A);
    expect(sums.get('file-two')).toBe(SHA_B);
    expect(sums.size).toBe(2);
  });

  it('maps only exact release asset names', () => {
    const release: ReleaseInfo = {
      tag: 'v1.2.3',
      version: '1.2.3',
      publishedAt: '',
      assets: [
        {
          name: 'glyph-pool-miner-v1.2.3-linux-x86_64-cpu',
          size: 10,
          browser_download_url: 'https://example.invalid/cpu',
        },
        {
          name: 'glyph-pool-miner-v1.2.3-linux-x86_64-archive.tar.gz',
          size: 10,
          browser_download_url: 'https://example.invalid/archive',
        },
      ],
    };
    const assets = buildAssets(release, new Map([['glyph-pool-miner-v1.2.3-linux-x86_64-cpu', SHA_A]]));
    expect(Object.keys(assets)).toEqual(['linux-x86_64-cpu']);
    expect(assets['linux-x86_64-cpu'].url).toBe('https://example.invalid/cpu');
  });
});

describe('manifest route', () => {
  it('returns the stable manifest with hashes from SHA256SUMS and edge cache headers', async () => {
    const h = harness([releaseFixture('v1.0.0'), releaseFixture('v1.1.0'), releaseFixture('v1.2.0-beta.1')]);
    const { response, body } = await manifest(h);

    expect(response.status).toBe(200);
    expect(response.headers.get('Access-Control-Allow-Origin')).toBe('*');
    expect(response.headers.get('Cache-Control')).toContain('s-maxage=180');
    expect(body.channel).toBe('stable');
    expect(body.version).toBe('1.1.0');
    expect(body.tag).toBe('v1.1.0');
    expect(body.published_at).toBe('2026-12-05T10:00:00Z');

    const assets = body.assets as Record<string, { sha256: string; size: number; filename: string; url: string }>;
    expect(Object.keys(assets).sort()).toEqual([
      'linux-x86_64-cpu',
      'linux-x86_64-cuda',
      'windows-x86_64-cpu',
      'windows-x86_64-cuda',
    ]);
    expect(assets['linux-x86_64-cpu'].sha256).toBe(SHA_A);
    expect(assets['linux-x86_64-cuda'].sha256).toBe(SHA_B);
    expect(assets['windows-x86_64-cpu'].filename).toBe(
      'glyph-pool-miner-v1.1.0-windows-x86_64-cpu.exe',
    );
    expect(assets['linux-x86_64-cpu'].size).toBe(7_500_000);
  });

  it('uses the GitHub asset digest when SHA256SUMS is absent', async () => {
    const h = harness([releaseFixture('v1.1.0', { digest: true, sums: false })]);
    const { body } = await manifest(h);
    const assets = body.assets as Record<string, { sha256: string }>;
    expect(assets['linux-x86_64-cpu'].sha256).toBe(SHA_A);
  });

  it('omits missing variants instead of inventing a CUDA asset', async () => {
    const h = harness([releaseFixture('v1.1.0', { cuda: false })]);
    const { body } = await manifest(h);
    expect(Object.keys(body.assets as Record<string, unknown>).sort()).toEqual([
      'linux-x86_64-cpu',
      'windows-x86_64-cpu',
    ]);
  });

  it('serves a stale cached manifest with a warning instead of failing on rate limit', async () => {
    const h = harness([releaseFixture('v1.1.0')]);
    const first = await manifest(h);
    expect(first.response.status).toBe(200);

    h.now.value += 10 * 60 * 1000;
    h.failFetch.value = true;
    const second = await manifest(h);

    expect(second.response.status).toBe(200);
    expect(second.body.version).toBe('1.1.0');
    expect(second.response.headers.get('Warning')).toContain('stale');
    expect(second.response.headers.get('Cache-Control')).toContain('max-age=30');
  });

  it('falls back to the releases Atom feed when the API is rate-limited', async () => {
    const atom = `<?xml version="1.0"?><feed><entry>
      <updated>2026-12-05T11:57:42Z</updated>
      <link rel="alternate" type="text/html" href="https://github.com/glyph-pool/miner/releases/tag/v1.1.0"/>
    </entry></feed>`;
    const h = harness([], new Map(), { atom, failApi: true, assetSize: 1234 });
    const { response, body } = await manifest(h);

    expect(response.status).toBe(200);
    expect(response.headers.get('Warning')).toBeNull();
    expect(body.tag).toBe('v1.1.0');
    const assets = body.assets as Record<string, { url: string; size: number; sha256: string }>;
    expect(assets['linux-x86_64-cpu'].url).toBe(
      'https://github.com/glyph-pool/miner/releases/download/v1.1.0/glyph-pool-miner-v1.1.0-linux-x86_64-cpu',
    );
    expect(assets['linux-x86_64-cpu'].size).toBe(1234);
    expect(assets['linux-x86_64-cpu'].sha256).toBe(SHA_A);
  });

  it('returns 503 JSON when no cached data and GitHub is unavailable', async () => {
    const h = harness([]);
    h.failFetch.value = true;
    const { response, body } = await manifest(h);
    expect(response.status).toBe(503);
    expect(body.error).toBe('upstream_unavailable');
  });
});

describe('download redirects', () => {
  it('defaults the variant to cpu', async () => {
    const h = harness([releaseFixture('v1.1.0')]);
    const response = await handle(request('/stable/linux-x86_64'), h.env, h.deps);
    expect(response.status).toBe(302);
    expect(response.headers.get('Location')).toBe(
      'https://github.com/glyph-pool/miner/releases/download/v1.1.0/glyph-pool-miner-v1.1.0-linux-x86_64-cpu',
    );
    expect(response.headers.get('Cache-Control')).toContain('max-age=60');
  });

  it('redirects CUDA and pinned versions to the exact release asset', async () => {
    const h = harness([releaseFixture('v1.1.0')]);
    const cuda = await handle(request('/stable/windows-x86_64/cuda'), h.env, h.deps);
    expect(cuda.status).toBe(302);
    expect(cuda.headers.get('Location')).toContain(
      '/download/v1.1.0/glyph-pool-miner-v1.1.0-windows-x86_64-cuda.exe',
    );

    const pinned = await handle(request('/v1.1.0/linux-x86_64/cpu'), h.env, h.deps);
    expect(pinned.status).toBe(302);
    expect(pinned.headers.get('Location')).toContain(
      '/download/v1.1.0/glyph-pool-miner-v1.1.0-linux-x86_64-cpu',
    );
  });

  it('redirects pinned SHA256SUMS lookups', async () => {
    const h = harness([releaseFixture('v1.1.0')]);
    const response = await handle(request('/v1.1.0/SHA256SUMS'), h.env, h.deps);
    expect(response.status).toBe(302);
    expect(response.headers.get('Location')).toContain('/download/v1.1.0/SHA256SUMS');
  });

  it('returns 404 JSON for unknown versions and missing variants', async () => {
    const h = harness([releaseFixture('v1.1.0', { cuda: false })]);
    const unknown = await handle(request('/v9.9.9/linux-x86_64'), h.env, h.deps);
    expect(unknown.status).toBe(404);
    expect((await unknown.json() as { error: string }).error).toBe('not_found');

    const missing = await handle(request('/stable/linux-x86_64/cuda'), h.env, h.deps);
    expect(missing.status).toBe(404);
    expect(missing.headers.get('Content-Type')).toContain('application/json');
  });

  it('supports HEAD on redirects and manifests without a body', async () => {
    const h = harness([releaseFixture('v1.1.0')]);
    const redirect = await handle(request('/stable/linux-x86_64', 'HEAD'), h.env, h.deps);
    expect(redirect.status).toBe(302);
    expect(redirect.body).toBeNull();
    expect(redirect.headers.get('Location')).toBeTruthy();

    const manifestHead = await handle(request('/channels/stable.json', 'HEAD'), h.env, h.deps);
    expect(manifestHead.status).toBe(200);
    expect(manifestHead.body).toBeNull();
    expect(Number(manifestHead.headers.get('Content-Length'))).toBeGreaterThan(0);
  });

  it('rejects unsupported methods', async () => {
    const h = harness([]);
    const response = await handle(request('/channels/stable.json', 'POST'), h.env, h.deps);
    expect(response.status).toBe(405);
    expect(response.headers.get('Allow')).toContain('GET');
  });
});

describe('installer and index routes', () => {
  it('serves install and update scripts from the worker', async () => {
    const h = harness([]);
    const shell = await handle(request('/install.sh'), h.env, h.deps);
    expect(shell.status).toBe(200);
    expect(shell.headers.get('Content-Type')).toContain('text/plain');
    const body = await shell.text();
    expect(body.startsWith('#!/bin/sh')).toBe(true);
    expect(body).toContain('checksum mismatch');

    const ps1 = await handle(request('/install.ps1'), h.env, h.deps);
    expect(ps1.status).toBe(200);
    expect(await ps1.text()).toContain('Get-FileHash');

    const update = await handle(request('/update.sh'), h.env, h.deps);
    expect(update.status).toBe(200);
    expect(await update.text()).toContain('--update');
  });

  it('renders a no-JS index with the latest stable version', async () => {
    const h = harness([releaseFixture('v1.1.0'), releaseFixture('v1.2.0-beta.1')]);
    const response = await handle(request('/'), h.env, h.deps);
    expect(response.status).toBe(200);
    expect(response.headers.get('Content-Type')).toContain('text/html');
    const body = await response.text();
    expect(body).toContain('v1.1.0');
    expect(body).toContain('curl -fsSL https://miner.glyphq.org/install.sh | sh');
    expect(body).not.toContain('<script');
  });

  it('returns JSON 404 for unknown routes', async () => {
    const h = harness([]);
    const response = await handle(request('/nope/whatever/extra/more'), h.env, h.deps);
    expect(response.status).toBe(404);
    expect(response.headers.get('Content-Type')).toContain('application/json');
    expect((await response.json() as { error: string }).error).toBe('not_found');
  });
});
