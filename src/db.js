const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { DatabaseSync } = require('node:sqlite');
const { normalizeFolderPath, normalizeWhitespace } = require('./utils');

const READ_LATER_JOB_STATUSES = new Set(['queued', 'running', 'done', 'failed']);
const SUBSCRIPTION_FOLDER_COLLATOR = new Intl.Collator('zh-CN', { numeric: true });
const SUBSCRIPTION_FOLDER_ORDER_SENTINEL = '';
const SUBSCRIPTION_FOLDER_ORDER_SENTINEL_POSITION = -1;
const READ_LATER_JOB_PATCH_FIELDS = new Map([
  ['status', 'status'],
  ['resultJson', 'result_json'],
  ['result_json', 'result_json'],
  ['error', 'error'],
  ['updatedAt', 'updated_at'],
  ['updated_at', 'updated_at'],
  ['startedAt', 'started_at'],
  ['started_at', 'started_at'],
  ['completedAt', 'completed_at'],
  ['completed_at', 'completed_at'],
]);

class Database {
  constructor(dbPath) {
    fs.mkdirSync(path.dirname(dbPath), { recursive: true });
    this.db = new DatabaseSync(dbPath);
    this.db.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA foreign_keys = ON;
      PRAGMA busy_timeout = 5000;

      CREATE TABLE IF NOT EXISTS feeds (
        name TEXT PRIMARY KEY,
        source_url TEXT NOT NULL,
        folder TEXT,
        title TEXT,
        translate_enabled INTEGER NOT NULL DEFAULT 0,
        content_updated_at TEXT,
        content_revision INTEGER NOT NULL DEFAULT 0,
        last_refreshed_at TEXT,
        last_refresh_status TEXT,
        last_refresh_error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS entries (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        feed_name TEXT NOT NULL,
        source_guid TEXT NOT NULL,
        source_url TEXT NOT NULL,
        search_text TEXT,
        source_title TEXT,
        source_author TEXT,
        source_published_at TEXT,
        source_content_html TEXT,
        extracted_content_html TEXT,
        source_fetched_at TEXT,
        content_updated_at TEXT,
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

      CREATE TABLE IF NOT EXISTS read_later_jobs (
        id TEXT PRIMARY KEY,
        idempotency_key TEXT NOT NULL UNIQUE,
        request_json TEXT NOT NULL,
        status TEXT NOT NULL CHECK (status IN ('queued', 'running', 'done', 'failed')),
        result_json TEXT,
        error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        started_at TEXT,
        completed_at TEXT
      );

      CREATE TABLE IF NOT EXISTS subscriptions (
        url TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        folder TEXT NOT NULL DEFAULT '',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS subscription_folder_orders (
        folder TEXT PRIMARY KEY,
        position INTEGER NOT NULL
      );
    `);

    this.ensureFeedSchema();
    this.ensureEntrySchema();
    this.ensureIndexes();
    this.recoverInterruptedFeedRefreshes();
    this.recoverInterruptedReadLaterJobs();

    this.setFeedRefreshResultStmt = this.db.prepare(`
      UPDATE feeds
      SET last_refreshed_at = ?, last_refresh_status = ?, last_refresh_error = ?, updated_at = ?
      WHERE name = ?
    `);

    this.bumpFeedContentRevisionStmt = this.db.prepare(`
      UPDATE feeds
      SET content_updated_at = ?,
          content_revision = content_revision + 1,
          updated_at = ?
      WHERE name = ?
    `);

    this.getFeedByNameStmt = this.db.prepare(`
      SELECT *
      FROM feeds
      WHERE name = ?
    `);

    this.getFeedBySourceUrlStmt = this.db.prepare(`
      SELECT *
      FROM feeds
      WHERE source_url = ?
      LIMIT 1
    `);

    this.hasFeedsStmt = this.db.prepare(`
      SELECT EXISTS(SELECT 1 FROM feeds LIMIT 1) AS has_feeds
    `);

    this.listFeedsStmt = this.db.prepare(`
      SELECT
        feeds.*,
        (
          SELECT COUNT(*)
          FROM entries
          WHERE entries.feed_name = feeds.name
        ) AS entry_count,
        (
          SELECT COUNT(*)
          FROM entries
          WHERE entries.feed_name = feeds.name
            AND (entries.refresh_status = 'error' OR entries.translation_retry_after IS NOT NULL)
        ) AS error_count
      FROM feeds
      ORDER BY COALESCE(feeds.folder, '') ASC, feeds.created_at ASC, feeds.name ASC
    `);

    this.deleteFeedStmt = this.db.prepare(`
      DELETE FROM feeds
      WHERE name = ?
    `);

    this.upsertEntryStmt = this.db.prepare(`
      INSERT INTO entries (
        feed_name,
        source_guid,
        source_url,
        search_text,
        source_title,
        source_author,
        source_published_at,
        source_content_html,
        extracted_content_html,
        source_fetched_at,
        content_updated_at,
        translated_title,
        translated_content_html,
        article_excerpt,
        translation_provider,
        refresh_status,
        refresh_error,
        refreshed_at,
        created_at,
        updated_at
      )
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(feed_name, source_guid) DO UPDATE SET
        source_url = excluded.source_url,
        search_text = excluded.search_text,
        source_title = excluded.source_title,
        source_author = excluded.source_author,
        source_published_at = excluded.source_published_at,
        source_content_html = excluded.source_content_html,
        extracted_content_html = excluded.extracted_content_html,
        source_fetched_at = excluded.source_fetched_at,
        content_updated_at = excluded.content_updated_at,
        translated_title = excluded.translated_title,
        translated_content_html = excluded.translated_content_html,
        article_excerpt = excluded.article_excerpt,
        translation_provider = excluded.translation_provider,
        refresh_status = excluded.refresh_status,
        refresh_error = excluded.refresh_error,
        refreshed_at = excluded.refreshed_at,
        updated_at = excluded.updated_at
    `);

    this.touchEntryRefreshStmt = this.db.prepare(`
      UPDATE entries
      SET refresh_status = ?,
          refresh_error = ?,
          refreshed_at = ?,
          source_fetched_at = COALESCE(?, source_fetched_at),
          updated_at = ?
      WHERE feed_name = ? AND source_guid = ?
    `);

    this.listEntriesByFeedStmt = this.db.prepare(`
      SELECT *
      FROM entries
      WHERE feed_name = ?
      ORDER BY COALESCE(source_published_at, refreshed_at) DESC, id DESC
      LIMIT ?
    `);

    this.listFeedEntriesForRenderStmt = this.db.prepare(`
      SELECT id,
             source_guid,
             source_url,
             source_title,
             source_author,
             source_published_at,
             source_content_html,
             extracted_content_html,
             translated_title,
             translated_content_html,
             article_excerpt,
             translation_provider,
             refresh_status,
             refreshed_at
      FROM entries
      WHERE feed_name = ?
      ORDER BY COALESCE(source_published_at, refreshed_at) DESC, id DESC
      LIMIT ?
    `);

    this.listReadLaterEntriesStmt = this.db.prepare(`
      SELECT id,
             source_guid,
             source_url,
             source_title,
             translated_title,
             source_published_at,
             refreshed_at,
             created_at,
             updated_at,
             CASE
               WHEN translated_content_html IS NOT NULL AND translated_content_html <> '' THEN 1
               ELSE 0
             END AS is_translated
      FROM entries
      WHERE feed_name = ?
        AND (
          ? = ''
          OR COALESCE(search_text, '') LIKE ? ESCAPE '\\' COLLATE NOCASE
        )
      ORDER BY COALESCE(source_published_at, refreshed_at) DESC, id DESC
      LIMIT ? OFFSET ?
    `);

    this.countReadLaterEntriesStmt = this.db.prepare(`
      SELECT COUNT(*) AS entry_count
      FROM entries
      WHERE feed_name = ?
        AND (
          ? = ''
          OR COALESCE(search_text, '') LIKE ? ESCAPE '\\' COLLATE NOCASE
        )
    `);

    this.listDueTranslationRetriesStmt = this.db.prepare(`
      SELECT entries.*
      FROM entries
      JOIN feeds ON feeds.name = entries.feed_name
      WHERE feeds.translate_enabled = 1
        AND entries.translation_retry_after IS NOT NULL
        AND entries.translation_retry_after <= ?
      ORDER BY entries.translation_retry_after ASC, entries.id ASC
      LIMIT ?
    `);

    this.listDueReadLaterTranslationRetriesStmt = this.db.prepare(`
      SELECT *
      FROM entries
      WHERE feed_name = ?
        AND translation_retry_after IS NOT NULL
        AND translation_retry_after <= ?
      ORDER BY translation_retry_after ASC, id ASC
      LIMIT ?
    `);

    this.getEntryByIdStmt = this.db.prepare(`
      SELECT *
      FROM entries
      WHERE id = ?
    `);

    this.getEntryByFeedAndGuidStmt = this.db.prepare(`
      SELECT *
      FROM entries
      WHERE feed_name = ? AND source_guid = ?
      LIMIT 1
    `);

    this.deleteEntryByFeedAndIdStmt = this.db.prepare(`
      DELETE FROM entries
      WHERE feed_name = ? AND id = ?
    `);

    const backfillEntryWhereClause = `
      feed_name = ?
      AND (
        refresh_status = 'error'
        OR (
          (extracted_content_html IS NULL OR trim(extracted_content_html, char(9, 10, 11, 12, 13, 32)) = '')
          AND (source_content_html IS NULL OR trim(source_content_html, char(9, 10, 11, 12, 13, 32)) = '')
        )
      )
    `;

    this.listBackfillEntriesByFeedStmt = this.db.prepare(`
      SELECT id, source_guid, source_url, source_title, source_author,
             source_published_at, source_content_html
      FROM entries
      WHERE ${backfillEntryWhereClause}
      ORDER BY source_published_at DESC, id DESC
      LIMIT ?
    `);

    this.countBackfillEntriesByFeedStmt = this.db.prepare(`
      SELECT count(*) AS count
      FROM entries
      WHERE ${backfillEntryWhereClause}
    `);

    this.listRecentEntryErrorsByFeedStmt = this.db.prepare(`
      SELECT id, source_title, source_url,
             COALESCE(translation_last_error, refresh_error) AS refresh_error,
             COALESCE(translation_last_failed_at, refreshed_at) AS refreshed_at
      FROM entries
      WHERE feed_name = ? AND (refresh_status = 'error' OR translation_retry_after IS NOT NULL)
      ORDER BY refreshed_at DESC, id DESC
      LIMIT ?
    `);

    this.clearEntryTranslationFailureStmt = this.db.prepare(`
      UPDATE entries
      SET translation_failure_count = 0,
          translation_last_error = NULL,
          translation_last_failed_at = NULL,
          translation_retry_after = NULL
      WHERE feed_name = ? AND source_guid = ?
    `);

    this.recordEntryTranslationFailureStmt = this.db.prepare(`
      UPDATE entries
      SET translation_failure_count = ?,
          translation_last_error = ?,
          translation_last_failed_at = ?,
          translation_retry_after = ?
      WHERE feed_name = ? AND source_guid = ?
    `);

    this.createReadLaterJobStmt = this.db.prepare(`
      INSERT INTO read_later_jobs (
        id,
        idempotency_key,
        request_json,
        status,
        result_json,
        error,
        created_at,
        updated_at,
        started_at,
        completed_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(idempotency_key) DO NOTHING
    `);

    this.getReadLaterJobByIdStmt = this.db.prepare(`
      SELECT *
      FROM read_later_jobs
      WHERE id = ?
    `);

    this.getReadLaterJobByIdempotencyKeyStmt = this.db.prepare(`
      SELECT *
      FROM read_later_jobs
      WHERE idempotency_key = ?
    `);

    this.listReadLaterJobsStmt = this.db.prepare(`
      SELECT *
      FROM read_later_jobs
      ORDER BY created_at DESC, id DESC
      LIMIT ? OFFSET ?
    `);

    this.listReadLaterJobsByStatusStmt = this.db.prepare(`
      SELECT *
      FROM read_later_jobs
      WHERE status = ?
      ORDER BY created_at ASC, id ASC
      LIMIT ? OFFSET ?
    `);

    this.upsertFeedStmt = this.db.prepare(`
      INSERT INTO feeds (name, source_url, folder, title, translate_enabled, last_refreshed_at, last_refresh_status, last_refresh_error, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(name) DO UPDATE SET
        source_url = excluded.source_url,
        folder = excluded.folder,
        title = COALESCE(excluded.title, feeds.title),
        translate_enabled = excluded.translate_enabled,
        last_refreshed_at = COALESCE(excluded.last_refreshed_at, feeds.last_refreshed_at),
        last_refresh_status = COALESCE(excluded.last_refresh_status, feeds.last_refresh_status),
        last_refresh_error = COALESCE(excluded.last_refresh_error, feeds.last_refresh_error),
        updated_at = excluded.updated_at
    `);

    this.normalizeFeedFolderStmt = this.db.prepare(`
      UPDATE feeds
      SET folder = ?, updated_at = ?
      WHERE name = ?
    `);

    this.listSubscriptionsStmt = this.db.prepare(`
      SELECT url, title, folder
      FROM subscriptions
      ORDER BY created_at ASC, rowid ASC
    `);

    this.listDistinctSubscriptionFoldersStmt = this.db.prepare(`
      SELECT DISTINCT folder
      FROM subscriptions
      WHERE folder <> ''
    `);

    this.listSubscriptionUrlFoldersStmt = this.db.prepare(`
      SELECT url, folder
      FROM subscriptions
    `);

    this.listSavedSubscriptionFolderOrdersStmt = this.db.prepare(`
      SELECT folder
      FROM subscription_folder_orders
      ORDER BY position ASC, folder ASC
    `);

    this.clearSubscriptionFolderOrdersStmt = this.db.prepare(`
      DELETE FROM subscription_folder_orders
    `);

    this.insertSubscriptionFolderOrderStmt = this.db.prepare(`
      INSERT INTO subscription_folder_orders (folder, position)
      VALUES (?, ?)
    `);

    this.insertSubscriptionIfMissingStmt = this.db.prepare(`
      INSERT INTO subscriptions (url, title, folder, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(url) DO NOTHING
    `);

    this.updateSubscriptionStmt = this.db.prepare(`
      UPDATE subscriptions
      SET title = ?, folder = ?, updated_at = ?
      WHERE url = ?
    `);

    this.deleteSubscriptionStmt = this.db.prepare(`
      DELETE FROM subscriptions
      WHERE url = ?
    `);

    this.normalizeStoredFolders();
  }

  ensureFeedSchema() {
    const columns = this.db.prepare(`PRAGMA table_info(feeds)`).all();
    const hasFolder = columns.some((column) => column.name === 'folder');
    const hasTranslateEnabled = columns.some((column) => column.name === 'translate_enabled');
    const hasContentUpdatedAt = columns.some((column) => column.name === 'content_updated_at');
    const hasContentRevision = columns.some((column) => column.name === 'content_revision');
    const hasLastRefreshStatus = columns.some((column) => column.name === 'last_refresh_status');
    const hasLastRefreshError = columns.some((column) => column.name === 'last_refresh_error');

    if (!hasFolder) {
      this.db.exec(`ALTER TABLE feeds ADD COLUMN folder TEXT;`);
    }

    if (!hasTranslateEnabled) {
      this.db.exec(`ALTER TABLE feeds ADD COLUMN translate_enabled INTEGER NOT NULL DEFAULT 0;`);
    }

    if (!hasContentUpdatedAt) {
      this.db.exec(`ALTER TABLE feeds ADD COLUMN content_updated_at TEXT;`);
    }

    if (!hasContentRevision) {
      this.db.exec(`ALTER TABLE feeds ADD COLUMN content_revision INTEGER NOT NULL DEFAULT 0;`);
    }

    if (!hasLastRefreshStatus) {
      this.db.exec(`ALTER TABLE feeds ADD COLUMN last_refresh_status TEXT;`);
    }

    if (!hasLastRefreshError) {
      this.db.exec(`ALTER TABLE feeds ADD COLUMN last_refresh_error TEXT;`);
    }
  }

  ensureEntrySchema() {
    const columns = this.db.prepare(`PRAGMA table_info(entries)`).all();
    const names = new Set(columns.map((column) => column.name));
    const additions = [
      ['translation_failure_count', 'INTEGER NOT NULL DEFAULT 0'],
      ['translation_last_error', 'TEXT'],
      ['translation_last_failed_at', 'TEXT'],
      ['translation_retry_after', 'TEXT'],
      ['source_fetched_at', 'TEXT'],
      ['content_updated_at', 'TEXT'],
      ['search_text', 'TEXT'],
    ];

    for (const [name, definition] of additions) {
      if (!names.has(name)) {
        this.db.exec(`ALTER TABLE entries ADD COLUMN ${name} ${definition};`);
      }
    }

    const updateSearchText = this.db.prepare(`UPDATE entries SET search_text = ? WHERE id = ?`);
    for (const entry of this.db.prepare(`
      SELECT id, source_url, source_title, translated_title
      FROM entries
      WHERE search_text IS NULL
    `).all()) {
      updateSearchText.run(buildEntrySearchText(entry), entry.id);
    }
  }

  ensureIndexes() {
    this.db.exec(`
      CREATE INDEX IF NOT EXISTS feeds_source_url_idx
      ON feeds(source_url);

      CREATE INDEX IF NOT EXISTS entries_feed_sort_idx
      ON entries(feed_name, COALESCE(source_published_at, refreshed_at) DESC, id DESC);

      CREATE INDEX IF NOT EXISTS entries_feed_errors_idx
      ON entries(
        feed_name,
        COALESCE(translation_last_failed_at, refreshed_at) DESC,
        id DESC
      )
      WHERE refresh_status = 'error' OR translation_retry_after IS NOT NULL;

      CREATE INDEX IF NOT EXISTS entries_translation_retry_due_idx
      ON entries(translation_retry_after, feed_name, id)
      WHERE translation_retry_after IS NOT NULL;

      CREATE INDEX IF NOT EXISTS entries_feed_search_idx
      ON entries(feed_name, search_text);

      CREATE INDEX IF NOT EXISTS read_later_jobs_status_created_idx
      ON read_later_jobs(status, created_at, id);
    `);
  }

  recoverInterruptedFeedRefreshes() {
    const now = new Date().toISOString();
    this.db.prepare(`
      UPDATE feeds
      SET last_refresh_status = 'error',
          last_refresh_error = 'refresh interrupted by process restart',
          updated_at = ?
      WHERE last_refresh_status = 'refreshing'
    `).run(now);
  }

  recoverInterruptedReadLaterJobs() {
    const now = new Date().toISOString();
    this.db.prepare(`
      UPDATE read_later_jobs
      SET status = 'queued',
          updated_at = ?,
          started_at = NULL,
          completed_at = NULL
      WHERE status = 'running'
    `).run(now);
  }

  normalizeStoredFolders() {
    const now = new Date().toISOString();
    const feeds = this.db.prepare(`SELECT name, folder FROM feeds`).all();

    for (const feed of feeds) {
      const normalized = normalizeFolderPath(feed.folder || '');
      const current = feed.folder || '';

      if (normalized !== current) {
        this.normalizeFeedFolderStmt.run(normalized || null, now, feed.name);
      }
    }
  }

  upsertFeed(feed) {
    this.upsertFeedStmt.run(
      feed.name,
      feed.sourceUrl,
      feed.folder || null,
      feed.title || null,
      feed.translateEnabled ? 1 : 0,
      feed.lastRefreshedAt || null,
      feed.lastRefreshStatus || null,
      feed.lastRefreshError || null,
      feed.createdAt,
      feed.updatedAt
    );
  }

  setFeedRefreshResult(name, refreshedAt, status, error) {
    this.setFeedRefreshResultStmt.run(refreshedAt, status || null, error || null, refreshedAt, name);
  }

  bumpFeedContentRevision(name, at = new Date().toISOString()) {
    this.bumpFeedContentRevisionStmt.run(at, at, name);
    return this.getFeedByName(name);
  }

  getFeedByName(name) {
    return this.getFeedByNameStmt.get(name);
  }

  getFeedBySourceUrl(sourceUrl) {
    return this.getFeedBySourceUrlStmt.get(sourceUrl);
  }

  hasFeeds() {
    return Boolean(this.hasFeedsStmt.get().has_feeds);
  }

  listFeeds() {
    return this.listFeedsStmt.all();
  }

  deleteFeed(name) {
    return this.deleteFeedStmt.run(name);
  }

  listSubscriptions() {
    return this.listSubscriptionsStmt.all().map((row) => ({
      url: row.url,
      title: row.title,
      folder: row.folder || '',
    }));
  }

  listSubscriptionFolders(subscriptions = null) {
    const existingSet = new Set();
    if (Array.isArray(subscriptions)) {
      for (const item of subscriptions) {
        if (item.folder) {
          existingSet.add(item.folder);
        }
      }
    } else {
      for (const row of this.listDistinctSubscriptionFoldersStmt.all()) {
        if (row.folder) {
          existingSet.add(row.folder);
        }
      }
    }
    if (!existingSet.size) {
      return [];
    }

    const { hasSavedOrder, folders: savedOrder } = this.readSubscriptionFolderOrderState();
    if (!hasSavedOrder) {
      return Array.from(existingSet).sort(compareSubscriptionFolderNames);
    }

    const ordered = [];
    const included = new Set();
    for (const folder of savedOrder) {
      if (existingSet.has(folder) && !included.has(folder)) {
        included.add(folder);
        ordered.push(folder);
      }
    }

    const missing = [];
    for (const folder of existingSet) {
      if (!included.has(folder)) {
        missing.push(folder);
      }
    }
    if (missing.length) {
      missing.sort(compareSubscriptionFolderNames);
      ordered.push(...missing);
    }

    return ordered;
  }

  setSubscriptionFolderOrder(requestedFolders) {
    return this.transaction(() => {
      const subscriptions = this.listSubscriptions();
      const currentFolders = this.listSubscriptionFolders(subscriptions);
      const currentSet = new Set(currentFolders);
      const nextOrder = [];
      const included = new Set();

      for (const folder of requestedFolders) {
        if (currentSet.has(folder) && !included.has(folder)) {
          included.add(folder);
          nextOrder.push(folder);
        }
      }
      for (const folder of currentFolders) {
        if (!included.has(folder)) {
          included.add(folder);
          nextOrder.push(folder);
        }
      }

      this.replaceSubscriptionFolderOrder(nextOrder);
      return {
        folders: nextOrder,
        subscriptions,
      };
    });
  }

  addSubscriptions(items, now = new Date().toISOString()) {
    return this.transaction(() => {
      const { hasSavedOrder, folders: savedOrder } = this.readSubscriptionFolderOrderState();
      let added = 0;
      const addedFolders = [];
      const seenAddedFolders = new Set();

      for (const item of items) {
        const result = this.insertSubscriptionIfMissingStmt.run(
          item.url,
          item.title,
          item.folder,
          now,
          now
        );
        const changes = Number(result.changes || 0);
        added += changes;
        if (changes > 0 && hasSavedOrder && item.folder && !seenAddedFolders.has(item.folder)) {
          seenAddedFolders.add(item.folder);
          addedFolders.push(item.folder);
        }
      }

      const subscriptions = this.listSubscriptions();
      if (hasSavedOrder && added > 0) {
        const existingFolders = collectSubscriptionFoldersSet(subscriptions);
        const nextOrder = [];
        const included = new Set();
        for (const folder of savedOrder) {
          if (existingFolders.has(folder) && !included.has(folder)) {
            included.add(folder);
            nextOrder.push(folder);
          }
        }
        for (const folder of addedFolders) {
          if (existingFolders.has(folder) && !included.has(folder)) {
            included.add(folder);
            nextOrder.push(folder);
          }
        }
        const remaining = [];
        for (const folder of existingFolders) {
          if (!included.has(folder)) {
            remaining.push(folder);
          }
        }
        if (remaining.length) {
          remaining.sort(compareSubscriptionFolderNames);
          nextOrder.push(...remaining);
        }
        if (!arraysEqual(savedOrder, nextOrder)) {
          this.replaceSubscriptionFolderOrder(nextOrder);
        }
      }

      return {
        added,
        subscriptions,
        folders: this.listSubscriptionFolders(subscriptions),
      };
    });
  }

  updateSubscriptions(items, now = new Date().toISOString()) {
    return this.transaction(() => {
      const { hasSavedOrder, folders: savedOrder } = this.readSubscriptionFolderOrderState();
      const beforeByUrl = hasSavedOrder ? this.getSubscriptionFoldersByUrl() : null;

      const updatedUrls = new Set();
      for (const item of items) {
        const result = this.updateSubscriptionStmt.run(
          item.title,
          item.folder,
          now,
          item.url
        );
        if (Number(result.changes || 0) > 0) {
          updatedUrls.add(item.url);
        }
      }

      const subscriptions = this.listSubscriptions();
      if (hasSavedOrder && updatedUrls.size > 0) {
        this.reconcileSubscriptionFolderOrderAfterUpdate({
          savedOrder,
          beforeByUrl,
          subscriptions,
          items,
        });
      }

      return {
        updated: updatedUrls.size,
        subscriptions,
        folders: this.listSubscriptionFolders(subscriptions),
      };
    });
  }

  deleteSubscription(url) {
    return this.transaction(() => {
      const result = this.deleteSubscriptionStmt.run(url);
      const deleted = Number(result.changes || 0);
      const subscriptions = this.listSubscriptions();
      if (deleted > 0) {
        const { hasSavedOrder, folders: savedOrder } = this.readSubscriptionFolderOrderState();
        if (hasSavedOrder) {
          const existingFolders = collectSubscriptionFoldersSet(subscriptions);
          const nextOrder = savedOrder.filter((folder) => existingFolders.has(folder));
          if (nextOrder.length !== savedOrder.length) {
            this.replaceSubscriptionFolderOrder(nextOrder);
          }
        }
      }
      return {
        deleted,
        subscriptions,
        folders: this.listSubscriptionFolders(subscriptions),
      };
    });
  }

  readSubscriptionFolderOrderState() {
    const rows = this.listSavedSubscriptionFolderOrdersStmt.all();
    return {
      hasSavedOrder: rows.length > 0,
      folders: rows
        .map((row) => row.folder)
        .filter((folder) => folder !== SUBSCRIPTION_FOLDER_ORDER_SENTINEL),
    };
  }

  getSubscriptionFoldersByUrl() {
    const map = new Map();
    for (const row of this.listSubscriptionUrlFoldersStmt.all()) {
      map.set(row.url, row.folder || '');
    }
    return map;
  }

  replaceSubscriptionFolderOrder(folders) {
    this.clearSubscriptionFolderOrdersStmt.run();
    this.insertSubscriptionFolderOrderStmt.run(
      SUBSCRIPTION_FOLDER_ORDER_SENTINEL,
      SUBSCRIPTION_FOLDER_ORDER_SENTINEL_POSITION
    );
    for (let position = 0; position < folders.length; position += 1) {
      this.insertSubscriptionFolderOrderStmt.run(folders[position], position);
    }
  }

  reconcileSubscriptionFolderOrderAfterUpdate({ savedOrder, beforeByUrl, subscriptions, items }) {
    const beforeFolders = new Set();
    for (const folder of beforeByUrl.values()) {
      if (folder) {
        beforeFolders.add(folder);
      }
    }

    const afterFolders = new Set();
    const afterByUrl = new Map();
    const sourcesByNewFolder = new Map();
    for (const sub of subscriptions) {
      afterByUrl.set(sub.url, sub.folder);
      if (!sub.folder) {
        continue;
      }
      afterFolders.add(sub.folder);
      if (!beforeFolders.has(sub.folder)) {
        if (!sourcesByNewFolder.has(sub.folder)) {
          sourcesByNewFolder.set(sub.folder, new Set());
        }
        sourcesByNewFolder.get(sub.folder).add(beforeByUrl.get(sub.url) || '');
      }
    }

    const savedOrderSet = new Set(savedOrder);
    const claimantsByOldFolder = new Map();
    for (const [newFolder, sources] of sourcesByNewFolder.entries()) {
      if (sources.size !== 1) {
        continue;
      }
      const [oldFolder] = sources;
      if (!oldFolder || afterFolders.has(oldFolder) || !savedOrderSet.has(oldFolder)) {
        continue;
      }
      if (!claimantsByOldFolder.has(oldFolder)) {
        claimantsByOldFolder.set(oldFolder, []);
      }
      claimantsByOldFolder.get(oldFolder).push(newFolder);
    }

    const replacements = new Map();
    const replacedNewFolders = new Set();
    for (const [oldFolder, claimants] of claimantsByOldFolder.entries()) {
      if (claimants.length === 1) {
        replacements.set(oldFolder, claimants[0]);
        replacedNewFolders.add(claimants[0]);
      }
    }

    const newFoldersInRequestOrder = [];
    const seenNewFolders = new Set();
    for (const item of items) {
      const folder = item.folder;
      if (
        folder
        && !beforeFolders.has(folder)
        && afterFolders.has(folder)
        && !replacedNewFolders.has(folder)
        && afterByUrl.get(item.url) === folder
        && !seenNewFolders.has(folder)
      ) {
        seenNewFolders.add(folder);
        newFoldersInRequestOrder.push(folder);
      }
    }

    const nextOrder = [];
    const included = new Set();
    for (const folder of savedOrder) {
      const candidate = replacements.has(folder) ? replacements.get(folder) : folder;
      if (afterFolders.has(candidate) && !included.has(candidate)) {
        included.add(candidate);
        nextOrder.push(candidate);
      }
    }
    for (const folder of newFoldersInRequestOrder) {
      if (!included.has(folder)) {
        included.add(folder);
        nextOrder.push(folder);
      }
    }
    const remaining = [];
    for (const folder of afterFolders) {
      if (!included.has(folder)) {
        remaining.push(folder);
      }
    }
    if (remaining.length) {
      remaining.sort(compareSubscriptionFolderNames);
      nextOrder.push(...remaining);
    }

    if (!arraysEqual(savedOrder, nextOrder)) {
      this.replaceSubscriptionFolderOrder(nextOrder);
    }
  }

  upsertEntry(entry) {
    this.upsertEntryStmt.run(
      entry.feedName,
      entry.sourceGuid,
      entry.sourceUrl,
      buildEntrySearchText({
        source_url: entry.sourceUrl,
        source_title: entry.sourceTitle,
        translated_title: entry.translatedTitle,
      }),
      entry.sourceTitle || null,
      entry.sourceAuthor || null,
      entry.sourcePublishedAt || null,
      entry.sourceContentHtml || null,
      entry.extractedContentHtml || null,
      entry.sourceFetchedAt || entry.refreshedAt,
      entry.contentUpdatedAt || entry.refreshedAt,
      entry.translatedTitle || null,
      entry.translatedContentHtml || null,
      entry.articleExcerpt || null,
      entry.translationProvider,
      entry.refreshStatus,
      entry.refreshError || null,
      entry.refreshedAt,
      entry.createdAt,
      entry.updatedAt
    );
  }

  touchEntryRefresh(feedName, sourceGuid, {
    refreshStatus,
    refreshError = '',
    refreshedAt,
    sourceFetchedAt = refreshedAt,
    updatedAt = refreshedAt,
  }) {
    return this.touchEntryRefreshStmt.run(
      refreshStatus,
      refreshError || null,
      refreshedAt,
      sourceFetchedAt,
      updatedAt,
      feedName,
      sourceGuid
    );
  }

  listEntriesByFeed(feedName, limit = 20) {
    return this.listEntriesByFeedStmt.all(feedName, limit);
  }

  listFeedEntriesForRender(feedName, limit = 20) {
    return this.listFeedEntriesForRenderStmt.all(feedName, limit);
  }

  listReadLaterEntries(feedName, { limit = 50, offset = 0, search = '' } = {}) {
    const normalizedLimit = normalizeLimit(limit, 50, 200);
    const normalizedOffset = normalizeOffset(offset);
    const normalizedSearch = String(search || '').trim();
    const pattern = normalizedSearch ? `%${escapeLikePattern(normalizedSearch)}%` : '';
    return this.listReadLaterEntriesStmt.all(
      feedName,
      normalizedSearch,
      pattern,
      normalizedLimit,
      normalizedOffset
    );
  }

  countReadLaterEntries(feedName, { search = '' } = {}) {
    const normalizedSearch = String(search || '').trim();
    const pattern = normalizedSearch ? `%${escapeLikePattern(normalizedSearch)}%` : '';
    return Number(
      this.countReadLaterEntriesStmt.get(feedName, normalizedSearch, pattern).entry_count || 0
    );
  }

  listDueTranslationRetries(now = new Date().toISOString(), limit = 50) {
    return this.listDueTranslationRetriesStmt.all(String(now), normalizeLimit(limit, 50, 200));
  }

  listDueReadLaterTranslationRetries(feedName, now = new Date().toISOString(), limit = 50) {
    return this.listDueReadLaterTranslationRetriesStmt.all(
      String(feedName),
      String(now),
      normalizeLimit(limit, 50, 200)
    );
  }

  getEntryById(id) {
    return this.getEntryByIdStmt.get(id);
  }

  getEntryByFeedAndGuid(feedName, sourceGuid) {
    return this.getEntryByFeedAndGuidStmt.get(feedName, sourceGuid);
  }

  // Entries the periodic refresh never revisits: missing full text, or stuck
  // in an error state outside the RSS window.
  listBackfillEntriesByFeed(feedName, limit = 100) {
    return this.listBackfillEntriesByFeedStmt.all(feedName, normalizeLimit(limit, 100, 2000));
  }

  countBackfillEntriesByFeed(feedName) {
    return this.countBackfillEntriesByFeedStmt.get(feedName).count;
  }

  deleteEntryByFeedAndId(feedName, entryId) {
    return this.deleteEntryByFeedAndIdStmt.run(feedName, entryId);
  }

  listRecentEntryErrorsByFeed(feedName, limit = 3) {
    return this.listRecentEntryErrorsByFeedStmt.all(feedName, limit);
  }

  listRecentEntryErrorsByFeeds(feedNames, limitPerFeed = 3) {
    const names = Array.from(new Set((feedNames || []).map((name) => String(name)).filter(Boolean)));
    if (!names.length) {
      return [];
    }

    const placeholders = names.map(() => '?').join(', ');
    const limit = normalizeLimit(limitPerFeed, 3, 100);
    return this.db.prepare(`
      WITH ranked_errors AS (
        SELECT feed_name,
               id,
               source_title,
               source_url,
               COALESCE(translation_last_error, refresh_error) AS refresh_error,
               COALESCE(translation_last_failed_at, refreshed_at) AS refreshed_at,
               ROW_NUMBER() OVER (
                 PARTITION BY feed_name
                 ORDER BY COALESCE(translation_last_failed_at, refreshed_at) DESC, id DESC
               ) AS error_rank
        FROM entries
        WHERE feed_name IN (${placeholders})
          AND (refresh_status = 'error' OR translation_retry_after IS NOT NULL)
      )
      SELECT feed_name, id, source_title, source_url, refresh_error, refreshed_at
      FROM ranked_errors
      WHERE error_rank <= ?
      ORDER BY feed_name ASC, refreshed_at DESC, id DESC
    `).all(...names, limit);
  }

  clearEntryTranslationFailure(feedName, sourceGuid) {
    this.clearEntryTranslationFailureStmt.run(feedName, sourceGuid);
  }

  recordEntryTranslationFailure(feedName, sourceGuid, error, failedAt, retryAfter) {
    const entry = this.getEntryByFeedAndGuid(feedName, sourceGuid);
    const failureCount = Number(entry?.translation_failure_count || 0) + 1;
    this.recordEntryTranslationFailureStmt.run(
      failureCount,
      String(error || ''),
      failedAt,
      retryAfter,
      feedName,
      sourceGuid
    );
    return failureCount;
  }

  createReadLaterJob(job = {}) {
    const id = String(job.id || randomUUID()).trim();
    const idempotencyKey = String(job.idempotencyKey || job.idempotency_key || id).trim();
    const status = String(job.status || 'queued').trim();
    validateReadLaterJobStatus(status);
    if (!id) {
      throw new Error('read-later job id is required');
    }
    if (!idempotencyKey) {
      throw new Error('read-later job idempotency key is required');
    }

    const now = new Date().toISOString();
    const createdAt = String(job.createdAt || job.created_at || now);
    const updatedAt = String(job.updatedAt || job.updated_at || createdAt);
    const startedAt = job.startedAt ?? job.started_at ?? (status === 'running' ? updatedAt : null);
    const completedAt = job.completedAt ?? job.completed_at ?? (
      status === 'done' || status === 'failed' ? updatedAt : null
    );
    const requestJson = serializeJsonColumn(job.requestJson ?? job.request_json ?? {});
    const resultJson = serializeJsonColumn(job.resultJson ?? job.result_json ?? null);
    const error = job.error == null ? null : String(job.error);

    this.createReadLaterJobStmt.run(
      id,
      idempotencyKey,
      requestJson,
      status,
      resultJson,
      error,
      createdAt,
      updatedAt,
      startedAt,
      completedAt
    );
    return this.getReadLaterJobByIdempotencyKeyStmt.get(idempotencyKey);
  }

  getReadLaterJobById(id) {
    return this.getReadLaterJobByIdStmt.get(String(id));
  }

  updateReadLaterJob(id, patch = {}) {
    const updates = new Map();
    for (const [key, value] of Object.entries(patch)) {
      const column = READ_LATER_JOB_PATCH_FIELDS.get(key);
      if (!column) {
        throw new Error(`unsupported read-later job patch field: ${key}`);
      }
      updates.set(column, value);
    }

    if (!updates.size) {
      return this.getReadLaterJobById(id);
    }

    const now = new Date().toISOString();
    if (updates.has('status')) {
      const status = String(updates.get('status')).trim();
      validateReadLaterJobStatus(status);
      updates.set('status', status);
      if (status === 'running' && !updates.has('started_at')) {
        updates.set('started_at', now);
      }
      if ((status === 'done' || status === 'failed') && !updates.has('completed_at')) {
        updates.set('completed_at', now);
      }
    }

    if (updates.has('result_json')) {
      updates.set('result_json', serializeJsonColumn(updates.get('result_json')));
    }
    if (updates.has('error')) {
      updates.set('error', updates.get('error') == null ? null : String(updates.get('error')));
    }
    for (const column of ['started_at', 'completed_at', 'updated_at']) {
      if (updates.has(column) && updates.get(column) != null) {
        updates.set(column, String(updates.get(column)));
      }
    }
    if (!updates.has('updated_at')) {
      updates.set('updated_at', now);
    }

    const assignments = Array.from(updates.keys(), (column) => `${column} = ?`).join(', ');
    this.db.prepare(`UPDATE read_later_jobs SET ${assignments} WHERE id = ?`).run(
      ...updates.values(),
      String(id)
    );
    return this.getReadLaterJobById(id);
  }

  listReadLaterJobs({ status = '', limit = 50, offset = 0 } = {}) {
    const normalizedLimit = normalizeLimit(limit, 50, 200);
    const normalizedOffset = normalizeOffset(offset);
    const normalizedStatus = String(status || '').trim();
    if (!normalizedStatus) {
      return this.listReadLaterJobsStmt.all(normalizedLimit, normalizedOffset);
    }

    validateReadLaterJobStatus(normalizedStatus);
    return this.listReadLaterJobsByStatusStmt.all(normalizedStatus, normalizedLimit, normalizedOffset);
  }

  transaction(operation) {
    if (typeof operation !== 'function') {
      throw new TypeError('transaction operation must be a function');
    }

    this.db.exec('BEGIN IMMEDIATE');
    try {
      const result = operation();
      if (result && typeof result.then === 'function') {
        throw new TypeError('transaction operation must be synchronous');
      }
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      try {
        this.db.exec('ROLLBACK');
      } catch {
        // Preserve the operation error when SQLite has already aborted the transaction.
      }
      throw error;
    }
  }
}

module.exports = Database;

function validateReadLaterJobStatus(status) {
  if (!READ_LATER_JOB_STATUSES.has(status)) {
    throw new Error(`invalid read-later job status: ${status}`);
  }
}

function serializeJsonColumn(value) {
  if (value == null) {
    return null;
  }
  return typeof value === 'string' ? value : JSON.stringify(value);
}

function normalizeLimit(value, fallback, maximum) {
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed <= 0) {
    return fallback;
  }
  return Math.min(parsed, maximum);
}

function normalizeOffset(value) {
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : 0;
}

function escapeLikePattern(value) {
  return String(value).replace(/[\\%_]/g, (character) => `\\${character}`);
}

function buildEntrySearchText(entry) {
  return normalizeWhitespace([
    entry.translated_title || '',
    entry.source_title || '',
    entry.source_url || '',
  ].join(' ')).toLowerCase();
}

function compareSubscriptionFolderNames(a, b) {
  const diff = SUBSCRIPTION_FOLDER_COLLATOR.compare(a, b);
  if (diff !== 0) {
    return diff;
  }
  return a < b ? -1 : a > b ? 1 : 0;
}

function collectSubscriptionFoldersSet(subscriptions) {
  const folders = new Set();
  for (const item of subscriptions) {
    if (item.folder) {
      folders.add(item.folder);
    }
  }
  return folders;
}

function arraysEqual(left, right) {
  if (left.length !== right.length) {
    return false;
  }
  for (let index = 0; index < left.length; index += 1) {
    if (left[index] !== right[index]) {
      return false;
    }
  }
  return true;
}
