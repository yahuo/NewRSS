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
const { parseSubscriptionsOpml } = require('../src/opml');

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
  db.db.exec('DELETE FROM subscription_folder_orders; DELETE FROM subscriptions; DELETE FROM entries; DELETE FROM feeds;');
}

test('root endpoint advertises hosted subscription routes', async () => {
  const response = await fetch(`${baseUrl}/`);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.equal(body.endpoints.subscriptions, '/api/subscriptions');
  assert.equal(body.endpoints.subscriptionsFolders, '/api/subscriptions/folders');
  assert.equal(body.endpoints.subscriptionsImport, '/api/subscriptions/import');
  assert.equal(body.endpoints.subscriptionsOpml, '/subscriptions.opml');
});

test('POST adds only missing URLs, preserves verbatim URL and slash folders, and allows LAN hosts', async () => {
  resetTables();

  const initial = await fetch(`${baseUrl}/api/subscriptions`);
  assert.equal(initial.status, 200);
  assert.deepEqual(await initial.json(), { ok: true, subscriptions: [], folders: [] });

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
    folders: ['AI / ML', 'Local/Feeds'],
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
    folders: ['AI / ML', 'Local/Feeds', 'Video / Tech'],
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
    folders: ['Keep', 'New / Name'],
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
    folders: [],
    subscriptions: [
      { url: 'https://example.com/stay.xml', title: 'Stay', folder: '' },
    ],
  });

  const absent = await fetch(`${baseUrl}/api/subscriptions?url=${encoded}`, { method: 'DELETE' });
  assert.equal(absent.status, 200);
  assert.deepEqual(await absent.json(), {
    ok: true,
    deleted: 0,
    folders: [],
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

  // Round-trip through parseSubscriptionsOpml preserves every field verbatim;
  // ungrouped stays first and folders follow default zh-CN numeric collator order.
  assert.deepEqual(parseSubscriptionsOpml(xml), [
    items[0],
    items[3],
    items[2],
    items[1],
  ]);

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

test('folder ordering defaults to zh-CN numeric collator before customization', async () => {
  resetTables();

  const created = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/1.xml', title: 'S1', folder: '新闻' },
        { url: 'https://example.com/2.xml', title: 'S2', folder: '科技' },
        { url: 'https://example.com/3.xml', title: 'S3', folder: 'Folder 10' },
        { url: 'https://example.com/4.xml', title: 'S4', folder: 'Folder 2' },
        { url: 'https://example.com/5.xml', title: 'S5', folder: '' },
      ],
    }),
  });
  assert.equal(created.status, 200);
  const createdBody = await created.json();
  assert.deepEqual(createdBody.folders, ['科技', '新闻', 'Folder 2', 'Folder 10']);

  // New folders still sort by name while never customized.
  const added = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/6.xml', title: 'S6', folder: '财经' },
        { url: 'https://example.com/7.xml', title: 'S7', folder: 'Folder 1' },
      ],
    }),
  });
  assert.equal(added.status, 200);
  assert.deepEqual((await added.json()).folders, ['财经', '科技', '新闻', 'Folder 1', 'Folder 2', 'Folder 10']);
});

