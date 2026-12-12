-- NULL denotes a pending image. A failed first attempt stays eligible for one retry.
ALTER TABLE items ADD COLUMN image_text_state TEXT
    CHECK(image_text_state IN ('retry','indexed','empty','failed'));
ALTER TABLE items ADD COLUMN image_generation INTEGER NOT NULL DEFAULT 0;
CREATE INDEX image_text_pending ON items(updated_at DESC,id DESC)
    WHERE kind='image' AND deleted_at IS NULL AND (image_text_state IS NULL OR image_text_state='retry');

-- Soft deletion allows a later copy to reuse the ID and CAS hash.
CREATE TRIGGER image_text_delete AFTER UPDATE OF deleted_at ON items
WHEN new.kind='image' AND old.deleted_at IS NULL AND new.deleted_at IS NOT NULL BEGIN
    UPDATE items SET image_generation=image_generation+1, image_text_state=NULL,
        search_text=preview_text WHERE seq=new.seq;
END;
PRAGMA user_version=4;
