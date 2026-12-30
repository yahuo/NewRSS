const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-subscriptions-'));
process.env.DB_PATH = path.join(directory, 'newrss.db');
process.env.READ_LATER_STORAGE_PATH = path.join(directory, 'read-later');
process.env.APP_BASE_URL = 'http://127.0.0.1:8787';
process.env.DEFAULT_FEED_NAME = '';
process.env.DEFAULT_FEED_URL = '';
process.env.REFRESH_ON_BOOT = 'false';

const { app, db, feedService } = require('../src/server');
const { parseOpml, parseSubscriptionsOpml } = require('../src/opml');

let server;
let baseUrl;

test.before(async () => {
  await new Promise((resolve) => {
    server = app.listen(0, '127.0.0.1', resolve);
  });
  baseUrl = `http://127.0.0.1:${server.address().port}`;
});

test.after(async () => {
  await new Promise((resolve) => server.close(resolve));
  db.db.close();
  fs.rmSync(directory, { recursive: true, force: true });
});

function resetTables() {
  db.db.exec('DELETE FROM subscriptions; DELETE FROM entries; DELETE FROM feeds;');
}

test('root endpoint advertises hosted subscription routes', async () => {
  const response = await fetch(`${baseUrl}/`);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.endpoints.subscriptions, '/api/subscriptions');
  assert.equal(body.endpoints.subscriptionsImport, '/api/subscriptions/import');
  assert.equal(body.endpoints.subscriptionsOpml, '/subscriptions.opml');
});

test('POST adds only missing URLs, preserves verbatim URL and slash folders, and allows LAN hosts', async () => {
  resetTables();

  const initial = await fetch(`${baseUrl}/api/subscriptions`);
  assert.equal(initial.status, 200);
  assert.deepEqual(await initial.json(), { ok: true, subscriptions: [] });

  const first = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        {
          url: '  https://Example.COM/Feed?b=2&a=1  ',
          title: '  Example Feed  ',
          folder: '  AI / ML  ',
        },
        {
          url: 'http://192.168.1.50:8787/feeds/wired.xml',
          title: '   ',
          folder: 'Local/Feeds',
        },
        {
          url: 'http://nas.local:8787/feeds/read-later.xml',
          title: 'NAS Read Later',
        },
      ],
    }),
  });
  assert.equal(first.status, 200);
  assert.deepEqual(await first.json(), {
    ok: true,
    added: 3,
    subscriptions: [
      {
        url: 'https://Example.COM/Feed?b=2&a=1',
        title: 'Example Feed',
        folder: 'AI / ML',
      },
      {
        url: 'http://192.168.1.50:8787/feeds/wired.xml',
        title: 'http://192.168.1.50:8787/feeds/wired.xml',
        folder: 'Local/Feeds',
      },
      {
        url: 'http://nas.local:8787/feeds/read-later.xml',
        title: 'NAS Read Later',
        folder: '',
      },
    ],
  });

  // Existing URLs keep their original title and folder; duplicate new URLs in one batch count once.
  const second = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        {
          url: 'https://Example.COM/Feed?b=2&a=1',
          title: 'Overwritten Title',
          folder: 'Overwritten Folder',
        },
        {
          url: 'https://www.youtube.com/feeds/videos.xml?channel_id=UC_TEST_1&sort=latest',
          title: 'YouTube Channel',
          folder: 'Video / Tech',
        },
        {
          url: 'https://www.youtube.com/feeds/videos.xml?channel_id=UC_TEST_1&sort=latest',
          title: 'Duplicate In Same Batch',
          folder: 'Ignored',
        },
      ],
    }),
  });
  assert.equal(second.status, 200);
  assert.deepEqual(await second.json(), {
    ok: true,
    added: 1,
    subscriptions: [
      {
        url: 'https://Example.COM/Feed?b=2&a=1',
        title: 'Example Feed',
        folder: 'AI / ML',
      },
      {
        url: 'http://192.168.1.50:8787/feeds/wired.xml',
        title: 'http://192.168.1.50:8787/feeds/wired.xml',
        folder: 'Local/Feeds',
      },
      {
        url: 'http://nas.local:8787/feeds/read-later.xml',
        title: 'NAS Read Later',
        folder: '',
      },
      {
        url: 'https://www.youtube.com/feeds/videos.xml?channel_id=UC_TEST_1&sort=latest',
        title: 'YouTube Channel',
        folder: 'Video / Tech',
      },
    ],
  });
});

