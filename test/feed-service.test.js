const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { JSDOM } = require('jsdom');

const Database = require('../src/db');
const FeedService = require('../src/feed-service');
const { stableGuid } = require('../src/utils');

const createService = (configOverrides = {}) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-feed-service-'));
  const db = new Database(path.join(directory, 'newrss.db'));
  const config = {
    appBaseUrl: '',
    defaultFeedName: '',
    defaultFeedUrl: '',
    openaiApiKey: '',
    httpTimeoutMs: 5_000,
    maxItemsPerFeed: 50,
    maxItemsPerRefresh: 10,
    articleRecheckHours: 24,
    itemRefreshConcurrency: 3,
    feedRefreshConcurrency: 2,
    outboundAllowedHosts: ['example.com', 'www.nytimes.com'],
    upstreamProxyUrl: '',
    userAgent: 'NewRSS test',
    ...configOverrides,
  };

  return {
    db,
    directory,
    service: new FeedService({ db, config }),
  };
};

test('manual feed display title defaults to its name and survives later updates', (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: '',
    translateEnabled: true,
  });
  assert.equal(db.getFeedByName('Economist').title, 'Economist');

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'The Economist',
    translateEnabled: true,
  });
  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: 'News',
    translateEnabled: false,
  });
  assert.equal(db.getFeedByName('Economist').title, 'The Economist');

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: 'News',
    title: '',
    translateEnabled: false,
  });
  assert.equal(db.getFeedByName('Economist').title, 'The Economist');
});

test('feed metadata changes advance the RSS revision and invalidate cached XML', (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const request = { get: () => 'newrss.local:8787', protocol: 'http' };
  service.saveFeed({
    name: 'MetadataFeed',
    sourceUrl: 'https://example.com/feed.xml',
    title: 'Old title',
    translateEnabled: false,
  });
  const firstXml = service.renderFeedXml({ request, feedName: 'MetadataFeed' });
  const firstRevision = db.getFeedByName('MetadataFeed').content_revision;

  service.saveFeed({
    name: 'MetadataFeed',
    sourceUrl: 'https://example.com/feed.xml',
    title: 'New title',
    translateEnabled: true,
  });
  const secondXml = service.renderFeedXml({ request, feedName: 'MetadataFeed' });
  const updated = db.getFeedByName('MetadataFeed');

  assert.ok(updated.content_revision > firstRevision);
  assert.notEqual(secondXml, firstXml);
  assert.match(secondXml, /New title/);
  assert.match(secondXml, /<language><!\[CDATA\[zh-CN\]\]><\/language>/);
});

test('RSS output removes invalid XML characters without corrupting Unicode', (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const now = new Date().toISOString();
  service.saveFeed({
    name: 'XmlSafety',
    sourceUrl: 'https://example.com/feed.xml',
    title: 'XML Safety',
    translateEnabled: false,
  });
  db.upsertEntry({
    feedName: 'XmlSafety',
    sourceGuid: 'invalid-control-character',
    sourceUrl: 'https://example.com/article',
    sourceTitle: 'Coffee\u000b story 😀',
    sourceContentHtml: '<p>Aga Wieckowska\u000b\u000bVIDEO 😀</p>',
    extractedContentHtml: null,
    translationProvider: 'readability',
    refreshStatus: 'ok',
    refreshedAt: now,
    createdAt: now,
    updatedAt: now,
  });

  const xml = service.renderFeedXml({
    request: { get: () => 'newrss.local:8787', protocol: 'http' },
    feedName: 'XmlSafety',
  });

  assert.equal(xml.includes('\u000b'), false);
  assert.match(xml, /Coffee story 😀/);
  assert.match(xml, /Aga WieckowskaVIDEO 😀/);
  assert.doesNotThrow(() => new JSDOM(xml, { contentType: 'text/xml' }));
});

test('RSS cache applies a global byte budget and evicts the least recently used feed', (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const request = { get: () => 'newrss.local:8787', protocol: 'http' };
  for (const name of ['FirstCacheFeed', 'SecondCacheFeed']) {
    service.saveFeed({
      name,
      sourceUrl: `https://example.com/${name}.xml`,
      title: name,
      translateEnabled: false,
    });
  }

  const firstXml = service.renderFeedXml({ request, feedName: 'FirstCacheFeed' });
  service.invalidateFeedXmlCache('FirstCacheFeed');
  service.config.rssCacheMaxBytes = Buffer.byteLength(firstXml, 'utf8') + 128;
  service.renderFeedXml({ request, feedName: 'FirstCacheFeed' });
  service.renderFeedXml({ request, feedName: 'SecondCacheFeed' });

  assert.equal(service.feedXmlCache.size, 1);
  assert.ok(service.feedXmlCacheBytes <= service.config.rssCacheMaxBytes);
  assert.match(service.feedXmlCache.keys().next().value, /^SecondCacheFeed\n/);
});

test('auto-derived feed name collisions get a stable URL hash and missing folder updates preserve the folder', (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const first = service.saveFeed({
    name: 'example-com-feed', sourceUrl: 'https://example.com/feed?edition=one', folder: 'News', autoName: true,
  });
  const second = service.saveFeed({
    name: 'example-com-feed', sourceUrl: 'https://example.com/feed?edition=two', folder: 'Other', autoName: true,
  });
  assert.equal(first.name, 'example-com-feed');
  assert.match(second.name, /^example-com-feed-[0-9a-f]{8}$/);
  assert.notEqual(second.name, first.name);

  service.saveFeed({ name: first.name, sourceUrl: first.source_url, title: 'Updated' });
  assert.equal(db.getFeedByName(first.name).folder, 'News');
});

