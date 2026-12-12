-- v4 builds may already have indexed images and interrupted retries.
ALTER TABLE config ADD COLUMN image_text_revision INTEGER NOT NULL DEFAULT 0;
ALTER TABLE items ADD COLUMN image_text_retry_at INTEGER NOT NULL DEFAULT 0;
DROP INDEX image_text_pending;
CREATE INDEX image_text_pending ON items(updated_at DESC, id DESC)
    WHERE kind='image' AND deleted_at IS NULL AND image_text_state IS NULL;
CREATE INDEX image_text_retries ON items(image_text_retry_at, updated_at DESC, id DESC)
    WHERE kind='image' AND deleted_at IS NULL AND image_text_state='retry';

-- Contentless terms for exact substring search. The application versions the token format.
CREATE VIRTUAL TABLE image_text_fts USING fts5(terms, tokenize='ascii', content='', contentless_delete=1);
DROP TRIGGER image_text_delete;
CREATE TRIGGER image_text_delete AFTER UPDATE OF deleted_at ON items
WHEN new.kind='image' AND old.deleted_at IS NULL AND new.deleted_at IS NOT NULL BEGIN
    DELETE FROM image_text_fts WHERE rowid=old.seq AND old.image_text_state='indexed';
    UPDATE items SET image_generation=image_generation+1, image_text_state=NULL,
        image_text_retry_at=0 WHERE seq=new.seq;
END;
CREATE TRIGGER image_text_purge AFTER DELETE ON items WHEN old.image_text_state='indexed' BEGIN
    DELETE FROM image_text_fts WHERE rowid=old.seq;
END;
PRAGMA user_version=5;
