const int cloudSchemaVersion = 1;
const ftsSourcesVersion = '7';

// The job revision changes even for a pause or a skipped page. Only the
// published layers belong to the search key. Keep the 2.1.6 revision for
// books already indexed with OCR first. An index that preferred native text
// when OCR was available has a different revision and is now stale.
const pdfReadingRevisionSql = '''
  'pdf-v2:' || COALESCE((
    SELECT MAX(server_seq) FROM reading_data_items
    WHERE kind='corrections' AND item_key>=x.ocr_id||'/' AND item_key<x.ocr_id||'0'
  ),0) || CASE WHEN w.text_revision!='' OR (w.book_key IS NOT NULL AND EXISTS (
    SELECT 1 FROM pdf_ocr_pages p WHERE p.book_key=w.book_key
      AND p.file_sha256=w.file_sha256 AND p.partial=0
  )) THEN ':1:' || w.text_revision ELSE '' END
''';

const pdfReadingJoinSql = '''
  LEFT JOIN pdf_ocr_work w ON w.book_key=b.book_key AND w.file_sha256=b.file_sha256
''';

// Installed after migrations so even a pre-OCR database can add the columns
// above before SQLite resolves this view.
const ftsCurrentView = '''
  CREATE VIEW IF NOT EXISTS fts_current AS
  SELECT b.book_key,s.passage_count,s.indexed_at_ms,s.file_sha256,
         x.first_row,x.last_row,x.revision,x.limited
  FROM books b JOIN blobs bl ON bl.sha256=b.file_sha256
  JOIN fts_book_status s ON s.book_key=b.book_key AND s.file_sha256=b.file_sha256
  JOIN fts_sources x ON x.kind='passage' AND x.id=b.book_key
    AND x.format=lower(b.format) AND x.md5 IS b.file_md5
  $pdfReadingJoinSql
  WHERE b.is_deleted=0 AND (x.format!='pdf' OR x.revision=($pdfReadingRevisionSql))
''';