test('generic feed operations cannot overwrite or delete the managed Read Later feed', (t) => {
  const { db, directory, service } = createService();
  service.config.readLaterFeedName = 'read-later';
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  assert.throws(
    () => service.saveFeed({ name: 'read-later', sourceUrl: 'https://example.com/feed.xml' }),
    (error) => error.code === 'FEED_CONFLICT'
  );
  assert.throws(
    () => service.deleteFeed('read-later'),
    (error) => error.code === 'FEED_CONFLICT'
  );
});

test('refresh exposes an in-progress status and does not replace the display title', async (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'The Economist',
    translateEnabled: false,
  });
  db.setFeedRefreshResult('Economist', '2026-07-20T00:00:00.000Z', 'error', 'fetch failed');

  let finishParsing;
  service.parseSourceFeed = () => new Promise((resolve) => {
    finishParsing = resolve;
  });

  const refresh = service.refreshStoredFeed({ parser: {}, feedName: 'Economist' });
  const refreshingFeed = db.getFeedByName('Economist');
  assert.equal(refreshingFeed.last_refresh_status, 'refreshing');
  assert.equal(refreshingFeed.last_refresh_error, null);

  finishParsing({
    title: 'Latest Updates',
    items: [],
  });
  const result = await refresh;
  const refreshedFeed = db.getFeedByName('Economist');

  assert.equal(result.status, 'ok');
  assert.equal(refreshedFeed.last_refresh_status, 'ok');
  assert.equal(refreshedFeed.title, 'The Economist');
});

test('unexpected refresh failures replace the in-progress status with an error', async (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'The Economist',
    translateEnabled: false,
  });
  service.parseSourceFeed = async () => ({
    title: 'Latest Updates',
    items: [{ guid: 'article-1', link: 'https://www.economist.com/article-1' }],
  });
  db.getEntryByFeedAndGuid = () => {
    throw new Error('Unable to read Codex auth file /Users/example/.codex/auth.json');
  };

  await assert.rejects(
    service.refreshStoredFeed({ parser: {}, feedName: 'Economist' }),
    /Codex auth file/
  );

  const feed = db.getFeedByName('Economist');
  assert.equal(feed.last_refresh_status, 'error');
  assert.equal(feed.last_refresh_error, 'operation failed; see server logs for details');
});

test('refresh skips New York Times live items before applying the item limit', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  let fetchCount = 0;

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'NYTimesWorld',
    sourceUrl: 'https://rss.nytimes.com/services/xml/rss/nyt/World.xml',
    folder: '',
    title: 'NYTimes World',
    translateEnabled: false,
  });
  service.config.maxItemsPerRefresh = 1;
  service.parseSourceFeed = async () => ({
    title: 'NYTimes World',
    items: [
      {
        guid: 'live-item',
        title: 'Live update',
        link: 'https://www.nytimes.com/live/2026/07/20/world/iran-war#latest',
      },
      {
        guid: 'regular-item',
        title: 'Regular article',
        link: 'https://www.nytimes.com/2026/07/20/world/regular-article.html',
      },
    ],
  });
  global.fetch = async () => {
    fetchCount += 1;
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Regular article</title></head>
        <body>
          <article>
            <h1>Regular article</h1>
            <p>${'Complete article paragraph. '.repeat(40)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  const result = await service.refreshStoredFeed({ parser: {}, feedName: 'NYTimesWorld' });
  const entries = db.listEntriesByFeed('NYTimesWorld', 10);

  assert.equal(result.status, 'ok');
  assert.equal(result.items.length, 1);
  assert.equal(result.items[0].title, 'Regular article');
  assert.equal(fetchCount, 1);
  assert.equal(entries.length, 1);
  assert.equal(entries[0].source_url, 'https://www.nytimes.com/2026/07/20/world/regular-article.html');
});

test('News Sitemap entries fetch article bodies and publish translated RSS content', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  const sourceUrl = 'https://www.reuters.com/arc/outboundfeeds/news-sitemap/?outputType=xml';
  const articleUrl = 'https://www.reuters.com/world/example-story-2026-08-01/';
  let articleFetchCount = 0;

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Reuters',
    sourceUrl,
    folder: 'News',
    title: 'Reuters',
    translateEnabled: true,
  });
  service.config.outboundAllowedHosts = ['www.reuters.com'];
  service.config.maxItemsPerRefresh = 1;
  service.config.newsSitemapLanguages = ['en'];
  service.config.newsSitemapSections = ['world'];
  service.fetchSourceFeed = async (requestedUrl) => {
    assert.equal(requestedUrl, sourceUrl);
    return `<?xml version="1.0" encoding="UTF-8"?>
      <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"
        xmlns:news="http://www.google.com/schemas/sitemap-news/0.9">
        <url>
          <loc>https://www.reuters.com/sports/excluded-story-2026-08-01/</loc>
          <news:news>
            <news:publication><news:name>Reuters</news:name><news:language>en</news:language></news:publication>
            <news:publication_date>2026-08-01T01:03:03.000Z</news:publication_date>
            <news:title>Excluded sports story</news:title>
          </news:news>
        </url>
        <url>
          <loc>${articleUrl}</loc>
          <news:news>
            <news:publication><news:name>Reuters</news:name><news:language>en</news:language></news:publication>
            <news:publication_date>2026-08-01T01:02:03.000Z</news:publication_date>
            <news:title>Example Reuters story</news:title>
          </news:news>
        </url>
      </urlset>`;
  };
  global.fetch = async (url) => {
    articleFetchCount += 1;
    assert.equal(url.toString(), articleUrl);
    return new Response(`<!doctype html><html><head><title>Example Reuters story</title></head><body>
      <article><h1>Example Reuters story</h1><p>${'Complete Reuters article paragraph. '.repeat(40)}</p></article>
    </body></html>`, { status: 200 });
  };
  service.translationService.shouldTranslate = () => true;
  service.translationService.translateArticle = async ({ sourceTitle, contentHtml, sourceUrl: translatedSourceUrl }) => {
    assert.equal(sourceTitle, 'Example Reuters story');
    assert.equal(translatedSourceUrl, articleUrl);
    assert.match(contentHtml, /Complete Reuters article paragraph/);
    return {
      translatedTitle: '路透社示例报道',
      translatedContentHtml: '<p>完整的中文译文。</p>',
      provider: 'test',
    };
  };

  const result = await service.refreshStoredFeed({
    parser: { parseString: () => { throw new Error('RSS parser should not receive a News Sitemap'); } },
    feedName: 'Reuters',
  });
  const [entry] = db.listEntriesByFeed('Reuters', 10);
  const xml = service.renderFeedXml({
    request: { get: () => 'newrss.local:8787', protocol: 'http' },
    feedName: 'Reuters',
  });

  assert.equal(result.status, 'ok');
  assert.equal(articleFetchCount, 1);
  assert.equal(entry.source_url, articleUrl);
  assert.equal(entry.source_published_at, '2026-08-01T01:02:03.000Z');
  assert.equal(entry.translated_title, '路透社示例报道');
  assert.equal(entry.translation_provider, 'readability+test');
  assert.match(xml, /路透社示例报道/);
  assert.match(xml, /完整的中文译文/);
});