test('PUT /api/subscriptions/folders handles trimming, deduplication, extra and missing folders, and persists across endpoints', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/u1.xml', title: 'U1', folder: '' },
        { url: 'https://example.com/a.xml', title: 'A', folder: 'Alpha' },
        { url: 'https://example.com/b.xml', title: 'B', folder: 'Beta' },
        { url: 'https://example.com/c.xml', title: 'C', folder: 'Gamma' },
        { url: 'https://example.com/d.xml', title: 'D', folder: 'Delta' },
      ],
    }),
  });

  // Extra names are ignored; duplicates keep first occurrence; omitted existing folders keep prior relative order at the end.
  const reordered = await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      folders: ['  Gamma  ', 'Ghost', 'Alpha', 'Gamma'],
    }),
  });
  assert.equal(reordered.status, 200);
  const reorderedBody = await reordered.json();
  assert.equal(reorderedBody.ok, true);
  assert.deepEqual(reorderedBody.folders, ['Gamma', 'Alpha', 'Beta', 'Delta']);
  assert.deepEqual(
    reorderedBody.subscriptions.map((item) => item.url),
    [
      'https://example.com/u1.xml',
      'https://example.com/a.xml',
      'https://example.com/b.xml',
      'https://example.com/c.xml',
      'https://example.com/d.xml',
    ]
  );

  // Subsequent partial reorder keeps prior custom relative order for omitted folders.
  const partial = await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      folders: ['Delta'],
    }),
  });
  assert.equal(partial.status, 200);
  assert.deepEqual((await partial.json()).folders, ['Delta', 'Gamma', 'Alpha', 'Beta']);

  // GET /api/subscriptions reflects saved order without changing subscription order.
  const listed = await (await fetch(`${baseUrl}/api/subscriptions`)).json();
  assert.deepEqual(listed.folders, ['Delta', 'Gamma', 'Alpha', 'Beta']);

  // POST /api/subscriptions appends multiple new folders in request order and ignores existing/ungrouped ones.
  const postAdded = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/a.xml', title: 'Dup URL', folder: 'IgnoredFolder' },
        { url: 'https://example.com/z.xml', title: 'Z', folder: 'Zeta' },
        { url: 'https://example.com/u2.xml', title: 'U2', folder: '' },
        { url: 'https://example.com/e.xml', title: 'E', folder: 'Epsilon' },
        { url: 'https://example.com/z2.xml', title: 'Z2', folder: 'Zeta' },
      ],
    }),
  });
  assert.equal(postAdded.status, 200);
  assert.deepEqual((await postAdded.json()).folders, ['Delta', 'Gamma', 'Alpha', 'Beta', 'Zeta', 'Epsilon']);

  // POST /api/subscriptions/import appends new folders in OPML appearance order.
  const importRes = await fetch(`${baseUrl}/api/subscriptions/import`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      opmlXml: `<opml version="2.0"><body>
        <outline text="Omega"><outline type="rss" text="O1" xmlUrl="https://example.com/o1.xml" /></outline>
        <outline text="Beta"><outline type="rss" text="B2" xmlUrl="https://example.com/b2.xml" /></outline>
        <outline text="AA"><outline type="rss" text="AA1" xmlUrl="https://example.com/aa1.xml" /></outline>
      </body></opml>`,
    }),
  });
  assert.equal(importRes.status, 200);
  assert.deepEqual(
    (await importRes.json()).folders,
    ['Delta', 'Gamma', 'Alpha', 'Beta', 'Zeta', 'Epsilon', 'Omega', 'AA']
  );

  // OPML export keeps ungrouped subscriptions first and exports folders in custom order.
  const opmlXml = await (await fetch(`${baseUrl}/subscriptions.opml`)).text();
  const parsedOpml = parseSubscriptionsOpml(opmlXml);
  assert.deepEqual(
    parsedOpml.slice(0, 2).map((item) => item.url),
    ['https://example.com/u1.xml', 'https://example.com/u2.xml']
  );
  const exportedFolderOrder = [];
  for (const item of parsedOpml) {
    if (item.folder && exportedFolderOrder[exportedFolderOrder.length - 1] !== item.folder) {
      exportedFolderOrder.push(item.folder);
    }
  }
  assert.deepEqual(exportedFolderOrder, ['Delta', 'Gamma', 'Alpha', 'Beta', 'Zeta', 'Epsilon', 'Omega', 'AA']);
});

test('emptied folders lose their position, renames keep position, and merges keep target position', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/n1.xml', title: 'N1', folder: '新闻' },
        { url: 'https://example.com/t1.xml', title: 'T1', folder: '科技' },
        { url: 'https://example.com/t2.xml', title: 'T2', folder: '科技' },
        { url: 'https://example.com/c1.xml', title: 'C1', folder: '文化' },
        { url: 'https://example.com/u1.xml', title: 'U1', folder: '' },
      ],
    }),
  });

  await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ folders: ['新闻', '科技', '文化'] }),
  });

  // Rename 科技 -> AI by moving all its subscriptions in one PUT: AI takes 科技's slot.
  const renamed = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/t1.xml', title: 'T1', folder: 'AI' },
        { url: 'https://example.com/t2.xml', title: 'T2', folder: 'AI' },
      ],
    }),
  });
  assert.equal(renamed.status, 200);
  assert.deepEqual((await renamed.json()).folders, ['新闻', 'AI', '文化']);

  // Merge 新闻 into existing 文化: 文化 keeps its slot and 新闻 is removed.
  const merged = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/n1.xml', title: 'N1', folder: '文化' },
      ],
    }),
  });
  assert.equal(merged.status, 200);
  assert.deepEqual((await merged.json()).folders, ['AI', '文化']);

  // Re-adding 新闻 after it became empty places it at the end as a new folder.
  const readded = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/n2.xml', title: 'N2', folder: '新闻' },
      ],
    }),
  });
  assert.equal(readded.status, 200);
  assert.deepEqual((await readded.json()).folders, ['AI', '文化', '新闻']);

  // Moving an ungrouped subscription into a brand new folder appends it at the end.
  const fromUngrouped = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/u1.xml', title: 'U1', folder: '播客' },
      ],
    }),
  });
  assert.equal(fromUngrouped.status, 200);
  assert.deepEqual((await fromUngrouped.json()).folders, ['AI', '文化', '新闻', '播客']);

  // Deleting the last subscription in a folder deletes its position; re-adding goes to the end.
  const deleted = await fetch(
    `${baseUrl}/api/subscriptions?url=${encodeURIComponent('https://example.com/n2.xml')}`,
    { method: 'DELETE' }
  );
  assert.equal(deleted.status, 200);
  assert.deepEqual((await deleted.json()).folders, ['AI', '文化', '播客']);

  const readdedAfterDelete = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/n3.xml', title: 'N3', folder: '新闻' },
      ],
    }),
  });
  assert.equal(readdedAfterDelete.status, 200);
  assert.deepEqual((await readdedAfterDelete.json()).folders, ['AI', '文化', '播客', '新闻']);

  // Splitting AI into two new folders in one PUT removes AI and appends both in request order.
  const split = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/t1.xml', title: 'T1', folder: '大模型' },
        { url: 'https://example.com/t2.xml', title: 'T2', folder: '硬件' },
      ],
    }),
  });
  assert.equal(split.status, 200);
  assert.deepEqual((await split.json()).folders, ['文化', '播客', '新闻', '大模型', '硬件']);
});

