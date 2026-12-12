use paste_core::*;
use std::io::Cursor;

fn image(width: u32) -> RawClipboardSnapshot {
    let mut data = Cursor::new(Vec::new());
    image::RgbaImage::new(width, 32)
        .write_to(&mut data, image::ImageFormat::Png)
        .unwrap();
    RawClipboardSnapshot {
        image: Some(data.into_inner()),
        source_app_id: "camera".into(),
        ..Default::default()
    }
}

fn enable(engine: &PasteEngine, enabled: bool) {
    engine
        .update_settings(SettingsPatch {
            image_text_search: Some(enabled),
            ..Default::default()
        })
        .unwrap();
}

#[test]
fn recognition_failure_defers_one_retry_and_never_blocks_fresh_images() {
    let dir = tempfile::tempdir().unwrap();
    let open = || PasteEngine::open(dir.path(), "mac", None).unwrap();
    let engine = open();
    enable(&engine, true);
    engine.ingest(image(12)).unwrap();
    engine.ingest(image(24)).unwrap();
    let first = engine.next_image_text_job().unwrap().unwrap();
    engine.finish_image_text(&first, None).unwrap();
    drop(engine);
    let engine = open();
    let next = engine.next_image_text_job().unwrap().unwrap();
    assert_ne!(next.id, first.id);
    assert!(engine.finish_image_text(&next, Some("fresh")).unwrap());
    assert!(engine.next_image_text_job().unwrap().is_none());
    // Move the persisted deadline into the past without sleeping in a wall-clock test.
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    assert_eq!(
        db.execute(
            "UPDATE items SET image_text_retry_at=1 WHERE id=? AND image_text_retry_at>0",
            [&first.id]
        )
        .unwrap(),
        1
    );
    engine.ingest(image(36)).unwrap();
    let fresh = engine.next_image_text_job().unwrap().unwrap();
    assert_ne!(fresh.id, first.id);
    engine.finish_image_text(&fresh, Some("")).unwrap();
    let retry = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(retry.id, first.id);
    assert!(retry.retry);
    engine.finish_image_text(&retry, None).unwrap();
    // Even after another retry window elapses the second failure must be terminal.
    assert_eq!(
        db.execute(
            "UPDATE items SET image_text_retry_at=1 WHERE id=? AND image_text_state='retry'",
            [&retry.id]
        )
        .unwrap(),
        0
    );
    assert!(engine.next_image_text_job().unwrap().is_none());
    assert_eq!(find(&engine, "24 × 32").len(), 1);
}

#[test]
fn pausing_defers_backfill_and_rejects_writes_without_spending_an_attempt() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    enable(&engine, true);
    engine.ingest(image(32)).unwrap();
    let job = engine.next_image_text_job().unwrap().unwrap();
    engine.set_capture_paused(Some(i64::MAX)).unwrap();
    assert!(engine.next_image_text_job().unwrap().is_none());
    assert!(!engine.finish_image_text(&job, Some("paused")).unwrap());
    engine.set_capture_paused(None).unwrap();
    let resumed = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(job.id, resumed.id);
    assert!(!resumed.retry);
    assert!(find(&engine, "paused").is_empty());
}

fn find(engine: &PasteEngine, term: &str) -> Vec<CardSummary> {
    engine
        .query_cards(QueryFilter {
            query: Some(term.into()),
            kinds: vec![ItemKind::Image],
            source_app_ids: vec!["camera".into()],
            ..Default::default()
        })
        .unwrap()
        .items
}

#[test]
fn monitor_observes_only_committed_search_changes_across_handles() {
    let dir = tempfile::tempdir().unwrap();
    let reader = PasteEngine::open(dir.path(), "reader", None).unwrap();
    let writer = PasteEngine::open(dir.path(), "writer", None).unwrap();
    let revision = || reader.monitor_state().unwrap().image_text_revision;
    let start = revision();
    enable(&writer, true);
    assert!(reader.monitor_state().unwrap().settings.image_text_search);
    for text in [None, Some(""), Some("find me")] {
        writer
            .ingest(image(12 + text.map_or(0, |s| s.len() as u32 + 1)))
            .unwrap();
        let job = writer.next_image_text_job().unwrap().unwrap();
        writer.finish_image_text(&job, text).unwrap();
        assert!(!writer.finish_image_text(&job, Some("duplicate")).unwrap());
        assert_eq!(revision(), start + i64::from(text == Some("find me")));
    }
    enable(&writer, false);
    enable(&writer, true);
    assert_eq!(revision(), start + 2);
    assert!(find(&reader, "find me").is_empty());
    assert!(!reader.next_image_text_job().unwrap().unwrap().retry);
}