test('scheduled and manual refreshes do not overlap', async (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  service.saveFeed({
    name: 'LockedFeed',
    sourceUrl: 'https://example.com/feed.xml',
    title: 'Locked Feed',
    translateEnabled: false,
  });

  let finishParsing;
  service.parseSourceFeed = () => new Promise((resolve) => { finishParsing = resolve; });
  const active = service.refreshStoredFeed({ parser: {}, feedName: 'LockedFeed' });
  const scheduled = await service.tryRefreshAllFeeds({ parser: {} });
  assert.equal(scheduled.skipped, true);
  assert.match(scheduled.reason, /feed:LockedFeed/);
  await assert.rejects(
    service.refreshStoredFeed({ parser: {}, feedName: 'LockedFeed' }),
    (error) => error.code === 'REFRESH_IN_PROGRESS'
  );

  finishParsing({ title: 'Locked Feed', items: [] });
  await active;
});

test('recent unchanged entries reuse extracted content without fetching the article again', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  let fetchCount = 0;
  global.fetch = async () => {
    fetchCount += 1;
    return new Response(`<article><p>${'Complete article content. '.repeat(40)}</p></article>`, { status: 200 });
  };
  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  service.saveFeed({ name: 'ReuseFeed', sourceUrl: 'https://example.com/feed.xml', translateEnabled: false });
  service.parseSourceFeed = async () => ({
    title: 'Reuse', items: [{ guid: 'same', title: 'Same', link: 'https://example.com/same' }],
  });

  await service.refreshStoredFeed({ parser: {}, feedName: 'ReuseFeed' });
  const before = db.getEntryByFeedAndGuid('ReuseFeed', stableGuid({ guid: 'same' })).source_fetched_at;
  const second = await service.refreshStoredFeed({ parser: {}, feedName: 'ReuseFeed' });
  const after = db.getEntryByFeedAndGuid('ReuseFeed', stableGuid({ guid: 'same' })).source_fetched_at;
  assert.equal(fetchCount, 1);
  assert.equal(second.items[0].reused, true);
  assert.equal(after, before);
});

test('due translations retry from stored content even after the entry falls outside the upstream slice', async (t) => {
  const { db, directory, service } = createService();
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  service.saveFeed({ name: 'DueFeed', sourceUrl: 'https://example.com/feed.xml', translateEnabled: true });
  const now = new Date().toISOString();
  db.upsertEntry({
    feedName: 'DueFeed', sourceGuid: 'old-entry', sourceUrl: 'https://example.com/old',
    sourceTitle: 'Old English title', sourceContentHtml: '<p>Old English article content.</p>',
    extractedContentHtml: null, translationProvider: 'readability', refreshStatus: 'error',
    refreshError: 'translation timeout', refreshedAt: now, createdAt: now, updatedAt: now,
  });
  db.db.prepare(`
    UPDATE entries
    SET translation_retry_after = ?, translation_failure_count = 1
    WHERE feed_name = ? AND source_guid = ?
  `).run('2020-01-01T00:00:00.000Z', 'DueFeed', 'old-entry');
  service.parseSourceFeed = async () => ({ title: 'DueFeed', items: [] });
  service.translationService.shouldTranslate = () => true;
  let calls = 0;
  service.translationService.translateArticle = async () => {
    calls += 1;
    return { translatedTitle: '旧文章', translatedContentHtml: '<p>旧文章译文</p>', provider: 'test' };
  };

  await service.refreshAllFeeds({ parser: {} });
  const entry = db.getEntryByFeedAndGuid('DueFeed', 'old-entry');
  assert.equal(calls, 1);
  assert.equal(entry.translated_content_html, '<p>旧文章译文</p>');
  assert.equal(entry.translation_retry_after, null);
});

