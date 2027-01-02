const test = require('node:test');
const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');

const {
  ECONOMIST_MIRROR_PREFIX,
  FT_CONTENT_API_PREFIX,
  NYTIMES_USER_AGENT,
  getArticleStrategy,
} = require('../src/article-strategies');
const { fetchViaNodeHttp } = require('../src/node-http-fetch');
const { resolveArticleContent } = require('../src/extractor');
const TEST_ALLOWED_HOSTS = [
  'www.ft.com',
  'app-api.ft.com',
  'www.newyorker.com',
  'foreignpolicy.com',
  'www.economist.com',
  'freedium-mirror.cfd',
  'www.nytimes.com',
  'hypebeast.com',
  'slashdot.org',
  'tech.slashdot.org',
  'notslashdot.org',
  'example.com',
];

test('article strategies only match the seven supported domains', () => {
  assert.equal(getArticleStrategy('https://www.economist.com/test').name, 'economist');
  assert.equal(getArticleStrategy('https://www.ft.com/content/test').name, 'ft');
  assert.equal(getArticleStrategy('https://app.ft.com/stream/home').name, 'ft');
  assert.equal(getArticleStrategy('https://www.newyorker.com/test').name, 'new-yorker');
  assert.equal(getArticleStrategy('https://foreignpolicy.com/test').name, 'foreign-policy');
  assert.equal(getArticleStrategy('https://www.nytimes.com/test').name, 'new-york-times');
  assert.equal(getArticleStrategy('https://hypebeast.com/test').name, 'hypebeast');
  assert.equal(getArticleStrategy('https://slashdot.org/story/test').name, 'slashdot');
  for (const subdomain of ['tech', 'news', 'yro', 'it', 'science']) {
    assert.equal(getArticleStrategy(`https://${subdomain}.slashdot.org/story/test`).name, 'slashdot');
  }
  assert.equal(getArticleStrategy('https://notslashdot.org/story/test'), null);
  assert.equal(getArticleStrategy('https://not-economist.com/test'), null);
  assert.equal(getArticleStrategy('https://not-ft.com/content/test'), null);
  assert.equal(getArticleStrategy('https://example.com/test'), null);
});

test('FT strategy rewrites content URLs to the app content API transport', () => {
  const strategy = getArticleStrategy('https://www.ft.com/content/8926a9f4-670c-436a-afd2-c8eab8d94893');

  assert.equal(strategy.fetchImpl, fetchViaNodeHttp);
  assert.equal(
    strategy.resolveFetchUrl('https://www.ft.com/content/8926a9f4-670c-436a-afd2-c8eab8d94893?syn-25a6b1a6=1'),
    `${FT_CONTENT_API_PREFIX}8926a9f4-670c-436a-afd2-c8eab8d94893?useVanities=false`
  );
  assert.equal(
    strategy.resolveFetchUrl('https://app.ft.com/content/8926a9f4-670c-436a-afd2-c8eab8d94893'),
    `${FT_CONTENT_API_PREFIX}8926a9f4-670c-436a-afd2-c8eab8d94893?useVanities=false`
  );
  assert.equal(strategy.resolveFetchUrl('https://www.ft.com/markets/oil'), 'https://www.ft.com/markets/oil');
});

test('FT strategy renders the content API body tree as article HTML', () => {
  const strategy = getArticleStrategy('https://www.ft.com/content/test');
  const html = strategy.transformResponse(
    JSON.stringify({
      data: {
        content: {
          title: 'Oil & Treasury <yields>',
          mainImage: { url: 'https://images.ft.com/x.jpg', altText: 'Alt text' },
          body: {
            structured: {
              tree: {
                type: 'body',
                children: [
                  { type: 'paragraph', children: [{ type: 'text', value: 'First paragraph & more.' }] },
                  {
                    type: 'paragraph',
                    children: [
                      { type: 'text', value: 'See ' },
                      { type: 'link', url: 'https://www.ft.com/iran', children: [{ type: 'text', value: 'Iran' }] },
                      { type: 'text', value: '.' },
                    ],
                  },
                  {
                    type: 'paragraph',
                    children: [{ type: 'emphasis', children: [{ type: 'text', value: 'Additional reporting.' }] }],
                  },
                ],
              },
            },
          },
        },
      },
    })
  );

  assert.match(html, /<title>Oil &amp; Treasury &lt;yields&gt;<\/title>/);
  assert.match(html, /<img src="https:\/\/images\.ft\.com\/x\.jpg" alt="Alt text">/);
  assert.match(html, /<p>First paragraph &amp; more\.<\/p>/);
  assert.match(html, /See <a href="https:\/\/www\.ft\.com\/iran">Iran<\/a>\./);
  assert.match(html, /<em>Additional reporting\.<\/em>/);

  assert.throws(() => strategy.transformResponse('not json'), /non-JSON response/);
  assert.throws(
    () => strategy.transformResponse(JSON.stringify({ data: { content: {} } })),
    /no article body/
  );
});