#[test]
fn successful_paste_makes_an_unswept_old_image_eligible_again() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    enable(&engine, true);
    let IngestResult::Inserted(card) = engine.ingest(image(32)).unwrap() else {
        panic!()
    };
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute("UPDATE items SET updated_at=1", []).unwrap();
    assert!(engine.next_image_text_job().unwrap().is_none());
    engine.record_item_pasted(&card.id).unwrap();
    let job = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(job.id, card.id);
    assert!(engine.finish_image_text(&job, Some("restored")).unwrap());
    assert_eq!(find(&engine, "restored")[0].id, card.id);
}

#[test]
fn image_index_preserves_exact_substrings_without_a_plaintext_copy_in_cards() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    enable(&engine, true);
    engine.ingest(image(64)).unwrap();
    let job = engine.next_image_text_job().unwrap().unwrap();
    engine
        .finish_image_text(&job, Some("报告 A-17.0 预算✅ \"BY\"\n重试 这 是 结果"))
        .unwrap();
    for term in [
        "报",
        "报告",
        "预算✅",
        "✅",
        "a-",
        "A-17.0",
        "\"by\"",
        "试 这",
        "是 结",
        "64 × 32",
    ] {
        assert_eq!(find(&engine, term).len(), 1, "{term:?}");
    }
    for term in ["这是", "a 17", "报告✅", "by 重试", "OR", "17x0"] {
        assert!(find(&engine, term).is_empty(), "{term:?}");
    }
    let search: String = db
        .query_row("SELECT search_text FROM items", [], |r| r.get(0))
        .unwrap();
    assert_eq!(search, "64 × 32");
    engine.delete_item(&job.id).unwrap();
    engine.ingest(image(64)).unwrap();
    assert!(find(&engine, "预算").is_empty());
    let next = engine.next_image_text_job().unwrap().unwrap();
    engine.finish_image_text(&next, Some("更新")).unwrap();
    engine.clear_history().unwrap();
    engine.ingest(image(64)).unwrap();
    assert!(find(&engine, "更新").is_empty());
}

#[test]
fn image_matches_span_old_and_recent_rows_in_recency_order_with_filters() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    enable(&engine, true);
    engine.ingest(image(12)).unwrap();
    let old = engine.next_image_text_job().unwrap().unwrap();
    engine.finish_image_text(&old, Some("审批计划")).unwrap();
    for n in 0..300 {
        engine
            .ingest(RawClipboardSnapshot {
                text: Some(format!("other-{n}")),
                ..Default::default()
            })
            .unwrap();
    }
    engine.ingest(image(24)).unwrap();
    let new = engine.next_image_text_job().unwrap().unwrap();
    engine.finish_image_text(&new, Some("审批计划")).unwrap();
    for term in ["审", "审批", "审批计划"] {
        let mut filter = QueryFilter {
            query: Some(term.into()),
            limit: 1,
            ..Default::default()
        };
        let first = engine.query_cards(filter.clone()).unwrap();
        assert_eq!(first.items[0].id, new.id);
        filter.cursor = Some(first.next_cursor.unwrap());
        let last = engine.query_cards(filter).unwrap();
        assert_eq!(last.items[0].id, old.id);
        assert!(last.next_cursor.is_none());
    }
    engine.record_item_pasted(&old.id).unwrap();
    assert_eq!(find(&engine, "审批")[0].id, old.id);
    for filter in [
        QueryFilter {
            kinds: vec![ItemKind::Text],
            ..Default::default()
        },
        QueryFilter {
            source_app_ids: vec!["other".into()],
            ..Default::default()
        },
    ] {
        assert!(
            engine
                .query_cards(QueryFilter {
                    query: Some("审批".into()),
                    ..filter
                })
                .unwrap()
                .items
                .is_empty()
        );
    }
}