test('translation backoff persists across service restart and content changes clear it', async (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-feed-backoff-'));
  const dbPath = path.join(directory, 'newrss.db');
  const originalFetch = global.fetch;
  let articleBody = 'Stable English article body. '.repeat(50);
  global.fetch = async () => new Response(`<!doctype html><html><head><title>Article</title></head><body><article><p>${articleBody}</p></article></body></html>`, { status: 200 });
  let db = new Database(dbPath);
  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const config = {
    appBaseUrl: '', defaultFeedName: '', defaultFeedUrl: '', httpTimeoutMs: 5_000,
    maxItemsPerFeed: 50, maxItemsPerRefresh: 10, upstreamProxyUrl: '', userAgent: 'NewRSS test',
    articleRecheckHours: 24, itemRefreshConcurrency: 3, feedRefreshConcurrency: 2,
    outboundAllowedHosts: ['example.com'],
  };
  const item = { guid: 'article-1', title: 'English article title', link: 'https://example.com/article' };
  const sourceGuid = stableGuid(item);
  let service = new FeedService({ db, config });
  service.saveFeed({
    name: 'BackoffFeed', sourceUrl: 'https://example.com/feed.xml', title: 'Backoff', translateEnabled: true,
  });
  service.parseSourceFeed = async () => ({ title: 'Backoff', items: [item] });
  service.translationService.shouldTranslate = () => true;
  service.translationService.translateArticle = async () => { throw new Error('translation timeout'); };

  const first = await service.refreshStoredFeed({ parser: {}, feedName: 'BackoffFeed' });
  assert.equal(first.items[0].status, 'error');
  let entry = db.getEntryByFeedAndGuid('BackoffFeed', sourceGuid);
  assert.equal(entry.translation_failure_count, 1);
  assert.ok(entry.translation_retry_after > entry.translation_last_failed_at);

  db.db.close();
  db = new Database(dbPath);
  service = new FeedService({ db, config });
  service.parseSourceFeed = async () => ({ title: 'Backoff', items: [item] });
  service.translationService.shouldTranslate = () => true;
  let translationCalls = 0;
  service.translationService.translateArticle = async () => {
    translationCalls += 1;
    return { translatedTitle: '中文标题', translatedContentHtml: '<p>中文正文</p>', provider: 'test' };
  };

  const second = await service.refreshStoredFeed({ parser: {}, feedName: 'BackoffFeed' });
  assert.equal(second.items[0].status, 'backoff');
  assert.equal(translationCalls, 0);
  assert.equal(db.getEntryByFeedAndGuid('BackoffFeed', sourceGuid).translation_failure_count, 1);

  articleBody = 'Changed English article body. '.repeat(50);
  db.db.prepare(`UPDATE entries SET source_fetched_at = ? WHERE feed_name = ? AND source_guid = ?`).run(
    '2020-01-01T00:00:00.000Z', 'BackoffFeed', sourceGuid
  );
  const third = await service.refreshStoredFeed({ parser: {}, feedName: 'BackoffFeed' });
  assert.equal(third.items[0].status, 'ok');
  assert.equal(translationCalls, 1);
  entry = db.getEntryByFeedAndGuid('BackoffFeed', sourceGuid);
  assert.equal(entry.translation_failure_count, 0);
  assert.equal(entry.translation_retry_after, null);
});

test('expired translation backoff retries instead of reusing an older translation', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  let articleBody = 'Original English article body. '.repeat(50);
  global.fetch = async () => new Response(`<article><p>${articleBody}</p></article>`, { status: 200 });
  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  service.saveFeed({
    name: 'RetryFeed', sourceUrl: 'https://example.com/feed.xml', title: 'Retry', translateEnabled: true,
  });
  const item = { guid: 'retry-article', title: 'English retry title', link: 'https://example.com/retry' };
  const sourceGuid = stableGuid(item);
  service.parseSourceFeed = async () => ({ title: 'Retry', items: [item] });
  service.translationService.shouldTranslate = () => true;
  service.translationService.translateArticle = async () => ({
    translatedTitle: '旧标题', translatedContentHtml: '<p>旧译文</p>', provider: 'test',
  });
  await service.refreshStoredFeed({ parser: {}, feedName: 'RetryFeed' });

  articleBody = 'Changed English article body. '.repeat(50);
  db.db.prepare(`UPDATE entries SET source_fetched_at = ? WHERE feed_name = ? AND source_guid = ?`).run(
    '2020-01-01T00:00:00.000Z', 'RetryFeed', sourceGuid
  );
  service.translationService.translateArticle = async () => { throw new Error('translation timeout'); };
  await service.refreshStoredFeed({ parser: {}, feedName: 'RetryFeed' });
  const duringResult = await service.refreshStoredFeed({ parser: {}, feedName: 'RetryFeed' });
  const during = db.getEntryByFeedAndGuid('RetryFeed', sourceGuid);
  assert.equal(duringResult.items[0].status, 'backoff');
  assert.equal(during.translated_content_html, null);
  assert.equal(during.translated_title, null);
  assert.match(during.extracted_content_html, /Changed English article body/);
  db.db.prepare(`UPDATE entries SET translation_retry_after = ? WHERE feed_name = ? AND source_guid = ?`).run(
    new Date(Date.now() - 1000).toISOString(), 'RetryFeed', sourceGuid
  );

  let retryCalls = 0;
  service.translationService.translateArticle = async () => {
    retryCalls += 1;
    return { translatedTitle: '新标题', translatedContentHtml: '<p>新译文</p>', provider: 'test' };
  };
  await service.refreshStoredFeed({ parser: {}, feedName: 'RetryFeed' });
  const entry = db.getEntryByFeedAndGuid('RetryFeed', sourceGuid);
  assert.equal(retryCalls, 1);
  assert.equal(entry.translated_content_html, '<p>新译文</p>');
  assert.equal(entry.translation_failure_count, 0);
});

