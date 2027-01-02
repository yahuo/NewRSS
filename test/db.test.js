const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const Database = require('../src/db');

function createFixture(t) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-db-'));
  const dbPath = path.join(directory, 'newrss.db');
  let db = new Database(dbPath);

  t.after(() => {
    try {
      db.db.close();
    } catch {
      // A test may close the connection before reopening the database.
    }
    fs.rmSync(directory, { recursive: true, force: true });
  });

  return {
    get db() {
      return db;
    },
    reopen() {
      db.db.close();
      db = new Database(dbPath);
      return db;
    },
  };
}

function insertFeed(db, name, { translateEnabled = false } = {}) {
  const now = '2026-07-23T00:00:00.000Z';
  db.upsertFeed({
    name,
    sourceUrl: `https://example.com/${name}.xml`,
    folder: '',
    title: name,
    translateEnabled,
    lastRefreshedAt: null,
    createdAt: now,
    updatedAt: now,
  });
}

function insertEntry(db, {
  feedName,
  guid,
  title = guid,
  sourceUrl = `https://example.com/${guid}`,
  publishedAt = null,
  refreshedAt = '2026-07-23T00:00:00.000Z',
  translatedContentHtml = null,
  refreshStatus = 'ok',
  refreshError = '',
  sourceContentHtml = '<p>source</p>',
  extractedContentHtml = '<p>extracted</p>',
} = {}) {
  db.upsertEntry({
    feedName,
    sourceGuid: guid,
    sourceUrl,
    sourceTitle: title,
    sourceAuthor: '',
    sourcePublishedAt: publishedAt,
    sourceContentHtml,
    extractedContentHtml,
    translatedTitle: translatedContentHtml ? `translated ${title}` : null,
    translatedContentHtml,
    articleExcerpt: title,
    translationProvider: 'test',
    refreshStatus,
    refreshError,
    refreshedAt,
    createdAt: refreshedAt,
    updatedAt: refreshedAt,
  });
}

test('database configures contention handling, query indexes, hasFeeds, and transactions', (t) => {
  const fixture = createFixture(t);
  const { db } = fixture;

  assert.equal(db.db.prepare('PRAGMA busy_timeout').get().timeout, 5000);
  const indexes = new Set(
    db.db.prepare(`SELECT name FROM sqlite_master WHERE type = 'index'`).all().map((row) => row.name)
  );
  for (const name of [
    'feeds_source_url_idx',
    'entries_feed_sort_idx',
    'entries_feed_errors_idx',
    'entries_translation_retry_due_idx',
    'read_later_jobs_status_created_idx',
  ]) {
    assert.equal(indexes.has(name), true, `${name} should exist`);
  }

  assert.equal(db.hasFeeds(), false);
  assert.throws(() => db.transaction(() => {
    insertFeed(db, 'rolled-back');
    throw new Error('stop');
  }), /stop/);
  assert.equal(db.hasFeeds(), false);

  const result = db.transaction(() => {
    insertFeed(db, 'committed');
    return 'committed';
  });
  assert.equal(result, 'committed');
  assert.equal(db.hasFeeds(), true);
  assert.throws(() => db.transaction(() => Promise.resolve()), /must be synchronous/);

  assert.equal(db.bumpFeedContentRevision('committed', '2026-07-23T01:00:00.000Z').content_revision, 1);
  const bumped = db.bumpFeedContentRevision('committed', '2026-07-23T02:00:00.000Z');
  assert.equal(bumped.content_revision, 2);
  assert.equal(bumped.content_updated_at, '2026-07-23T02:00:00.000Z');

  insertEntry(db, { feedName: 'committed', guid: 'touch' });
  const beforeTouch = db.getEntryByFeedAndGuid('committed', 'touch');
  assert.equal(beforeTouch.source_fetched_at, beforeTouch.refreshed_at);
  assert.equal(beforeTouch.content_updated_at, beforeTouch.refreshed_at);
  db.touchEntryRefresh('committed', 'touch', {
    refreshStatus: 'ok',
    refreshedAt: '2026-07-24T00:00:00.000Z',
    updatedAt: '2026-07-24T00:00:01.000Z',
  });
  const touched = db.getEntryByFeedAndGuid('committed', 'touch');
  assert.equal(touched.source_fetched_at, '2026-07-24T00:00:00.000Z');
  assert.equal(touched.content_updated_at, beforeTouch.content_updated_at);
  assert.equal(touched.extracted_content_html, beforeTouch.extracted_content_html);
});