#[test]
fn image_text_resumes_newest_first_and_preserves_original_and_order() {
    let dir = tempfile::tempdir().unwrap();
    let open = || PasteEngine::open(dir.path(), "mac", None).unwrap();
    let engine = open();
    engine.ingest(image(16)).unwrap();
    assert!(!engine.get_settings().unwrap().image_text_search);
    assert!(engine.next_image_text_job().unwrap().is_none());
    enable(&engine, true);
    let interrupted = engine.next_image_text_job().unwrap().unwrap();
    drop(engine);
    let engine = open();
    let IngestResult::Inserted(card) = engine.ingest(image(512)).unwrap() else {
        panic!()
    };
    let job = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(job.id, card.id);
    let original = engine.load_item_detail(&card.id).unwrap();
    assert!(
        engine
            .finish_image_text(&job, Some("  截图 Quarterly REPORT  "))
            .unwrap()
    );
    for term in ["图", "截图", "quarterly", "512 × 32"] {
        assert_eq!(find(&engine, term), std::slice::from_ref(&card));
    }
    assert_eq!(engine.load_item_detail(&card.id).unwrap(), original);
    std::fs::remove_file(card.thumbnail_path.as_ref().unwrap()).unwrap();
    for _ in 0..2 {
        assert!(matches!(
            engine.ingest(image(512)).unwrap(),
            IngestResult::Bumped(_)
        ));
        assert_eq!(find(&engine, "quarterly")[0].id, card.id);
        assert!(card.thumbnail_path.as_ref().unwrap().is_file());
    }
    let next = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(next.id, interrupted.id);
    assert!(!engine.finish_image_text(&next, Some("")).unwrap());
    assert!(engine.next_image_text_job().unwrap().is_none());
    enable(&engine, false);
    assert!(find(&engine, "截图").is_empty());
    assert!(find(&engine, "quarterly").is_empty());
    assert_eq!(find(&engine, "512 × 32")[0].id, card.id);
    assert_eq!(engine.load_item_detail(&card.id).unwrap(), original);
}

#[test]
fn stale_results_cannot_cross_revocation_revival_or_clear_on_another_handle() {
    let dir = tempfile::tempdir().unwrap();
    let reader = PasteEngine::open(dir.path(), "reader", None).unwrap();
    let writer = PasteEngine::open(dir.path(), "writer", None).unwrap();
    enable(&writer, true);
    writer.ingest(image(12)).unwrap();
    let pending = || reader.next_image_text_job().unwrap().unwrap();
    let stale = |job: &ImageTextJob| {
        assert!(!reader.finish_image_text(job, Some("obsolete")).unwrap());
        assert!(find(&writer, "obsolete").is_empty());
    };
    let before_disable = pending();
    enable(&writer, false);
    stale(&before_disable);
    enable(&writer, true);
    stale(&before_disable);
    let before_delete = pending();
    writer.delete_item(&before_delete.id).unwrap();
    stale(&before_delete);
    writer.ingest(image(12)).unwrap();
    assert_eq!(pending().id, before_delete.id);
    stale(&before_delete);
    let before_clear = pending();
    writer.clear_history().unwrap();
    writer.ingest(image(12)).unwrap();
    stale(&before_clear);
    let first = pending();
    reader.finish_image_text(&first, None).unwrap();
    stale(&first);
    assert!(reader.next_image_text_job().unwrap().is_none());
    assert_eq!(find(&writer, "12 × 32").len(), 1);
}

#[test]
fn version_five_requeues_the_old_contentless_index_without_losing_images() {
    let dir = tempfile::tempdir().unwrap();
    let open = || PasteEngine::open(dir.path(), "mac", None).unwrap();
    let db = ocr_fixture(dir.path(), 5);
    db.execute_batch(
        "INSERT INTO image_text_fts(rowid,terms) SELECT seq,'65 78 61 6d 70 6c 65' FROM items;",
    )
    .unwrap();
    let old = ImageTextJob {
        id: "shot".into(),
        blob_hash: "1".repeat(64),
        item_generation: 0,
        clear_generation: 0,
        settings_generation: 0,
        retry: false,
    };
    let engine = open();
    assert!(engine.get_settings().unwrap().image_text_search);
    let pending = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(pending.id, old.id);
    assert_eq!(pending.blob_hash, old.blob_hash);
    assert!(!engine.finish_image_text(&old, Some("stale")).unwrap());
    assert!(
        engine
            .finish_image_text(&pending, Some("example 例子"))
            .unwrap()
    );
    drop(engine);
    let engine = open();
    assert_eq!(find(&engine, "example")[0].id, old.id);
    assert_eq!(find(&engine, "例子")[0].id, old.id);
    assert!(engine.next_image_text_job().unwrap().is_none());
}