test('Codex usage-limit error uses ordinary translation failure backoff with retry-after', async (t) => {
  const authDirectory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-codex-auth-'));
  const authFile = path.join(authDirectory, 'auth.json');
  const payload = Buffer.from(JSON.stringify({ exp: Math.floor(Date.now() / 1000) + 3600 }))
    .toString('base64')
    .replace(/=/g, '')
    .replace(/\+/g, '-')
    .replace(/\//g, '_');
  fs.writeFileSync(authFile, JSON.stringify({
    tokens: {
      access_token: `header.${payload}.signature`,
      refresh_token: 'refresh-token',
    },
  }));
  const { db, directory, service } = createService({
    translationProvider: 'codex-oauth',
    codexAuthFile: authFile,
    codexBaseUrl: 'https://codex.example/backend-api/codex',
    codexModel: 'openai-codex/gpt-5.5',
    codexTimeoutMs: 5_000,
    translationChunkMaxWords: 2_000,
    translateTargetLanguage: 'Simplified Chinese',
  });
  const originalFetch = global.fetch;
  let codexCalls = 0;
  let shouldFailCodex = true;
  global.fetch = async (url) => {
    if (String(url).startsWith('https://codex.example/')) {
      codexCalls += 1;
      if (shouldFailCodex) {
        return new Response(JSON.stringify({ detail: 'The usage limit has been reached' }), {
          status: 429,
          headers: {
            'content-type': 'application/json',
            'retry-after': '21600',
          },
        });
      }
      return new Response(
        `event: response.output_text.done\ndata: ${JSON.stringify({
          type: 'response.output_text.done',
          text: JSON.stringify({
            translatedTitle: '中文标题',
            translatedContentHtml: '<p>中文正文</p>',
          }),
        })}\n\n`,
        { status: 200, headers: { 'content-type': 'text/event-stream' } }
      );
    }
    return new Response(`<article><p>${'English article body. '.repeat(50)}</p></article>`, { status: 200 });
  };
  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
    fs.rmSync(authDirectory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'LimitFeed', sourceUrl: 'https://example.com/feed.xml', title: 'Limit', translateEnabled: true,
  });
  const item = { guid: 'limit-article', title: 'English limit title', link: 'https://example.com/limit' };
  const sourceGuid = stableGuid(item);
  service.parseSourceFeed = async () => ({ title: 'Limit', items: [item] });

  const startedAt = Date.now();
  const firstRefresh = await service.refreshStoredFeed({ parser: {}, feedName: 'LimitFeed' });
  const failedEntry = db.getEntryByFeedAndGuid('LimitFeed', sourceGuid);
  assert.equal(firstRefresh.items[0].status, 'error');
  assert.equal(codexCalls, 1);
  assert.equal(failedEntry.translation_failure_count, 1);
  assert.match(failedEntry.translation_last_error, /usage limit/);
  const retryAtMs = new Date(failedEntry.translation_retry_after).getTime();
  assert.ok(retryAtMs >= startedAt + 21_599_000);
  assert.ok(retryAtMs <= Date.now() + 21_601_000);

  const backoffRefresh = await service.refreshStoredFeed({ parser: {}, feedName: 'LimitFeed' });
  assert.equal(backoffRefresh.items[0].status, 'backoff');
  assert.equal(codexCalls, 1);

  db.db.prepare(`UPDATE entries SET translation_retry_after = ? WHERE feed_name = ? AND source_guid = ?`).run(
    new Date(Date.now() - 1000).toISOString(), 'LimitFeed', sourceGuid
  );
  shouldFailCodex = false;
  const retryResults = await service.retryDueTranslations();
  const recoveredEntry = db.getEntryByFeedAndGuid('LimitFeed', sourceGuid);
  assert.equal(retryResults[0].status, 'ok');
  assert.equal(codexCalls, 2);
  assert.equal(recoveredEntry.translation_failure_count, 0);
  assert.equal(recoveredEntry.translation_retry_after, null);
  assert.equal(recoveredEntry.translated_title, '中文标题');
});

