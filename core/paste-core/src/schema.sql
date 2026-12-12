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
    history_removed_at INTEGER,
    custom_title TEXT,
    origin_device_id TEXT NOT NULL,
    -- NULL denotes a pending image. A failed first attempt is eligible for one retry.
    image_text_state TEXT CHECK(image_text_state IN ('retry','indexed','empty','failed')),
    image_generation INTEGER NOT NULL DEFAULT 0,
    image_text_retry_at INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX items_recent ON items(updated_at DESC,id DESC) WHERE deleted_at IS NULL;
CREATE INDEX items_kind_recent ON items(kind,updated_at DESC,id DESC) WHERE deleted_at IS NULL;
CREATE INDEX items_app_recent ON items(source_app_id,updated_at DESC,id DESC) WHERE deleted_at IS NULL;

CREATE TABLE config (
    id INTEGER PRIMARY KEY CHECK(id=1),
    settings TEXT NOT NULL,
    paused_until INTEGER,
    image_text_revision INTEGER NOT NULL DEFAULT 0
);
INSERT INTO config(id,settings) VALUES(1,'{}');

CREATE INDEX items_history_recent ON items(updated_at DESC,id DESC)
    WHERE deleted_at IS NULL AND history_removed_at IS NULL;

CREATE TABLE pinboards (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL CHECK(length(trim(name))>0),
    color TEXT NOT NULL,
    position INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE pinboard_items (
    pinboard_id TEXT NOT NULL REFERENCES pinboards(id) ON DELETE CASCADE,
    item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    added_at INTEGER NOT NULL,
    PRIMARY KEY(pinboard_id,item_id)
);
CREATE INDEX pinboards_order ON pinboards(position,created_at,id);
CREATE INDEX pinboard_items_order ON pinboard_items(pinboard_id,position,added_at DESC,item_id DESC);
CREATE INDEX pinboard_items_by_item ON pinboard_items(item_id);

-- The display title stays verbatim. Trigrams must use the same Unicode
-- normalization as inline searches, including lowercase expansions.
CREATE VIRTUAL TABLE items_fts USING fts5(search_text, custom_title, tokenize='trigram', content='', contentless_delete=1);
CREATE TRIGGER items_insert AFTER INSERT ON items WHEN new.deleted_at IS NULL BEGIN
    INSERT INTO items_fts(rowid,search_text,custom_title)
        VALUES(new.seq,new.search_text,paste_normalize(new.custom_title));
END;
CREATE TRIGGER items_update AFTER UPDATE OF search_text,custom_title,deleted_at ON items BEGIN
    DELETE FROM items_fts WHERE rowid=old.seq;
    INSERT INTO items_fts(rowid,search_text,custom_title)
        SELECT new.seq,new.search_text,paste_normalize(new.custom_title) WHERE new.deleted_at IS NULL;
END;
CREATE TRIGGER items_delete AFTER DELETE ON items WHEN old.deleted_at IS NULL BEGIN
    DELETE FROM items_fts WHERE rowid=old.seq;
END;

CREATE INDEX image_text_pending ON items(updated_at DESC, id DESC)
    WHERE kind='image' AND deleted_at IS NULL AND image_text_state IS NULL;
CREATE INDEX image_text_retries ON items(image_text_retry_at, updated_at DESC, id DESC)
    WHERE kind='image' AND deleted_at IS NULL AND image_text_state='retry';

-- Contentless terms for exact substring search. The application versions the token format.
CREATE VIRTUAL TABLE image_text_fts USING fts5(terms, tokenize='ascii', content='', contentless_delete=1);
CREATE TRIGGER image_text_delete AFTER UPDATE OF deleted_at ON items
WHEN new.kind='image' AND old.deleted_at IS NULL AND new.deleted_at IS NOT NULL BEGIN
    DELETE FROM image_text_fts WHERE rowid=old.seq AND old.image_text_state='indexed';
    UPDATE items SET image_generation=image_generation+1, image_text_state=NULL,
        image_text_retry_at=0 WHERE seq=new.seq;
END;
CREATE TRIGGER image_text_purge AFTER DELETE ON items WHEN old.image_text_state='indexed' BEGIN
    DELETE FROM image_text_fts WHERE rowid=old.seq;
END;
