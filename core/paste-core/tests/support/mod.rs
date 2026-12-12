use paste_core::PasteEngine;
use rusqlite::{Connection, functions::FunctionFlags};
use std::path::Path;

/// Skip image decoding and Vision, but exercise the live schema, OCR queue and FTS triggers.
pub fn seed_images(dir: &Path, count: i64) -> PasteEngine {
    let engine = PasteEngine::open(dir, "mac", None).unwrap();
    let db = Connection::open(dir.join("paste.sqlite3")).unwrap();
    // The insert trigger normalizes custom titles. All synthetic titles here are NULL.
    db.create_scalar_function("paste_normalize", 1, FunctionFlags::SQLITE_UTF8, |ctx| {
        ctx.get::<Option<String>>(0)
    })
    .unwrap();
    db.execute(
        r#"
        WITH RECURSIVE images(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM images WHERE n<?1)
        INSERT INTO items(id,kind,fingerprint,preview_text,search_text,meta_json,source_app_id,
            source_app_name,byte_size,created_at,updated_at,origin_device_id)
        SELECT n,'image',randomblob(32),'1440 × 900','1440 × 900',
            '{"kind":"image","width":1440,"height":900,"format":"png"}',
            'camera','Camera',100,n,unixepoch()*1000-?1+n,'mac' FROM images;
    "#,
        [count],
    )
    .unwrap();
    engine
}
