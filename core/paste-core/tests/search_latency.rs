use paste_core::*;
use std::time::{Duration, Instant};

#[test]
fn median_search_latency_in_ten_thousand_mixed_items() {
    // Keep the timed queries separate from the other fixture's bulk database writes.
    text_history();
    indexed_screenshots();
}

fn text_history() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let fragment = "季度交付记录 Project notes。";
    let long_body = fragment.repeat(5 * 1024 * 1024 / fragment.len() + 1);
    for n in 0..10_000 {
        let tag = if n % 1000 == 0 {
            "独特标记"
        } else {
            "工作笔记"
        };
        let mut text = format!("{n} Project meeting 剪贴板 {tag} mixed notes");
        if n % 500 == 0 {
            text.push_str(&long_body);
        }
        let item = RawClipboardSnapshot {
            text: Some(text),
            source_app_name: "Editor".into(),
            source_app_id: "editor".into(),
            ..Default::default()
        };
        assert!(matches!(e.ingest(item).unwrap(), IngestResult::Inserted(_)));
    }
    // SQLite's logical page count includes pages still in the WAL and all FTS tables.
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    let db_bytes: i64 = db
        .query_row(
            "SELECT page_count * page_size FROM pragma_page_count, pragma_page_size",
            [],
            |row| row.get(0),
        )
        .unwrap();
    eprintln!("10000 items including 20 × 5 MiB texts, database {db_bytes} bytes");
    assert_latency(
        &e,
        &[
            ("特标记", 10, false),
            ("独", 10, false),
            ("独特", 10, false),
            ("剪贴板", 50, true),
        ],
    );
    assert!(
        db_bytes < 24 * 1024 * 1024,
        "database grew to {db_bytes} bytes"
    );
}

fn indexed_screenshots() {
    let dir = tempfile::tempdir().unwrap();
    // Skip image decoding and Vision. Exercise the actual queue, index writes and card queries.
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute_batch(include_str!("fixtures/schema_v3.sql"))
        .unwrap();
    db.execute_batch(
        r#"
        WITH RECURSIVE images(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM images WHERE n<10000)
        INSERT INTO items(id,kind,fingerprint,preview_text,search_text,meta_json,source_app_id,
            source_app_name,byte_size,created_at,updated_at,origin_device_id)
        SELECT n,'image',randomblob(32),'1440 × 900','1440 × 900',
            '{"kind":"image","width":1440,"height":900,"format":"png"}',
            'camera','Camera',100,n,unixepoch()*1000+n,'mac' FROM images;
    "#,
    )
    .unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    engine
        .update_settings(SettingsPatch {
            image_text_search: Some(true),
            ..Default::default()
        })
        .unwrap();
    let body = "季度财务总结 2026 Q4 planning. 会议记录 审批申请进度 1234567890\n".repeat(32);
    for n in 1..=10_000 {
        let job = engine.next_image_text_job().unwrap().unwrap();
        let tag = if n % 1000 == 0 { "稀缺词" } else { "" };
        assert!(
            engine
                .finish_image_text(&job, Some(&format!("{body}{n}{tag}")))
                .unwrap()
        );
    }
    assert!(engine.next_image_text_job().unwrap().is_none());
    eprintln!(
        "10000 screenshots with {} bytes of recognized text each",
        body.len()
    );
    assert_latency(
        &engine,
        &[
            ("稀", 10, false),
            ("稀缺", 10, false),
            ("稀缺词", 10, false),
            ("审批", 50, true),
            ("planning", 50, true),
            ("planing", 0, false),
            (
                "季度财务总结 2026 Q4 planning. 会议记录 审批申请进度 1234567891",
                0,
                false,
            ),
        ],
    );
}

fn assert_latency(e: &PasteEngine, cases: &[(&str, usize, bool)]) {
    let mut medians = Vec::new();
    for &(term, expected, has_next) in cases {
        let mut durations = Vec::new();
        for _ in 0..31 {
            let filter = QueryFilter {
                query: Some(term.into()),
                ..Default::default()
            };
            let start = Instant::now();
            let page = e.query_cards(filter).unwrap();
            durations.push(start.elapsed());
            assert_eq!(page.items.len(), expected);
            assert_eq!(page.next_cursor.is_some(), has_next);
        }
        durations.sort();
        let median = durations[durations.len() / 2];
        eprintln!("10000 items, {term:?}, 31 queries, median {median:?}");
        medians.push((term, median));
    }
    for (term, median) in medians {
        assert!(median < Duration::from_millis(10), "{term:?}: {median:?}");
    }
}
