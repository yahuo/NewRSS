const test = require('node:test');
const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');

const { renderAdminPage, renderFaviconSvg } = require('../src/admin-page');

test('admin page renders the NewRSS logo beside the heading', () => {
  const html = renderAdminPage({
    feeds: [],
    folders: [],
    baseUrl: 'http://localhost:8787',
    readLaterFeedName: 'read-later',
  });
  const dom = new JSDOM(html);
  const heading = dom.window.document.querySelector('.brand-title');
  const logo = heading.querySelector('.brand-logo');

  assert.equal(heading.textContent.trim(), 'NewRSS Feed 管理');
  assert.equal(logo.getAttribute('viewBox'), '0 0 28 28');
  assert.equal(logo.getAttribute('aria-hidden'), 'true');
  assert.equal(logo.querySelectorAll('circle').length, 1);
  assert.equal(logo.querySelectorAll('path').length, 2);
  const favicon = dom.window.document.querySelector('link[rel="icon"]');
  assert.equal(favicon.getAttribute('type'), 'image/svg+xml');
  assert.equal(favicon.getAttribute('href'), '/favicon.svg?v=1');
});

test('favicon reuses the NewRSS RSS mark', () => {
  const dom = new JSDOM(renderFaviconSvg(), { contentType: 'image/svg+xml' });
  const svg = dom.window.document.documentElement;
  assert.equal(svg.getAttribute('viewBox'), '0 0 28 28');
  assert.equal(svg.querySelectorAll('circle').length, 1);
  assert.equal(svg.querySelectorAll('path').length, 2);
});

test('admin feed list renders a per-feed translation switch', () => {
  const html = renderAdminPage({
    feeds: [
      {
        name: 'wired',
        title: 'Wired',
        sourceUrl: 'https://example.com/rss.xml',
        folder: 'TECH',
        feedUrl: 'http://localhost:8787/feeds/wired.xml',
        translateEnabled: true,
        lastRefreshStatus: 'ok',
        lastRefreshedAt: '',
        entryCount: 3,
        errorCount: 0,
        recentEntryErrors: [],
        isManaged: false,
        items: [],
      },
    ],
    folders: ['TECH'],
    baseUrl: 'http://localhost:8787',
    readLaterFeedName: 'read-later',
  });

  assert.match(html, /data-action="toggle-translate"/);
  assert.match(html, /role="switch"/);
  assert.match(html, /"name":"wired"/);
  assert.match(html, /"sourceUrl":"https:\/\/example\.com\/rss\.xml"/);
  assert.match(html, /"folder":"TECH"/);
  assert.match(html, /"translateEnabled":true/);
  assert.ok(html.includes('aria-checked="${feed.translateEnabled ? \'true\' : \'false\'}"'));
  assert.ok(html.includes('data-name="${escapeHtml(feed.name)}"'));
  assert.ok(html.includes('data-source-url="${escapeHtml(feed.sourceUrl)}"'));
  assert.ok(html.includes('data-folder="${escapeHtml(feed.folder || \'\')}"'));
  assert.ok(html.includes('data-translate-enabled="${feed.translateEnabled ? \'true\' : \'false\'}"'));
  assert.ok(html.includes("${feed.translateEnabled ? '关闭' : '开启'}</button>"));
  assert.match(html, /fetch\('\/api\/feeds'/);
  assert.match(html, /translateEnabled: nextTranslateEnabled/);
});

test('admin page keeps recent article failures collapsed with accessible details', () => {
  const feed = {
    ...sourceFeed('wired', 'TECH'),
    lastRefreshStatus: 'partial',
    lastRefreshError: 'feed refresh partially failed',
    errorCount: 2,
    recentEntryErrors: [
      {
        id: 1,
        title: 'Story <script>alert(1)</script>',
        sourceUrl: 'https://example.com/story-1',
        refreshedAt: '2026-07-24T01:02:03.000Z',
        error: 'fetch failed <b>hard</b>',
      },
      {
        id: 2,
        title: 'Story two',
        sourceUrl: 'https://example.com/story-2',
        refreshedAt: '2026-07-24T02:03:04.000Z',
        error: 'translation retry pending',
      },
    ],
  };
  const dom = createAdminDom({
    feeds: [feed],
    fetch: adminPageBootstrapFetch,
  });
  const feedItem = dom.window.document.querySelector('.feed-item');
  const sourceError = feedItem.querySelector('.errors > .error-box:not(details)');
  const details = feedItem.querySelector('details.error-box.error-details');

  assert.equal(sourceError.textContent.trim(), '最近一次源级错误feed refresh partially failed');
  assert.ok(details);
  assert.equal(details.hasAttribute('open'), false);
  assert.match(details.querySelector('summary').textContent, /最近文章处理失败/);
  assert.equal(details.querySelector('.pill.danger').textContent.trim(), '2 条');
  assert.equal(details.querySelectorAll('.error-list > li').length, 2);
  assert.equal(details.querySelector('time').getAttribute('datetime'), '2026-07-24T01:02:03.000Z');
  assert.match(details.textContent, /Story <script>alert\(1\)<\/script>/);
  assert.match(details.textContent, /fetch failed <b>hard<\/b>/);
  assert.equal(details.querySelector('script'), null);
  const sourceLink = details.querySelector('a[href="https://example.com/story-1"]');
  assert.equal(sourceLink.getAttribute('target'), '_blank');
  assert.equal(sourceLink.getAttribute('rel'), 'noreferrer');
  assert.equal(details.querySelector('.error-list-hint'), null);
});

test('admin page distinguishes total failures from the recent failure details', () => {
  const feed = {
    ...sourceFeed('wired', 'TECH'),
    errorCount: 5,
    recentEntryErrors: [
      {
        id: 1,
        title: 'Story one',
        sourceUrl: 'https://example.com/story-1',
        refreshedAt: '2026-07-24T01:02:03.000Z',
        error: 'fetch failed',
      },
      {
        id: 2,
        title: 'Story two',
        sourceUrl: 'https://example.com/story-2',
        refreshedAt: '2026-07-24T02:03:04.000Z',
        error: 'translation retry pending',
      },
    ],
  };
  const dom = createAdminDom({
    feeds: [feed],
    fetch: adminPageBootstrapFetch,
  });
  const details = dom.window.document.querySelector('details.error-details');

  assert.equal(details.querySelector('.pill.danger').textContent.trim(), '最近 2 条');
  assert.equal(details.querySelector('.error-list-hint').textContent.trim(), '共 5 篇文章失败，仅显示最近 2 篇。');
});

test('admin page accepts a display title and renders an in-progress refresh status', async () => {
  const requests = [];
  const html = renderAdminPage({
    feeds: [
      {
        name: 'Economist',
        title: 'The Economist',
        sourceUrl: 'https://www.economist.com/latest/rss.xml',
        folder: '',
        feedUrl: 'http://localhost:8787/feeds/Economist.xml',
        translateEnabled: true,
        lastRefreshStatus: 'refreshing',
        lastRefreshedAt: '2026-07-20T00:00:00.000Z',
        entryCount: 3,
        errorCount: 0,
        recentEntryErrors: [],
        isManaged: false,
        items: [],
      },
    ],
    baseUrl: 'http://localhost:8787',
    readLaterFeedName: 'read-later',
  });
  const dom = new JSDOM(html, {
    runScripts: 'dangerously',
    url: 'http://localhost:8787/admin',
    beforeParse(window) {
      window.fetch = async (url, options = {}) => {
        requests.push({ url, options });
        return {
          ok: true,
          json: async () => options.method === 'POST' ? { ok: true } : { ok: true, feeds: [] },
        };
      };
    },
  });

  assert.ok(dom.window.document.querySelector('input[name="title"]'));
  assert.equal(dom.window.document.querySelector('.feed-item .pill').textContent, '刷新中');

  const form = dom.window.document.getElementById('feed-form');
  form.elements.name.value = 'Economist';
  form.elements.sourceUrl.value = 'https://www.economist.com/latest/rss.xml';
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));
  await new Promise((resolve) => setImmediate(resolve));

  const request = requests.find(({ options }) => options.method === 'POST');
  assert.ok(request);
  assert.equal(Object.hasOwn(JSON.parse(request.options.body), 'title'), false);
});