test('database migrates legacy feeds and entries without deleting their data', (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-db-legacy-'));
  const dbPath = path.join(directory, 'legacy.db');
  const legacy = new DatabaseSync(dbPath);
  legacy.exec(`
    CREATE TABLE feeds (
      name TEXT PRIMARY KEY,
      source_url TEXT NOT NULL,
      folder TEXT,
      title TEXT,
      translate_enabled INTEGER NOT NULL DEFAULT 0,
      last_refreshed_at TEXT,
      last_refresh_status TEXT,
      last_refresh_error TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE TABLE entries (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      feed_name TEXT NOT NULL,
      source_guid TEXT NOT NULL,
      source_url TEXT NOT NULL,
      source_title TEXT,
      source_author TEXT,
      source_published_at TEXT,
      source_content_html TEXT,
      extracted_content_html TEXT,
      translated_title TEXT,
      translated_content_html TEXT,
      article_excerpt TEXT,
      translation_provider TEXT NOT NULL,
      refresh_status TEXT NOT NULL,
      refresh_error TEXT,
      refreshed_at TEXT NOT NULL,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      UNIQUE(feed_name, source_guid),
      FOREIGN KEY(feed_name) REFERENCES feeds(name) ON DELETE CASCADE
    );
    INSERT INTO feeds (
      name, source_url, title, translate_enabled, created_at, updated_at
    ) VALUES (
      'legacy', 'https://example.com/legacy.xml', 'Legacy', 0,
      '2026-07-20T00:00:00.000Z', '2026-07-20T00:00:00.000Z'
    );
    INSERT INTO entries (
      feed_name, source_guid, source_url, source_title, source_content_html,
      extracted_content_html, translation_provider, refresh_status,
      refreshed_at, created_at, updated_at
    ) VALUES (
      'legacy', 'legacy-entry', 'https://example.com/legacy', 'Legacy entry',
      '<p>source</p>', '<p>content</p>', 'test', 'ok',
      '2026-07-20T00:00:00.000Z', '2026-07-20T00:00:00.000Z', '2026-07-20T00:00:00.000Z'
    );
  `);
  legacy.close();

  const db = new Database(dbPath);
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  assert.equal(db.getFeedByName('legacy').content_revision, 0);
  const entry = db.getEntryByFeedAndGuid('legacy', 'legacy-entry');
  assert.equal(entry.extracted_content_html, '<p>content</p>');
  assert.equal(entry.source_fetched_at, null);
  assert.equal(entry.content_updated_at, null);
  assert.equal(
    db.db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'read_later_jobs'`).get().name,
    'read_later_jobs'
  );
  assert.equal(
    db.db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'subscriptions'`).get().name,
    'subscriptions'
  );
  assert.equal(
    db.db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'subscription_folder_orders'`).get().name,
    'subscription_folder_orders'
  );
  const added = db.addSubscriptions([
    { url: 'https://example.com/sub.xml', title: 'Sub', folder: 'AI / ML' },
  ]);
  assert.equal(added.added, 1);
  assert.deepEqual(added.folders, ['AI / ML']);
  assert.deepEqual(db.listSubscriptions(), [
    { url: 'https://example.com/sub.xml', title: 'Sub', folder: 'AI / ML' },
  ]);
});

test('legacy database with subscriptions table upgrades without altering subscriptions schema', (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'newrss-db-legacy-subs-'));
  const dbPath = path.join(directory, 'legacy-subs.db');
  const legacy = new DatabaseSync(dbPath);
  legacy.exec(`
    CREATE TABLE subscriptions (
      url TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      folder TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    INSERT INTO subscriptions (url, title, folder, created_at, updated_at) VALUES
      ('https://example.com/1.xml', 'One', '新闻', '2026-07-20T00:00:00.000Z', '2026-07-20T00:00:00.000Z'),
      ('https://example.com/2.xml', 'Two', '科技', '2026-07-20T00:01:00.000Z', '2026-07-20T00:01:00.000Z');
  `);
  legacy.close();

  const db = new Database(dbPath);
  t.after(() => {
    db.db.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });

  const subColumns = db.db.prepare('PRAGMA table_info(subscriptions)').all().map((column) => column.name);
  assert.deepEqual(subColumns, ['url', 'title', 'folder', 'created_at', 'updated_at']);
  assert.deepEqual(db.listSubscriptionFolders(), ['科技', '新闻']);

  const saved = db.setSubscriptionFolderOrder(['新闻', '科技']);
  assert.deepEqual(saved.folders, ['新闻', '科技']);
});

test('subscription folder order survives database reopen', (t) => {
  const fixture = createFixture(t);
  let db = fixture.db;

  db.addSubscriptions([
    { url: 'https://example.com/1.xml', title: 'One', folder: 'Alpha' },
    { url: 'https://example.com/2.xml', title: 'Two', folder: 'Beta' },
    { url: 'https://example.com/3.xml', title: 'Three', folder: 'Gamma' },
  ]);
  assert.deepEqual(db.listSubscriptionFolders(), ['Alpha', 'Beta', 'Gamma']);

  db.setSubscriptionFolderOrder(['Gamma', 'Alpha', 'Beta']);
  db = fixture.reopen();
  assert.deepEqual(db.listSubscriptionFolders(), ['Gamma', 'Alpha', 'Beta']);

  db.addSubscriptions([
    { url: 'https://example.com/4.xml', title: 'Four', folder: '00-FirstByName' },
  ]);
  db = fixture.reopen();
  assert.deepEqual(db.listSubscriptionFolders(), ['Gamma', 'Alpha', 'Beta', '00-FirstByName']);

  // Emptying all folders and reopening still remembers that custom ordering was enabled.
  for (const url of [
    'https://example.com/1.xml',
    'https://example.com/2.xml',
    'https://example.com/3.xml',
    'https://example.com/4.xml',
  ]) {
    db.deleteSubscription(url);
  }
  db = fixture.reopen();
  assert.deepEqual(db.listSubscriptionFolders(), []);

  const afterEmptyReopen = db.addSubscriptions([
    { url: 'https://example.com/z.xml', title: 'Z', folder: 'Zeta' },
    { url: 'https://example.com/a.xml', title: 'A', folder: 'Alpha' },
  ]);
  assert.deepEqual(afterEmptyReopen.folders, ['Zeta', 'Alpha']);
});

test('subscriptions preserve insertion order, slash folder names, and survive reopen untouched', (t) => {
  const fixture = createFixture(t);
  let db = fixture.db;

  const first = db.addSubscriptions([
    { url: 'https://example.com/one.xml', title: 'One', folder: 'AI / ML' },
    { url: 'https://example.com/two.xml', title: 'Two', folder: 'Tech/News' },
  ], '2026-07-23T01:00:00.000Z');
  assert.equal(first.added, 2);

  const second = db.addSubscriptions([
    { url: 'https://example.com/one.xml', title: 'Changed', folder: 'Other' },
    { url: 'https://example.com/three.xml', title: 'Three', folder: '' },
  ], '2026-07-23T02:00:00.000Z');
  assert.equal(second.added, 1);
  assert.deepEqual(second.subscriptions, [
    { url: 'https://example.com/one.xml', title: 'One', folder: 'AI / ML' },
    { url: 'https://example.com/two.xml', title: 'Two', folder: 'Tech/News' },
    { url: 'https://example.com/three.xml', title: 'Three', folder: '' },
  ]);

  const updated = db.updateSubscriptions([
    { url: 'https://example.com/one.xml', title: 'One Renamed', folder: 'Deep / Learning' },
    { url: 'https://example.com/missing.xml', title: 'Missing', folder: 'None' },
  ], '2026-07-23T03:00:00.000Z');
  assert.equal(updated.updated, 1);
  assert.deepEqual(updated.subscriptions.map((item) => item.url), [
    'https://example.com/one.xml',
    'https://example.com/two.xml',
    'https://example.com/three.xml',
  ]);

  db = fixture.reopen();
  assert.deepEqual(db.listSubscriptions(), [
    { url: 'https://example.com/one.xml', title: 'One Renamed', folder: 'Deep / Learning' },
    { url: 'https://example.com/two.xml', title: 'Two', folder: 'Tech/News' },
    { url: 'https://example.com/three.xml', title: 'Three', folder: '' },
  ]);

  const deleted = db.deleteSubscription('https://example.com/two.xml');
  assert.equal(deleted.deleted, 1);
  assert.equal(db.deleteSubscription('https://example.com/two.xml').deleted, 0);
  assert.deepEqual(db.listSubscriptions().map((item) => item.url), [
    'https://example.com/one.xml',
    'https://example.com/three.xml',
  ]);
});

test('database restart recovers interrupted feeds and jobs without deleting durable history', (t) => {
  const fixture = createFixture(t);
  let db = fixture.db;
  insertFeed(db, 'feed', { translateEnabled: true });
  db.setFeedRefreshResult('feed', '2026-07-23T01:00:00.000Z', 'refreshing', '');
  insertEntry(db, { feedName: 'feed', guid: 'entry' });
  db.createReadLaterJob({
    id: 'running-job',
    idempotencyKey: 'running-key',
    requestJson: { url: 'https://example.com/running' },
    status: 'running',
    startedAt: '2026-07-23T01:00:00.000Z',
  });
  db.createReadLaterJob({
    id: 'queued-job',
    idempotencyKey: 'queued-key',
    requestJson: { url: 'https://example.com/queued' },
  });

  db = fixture.reopen();
  const feed = db.getFeedByName('feed');
  assert.equal(feed.last_refresh_status, 'error');
  assert.equal(feed.last_refresh_error, 'refresh interrupted by process restart');
  const recovered = db.getReadLaterJobById('running-job');
  assert.equal(recovered.status, 'queued');
  assert.equal(recovered.started_at, null);
  assert.equal(recovered.completed_at, null);
  assert.equal(db.getReadLaterJobById('queued-job').status, 'queued');
  assert.equal(db.listEntriesByFeed('feed', 10).length, 1);
});

test('fresh databases omit legacy Codex guard tables while legacy databases open untouched', (t) => {
  const fixture = createFixture(t);
  let db = fixture.db;
  const legacyTables = ['translation_circuits', 'translation_usage', 'translation_usage_totals'];
  for (const table of legacyTables) {
    assert.equal(
      db.db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?`).get(table),
      undefined
    );
  }

  db.db.exec(`
    CREATE TABLE translation_circuits (
      provider TEXT PRIMARY KEY,
      state TEXT NOT NULL,
      failure_count INTEGER NOT NULL DEFAULT 0,
      opened_at TEXT,
      next_probe_at TEXT,
      last_probe_at TEXT,
      last_error TEXT,
      probe_in_progress INTEGER NOT NULL DEFAULT 0,
      updated_at TEXT NOT NULL
    );
    CREATE TABLE translation_usage (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      provider TEXT NOT NULL,
      model TEXT NOT NULL,
      request_kind TEXT NOT NULL,
      status TEXT NOT NULL,
      input_tokens INTEGER,
      output_tokens INTEGER,
      total_tokens INTEGER,
      error TEXT,
      created_at TEXT NOT NULL
    );
    CREATE TABLE translation_usage_totals (
      provider TEXT PRIMARY KEY,
      request_count INTEGER NOT NULL DEFAULT 0,
      input_tokens INTEGER NOT NULL DEFAULT 0,
      output_tokens INTEGER NOT NULL DEFAULT 0,
      total_tokens INTEGER NOT NULL DEFAULT 0,
      updated_at TEXT NOT NULL
    );
    INSERT INTO translation_circuits (provider, state, failure_count, opened_at, next_probe_at, last_error, probe_in_progress, updated_at)
    VALUES ('codex-oauth', 'open', 3, '2026-07-23T01:00:00.000Z', '2099-01-01T00:00:00.000Z', 'The usage limit has been reached', 1, '2026-07-23T01:00:00.000Z');
    INSERT INTO translation_usage (provider, model, request_kind, status, input_tokens, output_tokens, total_tokens, created_at)
    VALUES ('codex-oauth', 'openai-codex/gpt-5.5', 'translation', 'ok', 10, 5, 15, '2026-07-23T01:00:00.000Z');
    INSERT INTO translation_usage_totals (provider, request_count, input_tokens, output_tokens, total_tokens, updated_at)
    VALUES ('codex-oauth', 1, 10, 5, 15, '2026-07-23T01:00:00.000Z');
  `);

  db = fixture.reopen();
  for (const table of legacyTables) {
    assert.equal(
      db.db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?`).get(table)?.name,
      table
    );
  }
  const circuitRow = db.db.prepare(`SELECT state, probe_in_progress FROM translation_circuits WHERE provider = 'codex-oauth'`).get();
  assert.equal(circuitRow.state, 'open');
  assert.equal(circuitRow.probe_in_progress, 1);
  assert.equal(db.db.prepare(`SELECT COUNT(*) AS count FROM translation_usage`).get().count, 1);
  assert.equal(db.db.prepare(`SELECT request_count FROM translation_usage_totals WHERE provider = 'codex-oauth'`).get().request_count, 1);
});

test('read-later jobs are idempotent and support whitelisted lifecycle updates', (t) => {
  const { db } = createFixture(t);
  const first = db.createReadLaterJob({
    id: 'job-1',
    idempotencyKey: 'same-request',
    requestJson: { url: 'https://example.com/first' },
    createdAt: '2026-07-23T01:00:00.000Z',
  });
  const duplicate = db.createReadLaterJob({
    id: 'job-2',
    idempotencyKey: 'same-request',
    requestJson: { url: 'https://example.com/second' },
    createdAt: '2026-07-23T02:00:00.000Z',
  });

  assert.equal(duplicate.id, first.id);
  assert.deepEqual(JSON.parse(duplicate.request_json), { url: 'https://example.com/first' });
  assert.equal(db.listReadLaterJobs().length, 1);

  const running = db.updateReadLaterJob(first.id, { status: 'running' });
  assert.equal(running.status, 'running');
  assert.ok(running.started_at);
  const done = db.updateReadLaterJob(first.id, {
    status: 'done',
    resultJson: { entryId: 42 },
    error: null,
  });
  assert.equal(done.status, 'done');
  assert.deepEqual(JSON.parse(done.result_json), { entryId: 42 });
  assert.ok(done.completed_at);
  assert.deepEqual(db.listReadLaterJobs({ status: 'done' }).map((job) => job.id), ['job-1']);
  assert.throws(() => db.updateReadLaterJob(first.id, { requestJson: '{}' }), /unsupported/);
  assert.throws(() => db.updateReadLaterJob(first.id, { status: 'unknown' }), /invalid/);
});

test('read-later projection paginates and searches without loading article bodies', (t) => {
  const { db } = createFixture(t);
  insertFeed(db, 'read-later');
  insertEntry(db, {
    feedName: 'read-later',
    guid: 'old',
    title: 'Old item',
    publishedAt: '2026-07-21T00:00:00.000Z',
  });
  insertEntry(db, {
    feedName: 'read-later',
    guid: 'percent',
    title: '100% coverage',
    publishedAt: '2026-07-22T00:00:00.000Z',
    translatedContentHtml: `<p>${'large translated body '.repeat(100)}</p>`,
  });
  insertEntry(db, {
    feedName: 'read-later',
    guid: 'new',
    title: 'Ｎｅｗｅｓｔ item',
    publishedAt: '2026-07-23T00:00:00.000Z',
  });

  assert.equal(db.countReadLaterEntries('read-later'), 3);
  assert.deepEqual(
    db.listReadLaterEntries('read-later', { limit: 2, offset: 1 }).map((entry) => entry.source_guid),
    ['percent', 'old']
  );
  const matches = db.listReadLaterEntries('read-later', { search: '%' });
  assert.equal(matches.length, 1);
  assert.equal(matches[0].source_guid, 'percent');
  assert.equal(matches[0].is_translated, 1);
  assert.equal(Object.hasOwn(matches[0], 'translated_content_html'), false);
  assert.equal(Object.hasOwn(matches[0], 'extracted_content_html'), false);
  assert.equal(db.listReadLaterEntries('read-later', { search: 'Newest' })[0].source_guid, 'new');
  assert.equal(db.countReadLaterEntries('read-later', { search: 'missing' }), 0);
});

test('due translation retries and batched recent errors return only eligible rows', (t) => {
  const { db } = createFixture(t);
  insertFeed(db, 'enabled', { translateEnabled: true });
  insertFeed(db, 'disabled', { translateEnabled: false });

  insertEntry(db, {
    feedName: 'enabled',
    guid: 'due',
    refreshedAt: '2026-07-23T01:00:00.000Z',
    refreshStatus: 'error',
    refreshError: 'due failed',
  });
  db.recordEntryTranslationFailure(
    'enabled',
    'due',
    'due translation',
    '2026-07-23T01:00:00.000Z',
    '2026-07-23T02:00:00.000Z'
  );
  insertEntry(db, {
    feedName: 'enabled',
    guid: 'future',
    refreshedAt: '2026-07-23T02:00:00.000Z',
    refreshStatus: 'error',
    refreshError: 'future failed',
  });
  db.recordEntryTranslationFailure(
    'enabled',
    'future',
    'future translation',
    '2026-07-23T02:00:00.000Z',
    '2026-07-24T00:00:00.000Z'
  );
  insertEntry(db, {
    feedName: 'disabled',
    guid: 'disabled-due',
    refreshedAt: '2026-07-23T03:00:00.000Z',
    refreshStatus: 'error',
    refreshError: 'disabled failed',
  });
  db.recordEntryTranslationFailure(
    'disabled',
    'disabled-due',
    'disabled translation',
    '2026-07-23T03:00:00.000Z',
    '2026-07-23T03:30:00.000Z'
  );

  assert.deepEqual(
    db.listDueTranslationRetries('2026-07-23T12:00:00.000Z').map((entry) => entry.source_guid),
    ['due']
  );
  const batched = db.listRecentEntryErrorsByFeeds(['enabled', 'disabled'], 1);
  assert.deepEqual(
    batched.map((entry) => [entry.feed_name, entry.source_url]),
    [
      ['disabled', 'https://example.com/disabled-due'],
      ['enabled', 'https://example.com/future'],
    ]
  );
  assert.equal(db.listRecentEntryErrorsByFeed('enabled', 1)[0].source_url, 'https://example.com/future');
});

test('listBackfillEntriesByFeed and countBackfillEntriesByFeed target entries with no content or in error state', (t) => {
  const fixture = createFixture(t);
  const { db } = fixture;
  insertFeed(db, 'economist');
  insertFeed(db, 'other-feed');

  insertEntry(db, { feedName: 'economist', guid: 'filled-1', publishedAt: '2026-12-30T00:00:00.000Z' });
  // Normal RSS-backed entry (extracted_content_html stored as NULL because it matched RSS): not a candidate.
  insertEntry(db, {
    feedName: 'economist',
    guid: 'rss-backed-1',
    publishedAt: '2026-12-31T01:00:00.000Z',
    sourceContentHtml: '<p>RSS body</p>',
    extractedContentHtml: null,
    refreshStatus: 'ok',
  });
  insertEntry(db, {
    feedName: 'economist',
    guid: 'empty-1',
    publishedAt: '2026-12-28T00:00:00.000Z',
    sourceContentHtml: null,
    extractedContentHtml: null,
    refreshStatus: 'error',
  });
  insertEntry(db, {
    feedName: 'economist',
    guid: 'empty-2',
    publishedAt: '2026-12-29T00:00:00.000Z',
    sourceContentHtml: ' \t\n\r ',
    extractedContentHtml: '   ',
    refreshStatus: 'ok',
  });
  // Filled but stuck in error state: still a backfill candidate.
  insertEntry(db, {
    feedName: 'economist',
    guid: 'errored-1',
    publishedAt: '2026-12-30T00:00:00.000Z',
    extractedContentHtml: '<p>Existing full text</p>',
    refreshStatus: 'error',
  });
  insertEntry(db, { feedName: 'economist', guid: 'filled-2', publishedAt: '2026-12-31T00:00:00.000Z' });
  insertEntry(db, {
    feedName: 'other-feed',
    guid: 'empty-3',
    publishedAt: '2026-12-27T00:00:00.000Z',
    sourceContentHtml: null,
    extractedContentHtml: null,
  });

  assert.equal(db.countBackfillEntriesByFeed('economist'), 3);
  assert.equal(db.countBackfillEntriesByFeed('other-feed'), 1);
  assert.equal(db.countBackfillEntriesByFeed('missing-feed'), 0);

  const backfillGuids = db.listBackfillEntriesByFeed('economist').map((entry) => entry.source_guid);
  assert.deepEqual(backfillGuids, ['errored-1', 'empty-2', 'empty-1']);

  assert.deepEqual(
    db.listBackfillEntriesByFeed('economist', 1).map((entry) => entry.source_guid),
    ['errored-1']
  );
  assert.deepEqual(
    db.listBackfillEntriesByFeed('economist', 0).map((entry) => entry.source_guid),
    ['errored-1', 'empty-2', 'empty-1']
  );
});