#[test]
fn version_four_keeps_indexed_images_searchable_across_the_fts_window() {
    let dir = tempfile::tempdir().unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute_batch(include_str!("fixtures/schema_v3.sql"))
        .unwrap();
    db.execute_batch(include_str!("../src/schema_v4.sql"))
        .unwrap();
    db.execute_batch(
        r#"
        UPDATE config SET settings='{"image_text_search":true}';
        WITH RECURSIVE images(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM images WHERE n<300)
        INSERT INTO items(id,kind,fingerprint,preview_text,search_text,meta_json,source_app_id,
            source_app_name,byte_size,created_at,updated_at,origin_device_id,image_text_state)
        SELECT n,'image',randomblob(32),'10 × 10','10 × 10'||char(10)||'预算 report '||n,
            '{"kind":"image","width":10,"height":10,"format":"png"}',
            'camera','Camera',100,n,n,'mac','indexed' FROM images;
    "#,
    )
    .unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let mut filter = QueryFilter {
        query: Some("预算".into()),
        limit: 47,
        ..Default::default()
    };
    let mut ids = Vec::new();
    loop {
        let page = engine.query_cards(filter.clone()).unwrap();
        ids.extend(page.items.into_iter().map(|card| card.id));
        let Some(next) = page.next_cursor else { break };
        filter.cursor = Some(next);
    }
    assert_eq!(
        ids,
        (1..=300).rev().map(|n| n.to_string()).collect::<Vec<_>>()
    );
    engine.record_item_pasted("1").unwrap();
    assert_eq!(find(&engine, "report")[0].id, "1");
    assert!(engine.next_image_text_job().unwrap().is_none());
    enable(&engine, false);
    assert!(find(&engine, "预算").is_empty());
    assert!(find(&engine, "report").is_empty());
    assert_eq!(find(&engine, "10 × 10").len(), 50);
}

#[test]
fn version_three_only_backfills_live_retained_images() {
    let dir = tempfile::tempdir().unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute_batch(include_str!("fixtures/schema_v3.sql"))
        .unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    for (id, stamp, deleted) in [
        ("live", now, None),
        ("old", now - 365 * 86_400_000, None),
        ("deleted", now, Some(now)),
    ] {
        db.execute("INSERT INTO items(id,kind,fingerprint,preview_text,search_text,meta_json,
            payload_blob_hash,source_app_id,source_app_name,byte_size,created_at,updated_at,deleted_at,origin_device_id)
            VALUES (?1,'image',randomblob(32),'10 × 10','10 × 10',
            '{\"kind\":\"image\",\"width\":10,\"height\":10,\"format\":\"png\"}',
            ?2, 'camera','Camera',100,?3,?3,?4,'mac')", rusqlite::params![id, "1".repeat(64), stamp, deleted]).unwrap();
    }
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    assert!(!engine.get_settings().unwrap().image_text_search);
    assert!(engine.next_image_text_job().unwrap().is_none());
    enable(&engine, true);
    let job = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(job.id, "live");
    let long_text = format!("\0HELLO {}beyondlimit", "汉".repeat(12_000));
    assert!(engine.finish_image_text(&job, Some(&long_text)).unwrap());
    assert_eq!(find(&engine, "hello")[0].id, "live");
    assert!(find(&engine, "beyondlimit").is_empty());
    assert!(engine.next_image_text_job().unwrap().is_none());
    assert!(matches!(
        engine.load_item_detail("deleted"),
        Err(PasteError::NotFound)
    ));
    engine
        .update_settings(SettingsPatch {
            retention_policy: Some(RetentionPolicy::Forever),
            ..Default::default()
        })
        .unwrap();
    let old = engine.next_image_text_job().unwrap().unwrap();
    assert_eq!(old.id, "old");
    engine
        .update_settings(SettingsPatch {
            retention_policy: Some(RetentionPolicy::Days30),
            ..Default::default()
        })
        .unwrap();
    assert!(!engine.finish_image_text(&old, Some("expired")).unwrap());
    assert!(find(&engine, "expired").is_empty());
}