test('PUT updates existing URLs in bulk without creating missing ones and keeps stable order', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/a.xml', title: 'A', folder: 'Old / Name' },
        { url: 'https://example.com/b.xml', title: 'B', folder: 'Old / Name' },
        { url: 'https://example.com/c.xml', title: 'C', folder: 'Keep' },
      ],
    }),
  });

  const updated = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/b.xml', title: 'B Updated', folder: 'New / Name' },
        { url: 'https://example.com/a.xml', title: '', folder: 'New / Name' },
        { url: 'https://example.com/nonexistent.xml', title: 'Ghost', folder: 'New / Name' },
      ],
    }),
  });
  assert.equal(updated.status, 200);
  assert.deepEqual(await updated.json(), {
    ok: true,
    updated: 2,
    subscriptions: [
      { url: 'https://example.com/a.xml', title: 'https://example.com/a.xml', folder: 'New / Name' },
      { url: 'https://example.com/b.xml', title: 'B Updated', folder: 'New / Name' },
      { url: 'https://example.com/c.xml', title: 'C', folder: 'Keep' },
    ],
  });
});

test('DELETE removes an encoded URL containing ? and & and succeeds with deleted 0 when absent', async () => {
  resetTables();

  const targetUrl = 'https://www.youtube.com/feeds/videos.xml?channel_id=UC_TEST_2&tab=videos&lang=zh';
  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: targetUrl, title: 'Channel 2', folder: 'Videos' },
        { url: 'https://example.com/stay.xml', title: 'Stay', folder: '' },
      ],
    }),
  });

  const encoded = encodeURIComponent(targetUrl);
  const removed = await fetch(`${baseUrl}/api/subscriptions?url=${encoded}`, { method: 'DELETE' });
  assert.equal(removed.status, 200);
  assert.deepEqual(await removed.json(), {
    ok: true,
    deleted: 1,
    subscriptions: [
      { url: 'https://example.com/stay.xml', title: 'Stay', folder: '' },
    ],
  });

  const absent = await fetch(`${baseUrl}/api/subscriptions?url=${encoded}`, { method: 'DELETE' });
  assert.equal(absent.status, 200);
  assert.deepEqual(await absent.json(), {
    ok: true,
    deleted: 0,
    subscriptions: [
      { url: 'https://example.com/stay.xml', title: 'Stay', folder: '' },
    ],
  });

  const missingParam = await fetch(`${baseUrl}/api/subscriptions`, { method: 'DELETE' });
  assert.equal(missingParam.status, 400);

  const duplicateParam = await fetch(
    `${baseUrl}/api/subscriptions?url=${encoded}&url=${encoded}`,
    { method: 'DELETE' }
  );
  assert.equal(duplicateParam.status, 400);

  const invalidScheme = await fetch(
    `${baseUrl}/api/subscriptions?url=${encodeURIComponent('ftp://example.com/feed.xml')}`,
    { method: 'DELETE' }
  );
  assert.equal(invalidScheme.status, 400);
});