test('PUT /api/subscriptions/folders rejects invalid payloads with 400 and leaves data unchanged', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/a.xml', title: 'A', folder: 'Alpha' },
        { url: 'https://example.com/b.xml', title: 'B', folder: 'Beta' },
      ],
    }),
  });

  await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ folders: ['Beta', 'Alpha'] }),
  });

  const invalidBodies = [
    {},
    { folders: 'Beta' },
    { folders: null },
    { folders: ['Beta', 123] },
    { folders: ['Beta', null] },
    { folders: [''] },
    { folders: ['   '] },
    { folders: ['Beta', '\t\n'] },
    { folders: Array.from({ length: 2001 }, (_, index) => `Folder-${index}`) },
  ];

  for (const payload of invalidBodies) {
    const response = await fetch(`${baseUrl}/api/subscriptions/folders`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(payload),
    });
    assert.equal(response.status, 400);
    assert.equal((await response.json()).ok, false);
  }

  const crossOrigin = await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: {
      'content-type': 'application/json',
      origin: 'https://attacker.example',
    },
    body: JSON.stringify({ folders: ['Alpha', 'Beta'] }),
  });
  assert.equal(crossOrigin.status, 403);

  const nonJson = await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: { 'content-type': 'text/plain' },
    body: '{"folders":["Alpha","Beta"]}',
  });
  assert.equal(nonJson.status, 415);

  const after = await (await fetch(`${baseUrl}/api/subscriptions`)).json();
  assert.deepEqual(after.folders, ['Beta', 'Alpha']);
});

test('clearing all folders via DELETE or PUT retains customized ordering mode for subsequent folders', async () => {
  resetTables();

  await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/a.xml', title: 'A', folder: 'A' },
        { url: 'https://example.com/b.xml', title: 'B', folder: 'B' },
      ],
    }),
  });

  await fetch(`${baseUrl}/api/subscriptions/folders`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ folders: ['B', 'A'] }),
  });

  // Delete every subscription so no folders remain.
  await fetch(`${baseUrl}/api/subscriptions?url=${encodeURIComponent('https://example.com/a.xml')}`, { method: 'DELETE' });
  const emptyAfterDelete = await fetch(
    `${baseUrl}/api/subscriptions?url=${encodeURIComponent('https://example.com/b.xml')}`,
    { method: 'DELETE' }
  );
  assert.deepEqual((await emptyAfterDelete.json()).folders, []);

  // Adding multiple new folders preserves request order rather than falling back to collator sort.
  const addedAfterDelete = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/z.xml', title: 'Z', folder: 'Z' },
        { url: 'https://example.com/c.xml', title: 'C', folder: 'C' },
      ],
    }),
  });
  assert.deepEqual((await addedAfterDelete.json()).folders, ['Z', 'C']);

  // Move every subscription to ungrouped via PUT so no folders remain.
  const emptyAfterPut = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/z.xml', title: 'Z', folder: '' },
        { url: 'https://example.com/c.xml', title: 'C', folder: '' },
      ],
    }),
  });
  assert.deepEqual((await emptyAfterPut.json()).folders, []);

  // Assigning new folders via PUT preserves request order.
  const putNewFolders = await fetch(`${baseUrl}/api/subscriptions`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      subscriptions: [
        { url: 'https://example.com/z.xml', title: 'Z', folder: 'Yankee' },
        { url: 'https://example.com/c.xml', title: 'C', folder: 'Alpha' },
      ],
    }),
  });
  assert.deepEqual((await putNewFolders.json()).folders, ['Yankee', 'Alpha']);
});
