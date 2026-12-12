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

INSERT INTO items_fts(rowid,search_text,custom_title)
    SELECT seq,search_text,paste_normalize(custom_title) FROM items WHERE deleted_at IS NULL;
PRAGMA user_version=5;