test('batch writes reject atomically with 400 when any item is invalid or exceeds 2000 items', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/base.xml', title: 'Base', folder: 'Root' },
      ],
    }),
  });

  const invalidPost = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/good.xml', title: 'Good', folder: 'Root' },
        { url: 'javascript:alert(1)', title: 'Bad', folder: 'Root' },
      ],
    }),
  });
  assert.equal(invalidPost.status, 400);
  assert.equal((await invalidPost.json()).ok, false);

  const invalidPut = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/base.xml', title: 'Should Not Apply', folder: 'Changed' },
        { url: 'https://example.com/\nnewline', title: 'Bad', folder: '' },
      ],
    }),
  });
  assert.equal(invalidPut.status, 400);

  const tooMany = Array.from({ length: 2001 }, (_, index) => ({
    url: `https://example.com/feed-${index}.xml`,
    title: `Feed ${index}`,
    folder: '',
  }));
  const oversized = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ subscriptions: tooMany }),
  });
  assert.equal(oversized.status, 400);

  const crossOrigin = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      origin: 'https://attacker.example',
    },
    body: JSON.stringify({
      subscriptions: [{ url: 'https://example.com/blocked.xml', title: 'Blocked', folder: '' }],
    }),
  });
  assert.equal(crossOrigin.status, 403);

  const nonJson = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'text/plain' },
    body: '{}',
  });
  assert.equal(nonJson.status, 415);

  const after = await (await fetch(`${baseUrl}/api/subscriptions`)).json();
  assert.deepEqual(after.subscriptions, [
    { url: 'https://example.com/base.xml', title: 'Base', folder: 'Root' },
  ]);
});

test('OPML export and import round-trip special characters, Chinese, slash folders, and nested folders', async () => {
  resetTables();

  const items = [
    {
      url: 'https://example.com/top.xml?a=1&b=2',
      title: '顶层 & "Quotes" \'Single\'',
      folder: '',
    },
    {
      url: 'https://example.com/slash.xml?x=1&y=2',
      title: '中文频道 <RSS> & 评论',
      folder: 'Tech/News',
    },
    {
      url: 'https://example.com/spaced-slash.xml',
      title: 'AI Weekly',
      folder: 'AI / ML & "Research"',
    },
    {
      url: 'https://example.com/cjk.xml',
      title: '每日新闻：早报',
      folder: '科技（中文）',
    },
  ];

  const added = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ subscriptions: items }),
  });
  assert.equal(added.status, 200);

  const opmlResponse = await fetch(`${baseUrl}/subscriptions.opml`);
  assert.equal(opmlResponse.status, 200);
  assert.match(opmlResponse.headers.get('content-type'), /text\/x-opml/i);
  const xml = await opmlResponse.text();

  // Round-trip through both parseSubscriptionsOpml and parseOpml preserves every field verbatim.
  assert.deepEqual(parseSubscriptionsOpml(xml), items);
  assert.deepEqual(
    parseOpml(xml).map((entry) => ({
      url: entry.sourceUrl,
      title: entry.title,
      folder: entry.folder,
    })),
    items
  );

  // Nested folders flatten to the closest enclosing folder, matching the reader clients.
  const nestedOpml = `<?xml version="1.0" encoding="UTF-8"?>
<opml version="2.0">
  <head><title>Nested</title></head>
  <body>
    <outline text="Outer" title="Outer">
      <outline text="Inner / Leaf" title="Inner / Leaf">
        <outline type="rss" text="Leaf Feed &amp; More" title="Leaf Feed &amp; More" xmlUrl="https://example.com/leaf.xml?k=1&amp;v=2" />
      </outline>
      <outline>
        <outline type="rss" text="Fallback Folder" xmlUrl="https://example.com/fallback.xml" />
      </outline>
    </outline>
  </body>
</opml>`;

  const imported = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ opmlXml: nestedOpml }),
  });
  assert.equal(imported.status, 200);
  const importBody = await imported.json();
  assert.equal(importBody.added, 2);
  assert.equal(importBody.total, 2);
  assert.deepEqual(importBody.subscriptions.slice(-2), [
    {
      url: 'https://example.com/leaf.xml?k=1&v=2',
      title: 'Leaf Feed & More',
      folder: 'Inner / Leaf',
    },
    {
      url: 'https://example.com/fallback.xml',
      title: 'Fallback Folder',
      folder: 'Outer',
    },
  ]);

  // Invalid OPML, malformed XML, or OPML containing an empty/invalid feed outline is rejected as a whole with 400.
  const invalidXml = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ opmlXml: '<opml version="2.0"></opml>' }),
  });
  assert.equal(invalidXml.status, 400);

  const malformedXml = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ opmlXml: '<opml><body>' }),
  });
  assert.equal(malformedXml.status, 400);
  assert.equal((await malformedXml.json()).ok, false);

  const blankUrlInOpml = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      opmlXml: `<opml version="2.0"><body>
        <outline text="Good" xmlUrl="https://example.com/would-leak-blank.xml" />
        <outline type="rss" text="Blank URL" xmlUrl="   " />
      </body></opml>`,
    }),
  });
  assert.equal(blankUrlInOpml.status, 400);

  const missingUrlRssInOpml = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      opmlXml: `<opml version="2.0"><body>
        <outline text="Good" xmlUrl="https://example.com/would-leak-missing.xml" />
        <outline type="rss" text="Missing URL" />
      </body></opml>`,
    }),
  });
  assert.equal(missingUrlRssInOpml.status, 400);

  const badUrlInOpml = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      opmlXml: `<opml version="2.0"><body>
        <outline text="Good" xmlUrl="https://example.com/would-leak.xml" />
        <outline text="Bad" xmlUrl="file:///etc/passwd" />
      </body></opml>`,
    }),
  });
  assert.equal(badUrlInOpml.status, 400);
  const currentUrls = (await (await fetch(`${baseUrl}/api/subscriptions`)).json()).subscriptions.map((s) => s.url);
  assert.equal(currentUrls.includes('https://example.com/would-leak-blank.xml'), false);
  assert.equal(currentUrls.includes('https://example.com/would-leak-missing.xml'), false);
  assert.equal(currentUrls.includes('https://example.com/would-leak.xml'), false);
});