#[test]
fn disabling_while_another_connection_commits_always_removes_matches() {
    let dir = tempfile::tempdir().unwrap();
    let reader = PasteEngine::open(dir.path(), "reader", None).unwrap();
    let writer = PasteEngine::open(dir.path(), "writer", None).unwrap();
    reader.ingest(image(64)).unwrap();
    for _ in 0..8 {
        enable(&reader, true);
        let job = reader.next_image_text_job().unwrap().unwrap();
        let start = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                start.wait();
                writer.finish_image_text(&job, Some("竞态 racing")).unwrap()
            });
            start.wait();
            enable(&reader, false);
        });
        assert!(find(&writer, "竞").is_empty());
        assert!(find(&writer, "racing").is_empty());
    }
}

fn ocr_fixture(dir: &std::path::Path, version: i64) -> rusqlite::Connection {
    let db = rusqlite::Connection::open(dir.join("paste.sqlite3")).unwrap();
    db.execute_batch(include_str!("fixtures/schema_v3.sql"))
        .unwrap();
    db.execute_batch(include_str!("../src/schema_v4.sql"))
        .unwrap();
    db.execute_batch(include_str!("../src/schema_v5.sql"))
        .unwrap();
    db.execute_batch(r#"UPDATE config SET settings='{"image_text_search":true}', image_text_revision=42;
        INSERT INTO items(id,kind,fingerprint,preview_text,search_text,meta_json,payload_blob_hash,source_app_id,source_app_name,byte_size,created_at,updated_at,origin_device_id,image_text_state)
        VALUES('shot','image',randomblob(32),'129 × 32','129 × 32','{"kind":"image","width":129,"height":32,"format":"png"}',
        replace(hex(zeroblob(32)),'0','1'),'camera','Camera',100,1,unixepoch()*1000,'mac','indexed');"#).unwrap();
    db.pragma_update(None, "user_version", version).unwrap();
    db
}

#[test]
fn version_six_preserves_ocr_terms_and_revision() {
    let dir = tempfile::tempdir().unwrap();
    let db = ocr_fixture(dir.path(), 6);
    // v6 encodes "a" as 62. No image data is available for re-recognition.
    db.execute_batch("INSERT INTO image_text_fts(rowid,terms) SELECT seq,'62' FROM items;")
        .unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    assert_eq!(find(&engine, "a")[0].id, "shot");
    assert_eq!(
        db.query_row("SELECT image_text_revision FROM config", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        42
    );
    assert!(engine.next_image_text_job().unwrap().is_none());
    assert!(engine.list_pinboards().unwrap().is_empty());
}

#[test]
fn pinned_ocr_survives_expiry_and_respects_clear_generation_and_filters() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "mac", None).unwrap();
    enable(&e, true);
    e.ingest(image(12)).unwrap();
    let old = e.next_image_text_job().unwrap().unwrap();
    let board = e
        .create_pinboard_with_item("资料", PinboardColor::Blue, Some(&old.id))
        .unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute("UPDATE items SET updated_at=1", []).unwrap();
    e.clear_history().unwrap();
    assert!(!e.finish_image_text(&old, Some("stale")).unwrap());
    let job = e.next_image_text_job().unwrap().unwrap();
    assert!(e.finish_image_text(&job, Some("预算 report")).unwrap());
    assert!(find(&e, "预算").is_empty());
    for scope in [QueryScope::All, QueryScope::Pinboard { id: board.id }] {
        for term in ["预算", "report"] {
            let page = e
                .query_cards(QueryFilter {
                    scope: scope.clone(),
                    query: Some(term.into()),
                    source_app_ids: vec!["camera".into()],
                    kinds: vec![ItemKind::Image],
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(page.items.len(), 1);
            assert_eq!(page.items[0].id, old.id);
            assert!(!page.items[0].in_history);
        }
    }
}

#[test]
fn incomplete_ocr_layout_rolls_back_before_marking_v7() {
    for ddl in [
        "DROP TABLE image_text_fts",
        "DROP INDEX image_text_pending",
        "DROP INDEX image_text_retries",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let db = ocr_fixture(dir.path(), 6);
        db.execute_batch(ddl).unwrap();
        assert!(PasteEngine::open(dir.path(), "mac", None).is_err());
        assert_eq!(
            db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            6
        );
        assert!(db.prepare("SELECT custom_title FROM items").is_err());
        assert_eq!(
            db.query_row("SELECT id FROM items", [], |r| r.get::<_, String>(0))
                .unwrap(),
            "shot"
        );
    }
}
