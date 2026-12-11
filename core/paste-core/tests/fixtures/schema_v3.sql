CREATE TABLE items (
    seq INTEGER PRIMARY KEY,
    id TEXT NOT NULL UNIQUE,
    kind TEXT NOT NULL CHECK (kind IN ('text','image','files','link','color')),
    fingerprint BLOB NOT NULL UNIQUE CHECK(length(fingerprint)=32),
    preview_text TEXT NOT NULL CHECK(length(preview_text)<=512),
    search_text TEXT NOT NULL,
    meta_json TEXT NOT NULL,
    inline_text TEXT,
    payload_blob_hash TEXT,
    rich_payload_blob_hash TEXT,
    thumb_blob_hash TEXT,
    source_app_id TEXT NOT NULL,
    source_app_name TEXT NOT NULL,
    byte_size INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    deleted_at INTEGER,
    origin_device_id TEXT NOT NULL
);

CREATE INDEX items_recent ON items(updated_at DESC,id DESC) WHERE deleted_at IS NULL;
CREATE INDEX items_kind_recent ON items(kind,updated_at DESC,id DESC) WHERE deleted_at IS NULL;
CREATE INDEX items_app_recent ON items(source_app_id,updated_at DESC,id DESC) WHERE deleted_at IS NULL;

CREATE VIRTUAL TABLE items_fts USING fts5(search_text, tokenize='trigram', content='', contentless_delete=1);
CREATE TRIGGER items_insert AFTER INSERT ON items WHEN new.deleted_at IS NULL BEGIN
    INSERT INTO items_fts(rowid,search_text) VALUES(new.seq,new.search_text);
END;
CREATE TRIGGER items_update AFTER UPDATE OF search_text,deleted_at ON items BEGIN
    DELETE FROM items_fts WHERE rowid=old.seq;
    INSERT INTO items_fts(rowid,search_text) SELECT new.seq,new.search_text WHERE new.deleted_at IS NULL;
END;
CREATE TRIGGER items_delete AFTER DELETE ON items WHEN old.deleted_at IS NULL BEGIN
    DELETE FROM items_fts WHERE rowid=old.seq;
END;

CREATE TABLE IF NOT EXISTS config (id INTEGER PRIMARY KEY CHECK(id=1), settings TEXT NOT NULL, paused_until INTEGER);
INSERT OR IGNORE INTO config(id,settings) VALUES(1,'{}');
PRAGMA user_version=3;