test('admin page omits the Codex quota guard card and makes no /api/codex requests', async () => {
  const requests = [];
  const html = renderAdminPage({
    feeds: [],
    folders: [],
    baseUrl: 'http://localhost:8787',
    readLaterFeedName: 'read-later',
  });
  assert.doesNotMatch(html, /Codex 额度保护|立即检测 Codex 额度|codex-status|codex-probe|\/api\/codex\//);

  const dom = createAdminDom({
    feeds: [],
    fetch: async (url) => {
      requests.push(String(url));
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  await waitFor(() => requests.some((url) => url.startsWith('/api/read-later/items?')));
  assert.equal(dom.window.document.getElementById('codex-status'), null);
  assert.equal(dom.window.document.getElementById('codex-probe'), null);
  assert.equal(requests.some((url) => url.includes('/api/codex/')), false);
});

test('admin page exposes live status regions', () => {
  const dom = createAdminDom({
    feeds: [],
    fetch: adminPageBootstrapFetch,
  });

  for (const id of ['status', 'read-later-status', 'opml-status', 'subscriptions-status']) {
    const element = dom.window.document.getElementById(id);
    assert.equal(element.getAttribute('role'), 'status');
    assert.equal(element.getAttribute('aria-live'), 'polite');
  }
});

test('Read Later form submits one async job and prevents duplicate submissions', async () => {
  const requests = [];
  let resolveSubmission;
  const submissionResponse = new Promise((resolve) => {
    resolveSubmission = resolve;
  });
  const feed = managedReadLaterFeed();
  const dom = createAdminDom({
    feeds: [feed],
    fetch: async (url, options = {}) => {
      requests.push({ url: String(url), options });
      if (url === '/api/read-later/jobs') {
        return submissionResponse;
      }
      if (url === '/api/read-later/jobs/job-1') {
        return jsonResponse({
          jobId: 'job-1',
          status: 'done',
          result: { title: 'Saved', strategy: 'readability', translated: false },
        });
      }
      if (url === '/api/feeds') {
        return jsonResponse({ ok: true, feeds: [feed] });
      }
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });
  const form = dom.window.document.getElementById('read-later-form');
  form.elements.url.value = 'https://example.com/story';

  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));
  assert.equal(form.querySelector('button[type="submit"]').disabled, true);
  assert.equal(requests.filter(({ url }) => url === '/api/read-later/jobs').length, 1);

  resolveSubmission(jsonResponse({ jobId: 'job-1', status: 'queued' }, 202));
  await waitFor(() => dom.window.document.getElementById('read-later-status').textContent.startsWith('已保存：Saved'));

  const submissions = requests.filter(({ url }) => url === '/api/read-later/jobs');
  assert.equal(submissions.length, 1);
  assert.ok(submissions[0].options.headers['Idempotency-Key']);
  assert.equal(form.querySelector('button[type="submit"]').disabled, false);
  assert.equal(form.elements.url.value, '');
});

test('Read Later list uses server pagination and normalizes search queries with NFKC', async () => {
  const itemRequests = [];
  const feed = managedReadLaterFeed({ entryCount: 21 });
  const firstPage = Array.from({ length: 20 }, (_, index) => readLaterItem(index + 1));
  const dom = createAdminDom({
    feeds: [feed],
    fetch: async (url) => {
      if (String(url).startsWith('/api/read-later/items?')) {
        const parsed = new URL(String(url), 'http://localhost:8787');
        itemRequests.push(parsed);
        const query = parsed.searchParams.get('q') || '';
        const offset = Number(parsed.searchParams.get('offset') || 0);
        if (query) {
          return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
        }
        return offset === 20
          ? jsonResponse({ items: [readLaterItem(21)], total: 21, limit: 20, offset: 20 })
          : jsonResponse({ items: firstPage, total: 21, limit: 20, offset: 0 });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  await waitFor(() => dom.window.document.querySelectorAll('[data-role="read-later-entry-item"]').length === 20);
  dom.window.document.querySelector('[data-action="read-later-page-next"]').click();
  await waitFor(() => dom.window.document.querySelector('.pagination-summary')?.textContent === '21-21 / 21');
  assert.equal(itemRequests.at(-1).searchParams.get('offset'), '20');

  const searchForm = dom.window.document.querySelector('[data-role="read-later-search-form"]');
  searchForm.querySelector('[data-role="read-later-search"]').value = 'Ａ';
  searchForm.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));
  await waitFor(() => itemRequests.at(-1).searchParams.get('q') === 'A');
  assert.equal(itemRequests.at(-1).searchParams.get('offset'), '0');
  await waitFor(() => dom.window.document.querySelector('.empty')?.textContent.includes('没有匹配'));
});

test('Read Later deletion errors stay in the Read Later status region', async () => {
  const feed = managedReadLaterFeed({ entryCount: 1 });
  const dom = createAdminDom({
    feeds: [feed],
    confirm: () => true,
    fetch: async (url, options = {}) => {
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [readLaterItem(1)], total: 1, limit: 20, offset: 0 });
      }
      if (url === '/api/read-later/items/1' && options.method === 'DELETE') {
        return jsonResponse({ ok: false, error: 'forced delete failure' }, 500);
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  await waitFor(() => Boolean(dom.window.document.querySelector('[data-action="delete-read-later-entry"]')));
  dom.window.document.querySelector('[data-action="delete-read-later-entry"]').click();
  await waitFor(() => dom.window.document.getElementById('read-later-status').textContent === 'forced delete failure');
  assert.equal(dom.window.document.getElementById('status').textContent, '');
});

test('reloading feeds keeps the OPML folder selector in sync', async () => {
  const initialFeed = sourceFeed('a', 'A');
  const nextFeeds = [initialFeed, sourceFeed('b', 'B')];
  const dom = createAdminDom({
    feeds: [initialFeed],
    folders: ['A'],
    fetch: async (url, options = {}) => {
      if (url === '/api/feeds' && options.method === 'POST') {
        return jsonResponse({ ok: true }, 201);
      }
      if (url === '/api/feeds') {
        return jsonResponse({ ok: true, feeds: nextFeeds });
      }
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });
  const form = dom.window.document.getElementById('feed-form');
  form.elements.name.value = 'b';
  form.elements.sourceUrl.value = 'https://example.com/b.xml';
  form.elements.folder.value = 'B';
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => Array.from(dom.window.document.querySelectorAll('#export-form option')).some((option) => option.value === 'B'));
  assert.deepEqual(
    Array.from(dom.window.document.querySelectorAll('#export-form option')).map((option) => option.value),
    ['', 'A', 'B']
  );
});

test('admin feed folders start collapsed and summarize source and error counts', () => {
  const dom = createAdminDom({
    feeds: [
      managedReadLaterFeed({ errorCount: 9 }),
      sourceFeed('alpha', 'News'),
      { ...sourceFeed('beta', 'News'), errorCount: 2 },
      { ...sourceFeed('gamma', 'Tech'), lastRefreshStatus: 'partial' },
      sourceFeed('quiet', 'Calm'),
    ],
    fetch: adminPageBootstrapFetch,
  });
  const folders = Array.from(dom.window.document.querySelectorAll('details.folder'));
  const news = folders.find((folder) => folder.dataset.folder === 'News');
  const tech = folders.find((folder) => folder.dataset.folder === 'Tech');
  const calm = folders.find((folder) => folder.dataset.folder === 'Calm');

  assert.equal(folders.length, 3);
  assert.ok(folders.every((folder) => !folder.open));
  assert.ok(news);
  assert.equal(news.querySelector('.folder-name').textContent, 'News');
  assert.equal(news.querySelector('.folder-summary-main .pill').textContent.trim(), '2 个源');
  assert.equal(news.querySelector('.folder-summary-meta .pill.danger').textContent.trim(), '1 个异常');
  assert.equal(tech.querySelector('.folder-summary-meta .pill.danger').textContent.trim(), '1 个异常');
  assert.equal(calm.querySelector('.folder-summary-meta .pill.danger'), null);
  assert.equal(dom.window.document.querySelector('[data-role="feed-list-summary"]').textContent, '共 4 个源');
});

test('admin feed search matches all supported fields without losing focus or folder state', () => {
  const feeds = [
    {
      ...sourceFeed('alpha-name', 'News'),
      title: 'Alpha Journal',
      feedUrl: 'http://localhost:8787/feeds/output-only.xml',
    },
    { ...sourceFeed('beta-name', 'Products'), sourceUrl: 'https://example.com/beta.xml' },
    { ...sourceFeed('gamma-name', 'Culture'), sourceUrl: 'https://feeds.example.com/gamma-path.xml' },
    { ...sourceFeed('delta-name', 'Special Folder') },
  ];
  const dom = createAdminDom({ feeds, fetch: adminPageBootstrapFetch });
  const document = dom.window.document;
  const news = document.querySelector('details.folder[data-folder="News"]');
  news.open = true;
  news.dispatchEvent(new dom.window.Event('toggle'));

  const search = document.querySelector('[data-role="feed-search"]');
  search.focus();
  const cases = [
    ['ＡＬＰＨＡ', 'alpha-name'],
    ['beta-name', 'beta-name'],
    ['gamma-path', 'gamma-name'],
    ['special folder', 'delta-name'],
    ['output-only', 'alpha-name'],
  ];
  for (const [query, expectedName] of cases) {
    search.value = query;
    search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
    assert.deepEqual(visibleFeedNames(document), [expectedName]);
    assert.equal(document.activeElement, search);
    assert.ok(document.querySelector('details.folder').open);
  }

  document.querySelector('[data-role="feed-clear"]').click();
  assert.equal(document.querySelector('details.folder[data-folder="News"]').open, true);
  assert.equal(document.querySelector('details.folder[data-folder="Special Folder"]').open, false);
  assert.equal(search.value, '');

  search.value = 'no-such-source';
  search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
  assert.match(document.querySelector('[data-role="feed-groups"] .empty').textContent, /没有匹配的源/);
  document.querySelector('[data-role="feed-reset"]').click();
  assert.deepEqual(visibleFeedNames(document), feeds.map((feed) => feed.name));
  assert.equal(search.value, '');
  assert.equal(document.querySelector('details.folder[data-folder="News"]').open, true);
});

test('admin feed status filters include article errors and feeds without a refresh timestamp', () => {
  const refreshedAt = '2026-07-24T08:00:00.000Z';
  const feeds = [
    { ...sourceFeed('healthy', 'A'), lastRefreshedAt: refreshedAt },
    { ...sourceFeed('source-error', 'A'), lastRefreshStatus: 'error', lastRefreshedAt: refreshedAt },
    { ...sourceFeed('partial', 'B'), lastRefreshStatus: 'partial', lastRefreshedAt: refreshedAt },
    { ...sourceFeed('article-error', 'B'), errorCount: 1, lastRefreshedAt: refreshedAt },
    { ...sourceFeed('idle', 'C'), lastRefreshStatus: 'idle' },
    sourceFeed('no-timestamp', 'C'),
  ];
  const dom = createAdminDom({ feeds, fetch: adminPageBootstrapFetch });
  const document = dom.window.document;

  document.querySelector('[data-feed-status="error"]').click();
  assert.deepEqual(visibleFeedNames(document), ['source-error', 'partial', 'article-error']);
  assert.equal(document.querySelector('[data-feed-status="error"]').getAttribute('aria-pressed'), 'true');

  document.querySelector('[data-feed-status="idle"]').click();
  assert.deepEqual(visibleFeedNames(document), ['idle', 'no-timestamp']);
  assert.equal(document.querySelector('[data-feed-status="idle"]').getAttribute('aria-pressed'), 'true');

  document.querySelector('[data-feed-status="all"]').click();
  assert.deepEqual(visibleFeedNames(document), feeds.map((feed) => feed.name));
  assert.equal(document.querySelector('[data-feed-status="all"]').getAttribute('aria-pressed'), 'true');
});

test('admin feed reload preserves search and manual folder state', async () => {
  const refreshedAt = '2026-07-24T08:00:00.000Z';
  const feeds = [
    { ...sourceFeed('alpha', 'A'), lastRefreshedAt: refreshedAt },
    { ...sourceFeed('beta', 'B'), lastRefreshedAt: refreshedAt },
  ];
  let feedReloads = 0;
  const dom = createAdminDom({
    feeds,
    fetch: async (url, options = {}) => {
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      if (url === '/api/feeds/beta/refresh' && options.method === 'POST') {
        return jsonResponse({ ok: true });
      }
      if (url === '/api/feeds') {
        feedReloads += 1;
        return jsonResponse({ ok: true, feeds });
      }
      throw new Error('unexpected request: ' + url);
    },
  });
  const document = dom.window.document;
  const folderA = document.querySelector('details.folder[data-folder="A"]');
  folderA.open = true;
  folderA.dispatchEvent(new dom.window.Event('toggle'));

  const search = document.querySelector('[data-role="feed-search"]');
  search.value = 'beta';
  search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
  document.querySelector('[data-action="refresh"][data-name="beta"]').click();

  await waitFor(() => feedReloads === 1 && document.querySelector('[data-role="feed-search"]')?.value === 'beta');
  assert.equal(document.querySelector('details.folder[data-folder="B"]').open, true);

  document.querySelector('[data-role="feed-clear"]').click();
  assert.equal(document.querySelector('details.folder[data-folder="A"]').open, true);
  assert.equal(document.querySelector('details.folder[data-folder="B"]').open, false);
});

test('OPML import rejects files over 2 MiB before reading or uploading', async () => {
  const requests = [];
  const dom = createAdminDom({
    feeds: [],
    fetch: async (url) => {
      requests.push(String(url));
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });
  const form = dom.window.document.getElementById('opml-form');
  const file = new dom.window.File([new Uint8Array(2 * 1024 * 1024 + 1)], 'large.opml');
  installOpmlFormData(dom.window, file);
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => dom.window.document.getElementById('opml-status').textContent.includes('2 MiB'));
  assert.equal(requests.includes('/api/opml/import'), false);
});

test('OPML import reports a readable error for a non-JSON server response', async () => {
  const dom = createAdminDom({
    feeds: [],
    fetch: async (url) => {
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      if (url === '/api/opml/import') {
        return {
          ok: false,
          status: 413,
          json: async () => {
            throw new SyntaxError('HTML response');
          },
        };
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });
  const form = dom.window.document.getElementById('opml-form');
  const file = new dom.window.File(['<opml version="2.0"></opml>'], 'small.opml');
  installOpmlFormData(dom.window, file);
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => dom.window.document.getElementById('opml-status').textContent === '导入失败（HTTP 413）');
});

test('admin page renders hosted subscriptions section and imports OPML into it', async () => {
  const requests = [];
  const dom = createAdminDom({
    feeds: [],
    subscriptions: [
      { url: 'https://example.com/existing.xml', title: 'Existing', folder: 'News' },
    ],
    fetch: async (url, options = {}) => {
      requests.push({ url: String(url), options });
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      if (url === '/api/subscriptions/import') {
        return jsonResponse({
          ok: true,
          added: 1,
          total: 2,
          subscriptions: [
            { url: 'https://example.com/existing.xml', title: 'Existing', folder: 'News' },
            { url: 'https://example.com/new.xml', title: 'New', folder: 'AI / ML' },
          ],
        });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  const { document } = dom.window;
  const section = document.getElementById('subscriptions-section');
  assert.ok(section);
  assert.match(section.textContent, /阅读器订阅列表/);
  assert.match(section.textContent, /服务端不会抓取/);
  assert.match(section.textContent, /只读/);
  assert.equal(document.getElementById('subscriptions-count').textContent.trim(), '1 条');
  assert.ok(section.querySelector('a[href="/subscriptions.opml"]'));
  assert.deepEqual(
    Array.from(section.querySelectorAll('#subscriptions-root details.folder')).map((folder) => folder.dataset.folder),
    ['News']
  );

  const form = document.getElementById('subscriptions-opml-form');
  const file = new dom.window.File(
    ['<opml version="2.0"><body><outline text="New" xmlUrl="https://example.com/new.xml" /></body></opml>'],
    'reader.opml'
  );
  installOpmlFormData(dom.window, file);
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => document.getElementById('subscriptions-count').textContent.trim() === '2 条');
  assert.equal(
    document.getElementById('subscriptions-status').textContent,
    '已解析 2 条，新增 1 条，跳过已存在 1 条'
  );
  const foldersAfterImport = Array.from(section.querySelectorAll('#subscriptions-root details.folder'));
  assert.deepEqual(
    foldersAfterImport.map((folder) => folder.dataset.folder),
    ['AI / ML', 'News']
  );
  assert.equal(section.querySelector('[data-role="subscription-list-summary"]').textContent, '共 2 条订阅');
  const importCall = requests.find((entry) => entry.url === '/api/subscriptions/import');
  assert.ok(importCall);
  assert.equal(importCall.options.method, 'POST');
});

test('hosted subscriptions list shows empty hint and updates immediately after first OPML import', async () => {
  const dom = createAdminDom({
    feeds: [],
    subscriptions: [],
    fetch: async (url) => {
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      if (url === '/api/subscriptions/import') {
        return jsonResponse({
          ok: true,
          added: 2,
          total: 2,
          subscriptions: [
            { url: 'https://example.com/b.xml', title: 'Beta', folder: 'Tech' },
            { url: 'https://example.com/a.xml', title: 'Alpha', folder: '' },
          ],
        });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  const { document } = dom.window;
  const subRoot = document.getElementById('subscriptions-root');
  assert.match(subRoot.querySelector('.empty').textContent, /还没有托管任何订阅/);
  assert.equal(subRoot.querySelector('[data-role="subscription-search"]'), null);

  const form = document.getElementById('subscriptions-opml-form');
  const file = new dom.window.File(['<opml version="2.0"></opml>'], 'first.opml');
  installOpmlFormData(dom.window, file);
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => document.getElementById('subscriptions-count').textContent.trim() === '2 条');
  assert.deepEqual(
    Array.from(subRoot.querySelectorAll('details.folder')).map((folder) => folder.dataset.folder),
    ['未分类', 'Tech']
  );
  assert.equal(subRoot.querySelector('[data-role="subscription-list-summary"]').textContent, '共 2 条订阅');
});

test('hosted subscriptions group by verbatim folder, sort like source list, and stay read-only', () => {
  const dom = createAdminDom({
    feeds: [],
    subscriptions: [
      { url: 'https://example.com/tech-1.xml', title: 'Tech First', folder: 'Tech' },
      { url: 'https://example.com/ai-slash.xml', title: 'AI Slash', folder: 'AI/ML' },
      { url: 'https://example.com/uncat-1.xml', title: 'Uncat One', folder: '' },
      { url: 'https://example.com/ai-spaced.xml', title: 'AI Spaced', folder: 'AI / ML' },
      { url: 'https://example.com/ai-double-spaced.xml', title: 'AI Double Spaced', folder: 'AI  /  ML' },
      { url: 'https://example.com/tech-2.xml', title: '', folder: 'Tech' },
      { url: 'https://example.com/uncat-2.xml', title: 'Uncat Two', folder: '' },
    ],
    fetch: adminPageBootstrapFetch,
  });

  const subRoot = dom.window.document.getElementById('subscriptions-root');
  const folders = Array.from(subRoot.querySelectorAll('details.folder'));

  assert.deepEqual(
    folders.map((folder) => ({
      name: folder.querySelector('.folder-name').textContent,
      count: folder.querySelector('.folder-summary-main .pill').textContent.trim(),
      open: folder.open,
    })),
    [
      { name: '未分类', count: '2 条', open: false },
      { name: 'AI  /  ML', count: '1 条', open: false },
      { name: 'AI / ML', count: '1 条', open: false },
      { name: 'AI/ML', count: '1 条', open: false },
      { name: 'Tech', count: '2 条', open: false },
    ]
  );
  assert.equal(
    dom.window.getComputedStyle(folders[1].querySelector('.folder-name')).whiteSpace,
    'pre'
  );

  const techTitles = Array.from(folders[4].querySelectorAll('.feed-item strong')).map((el) => el.textContent);
  assert.deepEqual(techTitles, ['Tech First', 'https://example.com/tech-2.xml']);

  const firstLink = folders[4].querySelector('.feed-item .meta a');
  assert.equal(firstLink.getAttribute('href'), 'https://example.com/tech-1.xml');
  assert.equal(firstLink.getAttribute('target'), '_blank');
  assert.equal(firstLink.getAttribute('rel'), 'noreferrer');

  assert.equal(subRoot.querySelector('[data-feed-status]'), null);
  assert.equal(subRoot.querySelector('.feed-item button'), null);
  assert.equal(subRoot.querySelector('.feed-item [data-action]'), null);
});

test('hosted subscriptions search matches title, url, and folder while preserving manual folder state', () => {
  const dom = createAdminDom({
    feeds: [],
    subscriptions: [
      { url: 'https://example.com/alpha-feed.xml', title: 'Alpha Journal', folder: 'News' },
      { url: 'https://feeds.example.com/beta-path.xml', title: 'Beta Weekly', folder: 'AI / ML' },
      { url: 'https://example.com/gamma.xml', title: 'Gamma Notes', folder: '' },
    ],
    fetch: adminPageBootstrapFetch,
  });

  const { document } = dom.window;
  const subRoot = document.getElementById('subscriptions-root');
  const newsFolder = subRoot.querySelector('details.folder[data-folder="News"]');
  newsFolder.open = true;
  newsFolder.dispatchEvent(new dom.window.Event('toggle'));

  const search = subRoot.querySelector('[data-role="subscription-search"]');
  const clear = subRoot.querySelector('[data-role="subscription-clear"]');
  assert.equal(clear.disabled, true);
  search.focus();

  const cases = [
    ['ＡＬＰＨＡ', ['Alpha Journal'], '显示 1 / 3 条订阅'],
    ['beta-path', ['Beta Weekly'], '显示 1 / 3 条订阅'],
    ['ai / ml', ['Beta Weekly'], '显示 1 / 3 条订阅'],
  ];
  for (const [query, expectedTitles, expectedSummary] of cases) {
    search.value = query;
    search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
    assert.equal(document.activeElement, search);
    assert.equal(clear.disabled, false);
    assert.equal(subRoot.querySelector('[data-role="subscription-list-summary"]').textContent, expectedSummary);
    assert.deepEqual(
      Array.from(subRoot.querySelectorAll('.feed-item strong')).map((el) => el.textContent),
      expectedTitles
    );
    assert.ok(Array.from(subRoot.querySelectorAll('details.folder')).every((folder) => folder.open));
  }

  clear.click();
  assert.equal(search.value, '');
  assert.equal(clear.disabled, true);
  assert.equal(subRoot.querySelector('[data-role="subscription-list-summary"]').textContent, '共 3 条订阅');
  assert.equal(subRoot.querySelector('details.folder[data-folder="News"]').open, true);
  assert.equal(subRoot.querySelector('details.folder[data-folder="AI / ML"]').open, false);

  search.value = 'no-match-subscription';
  search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
  assert.equal(subRoot.querySelector('[data-role="subscription-list-summary"]').textContent, '显示 0 / 3 条订阅');
  assert.match(subRoot.querySelector('[data-role="subscription-groups"] .empty').textContent, /没有匹配的订阅/);

  subRoot.querySelector('[data-role="subscription-reset"]').click();
  assert.equal(search.value, '');
  assert.equal(subRoot.querySelectorAll('.feed-item').length, 3);
  assert.equal(subRoot.querySelector('details.folder[data-folder="News"]').open, true);
});

test('hosted subscriptions escape HTML in title, folder, and url and neutralize non-http links', () => {
  const dom = createAdminDom({
    feeds: [],
    subscriptions: [
      {
        url: 'https://example.com/feed?a=1&b="><img src=x onerror=alert(1)>',
        title: '<script>alert("title")</script> & <b>Bold</b>',
        folder: '<img src=x onerror=alert(1)> / "Quotes"',
      },
      {
        url: 'javascript:alert(1)',
        title: 'Bad Scheme',
        folder: 'Safe',
      },
    ],
    fetch: adminPageBootstrapFetch,
  });

  const subRoot = dom.window.document.getElementById('subscriptions-root');
  assert.equal(subRoot.querySelector('script'), null);
  assert.equal(subRoot.querySelector('img'), null);

  const folders = Array.from(subRoot.querySelectorAll('details.folder'));
  const xssFolder = folders[0];
  assert.equal(xssFolder.querySelector('.folder-name').textContent, '<img src=x onerror=alert(1)> / "Quotes"');
  assert.equal(xssFolder.querySelector('.feed-item strong').textContent, '<script>alert("title")</script> & <b>Bold</b>');
  const escapedLink = xssFolder.querySelector('.feed-item .meta a');
  assert.equal(escapedLink.getAttribute('href'), 'https://example.com/feed?a=1&b="><img src=x onerror=alert(1)>');
  assert.equal(escapedLink.textContent, 'https://example.com/feed?a=1&b="><img src=x onerror=alert(1)>');

  const safeFolder = folders[1];
  assert.equal(safeFolder.querySelector('.feed-item .meta a'), null);
  assert.match(safeFolder.querySelector('.feed-item .meta').textContent, /javascript:alert\(1\)/);
});

test('hosted subscriptions OPML import rejects files over 2 MiB before uploading', async () => {
  const requests = [];
  const dom = createAdminDom({
    feeds: [],
    fetch: async (url) => {
      requests.push(String(url));
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  const form = dom.window.document.getElementById('subscriptions-opml-form');
  const file = new dom.window.File([new Uint8Array(2 * 1024 * 1024 + 1)], 'huge.opml');
  installOpmlFormData(dom.window, file);
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => dom.window.document.getElementById('subscriptions-status').textContent.includes('2 MiB'));
  assert.equal(requests.includes('/api/subscriptions/import'), false);
});

test('hosted subscriptions follow server folder order initially, during search, and after OPML import', async () => {
  const dom = createAdminDom({
    feeds: [],
    subscriptions: [
      { url: 'https://example.com/a.xml', title: 'Alpha Feed', folder: 'Alpha' },
      { url: 'https://example.com/u.xml', title: 'Uncat Feed', folder: '' },
      { url: 'https://example.com/t.xml', title: 'Tech Feed', folder: '科技' },
      { url: 'https://example.com/n.xml', title: 'News Feed', folder: '新闻' },
    ],
    subscriptionFolders: ['新闻', 'Alpha', '科技'],
    fetch: async (url) => {
      if (String(url).startsWith('/api/read-later/items?')) {
        return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
      }
      if (url === '/api/subscriptions/import') {
        return jsonResponse({
          ok: true,
          added: 1,
          total: 1,
          folders: ['新闻', 'Alpha', '科技', '播客'],
          subscriptions: [
            { url: 'https://example.com/a.xml', title: 'Alpha Feed', folder: 'Alpha' },
            { url: 'https://example.com/u.xml', title: 'Uncat Feed', folder: '' },
            { url: 'https://example.com/t.xml', title: 'Tech Feed', folder: '科技' },
            { url: 'https://example.com/n.xml', title: 'News Feed', folder: '新闻' },
            { url: 'https://example.com/p.xml', title: 'Podcast Feed', folder: '播客' },
          ],
        });
      }
      throw new Error(`unexpected request: ${url}`);
    },
  });

  const { document } = dom.window;
  const subRoot = document.getElementById('subscriptions-root');
  const getFolderNames = () =>
    Array.from(subRoot.querySelectorAll('details.folder')).map((folder) => folder.dataset.folder);

  assert.deepEqual(getFolderNames(), ['未分类', '新闻', 'Alpha', '科技']);

  // Filtering preserves server folder order.
  const search = subRoot.querySelector('[data-role="subscription-search"]');
  search.value = 'Feed';
  search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));
  assert.deepEqual(getFolderNames(), ['未分类', '新闻', 'Alpha', '科技']);
  search.value = '';
  search.dispatchEvent(new dom.window.Event('input', { bubbles: true }));

  // Importing OPML updates groups using the returned folders order.
  const form = document.getElementById('subscriptions-opml-form');
  const file = new dom.window.File(
    ['<opml version="2.0"><body><outline text="播客"><outline type="rss" text="Podcast Feed" xmlUrl="https://example.com/p.xml" /></outline></body></opml>'],
    'podcast.opml'
  );
  installOpmlFormData(dom.window, file);
  form.dispatchEvent(new dom.window.Event('submit', { bubbles: true, cancelable: true }));

  await waitFor(() => document.getElementById('subscriptions-count').textContent.trim() === '5 条');
  assert.deepEqual(getFolderNames(), ['未分类', '新闻', 'Alpha', '科技', '播客']);
});

function createAdminDom({ feeds, folders = [], subscriptions = [], subscriptionFolders = [], fetch, confirm = () => false }) {
  return new JSDOM(renderAdminPage({
    feeds,
    folders,
    baseUrl: 'http://localhost:8787',
    readLaterFeedName: 'read-later',
    subscriptions,
    subscriptionFolders,
  }), {
    runScripts: 'dangerously',
    url: 'http://localhost:8787/admin',
    beforeParse(window) {
      window.fetch = fetch;
      window.confirm = confirm;
    },
  });
}

function jsonResponse(data, status = 200) {
  return {
    ok: status >= 200 && status < 300,
    status,
    json: async () => data,
  };
}

async function adminPageBootstrapFetch(url) {
  if (String(url).startsWith('/api/read-later/items?')) {
    return jsonResponse({ items: [], total: 0, limit: 20, offset: 0 });
  }
  throw new Error(`unexpected request: ${url}`);
}

function installOpmlFormData(window, file) {
  window.FormData = class {
    constructor(form) {
      this.form = form;
    }

    get(name) {
      if (name === 'opmlFile') {
        return file;
      }
      return this.form.elements[name]?.value || '';
    }
  };
}

function managedReadLaterFeed(overrides = {}) {
  return {
    name: 'read-later',
    title: 'Read Later',
    sourceUrl: 'newrss-managed://read-later',
    folder: 'Read Later',
    feedUrl: 'http://localhost:8787/feeds/read-later.xml',
    translateEnabled: false,
    lastRefreshStatus: 'ok',
    lastRefreshedAt: '',
    entryCount: 0,
    errorCount: 0,
    recentEntryErrors: [],
    isManaged: true,
    items: [],
    ...overrides,
  };
}

function sourceFeed(name, folder) {
  return {
    name,
    title: name.toUpperCase(),
    sourceUrl: `https://example.com/${name}.xml`,
    folder,
    feedUrl: `http://localhost:8787/feeds/${name}.xml`,
    translateEnabled: false,
    lastRefreshStatus: 'ok',
    lastRefreshedAt: '',
    entryCount: 0,
    errorCount: 0,
    recentEntryErrors: [],
    isManaged: false,
    items: [],
  };
}

function visibleFeedNames(document) {
  return Array.from(document.querySelectorAll('.feed-item [data-action="refresh"]'))
    .map((button) => button.dataset.name);
}

function readLaterItem(id) {
  return {
    id,
    title: `Item ${id}`,
    sourceUrl: `https://example.com/items/${id}`,
    articleUrl: `http://localhost:8787/articles/${id}`,
    sourcePublishedAt: '2026-07-23T00:00:00.000Z',
    translated: false,
  };
}

async function waitFor(predicate, message = 'timed out waiting for admin page state') {
  for (let attempt = 0; attempt < 200; attempt += 1) {
    if (predicate()) {
      return;
    }
    await new Promise((resolve) => setImmediate(resolve));
  }
  assert.fail(message);
}