test('previously 403-failed Slashdot entries recover from RSS content, translate, and clear errors on refresh', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  let fetchCount = 0;
  global.fetch = async () => {
    fetchCount += 1;
    throw new Error('unexpected page fetch');
  };
  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  const articleUrl = 'https://tech.slashdot.org/story/26/12/29/1624237/example-story?utm_source=rss1.0mainlinkanon&utm_medium=feed';
  const rawContent = `
    <p>An anonymous reader cites <a href="https://example.com/source">an upstream report</a> on the outage.</p>
    <p><div class="share_submission" style="position:relative;">
    <a class="slashpop" href="http://twitter.com/home?status=Example"><img src="https://a.fsdn.com/sd/twitter_icon_large.png"></a>
    <a class="slashpop" href="http://www.facebook.com/sharer.php?u=test"><img src="https://a.fsdn.com/sd/facebook_icon_large.png"></a>
    </div></p><p><a href="https://tech.slashdot.org/story/26/12/29/1624237/example-story?utm_source=rss1.0moreanon&amp;utm_medium=feed">Read more of this story</a> at Slashdot.</p><iframe src="https://slashdot.org/slashdot-it.pl?op=discuss&amp;id=24188976&amp;smallembed=1"></iframe>
  `;
  const item = {
    title: 'Example Slashdot Story',
    link: articleUrl,
    content: rawContent,
    isoDate: '2026-12-29T16:30:00.000Z',
  };
  const sourceGuid = stableGuid(item);
  const failedAt = '2026-12-29T16:35:00.000Z';

  service.saveFeed({
    name: 'Slashdot',
    sourceUrl: 'https://rss.slashdot.org/Slashdot/slashdotMain',
    folder: 'Tech',
    title: 'Slashdot',
    translateEnabled: true,
  });
  db.upsertEntry({
    feedName: 'Slashdot',
    sourceGuid,
    sourceUrl: articleUrl,
    sourceTitle: item.title,
    sourceContentHtml: rawContent,
    extractedContentHtml: '',
    sourceFetchedAt: failedAt,
    contentUpdatedAt: failedAt,
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: 'An anonymous reader cites an upstream report',
    translationProvider: 'source-feed',
    refreshStatus: 'error',
    refreshError: 'HTTP 403',
    refreshedAt: failedAt,
    createdAt: failedAt,
    updatedAt: failedAt,
  });
  db.setFeedRefreshResult('Slashdot', failedAt, 'partial', 'Example Slashdot Story: HTTP 403');

  service.parseSourceFeed = async () => ({
    title: 'Slashdot',
    items: [item],
  });
  service.translationService.shouldTranslate = () => true;
  let translationCalls = 0;
  service.translationService.translateArticle = async ({ sourceTitle, contentHtml, sourceUrl }) => {
    translationCalls += 1;
    assert.equal(sourceTitle, 'Example Slashdot Story');
    assert.equal(sourceUrl, articleUrl);
    assert.match(contentHtml, /https:\/\/example\.com\/source/);
    assert.doesNotMatch(contentHtml, /share_submission/);
    assert.doesNotMatch(contentHtml, /Read more of this story/i);
    return {
      translatedTitle: 'Slashdot 示例新闻',
      translatedContentHtml: '<p>匿名读者引用了<a href="https://example.com/source">上游报道</a>。</p>',
      provider: 'test',
    };
  };

  const result = await service.refreshStoredFeed({ parser: {}, feedName: 'Slashdot' });
  const entry = db.getEntryByFeedAndGuid('Slashdot', sourceGuid);
  const [feedSummary] = service.listFeeds({ get: () => 'newrss.local:8787', protocol: 'http' });
  const xml = service.renderFeedXml({
    request: { get: () => 'newrss.local:8787', protocol: 'http' },
    feedName: 'Slashdot',
  });

  assert.equal(fetchCount, 0);
  assert.equal(translationCalls, 1);
  assert.equal(result.status, 'ok');
  assert.equal(result.error, '');
  assert.equal(result.items[0].status, 'ok');
  assert.equal(entry.refresh_status, 'ok');
  assert.equal(entry.refresh_error, null);
  assert.equal(entry.translated_title, 'Slashdot 示例新闻');
  assert.equal(entry.translation_provider, 'rss+test');
  assert.match(entry.extracted_content_html, /https:\/\/example\.com\/source/);
  assert.doesNotMatch(entry.extracted_content_html, /share_submission/);
  assert.doesNotMatch(entry.extracted_content_html, /Read more of this story/i);
  assert.equal(feedSummary.lastRefreshStatus, 'ok');
  assert.equal(feedSummary.lastRefreshError, '');
  assert.equal(feedSummary.errorCount, 0);
  assert.deepEqual(feedSummary.recentEntryErrors, []);
  assert.match(xml, /Slashdot 示例新闻/);
  assert.doesNotMatch(xml, /share_submission/);
  assert.doesNotMatch(xml, /twitter_icon_large\.png/);
  assert.doesNotMatch(xml, /Read more of this story/i);
});

test('backfillFeedEntries refetches empty entries in place and leaves filled entries alone', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  const fetchedUrls = [];

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'Economist',
    translateEnabled: false,
  });

  const refreshedAt = '2026-12-31T00:00:00.000Z';
  const emptyGuid = stableGuid({ guid: 'empty-entry' });
  db.upsertEntry({
    feedName: 'Economist',
    sourceGuid: emptyGuid,
    sourceUrl: 'https://example.com/empty-entry',
    sourceTitle: 'Empty entry',
    sourceAuthor: '',
    sourcePublishedAt: '2026-12-28T00:00:00.000Z',
    sourceContentHtml: '',
    extractedContentHtml: null,
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: '',
    translationProvider: 'source-feed',
    refreshStatus: 'error',
    refreshError: 'outbound request failed with status 403',
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });
  db.upsertEntry({
    feedName: 'Economist',
    sourceGuid: stableGuid({ guid: 'filled-entry' }),
    sourceUrl: 'https://example.com/filled-entry',
    sourceTitle: 'Filled entry',
    sourceAuthor: '',
    sourcePublishedAt: '2026-12-29T00:00:00.000Z',
    sourceContentHtml: '<p>source</p>',
    extractedContentHtml: '<p>Existing full text</p>',
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: 'Filled entry',
    translationProvider: 'source-feed',
    refreshStatus: 'ok',
    refreshError: '',
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });

  global.fetch = async (url) => {
    fetchedUrls.push(String(url));
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Empty entry</title></head>
        <body>
          <article>
            <h1>Empty entry</h1>
            <p>${'Backfilled article paragraph. '.repeat(40)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  const result = await service.backfillFeedEntries({ feedName: 'Economist' });

  assert.equal(result.processed, 1);
  assert.equal(result.succeeded, 1);
  assert.equal(result.failed, 0);
  assert.equal(result.remaining, 0);
  assert.deepEqual(fetchedUrls, ['https://example.com/empty-entry']);

  const entries = db.listEntriesByFeed('Economist', 10);
  assert.equal(entries.length, 2);
  const backfilled = entries.find((entry) => entry.source_url === 'https://example.com/empty-entry');
  assert.ok(backfilled.extracted_content_html.includes('Backfilled article paragraph'));
  assert.equal(backfilled.refresh_status, 'ok');
  assert.equal(backfilled.refresh_error, null);
  assert.equal(backfilled.source_guid, emptyGuid);
});