test('FT strategy bypasses the RSS summary and extracts the full body from the content API', async () => {
  let requestedUrl;
  const fetchImpl = async (url) => {
    requestedUrl = String(url);
    return new Response(
      JSON.stringify({
        data: {
          content: {
            title: 'Oil and Treasury yields jump',
            body: {
              structured: {
                tree: {
                  type: 'body',
                  children: [
                    { type: 'paragraph', children: [{ type: 'text', value: 'First full body paragraph. '.repeat(20) }] },
                    { type: 'paragraph', children: [{ type: 'text', value: 'Second full body paragraph. '.repeat(20) }] },
                  ],
                },
              },
            },
          },
        },
      }),
      { status: 200 }
    );
  };

  const result = await resolveArticleContent(
    {
      link: 'https://www.ft.com/content/8926a9f4-670c-436a-afd2-c8eab8d94893?syn-25a6b1a6=1',
      content: '<p>Short RSS summary.</p>',
    },
    {
      timeoutMs: 5_000,
      userAgent: 'NewRSS default user agent',
      fetchImpl,
      allowedHosts: TEST_ALLOWED_HOSTS,
    }
  );

  assert.equal(result.source, 'readability');
  assert.equal(
    requestedUrl,
    `${FT_CONTENT_API_PREFIX}8926a9f4-670c-436a-afd2-c8eab8d94893?useVanities=false`
  );
  assert.match(result.html, /First full body paragraph/);
  assert.match(result.html, /Second full body paragraph/);
});