test('hosted subscriptions never trigger server fetches and stay isolated from feeds, /opml.xml, and /api/opml/import', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://hosted-only.example/rss.xml', title: 'Hosted Only', folder: 'Hosted' },
      ],
    }),
  });

  // Legacy /api/opml/import still writes only to feeds and leaves subscriptions untouched.
  const legacyImport = await fetch(`${baseUrl}/api/opml/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      opmlXml: `<opml version="2.0"><body>
        <outline text="Server Feed" xmlUrl="https://server-feed.example/rss.xml" />
      </body></opml>`,
    }),
  });
  assert.equal(legacyImport.status, 201);

  const feedsBody = await (await fetch(`${baseUrl}/api/feeds`)).json();
  assert.deepEqual(
    feedsBody.feeds.map((feed) => feed.sourceUrl),
    ['https://server-feed.example/rss.xml']
  );

  const serverOpml = await (await fetch(`${baseUrl}/opml.xml`)).text();
  assert.doesNotMatch(serverOpml, /hosted-only\.example/);
  assert.match(serverOpml, /server-feed\.example/);

  const subsBody = await (await fetch(`${baseUrl}/api/subscriptions`)).json();
  assert.deepEqual(subsBody.subscriptions, [
    { url: 'https://hosted-only.example/rss.xml', title: 'Hosted Only', folder: 'Hosted' },
  ]);

  const refreshedUrls = [];
  const originalRefreshFeed = feedService.refreshFeed;
  feedService.refreshFeed = async (options) => {
    refreshedUrls.push(options.sourceUrl);
    return { feedName: options.feedName, sourceUrl: options.sourceUrl, status: 'ok' };
  };
  try {
    const refreshed = await fetch(`${baseUrl}/refresh`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: '{}',
    });
    assert.equal(refreshed.status, 200);
    assert.deepEqual(refreshedUrls, ['https://server-feed.example/rss.xml']);
  } finally {
    feedService.refreshFeed = originalRefreshFeed;
  }
});
