use paste_core::*;
use std::time::{Duration, Instant};

#[test]
fn median_search_latency_in_ten_thousand_mixed_items() {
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
    let mut medians = Vec::new();
    for (term, expected, has_next) in [
        ("特标记", 10, false),
        ("独", 10, false),
        ("独特", 10, false),
        ("剪贴板", 50, true),
    ] {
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
    assert!(
        db_bytes < 24 * 1024 * 1024,
        "database grew to {db_bytes} bytes"
    );
}