test('FT strategy preserves structured headings, formatting, breaks, images, and cards through Readability and sanitizeHtml', async () => {
  const fetchImpl = async () =>
    new Response(
      JSON.stringify({
        data: {
          content: {
            title: 'Harbour Bistro Review',
            mainImage: {
              id: 'img-lead',
              url: 'https://images.ft.com/lead.jpg',
              altText: 'Harbour dining room',
            },
            body: {
              structured: {
                references: [
                  {
                    type: 'image-set',
                    picture: {
                      alt: 'Roasted cod & herbs',
                      caption: 'Roasted cod on ceramic plate',
                      credit: '© Fiction Studio',
                      fallbackImage: {
                        id: 'img-single',
                        url: 'https://images.ft.com/single.jpg',
                      },
                    },
                  },
                  {
                    type: 'image-set',
                    picture: {
                      alt: 'Pair left dish',
                      caption: 'Left tasting dish',
                      credit: null,
                      fallbackImage: {
                        id: 'img-pair-1',
                        url: 'https://images.ft.com/pair-1.jpg',
                      },
                    },
                  },
                  {
                    type: 'image-set',
                    picture: {
                      alt: 'Pair right dish',
                      caption: '',
                      credit: '© Pair Photographer',
                      fallbackImage: {
                        id: 'img-pair-2',
                        url: 'https://images.ft.com/pair-2.jpg',
                      },
                    },
                  },
                  {
                    type: 'image-set',
                    picture: {
                      alt: 'Duplicate lead image',
                      caption: 'Should not duplicate lead',
                      fallbackImage: {
                        id: 'img-lead',
                        url: 'https://images.ft.com/lead.jpg',
                      },
                    },
                  },
                  {
                    type: 'image-set',
                    picture: {
                      alt: 'No URL image',
                      fallbackImage: {},
                    },
                  },
                ],
                tree: {
                  type: 'body',
                  children: [
                    {
                      type: 'paragraph',
                      children: [
                        {
                          type: 'text',
                          value: 'An invented neighbourhood restaurant opens beside the canal with seasonal plates and attentive service. '.repeat(3),
                        },
                      ],
                    },
                    {
                      type: 'heading',
                      level: 'subheading',
                      children: [{ type: 'text', value: 'First Course & Atmosphere' }],
                    },
                    {
                      type: 'paragraph',
                      children: [
                        { type: 'text', value: 'The dining room feels ' },
                        { type: 'strong', children: [{ type: 'text', value: 'quietly lively' }] },
                        { type: 'text', value: ' with warm timber tables and crisp linen napkins.' },
                      ],
                    },
                    {
                      type: 'pullquote',
                      text: 'Repeated sentence that should not appear twice',
                      source: 'Chef',
                    },
                    {
                      type: 'image-set',
                      id: 'set-duplicate-lead',
                      data: { referenceIndex: 3 },
                    },
                    {
                      type: 'image-set',
                      id: 'set-single',
                      data: { referenceIndex: 0 },
                    },
                    {
                      type: 'image-set',
                      id: 'set-missing-ref',
                      data: { referenceIndex: 99 },
                    },
                    {
                      type: 'image-set',
                      id: 'set-missing-url',
                      data: { referenceIndex: 4 },
                    },
                    {
                      type: 'thematic-break',
                    },
                    {
                      type: 'paragraph',
                      children: [
                        {
                          type: 'text',
                          value: 'Midway through dinner the kitchen sends out two plates side by side so diners can compare textures and acidity across courses. '.repeat(2),
                        },
                      ],
                    },
                    {
                      type: 'image-pair',
                      children: [
                        { type: 'image-set', id: 'set-pair-1', data: { referenceIndex: 1 } },
                        { type: 'image-set', id: 'set-pair-2', data: { referenceIndex: 2 } },
                      ],
                    },
                    {
                      type: 'recommended',
                      id: 'rec-1',
                    },
                    {
                      type: 'flourish',
                      id: 'fl-1',
                    },
                    {
                      type: 'info-box',
                      children: [
                        {
                          type: 'card',
                          title: 'Menu & Prices',
                          children: [
                            {
                              type: 'paragraph',
                              children: [
                                { type: 'text', value: 'Herb flatbread £8' },
                                { type: 'break' },
                                { type: 'text', value: 'Baked fennel £14' },
                              ],
                            },
                          ],
                        },
                      ],
                    },
                    {
                      type: 'paragraph',
                      children: [
                        {
                          type: 'text',
                          value: 'Dessert finishes on a restrained note with poached pear and almond cream, leaving a clear impression of care. '.repeat(2),
                        },
                      ],
                    },
                  ],
                },
              },
            },
          },
        },
      }),
      { status: 200 }
    );

  const result = await resolveArticleContent(
    {
      link: 'https://www.ft.com/content/12345678-1234-1234-1234-1234567890ab',
      content: '<p><img src="https://images.ft.com/lead.jpg" alt="RSS lead">Short teaser.</p>',
    },
    {
      timeoutMs: 5_000,
      userAgent: 'NewRSS default user agent',
      fetchImpl,
      allowedHosts: TEST_ALLOWED_HOSTS,
    }
  );

  const dom = new JSDOM(`<body>${result.html}</body>`);
  const { document } = dom.window;

  const h2Texts = Array.from(document.querySelectorAll('h2'), (el) => el.textContent.trim());
  assert.deepEqual(h2Texts, ['First Course & Atmosphere']);

  const h3Texts = Array.from(document.querySelectorAll('h3'), (el) => el.textContent.trim());
  assert.deepEqual(h3Texts, ['Menu & Prices']);

  assert.equal(document.querySelector('strong')?.textContent, 'quietly lively');
  assert.equal(document.querySelectorAll('hr').length, 1);
  assert.match(result.html, /Herb flatbread £8<br>Baked fennel £14/);
  assert.doesNotMatch(result.html, /Repeated sentence that should not appear twice/);

  const imgSrcs = Array.from(document.querySelectorAll('img'), (el) => el.getAttribute('src'));
  assert.deepEqual(imgSrcs, [
    'https://images.ft.com/lead.jpg',
    'https://images.ft.com/single.jpg',
    'https://images.ft.com/pair-1.jpg',
    'https://images.ft.com/pair-2.jpg',
  ]);

  const singleImg = document.querySelector('img[src="https://images.ft.com/single.jpg"]');
  assert.equal(singleImg?.getAttribute('alt'), 'Roasted cod & herbs');

  const captions = Array.from(document.querySelectorAll('figcaption'), (el) => el.textContent.trim());
  assert.deepEqual(captions, [
    'Roasted cod on ceramic plate © Fiction Studio',
    'Left tasting dish',
    '© Pair Photographer',
  ]);
});