test('backfillFeedEntries refetches filled-but-errored entries in place', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  const fetchedUrls = [];

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'Economist',
    translateEnabled: false,
  });

  const refreshedAt = '2026-12-31T00:00:00.000Z';
  const erroredGuid = stableGuid({ guid: 'errored-entry' });
  db.upsertEntry({
    feedName: 'Economist',
    sourceGuid: erroredGuid,
    sourceUrl: 'https://example.com/errored-entry',
    sourceTitle: 'Errored entry',
    sourceAuthor: '',
    sourcePublishedAt: '2026-12-28T00:00:00.000Z',
    sourceContentHtml: '<p>source</p>',
    extractedContentHtml: '<p>Stale full text</p>',
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: 'Errored entry',
    translationProvider: 'source-feed',
    refreshStatus: 'error',
    refreshError: 'Codex circuit is open until 2026-08-15T07:56:47.784Z',
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });

  global.fetch = async (url) => {
    fetchedUrls.push(String(url));
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Errored entry</title></head>
        <body>
          <article>
            <h1>Errored entry</h1>
            <p>${'Refetched full text paragraph. '.repeat(40)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  const result = await service.backfillFeedEntries({ feedName: 'Economist' });

  assert.equal(result.processed, 1);
  assert.equal(result.succeeded, 1);
  assert.equal(result.failed, 0);
  assert.equal(result.remaining, 0);
  assert.deepEqual(fetchedUrls, ['https://example.com/errored-entry']);

  const entries = db.listEntriesByFeed('Economist', 10);
  assert.equal(entries.length, 1);
  const refetched = entries.find((entry) => entry.source_url === 'https://example.com/errored-entry');
  assert.ok(refetched.extracted_content_html.includes('Refetched full text paragraph'));
  assert.equal(refetched.refresh_status, 'ok');
  assert.equal(refetched.refresh_error, null);
  assert.equal(refetched.source_guid, erroredGuid);
});

test('backfillFeedEntries honours the limit, counts failures, and rejects unknown feeds', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'Economist',
    translateEnabled: false,
  });

  const refreshedAt = '2026-12-31T00:00:00.000Z';
  for (const [guid, url] of [
    ['empty-a', 'https://example.com/empty-a'],
    ['empty-b', 'https://example.com/empty-b'],
  ]) {
    db.upsertEntry({
      feedName: 'Economist',
      sourceGuid: stableGuid({ guid }),
      sourceUrl: url,
      sourceTitle: guid,
      sourceAuthor: '',
      sourcePublishedAt: '2026-12-28T00:00:00.000Z',
      sourceContentHtml: '',
      extractedContentHtml: null,
      translatedTitle: null,
      translatedContentHtml: null,
      articleExcerpt: '',
      translationProvider: 'source-feed',
      refreshStatus: 'error',
      refreshError: 'outbound request failed with status 403',
      refreshedAt,
      createdAt: refreshedAt,
      updatedAt: refreshedAt,
    });
  }

  global.fetch = async () => new Response('nope', { status: 403 });

  const result = await service.backfillFeedEntries({ feedName: 'Economist', limit: 1 });
  assert.equal(result.processed, 1);
  assert.equal(result.succeeded, 0);
  assert.equal(result.failed, 1);
  assert.equal(result.remaining, 2);

  await assert.rejects(service.backfillFeedEntries({ feedName: 'missing-feed' }), /not found/);
});

test('backfillFeedEntries shares the refresh lock', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Economist',
    sourceUrl: 'https://www.economist.com/latest/rss.xml',
    folder: '',
    title: 'Economist',
    translateEnabled: false,
  });

  db.upsertEntry({
    feedName: 'Economist',
    sourceGuid: stableGuid({ guid: 'empty-entry' }),
    sourceUrl: 'https://example.com/empty-entry',
    sourceTitle: 'Empty entry',
    sourceAuthor: '',
    sourcePublishedAt: '2026-12-28T00:00:00.000Z',
    sourceContentHtml: '',
    extractedContentHtml: null,
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: '',
    translationProvider: 'source-feed',
    refreshStatus: 'error',
    refreshError: 'outbound request failed with status 403',
    refreshedAt: '2026-12-31T00:00:00.000Z',
    createdAt: '2026-12-31T00:00:00.000Z',
    updatedAt: '2026-12-31T00:00:00.000Z',
  });

  // A running refresh holds the lock, so backfill is rejected instead of racing it.
  service.activeRefresh = { label: 'all-feeds', startedAt: '2026-12-31T00:00:00.000Z' };
  await assert.rejects(
    service.backfillFeedEntries({ feedName: 'Economist' }),
    (error) => {
      assert.equal(error.code, 'REFRESH_IN_PROGRESS');
      assert.match(error.message, /refresh already running: all-feeds/);
      return true;
    }
  );

  // With the lock free, backfill acquires it under its own label and releases it.
  service.activeRefresh = null;
  let labelDuringFetch = null;
  global.fetch = async () => {
    labelDuringFetch = service.activeRefresh?.label ?? null;
    return new Response('nope', { status: 403 });
  };

  const result = await service.backfillFeedEntries({ feedName: 'Economist' });
  assert.equal(result.processed, 1);
  assert.equal(labelDuringFetch, 'backfill:Economist');
  assert.equal(service.activeRefresh, null);
});