final List<String> cloudSchemaStatements = [
  '''
  CREATE TABLE IF NOT EXISTS server_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS devices (
    device_id     TEXT PRIMARY KEY,
    device_name   TEXT NOT NULL,
    platform      TEXT NOT NULL,
    token_hash    TEXT NOT NULL UNIQUE,
    created_at_ms INTEGER NOT NULL,
    last_seen_ms  INTEGER NOT NULL,
    revoked_at_ms INTEGER
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS web_sessions (
    session_hash  TEXT PRIMARY KEY,
    device_id     TEXT NOT NULL,
    user_agent    TEXT NOT NULL DEFAULT '',
    created_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS uploads (
    task           TEXT PRIMARY KEY,
    owner          TEXT NOT NULL,
    device_id      TEXT NOT NULL,
    via_cookie     INTEGER NOT NULL,
    upload_id      TEXT NOT NULL,
    metadata       TEXT NOT NULL,
    received       TEXT NOT NULL DEFAULT '{}',
    state          TEXT NOT NULL DEFAULT 'uploading',
    outcome        TEXT,
    confirmation   TEXT,
    expires_at_ms  INTEGER NOT NULL,
    UNIQUE (owner, upload_id)
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_uploads_expiry ON uploads(expires_at_ms)',
  'CREATE INDEX IF NOT EXISTS idx_web_uploads ON uploads(upload_id) WHERE via_cookie=1',
  '''
  CREATE TABLE IF NOT EXISTS web_import_results (
    id              INTEGER PRIMARY KEY,
    source          TEXT NOT NULL,
    file_name       TEXT NOT NULL,
    book_key        TEXT,
    outcome         TEXT NOT NULL,
    error_code      TEXT,
    finished_at_ms  INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_web_import_results_order ON web_import_results(source, finished_at_ms DESC, id DESC)',
  '''
  CREATE TABLE IF NOT EXISTS blobs (
    sha256        TEXT PRIMARY KEY,
    md5           TEXT NOT NULL,
    kind          TEXT NOT NULL,
    ext           TEXT NOT NULL,
    size_bytes    INTEGER NOT NULL,
    mime_type     TEXT NOT NULL,
    rel_path      TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_blobs_md5 ON blobs(md5)',
  'CREATE INDEX IF NOT EXISTS idx_blobs_kind ON blobs(kind)',
  '''
  CREATE TABLE IF NOT EXISTS book_sources (
    book_key TEXT PRIMARY KEY,
    sha256 TEXT NOT NULL,
    filename TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS books (
    book_key                 TEXT PRIMARY KEY,
    file_md5                 TEXT,
    file_sha256              TEXT,
    cover_sha256             TEXT,
    format                   TEXT NOT NULL DEFAULT 'epub',
    title                    TEXT NOT NULL,
    author                   TEXT NOT NULL DEFAULT '',
    description              TEXT,
    cover_path               TEXT NOT NULL DEFAULT '',
    file_path                TEXT NOT NULL DEFAULT '',
    rating                   REAL NOT NULL DEFAULT 0.0,
    group_key                TEXT NOT NULL DEFAULT 'group:root',
    create_time_iso          TEXT NOT NULL,
    meta_hlc                 TEXT NOT NULL,
    last_read_position       TEXT NOT NULL DEFAULT '',
    reading_percentage       REAL NOT NULL DEFAULT 0.0,
    last_read_at_iso         TEXT,
    progress_update_time_iso TEXT NOT NULL,
    progress_hlc             TEXT NOT NULL,
    is_deleted               INTEGER NOT NULL DEFAULT 0,
    delete_hlc               TEXT NOT NULL,
    explicit_delete          INTEGER NOT NULL DEFAULT 0,
    deleted_at_ms            INTEGER,
    server_seq               INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_books_seq ON books(server_seq)',
  'CREATE INDEX IF NOT EXISTS idx_books_deleted_updated ON books(is_deleted, progress_update_time_iso DESC)',
  '''
  CREATE TABLE IF NOT EXISTS notes (
    note_key              TEXT PRIMARY KEY,
    book_key              TEXT NOT NULL,
    cfi                   TEXT NOT NULL,
    type                  TEXT NOT NULL,
    content               TEXT NOT NULL,
    chapter               TEXT NOT NULL DEFAULT '',
    color                 TEXT NOT NULL DEFAULT '',
    style_hlc             TEXT NOT NULL,
    reader_note           TEXT,
    reader_note_hlc       TEXT NOT NULL,
    ai_reply_json         TEXT,
    thought_versions_json TEXT,
    excerpt_sources_json  TEXT,
    reference_json        TEXT,
    reference_hlc         TEXT NOT NULL,
    create_time_iso       TEXT,
    update_time_iso       TEXT NOT NULL,
    is_deleted            INTEGER NOT NULL DEFAULT 0,
    delete_hlc            TEXT NOT NULL,
    server_seq            INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_notes_book ON notes(book_key, is_deleted)',
  'CREATE INDEX IF NOT EXISTS idx_notes_seq ON notes(server_seq)',
  '''
  CREATE TABLE IF NOT EXISTS groups (
    group_key       TEXT PRIMARY KEY,
    name            TEXT NOT NULL,
    parent_key      TEXT,
    manual_order    TEXT,
    shelf           TEXT,
    shelf_orders    TEXT,
    create_time_iso TEXT,
    update_time_iso TEXT,
    is_deleted      INTEGER NOT NULL DEFAULT 0,
    hlc             TEXT NOT NULL,
    server_seq      INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_groups_seq ON groups(server_seq)',
  // Cabinet membership is independent of the legacy, single-folder shelf.
  // Never cascade from books. Its metadata and progress use INSERT OR REPLACE,
  // and a temporary trip to the trash must preserve every placement.
  '''
  CREATE TABLE IF NOT EXISTS shelf_cabinets (
    id TEXT PRIMARY KEY,
    shelf TEXT NOT NULL CHECK (shelf IN ('book','comic')),
    name TEXT NOT NULL,
    name_key TEXT NOT NULL,
    UNIQUE (shelf, name_key)
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS shelf_series (
    id TEXT PRIMARY KEY,
    cabinet_id TEXT NOT NULL REFERENCES shelf_cabinets(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    name_key TEXT NOT NULL,
    UNIQUE (cabinet_id, name_key),
    UNIQUE (cabinet_id, id)
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS shelf_places (
    cabinet_id TEXT NOT NULL REFERENCES shelf_cabinets(id) ON DELETE CASCADE,
    book_key TEXT NOT NULL,
    series_id TEXT,
    sort_order INTEGER,
    PRIMARY KEY (cabinet_id, book_key),
    FOREIGN KEY (cabinet_id, series_id) REFERENCES shelf_series(cabinet_id, id) ON DELETE CASCADE
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_shelf_places_series ON shelf_places(cabinet_id, series_id, sort_order)',

  '''
  CREATE TABLE IF NOT EXISTS tags (
    tag_key    TEXT PRIMARY KEY,
    name       TEXT NOT NULL,
    color      INTEGER,
    is_deleted INTEGER NOT NULL DEFAULT 0,
    hlc        TEXT NOT NULL,
    server_seq INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_tags_seq ON tags(server_seq)',
  '''
  CREATE TABLE IF NOT EXISTS book_tags (
    relation_key TEXT PRIMARY KEY,
    book_key     TEXT NOT NULL,
    tag_key      TEXT NOT NULL,
    is_deleted   INTEGER NOT NULL DEFAULT 0,
    hlc          TEXT NOT NULL,
    server_seq   INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_book_tags_book ON book_tags(book_key, is_deleted)',
  'CREATE INDEX IF NOT EXISTS idx_book_tags_seq ON book_tags(server_seq)',
  '''
  CREATE TABLE IF NOT EXISTS themes (
    theme_key             TEXT PRIMARY KEY,
    background_color      TEXT NOT NULL,
    text_color            TEXT NOT NULL,
    background_image_path TEXT NOT NULL DEFAULT '',
    is_deleted            INTEGER NOT NULL DEFAULT 0,
    hlc                   TEXT NOT NULL,
    server_seq            INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_themes_seq ON themes(server_seq)',
  '''
  CREATE TABLE IF NOT EXISTS reading_time_counters (
    device_id  TEXT NOT NULL,
    book_key   TEXT NOT NULL,
    date       TEXT NOT NULL,
    seconds    INTEGER NOT NULL,
    server_seq INTEGER NOT NULL,
    PRIMARY KEY (device_id, book_key, date)
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_rt_seq ON reading_time_counters(server_seq)',
  'CREATE INDEX IF NOT EXISTS idx_rt_book_date ON reading_time_counters(book_key, date)',
  '''
  CREATE TABLE IF NOT EXISTS reading_time_cleared (
    writer_device_id TEXT NOT NULL,
    book_key         TEXT NOT NULL,
    date             TEXT NOT NULL,
    cleared_seconds  INTEGER NOT NULL,
    server_seq       INTEGER NOT NULL,
    PRIMARY KEY (writer_device_id, book_key, date)
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_rt_cleared_seq ON reading_time_cleared(server_seq)',
  '''
  CREATE TABLE IF NOT EXISTS change_log (
    seq           INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_type   TEXT NOT NULL,
    entity_key    TEXT NOT NULL,
    source_device TEXT NOT NULL,
    summary_json  TEXT,
    created_at_ms INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS web_note_receipts (
    operation_id TEXT PRIMARY KEY,
    request_hash TEXT NOT NULL,
    note_key TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS push_idempotency (
    idempotency_key TEXT PRIMARY KEY,
    device_id       TEXT NOT NULL,
    response_json   TEXT NOT NULL,
    created_at_ms   INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS ai_sessions (
    session_id      TEXT PRIMARY KEY,
    book_key        TEXT,
    title           TEXT NOT NULL DEFAULT '',
    pinned          INTEGER NOT NULL DEFAULT 0,
    archived        INTEGER NOT NULL DEFAULT 0,
    payload_json    TEXT NOT NULL,
    hlc             TEXT NOT NULL,
    is_deleted      INTEGER NOT NULL DEFAULT 0,
    server_seq      INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_ai_sessions_seq ON ai_sessions(server_seq)',
  // Web reply lifecycle, independent of chat history and sync. No prompts,
  // credentials, raw tool arguments or model reasoning belong here.
  '''
  CREATE TABLE IF NOT EXISTS ai_turns (
    submission_id TEXT PRIMARY KEY,
    request_id TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    session_id TEXT,
    question_id TEXT,
    note_key TEXT,
    book_key TEXT,
    cfi TEXT,
    thought_id TEXT,
    operation_id TEXT,
    status TEXT NOT NULL,
    seq INTEGER NOT NULL,
    unread INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL,
    retry_sealed TEXT,
    snapshot TEXT NOT NULL DEFAULT '{}'
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_ai_turns_session ON ai_turns(session_id)',
  'CREATE INDEX IF NOT EXISTS idx_ai_turns_note ON ai_turns(note_key)',
  'CREATE INDEX IF NOT EXISTS idx_ai_turns_thread ON ai_turns(book_key,cfi) WHERE note_key IS NOT NULL',
  "CREATE INDEX IF NOT EXISTS idx_ai_turns_recent ON ai_turns(updated_at_ms) WHERE unread=1 OR status='running'",
  "CREATE UNIQUE INDEX IF NOT EXISTS idx_ai_turns_active_session ON ai_turns(session_id) WHERE status='running'",
  "CREATE UNIQUE INDEX IF NOT EXISTS idx_ai_turns_active_note ON ai_turns(note_key) WHERE status='running'",
  '''
  CREATE TABLE IF NOT EXISTS web_sent_drafts (
    state_key TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    digest TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS web_state (
    state_key   TEXT PRIMARY KEY,
    state_value TEXT NOT NULL,
    revision    INTEGER NOT NULL,
    session_id  TEXT
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_web_revision ON web_state(revision)',
  'CREATE INDEX IF NOT EXISTS idx_web_session ON web_state(session_id) WHERE session_id IS NOT NULL',
  '''
  CREATE TABLE IF NOT EXISTS reading_data_items (
    kind         TEXT NOT NULL,
    item_key     TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    hlc          TEXT NOT NULL,
    is_deleted   INTEGER NOT NULL DEFAULT 0,
    server_seq   INTEGER NOT NULL,
    PRIMARY KEY (kind, item_key)
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_reading_data_seq ON reading_data_items(server_seq)',
  '''
  CREATE TABLE IF NOT EXISTS user_preferences (
    pref_group   TEXT PRIMARY KEY,
    payload_json TEXT NOT NULL,
    hlc          TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    server_seq   INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS assets_registry (
    kind          TEXT NOT NULL,
    name          TEXT NOT NULL,
    blob_sha256   TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL,
    PRIMARY KEY (kind, name)
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS fts_book_status (
    book_key      TEXT PRIMARY KEY,
    file_sha256   TEXT NOT NULL,
    passage_count INTEGER NOT NULL DEFAULT 0,
    indexed_at_ms INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS fts_boundaries (
    book_key TEXT PRIMARY KEY REFERENCES fts_book_status(book_key) ON DELETE CASCADE,
    continuations TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS fts_chapter_starts (
    book_key TEXT NOT NULL REFERENCES fts_book_status(book_key) ON DELETE CASCADE,
    section_index INTEGER NOT NULL,
    first_row INTEGER NOT NULL,
    PRIMARY KEY(book_key,section_index)
  ) WITHOUT ROWID
  ''',
  '''
  CREATE VIRTUAL TABLE IF NOT EXISTS fts_passages USING fts5(
    entity_type   UNINDEXED,
    entity_key    UNINDEXED,
    book_key      UNINDEXED,
    title_raw     UNINDEXED,
    chapter_raw   UNINDEXED,
    locator       UNINDEXED,
    body_raw      UNINDEXED,
    section_index UNINDEXED,
    section_total UNINDEXED,
    search_title,
    search_body,
    tokenize='unicode61 remove_diacritics 2'
  )
  ''',
  // Only derived data. A range lets us replace one source without walking
  // every UNINDEXED book_key in the FTS virtual table.
  '''
  CREATE TABLE IF NOT EXISTS fts_sources (
    kind TEXT NOT NULL, id TEXT NOT NULL,
    first_row INTEGER, last_row INTEGER,
    format TEXT, md5 TEXT, ocr_id TEXT, revision TEXT,
    limited INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(kind,id)
  )
  ''',
  // A book metadata or progress write uses INSERT OR REPLACE. A foreign key
  // with ON DELETE CASCADE would drop a paid recognition on every page turn.
  '''
  CREATE TABLE IF NOT EXISTS pdf_ocr_work (
    book_key TEXT PRIMARY KEY, file_sha256 TEXT NOT NULL,
    revision TEXT NOT NULL, job_json TEXT,
    text_revision TEXT NOT NULL DEFAULT ''
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS pdf_ocr_pages (
    book_key TEXT NOT NULL, file_sha256 TEXT NOT NULL, page INTEGER NOT NULL,
    revision TEXT NOT NULL, partial INTEGER NOT NULL, data_json TEXT NOT NULL,
    PRIMARY KEY (book_key, file_sha256, page)
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS pdf_review_pages (
    book_key TEXT NOT NULL, file_sha256 TEXT NOT NULL, page INTEGER NOT NULL,
    revision TEXT NOT NULL, source TEXT NOT NULL, data_json TEXT NOT NULL,
    dirty INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT 'draft',
    PRIMARY KEY (book_key, file_sha256, page)
  )
  ''',
  // Drafts belong to an edition, including when a replacement races a
  // save. Keep them separate until the book is permanently removed.
  '''
  CREATE TRIGGER IF NOT EXISTS pdf_review_purge AFTER DELETE ON books
  BEGIN
    DELETE FROM pdf_review_pages WHERE book_key=OLD.book_key;
  END
  ''',
  for (final event in ['INSERT', 'UPDATE'])
    '''
    CREATE TRIGGER IF NOT EXISTS pdf_ocr_edition_$event AFTER $event ON books
    WHEN NEW.is_deleted=0 AND NEW.file_sha256 IS NOT NULL AND EXISTS (
      SELECT 1 FROM pdf_ocr_work WHERE book_key=NEW.book_key AND
        (file_sha256!=NEW.file_sha256 OR NEW.format!='pdf')
    )
    BEGIN
      DELETE FROM pdf_ocr_pages WHERE book_key=NEW.book_key;
      DELETE FROM pdf_ocr_work WHERE book_key=NEW.book_key;
    END
    ''',
  '''
  CREATE TRIGGER IF NOT EXISTS pdf_ocr_purge AFTER DELETE ON books
  BEGIN
    DELETE FROM pdf_ocr_pages WHERE book_key=OLD.book_key;
    DELETE FROM pdf_ocr_work WHERE book_key=OLD.book_key;
  END
  ''',
  '''
  CREATE TABLE IF NOT EXISTS fts_pdf_coverage (
    book_key TEXT PRIMARY KEY REFERENCES fts_book_status(book_key) ON DELETE CASCADE,
    total_pages INTEGER NOT NULL,
    gap_pages INTEGER NOT NULL,
    ranges_json TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS fts_extraction_errors (
    book_key TEXT PRIMARY KEY REFERENCES fts_book_status(book_key) ON DELETE CASCADE,
    reason TEXT NOT NULL
  )
  ''',
  '''
  CREATE TABLE IF NOT EXISTS fts_dirty (
    kind TEXT NOT NULL, id TEXT NOT NULL,
    PRIMARY KEY(kind,id)
  )
  ''',
  for (final (table, kind, key) in const [
    ('books', 'book', 'book_key'),
    ('notes', 'note', 'note_key'),
    ('ai_sessions', 'ai_session', 'session_id'),
  ])
    for (final event in ['INSERT', 'UPDATE', 'DELETE'])
      '''
      CREATE TRIGGER IF NOT EXISTS fts_${table}_$event AFTER $event ON $table
      BEGIN
        INSERT INTO fts_dirty(kind,id)
          VALUES ('$kind', ${event == 'DELETE' ? 'OLD' : 'NEW'}.$key)
          ON CONFLICT DO NOTHING;
      END
      ''',
  '''
  CREATE TABLE IF NOT EXISTS translation_cache (
    cache_key       TEXT PRIMARY KEY,
    provider        TEXT NOT NULL,
    source_lang     TEXT NOT NULL,
    target_lang     TEXT NOT NULL,
    source_text     TEXT NOT NULL,
    translated_text TEXT NOT NULL,
    created_at_ms   INTEGER NOT NULL
  )
  ''',
  'CREATE INDEX IF NOT EXISTS idx_translation_cache_created ON translation_cache(created_at_ms)',
];