test('New Yorker strategy merges split article body containers', () => {
  const dom = new JSDOM(`
    <article>
      <div class="body__inner-container"><p>First paragraph</p></div>
      <aside>Advertisement</aside>
      <div class="body__inner-container"><p>Final paragraph</p></div>
    </article>
  `);
  const strategy = getArticleStrategy('https://www.newyorker.com/magazine/test');

  strategy.prepareDocument(dom.window.document);

  const containers = dom.window.document.querySelectorAll('.body__inner-container');
  assert.equal(containers.length, 1);
  assert.deepEqual(
    Array.from(containers[0].querySelectorAll('p'), (paragraph) => paragraph.textContent),
    ['First paragraph', 'Final paragraph']
  );
});

test('Foreign Policy strategy removes the preview and exposes the full body', () => {
  const dom = new JSDOM(`
    <article>
      <div class="content-ungated"><p>Repeated preview</p></div>
      <div class="content-gated"><p>Complete article body</p></div>
    </article>
  `);
  const strategy = getArticleStrategy('https://foreignpolicy.com/2026/07/17/test/');

  strategy.prepareDocument(dom.window.document);

  assert.equal(dom.window.document.querySelector('.content-ungated'), null);
  assert.equal(dom.window.document.querySelector('.content-gated'), null);
  assert.equal(dom.window.document.querySelector('article').textContent.trim(), 'Complete article body');
});

test('New York Times strategy removes ad containers without deleting similarly named content wrappers', () => {
  const dom = new JSDOM(`
    <main>
      <div id="top-wrapper">Top advertisement</div>
      <div id="plain-ad" class="ad-wrapper extra-class">Advertisement</div>
      <div id="named-ad" class="story-ad-wrapper extra-class">Advertisement</div>
      <div id="ad-unit" class="content adunit_inline">Advertisement</div>
      <div id="standard-ad" class="css-slot"><div data-testid="StandardAd">Advertisement</div></div>
      <section id="fallback-ad"><div data-testid="StandardAd">Advertisement</div></section>
      <div id="article-lead" class="lead-wrapper"><p>Article lead must remain</p></div>
    </main>
  `);
  const strategy = getArticleStrategy('https://www.nytimes.com/2026/07/20/test.html');

  strategy.prepareDocument(dom.window.document);

  for (const id of ['top-wrapper', 'plain-ad', 'named-ad', 'ad-unit', 'standard-ad']) {
    assert.equal(dom.window.document.getElementById(id), null);
  }
  assert.equal(dom.window.document.querySelector('#fallback-ad [data-testid="StandardAd"]'), null);
  assert.equal(dom.window.document.querySelector('#article-lead').textContent.trim(), 'Article lead must remain');
});