test('backfillFeedEntries rejects managed feeds without modifying translated entries', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  let fetchCount = 0;

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'read-later',
    sourceUrl: 'newrss://read-later',
    folder: 'Read Later',
    title: 'Read Later',
    translateEnabled: true,
  });

  const refreshedAt = '2026-12-31T00:00:00.000Z';
  const guid = stableGuid({ guid: 'saved-translated' });
  db.upsertEntry({
    feedName: 'read-later',
    sourceGuid: guid,
    sourceUrl: 'https://example.com/saved-translated',
    sourceTitle: 'Original title',
    sourceAuthor: 'Author',
    sourcePublishedAt: '2026-12-30T00:00:00.000Z',
    sourceContentHtml: '',
    extractedContentHtml: null,
    translatedTitle: '已保存译题',
    translatedContentHtml: '<p>已保存译文</p>',
    articleExcerpt: '已保存译文',
    translationProvider: 'readability+openai',
    refreshStatus: 'error',
    refreshError: 'previous error',
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });
  const before = db.getEntryByFeedAndGuid('read-later', guid);

  global.fetch = async () => {
    fetchCount += 1;
    throw new Error('unexpected network fetch');
  };

  await assert.rejects(
    service.backfillFeedEntries({ feedName: 'read-later' }),
    /feed 'read-later' is managed locally/
  );
  assert.equal(fetchCount, 0);
  assert.deepEqual(db.getEntryByFeedAndGuid('read-later', guid), before);
});

test('backfillFeedEntries skips RSS-backed ok entries and selects older error and empty ok entries', async (t) => {
  const { db, directory, service } = createService();
  const originalFetch = global.fetch;
  const fetchedUrls = [];

  t.after(() => {
    global.fetch = originalFetch;
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  service.saveFeed({
    name: 'Blog',
    sourceUrl: 'https://example.com/rss.xml',
    folder: '',
    title: 'Blog',
    translateEnabled: false,
  });

  const refreshedAt = '2026-12-31T00:00:00.000Z';
  for (const [guid, publishedAt] of [
    ['rss-normal-1', '2026-12-31T00:00:00.000Z'],
    ['rss-normal-2', '2026-12-30T00:00:00.000Z'],
    ['rss-normal-3', '2026-12-29T00:00:00.000Z'],
  ]) {
    db.upsertEntry({
      feedName: 'Blog',
      sourceGuid: stableGuid({ guid }),
      sourceUrl: `https://example.com/${guid}`,
      sourceTitle: guid,
      sourceAuthor: '',
      sourcePublishedAt: publishedAt,
      sourceContentHtml: `<p>${'Complete RSS content. '.repeat(20)}</p>`,
      extractedContentHtml: null,
      translatedTitle: null,
      translatedContentHtml: null,
      articleExcerpt: 'Complete RSS content.',
      translationProvider: 'rss',
      refreshStatus: 'ok',
      refreshError: '',
      refreshedAt,
      createdAt: refreshedAt,
      updatedAt: refreshedAt,
    });
  }

  const olderErrorGuid = stableGuid({ guid: 'older-error' });
  db.upsertEntry({
    feedName: 'Blog',
    sourceGuid: olderErrorGuid,
    sourceUrl: 'https://example.com/older-error',
    sourceTitle: 'Older error',
    sourceAuthor: '',
    sourcePublishedAt: '2026-12-20T00:00:00.000Z',
    sourceContentHtml: '<p>Short summary</p>',
    extractedContentHtml: null,
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: 'Short summary',
    translationProvider: 'source-feed',
    refreshStatus: 'error',
    refreshError: 'outbound request failed with status 503',
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });

  global.fetch = async (url) => {
    fetchedUrls.push(String(url));
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Backfilled article</title></head>
        <body>
          <article>
            <h1>Backfilled article</h1>
            <p>${'Recovered full body paragraph. '.repeat(30)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  const firstResult = await service.backfillFeedEntries({ feedName: 'Blog', limit: 1 });
  assert.deepEqual(firstResult, { processed: 1, succeeded: 1, failed: 0, remaining: 0 });
  assert.deepEqual(fetchedUrls, ['https://example.com/older-error']);
  assert.equal(db.getEntryByFeedAndGuid('Blog', olderErrorGuid).refresh_status, 'ok');

  // An entry with both content columns empty/whitespace and ok status is still selected.
  const emptyOkGuid = stableGuid({ guid: 'empty-ok' });
  db.upsertEntry({
    feedName: 'Blog',
    sourceGuid: emptyOkGuid,
    sourceUrl: 'https://example.com/empty-ok',
    sourceTitle: 'Empty ok',
    sourceAuthor: '',
    sourcePublishedAt: '2026-12-25T00:00:00.000Z',
    sourceContentHtml: '   \n\t ',
    extractedContentHtml: null,
    translatedTitle: null,
    translatedContentHtml: null,
    articleExcerpt: '',
    translationProvider: 'source-feed',
    refreshStatus: 'ok',
    refreshError: '',
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });

  const secondResult = await service.backfillFeedEntries({ feedName: 'Blog', limit: 1 });
  assert.deepEqual(secondResult, { processed: 1, succeeded: 1, failed: 0, remaining: 0 });
  assert.deepEqual(fetchedUrls, ['https://example.com/older-error', 'https://example.com/empty-ok']);
  assert.match(db.getEntryByFeedAndGuid('Blog', emptyOkGuid).extracted_content_html, /Recovered full body paragraph/);
});