test('New Yorker document preparation runs before Readability', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => new Response(`
    <!doctype html>
    <html>
      <head><title>Split article</title></head>
      <body>
        <article>
          <h1>Split article</h1>
          <div class="body__inner-container"><p>${'Primary body sentence. '.repeat(30)}</p></div>
        </article>
        <aside><div class="body__inner-container"><p>${'Final body sentence. '.repeat(30)}</p></div></aside>
      </body>
    </html>
  `, { status: 200 });

  try {
    const result = await resolveArticleContent(
      { link: 'https://www.newyorker.com/magazine/test' },
      { timeoutMs: 5_000, userAgent: 'NewRSS default user agent', allowedHosts: TEST_ALLOWED_HOSTS }
    );

    assert.match(result.html, /Primary body sentence/);
    assert.match(result.html, /Final body sentence/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('Foreign Policy document preparation removes duplicated preview before Readability', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => new Response(`
    <!doctype html>
    <html>
      <head><title>Gated article</title></head>
      <body>
        <article>
          <h1>Gated article</h1>
          <div class="content-ungated"><p>${'Repeated preview sentence. '.repeat(20)}</p></div>
          <div class="content-gated"><p>${'Complete body sentence. '.repeat(30)}</p></div>
        </article>
      </body>
    </html>
  `, { status: 200 });

  try {
    const result = await resolveArticleContent(
      { link: 'https://foreignpolicy.com/2026/07/17/test/' },
      { timeoutMs: 5_000, userAgent: 'NewRSS default user agent', allowedHosts: TEST_ALLOWED_HOSTS }
    );

    assert.doesNotMatch(result.html, /Repeated preview sentence/);
    assert.match(result.html, /Complete body sentence/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('Economist strategy bypasses a long RSS teaser, fetches through freedium-mirror, and does not leak Economist cookies', async () => {
  const originalFetch = global.fetch;
  let requestedUrl;
  let requestHeaders;
  global.fetch = async (url, options) => {
    requestedUrl = String(url);
    requestHeaders = new Headers(options.headers);
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Fetched Economist article - Freedium</title></head>
        <body>
          <article>
            <h1>Fetched Economist article</h1>
            <p>${'First fetched paragraph. '.repeat(30)}</p>
            <p>${'Second fetched paragraph. '.repeat(30)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  const articleUrl = 'https://www.economist.com/united-states/2026/12/29/the-thorny-politics-of-americas-strike-on-cuba';

  try {
    const result = await resolveArticleContent(
      {
        link: articleUrl,
        content: `<p>${'Long RSS teaser. '.repeat(30)}</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        articleCookieDomain: 'economist.com',
        articleCookieHeader: 'ec_session=secret',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(result.source, 'readability');
    assert.equal(requestedUrl, `${ECONOMIST_MIRROR_PREFIX}${articleUrl}`);
    assert.equal(requestHeaders.get('user-agent'), 'NewRSS default user agent');
    assert.equal(requestHeaders.get('cookie'), null);
    assert.match(result.html, /Second fetched paragraph/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('Economist strategy rejects a 200 Freedium error page instead of saving fallback shell content', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => new Response(`
    <!doctype html>
    <html>
      <head><title>Freedium - Freedium</title></head>
      <body>
        <main>
          <div class="error-card">
            <h1 class="error-title">Site not supported.</h1>
            <p class="error-message">no renderable body</p>
            <div class="fallback-card">
              <p>A preserved snapshot of this article may already be available:</p>
            </div>
          </div>
        </main>
      </body>
    </html>
  `, { status: 200 });

  try {
    await assert.rejects(
      () => resolveArticleContent(
        {
          link: 'https://www.economist.com/united-states/2026/12/29/non-existent',
        },
        {
          timeoutMs: 5_000,
          userAgent: 'NewRSS default user agent',
          allowedHosts: TEST_ALLOWED_HOSTS,
        }
      ),
      /economist mirror failed: no renderable body/
    );
  } finally {
    global.fetch = originalFetch;
  }
});

test('Economist strategy rejects a Freedium footer-only page instead of saving the shell', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => new Response(`
    <!doctype html>
    <html>
      <head><title>Freedium</title></head>
      <body>
        <div class="page"><div>
          <div><p><a href="https://www.economist.com/" rel="noopener noreferrer"><span><span>·</span> Freedium</span></a></p></div>
        </div></div>
      </body>
    </html>
  `, { status: 200 });

  try {
    await assert.rejects(
      () => resolveArticleContent(
        {
          link: 'https://www.economist.com/united-states/2026/11/18/test',
        },
        {
          timeoutMs: 5_000,
          userAgent: 'NewRSS default user agent',
          allowedHosts: TEST_ALLOWED_HOSTS,
        }
      ),
      /readability extracted too little article content/
    );
  } finally {
    global.fetch = originalFetch;
  }
});

test('New York Times strategy fetches the page with its request user agent and removes ads', async () => {
  const originalFetch = global.fetch;
  let requestHeaders;
  global.fetch = async (_url, options) => {
    requestHeaders = new Headers(options.headers);
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Fetched New York Times article</title></head>
        <body>
          <article>
            <h1>Fetched New York Times article</h1>
            <p>${'First fetched paragraph. '.repeat(30)}</p>
            <div data-testid="Dropzone-inarticle">Advertisement that should be removed</div>
            <p>${'Second fetched paragraph. '.repeat(30)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://www.nytimes.com/2026/07/20/test.html',
        content: `<p>${'Long RSS summary. '.repeat(30)}</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(result.source, 'readability');
    assert.equal(requestHeaders.get('user-agent'), NYTIMES_USER_AGENT);
    assert.match(result.html, /Second fetched paragraph/);
    assert.doesNotMatch(result.html, /Advertisement that should be removed/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('unmatched sites keep using complete RSS content without fetching the page', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => {
    throw new Error('unexpected page fetch');
  };

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://example.com/article',
        content: `<p>${'Complete embedded article. '.repeat(30)}</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
      }
    );

    assert.equal(result.source, 'rss');

    const entityBoundaryResult = await resolveArticleContent(
      {
        link: 'https://example.com/entity-boundary',
        content: `<p>${'a'.repeat(270)}&#8217;&#8217;</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
      }
    );

    assert.equal(entityBoundaryResult.source, 'rss');
  } finally {
    global.fetch = originalFetch;
  }
});

test('Hypebeast strategy accepts substantial RSS content ending with its publisher footer', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => {
    throw new Error('unexpected page fetch');
  };

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://hypebeast.com/2026/7/test-article',
        content: `
          <p>${'Complete Hypebeast article paragraph. '.repeat(20)}</p>
          <p><a href="https://hypebeast.com/2026/7/test-article">Read more at Hypebeast</a></p>
        `,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(result.source, 'rss');
    assert.match(result.html, /Complete Hypebeast article paragraph/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('Hypebeast strategy still fetches the page when its RSS content is too short', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => new Response(`
    <!doctype html>
    <html>
      <head><title>Fetched Hypebeast article</title></head>
      <body>
        <article>
          <h1>Fetched Hypebeast article</h1>
          <p>${'Complete fetched paragraph. '.repeat(30)}</p>
        </article>
      </body>
    </html>
  `, { status: 200 });

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://hypebeast.com/2026/7/short-rss-item',
        content: '<p>Short summary.</p><p>Read more at Hypebeast</p>',
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(result.source, 'readability');
    assert.match(result.html, /Complete fetched paragraph/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('other sites still treat substantial RSS content ending with read more as truncated', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => new Response(`
    <!doctype html>
    <html>
      <head><title>Fetched article</title></head>
      <body>
        <article>
          <h1>Fetched article</h1>
          <p>${'Complete fetched paragraph. '.repeat(30)}</p>
        </article>
      </body>
    </html>
  `, { status: 200 });

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://example.com/article',
        content: `<p>${'Long RSS summary. '.repeat(30)}</p><p>Read more</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(result.source, 'readability');
    assert.match(result.html, /Complete fetched paragraph/);
  } finally {
    global.fetch = originalFetch;
  }
});

test('Slashdot strategy uses RSS content directly for apex and subdomains and strips footer blocks', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => {
    throw new Error('unexpected page fetch');
  };

  const urls = [
    'https://slashdot.org/story/26/12/29/1636241/example-story',
    'https://tech.slashdot.org/story/26/12/30/0233237/example-story',
    'https://news.slashdot.org/story/26/12/29/2136254/example-story',
    'https://yro.slashdot.org/story/26/12/29/2113231/example-story',
    'https://it.slashdot.org/story/26/12/28/2230244/example-story',
    'https://science.slashdot.org/story/26/12/29/012207/example-story',
  ];

  try {
    for (const link of urls) {
      const result = await resolveArticleContent(
        {
          link,
          content: `
            <p>An anonymous reader cites <a href="https://example.com/report">the original report</a>.</p>
            <blockquote><p>Quoted detail with <a href="https://example.com/ref">reference</a>.</p></blockquote>
            <p>Closing summary paragraph.</p><p><div class="share_submission" style="position:relative;">
            <a class="slashpop" href="http://twitter.com/home?status=Test"><img src="https://a.fsdn.com/sd/twitter_icon_large.png"></a>
            <a class="slashpop" href="http://www.facebook.com/sharer.php?u=https%3A%2F%2Fslashdot.org%2Fstory%2Ftest"><img src="https://a.fsdn.com/sd/facebook_icon_large.png"></a>
            </div></p><p><a href="${link}?utm_source=rss1.0moreanon&amp;utm_medium=feed">Read more of this story</a> at Slashdot.</p><iframe src="https://slashdot.org/slashdot-it.pl?op=discuss&amp;id=12345&amp;smallembed=1" style="height: 300px; width: 100%; border: none;"></iframe>
          `,
        },
        {
          timeoutMs: 5_000,
          userAgent: 'NewRSS default user agent',
          allowedHosts: TEST_ALLOWED_HOSTS,
        }
      );

      assert.equal(result.source, 'rss');
      assert.match(result.html, /https:\/\/example\.com\/report/);
      assert.match(result.html, /<blockquote><p>Quoted detail with <a href="https:\/\/example\.com\/ref"/);
      assert.match(result.html, /Closing summary paragraph\./);
      assert.doesNotMatch(result.html, /share_submission/);
      assert.doesNotMatch(result.html, /twitter_icon_large\.png/);
      assert.doesNotMatch(result.html, /facebook_icon_large\.png/);
      assert.doesNotMatch(result.html, /Read more of this story/i);
      assert.doesNotMatch(result.html, /<iframe/i);
      assert.doesNotMatch(result.html, /<p><\/p>\s*$/);
    }
  } finally {
    global.fetch = originalFetch;
  }
});

test('Slashdot strategy still uses short RSS content without fetching the article page', async () => {
  const originalFetch = global.fetch;
  global.fetch = async () => {
    throw new Error('unexpected page fetch');
  };

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://tech.slashdot.org/story/26/12/30/0000001/short-note',
        content: `Short Slashdot blurb with <a href="https://example.com/brief">link</a>.<p></p><div class="share_submission">
<a class="slashpop" href="http://twitter.com/home?status=Short"><img src="https://a.fsdn.com/sd/twitter_icon_large.png"></a>
<a class="slashpop" href="http://www.facebook.com/sharer.php?u=test"><img src="https://a.fsdn.com/sd/facebook_icon_large.png"></a>
</div><p></p><p><a href="https://tech.slashdot.org/story/26/12/30/0000001/short-note?utm_source=rss1.0moreanon&amp;utm_medium=feed">Read more of this story</a> at Slashdot.</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(result.source, 'rss');
    assert.match(result.html, /Short Slashdot blurb with <a href="https:\/\/example\.com\/brief"/);
    assert.doesNotMatch(result.html, /share_submission/);
    assert.doesNotMatch(result.html, /Read more of this story/i);
  } finally {
    global.fetch = originalFetch;
  }
});

test('Slashdot strategy still fetches the page when no RSS body is present', async () => {
  const originalFetch = global.fetch;
  let fetchCount = 0;
  global.fetch = async () => {
    fetchCount += 1;
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Fetched Slashdot page</title></head>
        <body>
          <article>
            <h1>Fetched Slashdot page</h1>
            <p>${'Complete fetched page body. '.repeat(30)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  try {
    const readLaterResult = await resolveArticleContent(
      {
        link: 'https://tech.slashdot.org/story/26/12/30/0000002/read-later',
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );
    assert.equal(readLaterResult.source, 'readability');
    assert.equal(fetchCount, 1);

    const footerOnlyResult = await resolveArticleContent(
      {
        link: 'https://tech.slashdot.org/story/26/12/30/0000003/footer-only',
        content: `<p><div class="share_submission"><a href="http://twitter.com/home?status=x"><img src="https://a.fsdn.com/sd/twitter_icon_large.png"></a></div></p><p><a href="https://tech.slashdot.org/story/test">Read more of this story</a> at Slashdot.</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );
    assert.equal(footerOnlyResult.source, 'readability');
    assert.equal(fetchCount, 2);
  } finally {
    global.fetch = originalFetch;
  }
});

test('domains like notslashdot.org do not match the Slashdot strategy and still fetch the page', async () => {
  const originalFetch = global.fetch;
  let fetchCount = 0;
  global.fetch = async () => {
    fetchCount += 1;
    return new Response(`
      <!doctype html>
      <html>
        <head><title>Fetched notslashdot article</title></head>
        <body>
          <article>
            <h1>Fetched notslashdot article</h1>
            <p>${'Complete fetched notslashdot paragraph. '.repeat(30)}</p>
          </article>
        </body>
      </html>
    `, { status: 200 });
  };

  try {
    const result = await resolveArticleContent(
      {
        link: 'https://notslashdot.org/story/test',
        content: `<p>${'Substantial RSS summary. '.repeat(20)}</p><p><a href="https://notslashdot.org/story/test">Read more of this story</a> at Slashdot.</p>`,
      },
      {
        timeoutMs: 5_000,
        userAgent: 'NewRSS default user agent',
        allowedHosts: TEST_ALLOWED_HOSTS,
      }
    );

    assert.equal(fetchCount, 1);
    assert.equal(result.source, 'readability');
    assert.match(result.html, /Complete fetched notslashdot paragraph/);
  } finally {
    global.fetch = originalFetch;
  }
});
