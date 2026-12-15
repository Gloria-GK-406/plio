use paste_core::*;
use std::time::{SystemTime, UNIX_EPOCH};

fn snapshot(text: &str, app: &str) -> RawClipboardSnapshot {
    RawClipboardSnapshot {
        text: Some(text.into()),
        source_app_id: app.to_lowercase(),
        source_app_name: app.into(),
        ..Default::default()
    }
}

fn inserted(result: IngestResult) -> CardSummary {
    match result {
        IngestResult::Inserted(card) => card,
        other => panic!("expected insertion, got {other:?}"),
    }
}

#[test]
fn stack_inline_text_does_not_require_blob_storage() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "one", None).unwrap();
    let lock = dir.path().join("blobs.lock");
    if lock.exists() {
        std::fs::rename(&lock, dir.path().join("previous.lock")).unwrap();
    }
    std::fs::create_dir(lock).unwrap();
    let version = engine.monitor_state().unwrap().clear_generation;
    let capture = |text: &str| RawClipboardSnapshot {
        expected_clear_generation: Some(version),
        ..snapshot(text, "Editor")
    };
    let card = inserted(engine.ingest(capture("short")).unwrap());
    assert_eq!(card.preview_text, "short");
    assert!(engine.ingest(capture(&"x".repeat(20_000))).is_err());
}

#[test]
fn stack_snapshots_cannot_cross_a_clear_while_waiting_to_be_ingested() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "one", None).unwrap();
    let other = PasteEngine::open(dir.path(), "two", None).unwrap();
    let queued = |generation| RawClipboardSnapshot {
        expected_clear_generation: Some(generation),
        ..snapshot("before clear", "Editor")
    };
    let before = e.monitor_state().unwrap().clear_generation;
    assert_eq!(before, 0);
    other.clear_history().unwrap();
    let after = e.monitor_state().unwrap().clear_generation;
    assert_eq!(after, before + 1);
    assert_eq!(
        e.ingest(queued(before)).unwrap(),
        IngestResult::Ignored(IgnoreReason::Empty)
    );
    assert!(
        e.query_cards(QueryFilter::default())
            .unwrap()
            .items
            .is_empty()
    );
    inserted(e.ingest(queued(after)).unwrap());
    e.set_capture_paused(Some(i64::MAX)).unwrap();
    assert_eq!(
        e.ingest(queued(after)).unwrap(),
        IngestResult::Ignored(IgnoreReason::Paused)
    );
}

#[test]
fn stack_liveness_checks_include_pins_and_ignore_tombstones_and_duplicates() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let a = inserted(e.ingest(snapshot("keep", "Editor")).unwrap()).id;
    let b = inserted(e.ingest(snapshot("remove", "Editor")).unwrap()).id;
    let board = e.create_pinboard("Pinned", PinboardColor::Teal).unwrap();
    e.pin_item(&board.id, &a).unwrap();
    e.delete_item(&a).unwrap();
    e.delete_item(&b).unwrap();
    let mut ids = vec![b, a.clone(), "unknown".to_owned(), a.clone()];
    ids.extend((0..1200).map(|i| i.to_string()));
    assert!(e.live_item_ids(&[]).unwrap().is_empty());
    assert_eq!(e.live_item_ids(&ids).unwrap(), std::slice::from_ref(&a));
    e.clear_history().unwrap();
    assert_eq!(e.live_item_ids(&ids).unwrap(), std::slice::from_ref(&a));
    e.unpin_item(&board.id, &a).unwrap();
    assert!(e.live_item_ids(&ids).unwrap().is_empty());
}

#[test]
fn duplicate_changes_source_and_rank_and_deleted_content_can_return() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let first = inserted(engine.ingest(snapshot("剪贴板笔记", "Mail")).unwrap());
    inserted(engine.ingest(snapshot("another", "Editor")).unwrap());
    let IngestResult::Bumped(bump) = engine.ingest(snapshot("剪贴板笔记", "Notes")).unwrap()
    else {
        panic!("expected bump")
    };
    assert_eq!(bump.id, first.id);
    assert_eq!(bump.source_app_name, "Notes");
    let cards = engine.query_cards(QueryFilter::default()).unwrap().items;
    assert_eq!(cards.len(), 2);
    assert_eq!(cards[0].id, first.id);
    engine.delete_item(&first.id).unwrap();
    assert!(matches!(
        engine.load_item_detail(&first.id),
        Err(PasteError::NotFound)
    ));
    let revived = inserted(engine.ingest(snapshot("剪贴板笔记", "Mail")).unwrap());
    assert_eq!(revived.id, first.id);
    assert_eq!(
        engine.query_cards(QueryFilter::default()).unwrap().items[0],
        revived
    );
}

fn search(engine: &PasteEngine, text: &str) -> Vec<CardSummary> {
    engine
        .query_cards(QueryFilter {
            query: Some(text.into()),
            ..Default::default()
        })
        .unwrap()
        .items
}

#[test]
fn search_filters_sources_and_metadata_refresh() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let link = inserted(
        e.ingest(snapshot("https://example.com/notes", "中文编辑器"))
            .unwrap(),
    );
    inserted(
        e.ingest(snapshot("HTTPS example 文本", "中文编辑器"))
            .unwrap(),
    );
    inserted(e.ingest(snapshot("https://example.org", "Mail")).unwrap());
    assert_eq!(search(&e, "AMPLE").len(), 3);
    // Free-text query must NOT match source_app_name unless source_app_ids filter is explicitly set.
    for term in ["编", "文编", "文编辑", "中文编辑器"] {
        assert!(search(&e, term).is_empty());
    }
    let page = e
        .query_cards(QueryFilter {
            query: Some(" ExAmPle ".into()),
            kinds: vec![ItemKind::Link, ItemKind::Color],
            source_app_ids: vec!["中文编辑器".into()],
            ..Default::default()
        })
        .unwrap();
    assert_eq!(page.items.as_slice(), std::slice::from_ref(&link));
    let apps = e.list_source_apps().unwrap();
    assert_eq!(apps.len(), 2);
    assert_eq!(apps[0].name, "Mail");
    assert_eq!(apps[1].name, "中文编辑器");
    assert!(apps.iter().all(|s| s.count == 0));
    e.update_link_metadata(&link.id, Some("页面标题".into()), None)
        .unwrap();
    assert_eq!(search(&e, "面标题")[0].id, link.id);
    let bumped = e
        .ingest(snapshot("https://example.com/notes", "Safari"))
        .unwrap();
    assert!(matches!(bumped, IngestResult::Bumped(_)));
    assert_eq!(search(&e, "面标题").len(), 1);
    assert!(search(&e, "编辑器").is_empty());
    assert!(search(&e, "afari").is_empty());
    let safari_only = e
        .query_cards(QueryFilter {
            source_app_ids: vec!["safari".into()],
            ..Default::default()
        })
        .unwrap();
    assert_eq!(safari_only.items.len(), 1);
    assert_eq!(safari_only.items[0].id, link.id);
    e.delete_item(&link.id).unwrap();
    assert!(search(&e, "面标题").is_empty());
    assert!(
        e.list_source_apps()
            .unwrap()
            .iter()
            .all(|s| s.name != "Safari")
    );
    e.clear_history().unwrap();
    assert!(search(&e, "AMPLE").is_empty());
    assert!(e.list_source_apps().unwrap().is_empty());
}

#[test]
fn rich_and_long_text_load_losslessly_through_detail() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let body = "剪贴板".repeat(2000) + "unique-tail";
    for format in [RichFormat::Rtf, RichFormat::Html] {
        let rich = RichPayload {
            format,
            data: vec![17, 23, 42],
        };
        let card = inserted(
            e.ingest(RawClipboardSnapshot {
                rich: Some(rich.clone()),
                ..snapshot(&body, "Notes")
            })
            .unwrap(),
        );
        assert_eq!(card.kind, ItemKind::Text);
        assert_eq!(card.preview_text.chars().count(), 512);
        assert_eq!(
            e.load_item_detail(&card.id).unwrap(),
            ItemDetail::Text {
                text: body.clone(),
                rich: Some(rich)
            }
        );
    }
    assert_eq!(search(&e, "unique-tail").len(), 2);
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    let hashes: (String, String) = db
        .query_row(
            "SELECT payload_blob_hash, rich_payload_blob_hash FROM items WHERE inline_text IS NULL",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(
        std::fs::read(dir.path().join("blobs").join(&hashes.0[..2]).join(hashes.0)).unwrap(),
        body.as_bytes()
    );
}

#[test]
fn files_precede_images_and_only_paths_are_stored() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let path = dir.path().join("文稿.txt");
    std::fs::write(&path, vec![0; 65536]).unwrap();
    let card = inserted(
        e.ingest(RawClipboardSnapshot {
            files: vec![Some(path.to_str().unwrap().to_owned())],
            image: Some(vec![0]),
            ..snapshot("#abc", "Files")
        })
        .unwrap(),
    );
    assert_eq!(card.kind, ItemKind::Files);
    assert_eq!(search(&e, "文稿")[0].id, card.id);
    assert_eq!(dir.path().join("blobs").read_dir().unwrap().count(), 0);
    for exists in [true, false] {
        if !exists {
            std::fs::remove_file(&path).unwrap();
        }
        let ItemDetail::Files { files } = e.load_item_detail(&card.id).unwrap() else {
            panic!()
        };
        assert_eq!(
            files,
            [FileReference {
                image: None,
                path: Some(path.to_str().unwrap().into()),
                exists
            }]
        );
    }
}

#[cfg(unix)]
#[test]
fn files_detail_marks_only_the_symlink_loop_unavailable() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let looping = dir.path().join("loop");
    let readable = dir.path().join("document.txt");
    std::os::unix::fs::symlink(&looping, &looping).unwrap();
    std::fs::write(&readable, "document").unwrap();
    let looping = looping.to_str().unwrap().to_owned();
    let readable = readable.to_str().unwrap().to_owned();
    let card = inserted(
        engine
            .ingest(RawClipboardSnapshot {
                files: vec![Some(looping.clone()), Some(readable.clone())],
                ..Default::default()
            })
            .unwrap(),
    );

    assert_eq!(
        engine.load_item_detail(&card.id).unwrap(),
        ItemDetail::Files {
            files: vec![
                FileReference {
                    image: None,
                    path: Some(looping),
                    exists: false,
                },
                FileReference {
                    image: None,
                    path: Some(readable),
                    exists: true,
                },
            ]
        }
    );
}

#[test]
fn images_round_trip_with_bounded_thumbnail() {
    use image::GenericImageView;
    use std::io::Cursor;
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let mut png = Cursor::new(Vec::new());
    image::DynamicImage::new_rgba8(640, 320)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let snap = RawClipboardSnapshot {
        image: Some(png.into_inner()),
        ..snapshot("fallback", "Camera")
    };
    let card = inserted(e.ingest(snap.clone()).unwrap());
    assert_eq!(card.kind, ItemKind::Image);
    let ItemDetail::Image {
        path,
        width,
        height,
        format,
    } = e.load_item_detail(&card.id).unwrap()
    else {
        panic!()
    };
    assert_eq!((width, height, format.as_str()), (640, 320, "png"));
    assert_eq!(std::fs::read(path).unwrap(), *snap.image.as_ref().unwrap());
    assert_eq!(
        image::load_from_memory(&std::fs::read(card.thumbnail_path.unwrap()).unwrap())
            .unwrap()
            .dimensions(),
        (480, 240)
    );
    assert!(matches!(e.ingest(snap).unwrap(), IngestResult::Bumped(b) if b.id == card.id));
}

#[test]
fn colors_and_links_require_the_entire_value() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    for (input, hex, alpha) in [
        ("#f00", "#FF0000", 255),
        ("#f008", "#FF000088", 136),
        ("#ff0000", "#FF0000", 255),
        ("#ff000080", "#FF000080", 128),
        ("rgb(255,0,0)", "#FF0000", 255),
        ("rgba(255,0,0,.5)", "#FF000080", 128),
        ("hsl(0,100%,50%)", "#FF0000", 255),
        ("hsla(0,100%,50%,.5)", "#FF000080", 128),
    ] {
        let card = inserted(e.ingest(snapshot(input, "Notes")).unwrap());
        let ItemDetail::Color { text, color } = e.load_item_detail(&card.id).unwrap() else {
            panic!("{input}")
        };
        assert_eq!(text, input);
        assert_eq!(color.hex, hex);
        assert_eq!(color.rgba, [255, 0, 0, alpha]);
        assert_eq!(color.hsl, [0., 1., 0.5]);
    }
    for text in [
        "red",
        "#12345",
        "look #abc",
        "https://example.com\nsecond",
        "ftp://example.org",
    ] {
        assert_eq!(
            inserted(e.ingest(snapshot(text, "Notes")).unwrap()).kind,
            ItemKind::Text
        );
    }
}

#[test]
fn privacy_limits_and_pause_are_enforced_and_persisted() {
    let dir = tempfile::tempdir().unwrap();
    let open = || PasteEngine::open(dir.path(), "device", None).unwrap();
    let e = open();
    let initial = e.get_settings().unwrap();
    assert_eq!(initial.retention_policy, RetentionPolicy::Days30);
    assert_eq!(initial.max_item_bytes, 50 * 1024 * 1024);
    assert_eq!(initial.paste_mode, PasteMode::PasteToActiveApp);
    assert!(!initial.always_paste_plain_text);
    assert_eq!(initial.quick_paste_modifier, QuickPasteModifier::Command);
    assert_eq!(initial.plain_text_key, PlainTextModifier::Shift);
    assert!(initial.ignore_concealed);
    assert!(initial.ignore_transient);
    assert!(!initial.show_during_screen_sharing);
    assert!(!initial.ignored_apps_initialized);
    let patch = SettingsPatch {
        retention_policy: Some(RetentionPolicy::Days7),
        max_item_bytes: Some(9),
        ignored_apps: Some(vec!["blocked".into(), "com.apple.Passwords".into()]),
        link_previews: Some(false),
        sound_enabled: Some(true),
        paste_mode: Some(PasteMode::CopyToClipboard),
        always_paste_plain_text: Some(true),
        quick_paste_modifier: Some(QuickPasteModifier::Option),
        plain_text_key: Some(PlainTextModifier::Option),
        show_during_screen_sharing: Some(true),
        ignored_apps_initialized: Some(true),
        ..Default::default()
    };
    let settings = e.update_settings(patch).unwrap();
    assert_eq!(settings.retention_policy, RetentionPolicy::Days7);
    assert_eq!(settings.max_item_bytes, 9);
    assert!(!settings.link_previews);
    assert!(settings.sound_enabled);
    assert_eq!(settings.ignored_apps, ["blocked", "com.apple.Passwords"]);
    assert_eq!(settings.paste_mode, PasteMode::CopyToClipboard);
    assert!(settings.always_paste_plain_text);
    assert_eq!(settings.quick_paste_modifier, QuickPasteModifier::Option);
    assert_eq!(settings.plain_text_key, PlainTextModifier::Option);
    assert!(settings.show_during_screen_sharing);
    assert!(settings.ignored_apps_initialized);
    for app in ["Blocked", "com.apple.passwords"] {
        assert_eq!(
            e.ingest(snapshot("secret", app)).unwrap(),
            IngestResult::Ignored(IgnoreReason::IgnoredApp)
        );
    }
    for sensitive in [
        RawClipboardSnapshot {
            concealed: true,
            ..snapshot("secret", "ok")
        },
        RawClipboardSnapshot {
            transient: true,
            ..snapshot("secret", "ok")
        },
        RawClipboardSnapshot {
            auto_generated: true,
            ..snapshot("secret", "ok")
        },
    ] {
        assert_eq!(
            e.ingest(sensitive).unwrap(),
            IngestResult::Ignored(IgnoreReason::Sensitive)
        );
    }
    // Disabling privacy flags or removing an ignored app allows capture.
    e.update_settings(SettingsPatch {
        ignored_apps: Some(vec![]),
        ignore_concealed: Some(false),
        ignore_transient: Some(false),
        ..Default::default()
    })
    .unwrap();
    for allowed in [
        snapshot("pw1", "com.apple.Passwords"),
        RawClipboardSnapshot {
            concealed: true,
            ..snapshot("pw2", "ok")
        },
        RawClipboardSnapshot {
            transient: true,
            ..snapshot("pw3", "ok")
        },
        RawClipboardSnapshot {
            auto_generated: true,
            ..snapshot("pw4", "ok")
        },
    ] {
        assert!(matches!(
            e.ingest(allowed).unwrap(),
            IngestResult::Inserted(_)
        ));
    }
    e.clear_history().unwrap();
    // Restore expected settings for persistence assertions below.
    let settings = e
        .update_settings(SettingsPatch {
            ignored_apps: Some(vec!["blocked".into(), "com.apple.Passwords".into()]),
            ignore_concealed: Some(true),
            ignore_transient: Some(true),
            ..Default::default()
        })
        .unwrap();
    assert_eq!(
        e.ingest(snapshot("0123456789", "ok")).unwrap(),
        IngestResult::Ignored(IgnoreReason::TooLarge)
    );
    e.set_capture_paused(Some(i64::MAX)).unwrap();
    drop(e);
    let e = open();
    assert_eq!(e.get_settings().unwrap(), settings);
    assert!(e.is_capture_paused().unwrap());
    assert_eq!(
        e.ingest(snapshot("ok", "ok")).unwrap(),
        IngestResult::Ignored(IgnoreReason::Paused)
    );
    let until = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
        + 20;
    e.set_capture_paused(Some(until)).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(25));
    assert!(!e.is_capture_paused().unwrap());
    assert!(
        e.query_cards(QueryFilter::default())
            .unwrap()
            .items
            .is_empty()
    );
    inserted(e.ingest(snapshot("012345678", "ok")).unwrap());
}

#[test]
fn cursor_handles_identical_timestamps() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    for n in 0..7 {
        inserted(e.ingest(snapshot(&format!("item {n}"), "App")).unwrap());
    }
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute("UPDATE items SET updated_at=42", []).unwrap();
    let all = search(&e, "item");
    let mut seen = Vec::new();
    let mut cursor = None;
    loop {
        let page = e
            .query_cards(QueryFilter {
                query: Some("item".into()),
                cursor,
                limit: 2,
                ..Default::default()
            })
            .unwrap();
        seen.extend(page.items);
        cursor = page.next_cursor;
        if cursor.is_none() {
            break;
        }
    }
    assert_eq!(seen.len(), 7);
    assert_eq!(seen, all);
    assert!(seen.windows(2).all(|c| c[0].id > c[1].id));
}

#[test]
fn maintenance_collects_expired_deleted_and_unreferenced_blobs() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let common = RichPayload {
        format: RichFormat::Html,
        data: b"<b>shared</b>".to_vec(),
    };
    let expired = inserted(
        e.ingest(RawClipboardSnapshot {
            rich: Some(common.clone()),
            ..snapshot(&"a".repeat(17000), "App")
        })
        .unwrap(),
    );
    let deleted = inserted(e.ingest(snapshot(&"b".repeat(17000), "App")).unwrap());
    let keep = inserted(
        e.ingest(RawClipboardSnapshot {
            rich: Some(common.clone()),
            ..snapshot("keep", "App")
        })
        .unwrap(),
    );
    let blob = |bytes: &[u8]| {
        let hash = blake3::hash(bytes).to_hex().to_string();
        dir.path().join("blobs").join(&hash[..2]).join(hash)
    };
    let orphan = blob(b"orphan");
    std::fs::create_dir_all(orphan.parent().unwrap()).unwrap();
    std::fs::write(&orphan, b"orphan").unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute("UPDATE items SET updated_at=0 WHERE id=?", [&expired.id])
        .unwrap();
    e.delete_item(&deleted.id).unwrap();
    e.run_maintenance_gc().unwrap();
    assert_eq!(search(&e, ""), [keep]);
    assert!(!blob("a".repeat(17000).as_bytes()).exists());
    assert!(!blob("b".repeat(17000).as_bytes()).exists());
    assert!(!orphan.exists());
    assert!(blob(&common.data).is_file());
    assert_eq!(
        db.query_row("SELECT count(*) FROM items", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    e.clear_history().unwrap();
    assert!(!blob(&common.data).exists());
}

#[test]
fn concurrent_handles_deduplicate_and_gc_preserves_live_payload() {
    use std::sync::{Arc, Barrier};
    let dir = tempfile::tempdir().unwrap();
    let handles: Vec<_> = (0..4)
        .map(|_| PasteEngine::open(dir.path(), "device", None).unwrap())
        .collect();
    let barrier = Arc::new(Barrier::new(handles.len()));
    let body = "long concurrent 简体中文".repeat(1500);
    let results = std::thread::scope(|scope| {
        let threads: Vec<_> = handles
            .iter()
            .map(|e| {
                let barrier = barrier.clone();
                let body = &body;
                scope.spawn(move || {
                    barrier.wait();
                    let result = e.ingest(snapshot(body, "Writer")).unwrap();
                    e.run_maintenance_gc().unwrap();
                    result
                })
            })
            .collect();
        threads
            .into_iter()
            .map(|t| t.join().unwrap())
            .collect::<Vec<_>>()
    });
    assert_eq!(
        results
            .iter()
            .filter(|r| matches!(r, IngestResult::Inserted(_)))
            .count(),
        1
    );
    assert_eq!(
        results
            .iter()
            .filter(|r| matches!(r, IngestResult::Bumped(_)))
            .count(),
        3
    );
    let page = search(&handles[0], "简体中文");
    assert_eq!(page.len(), 1);
    assert_eq!(
        handles[0].load_item_detail(&page[0].id).unwrap(),
        ItemDetail::Text {
            text: body,
            rich: None
        }
    );
}

#[test]
fn callbacks_can_reenter_and_only_observe_committed_changes() {
    use std::sync::{Arc, Mutex, OnceLock, Weak};
    #[derive(Default)]
    struct Observer {
        engine: OnceLock<Weak<PasteEngine>>,
        updates: Mutex<Vec<(String, ItemUpdateCause)>>,
        history_sizes: Mutex<Vec<usize>>,
    }
    impl EngineEventListener for Observer {
        fn on_item_updated(&self, c: CardSummary, cause: ItemUpdateCause) {
            let engine = self.engine.get().unwrap().upgrade().unwrap();
            assert_eq!(search(&engine, "")[0], c);
            self.updates.lock().unwrap().push((c.id, cause));
        }
        fn on_history_changed(&self) {
            let engine = self.engine.get().unwrap().upgrade().unwrap();
            self.history_sizes
                .lock()
                .unwrap()
                .push(search(&engine, "").len());
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let observer = Arc::new(Observer::default());
    let e = Arc::new(PasteEngine::open(dir.path(), "device", Some(observer.clone())).unwrap());
    observer.engine.set(Arc::downgrade(&e)).unwrap();
    let card = inserted(e.ingest(snapshot("https://example.org", "Web")).unwrap());
    let ignored = e.ingest(RawClipboardSnapshot::default()).unwrap();
    assert_eq!(ignored, IngestResult::Ignored(IgnoreReason::Empty));
    assert!(
        e.update_link_metadata(&card.id, None, Some("../other".into()))
            .is_err()
    );
    e.update_link_metadata(&card.id, Some("更新".into()), None)
        .unwrap();
    e.record_item_pasted(&card.id).unwrap();
    e.delete_item(&card.id).unwrap();
    e.record_item_pasted(&card.id).unwrap();
    assert!(matches!(
        e.update_link_metadata(&card.id, None, None),
        Err(PasteError::NotFound)
    ));
    e.run_maintenance_gc().unwrap();
    e.clear_history().unwrap();
    assert_eq!(
        observer.updates.lock().unwrap().as_slice(),
        [
            (card.id.clone(), ItemUpdateCause::Capture),
            (card.id, ItemUpdateCause::LinkMetadata)
        ]
    );
    assert_eq!(*observer.history_sizes.lock().unwrap(), [1, 0, 0, 0]);
}

#[test]
fn yearly_retention_keeps_364_day_items_and_expires_366_day_items() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    for (age, text) in [(364, "recent"), (366, "expired")] {
        let card = inserted(engine.ingest(snapshot(text, "App")).unwrap());
        db.execute(
            "UPDATE items SET updated_at=? WHERE id=?",
            rusqlite::params![now - age * 86_400_000_i64, card.id],
        )
        .unwrap();
    }
    engine
        .update_settings(SettingsPatch {
            retention_policy: Some(RetentionPolicy::Days365),
            ..Default::default()
        })
        .unwrap();
    engine.run_maintenance_gc().unwrap();
    assert_eq!(search(&engine, "recent").len(), 1);
    assert!(search(&engine, "expired").is_empty());
}

#[test]
fn retention_policies_use_last_copy_and_preserve_referenced_favicons() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    let link = inserted(
        e.ingest(snapshot("https://example.org/a/b?x=1", "Web"))
            .unwrap(),
    );
    let rich = RichPayload {
        format: RichFormat::Html,
        data: vec![1, 3, 5],
    };
    let hash = blake3::hash(&rich.data).to_hex().to_string();
    let path = dir.path().join("blobs").join(&hash[..2]).join(&hash);
    let blob_owner = inserted(
        e.ingest(RawClipboardSnapshot {
            rich: Some(rich),
            ..snapshot("owner", "App")
        })
        .unwrap(),
    );
    e.update_link_metadata(&link.id, Some("Title".into()), Some(hash.clone()))
        .unwrap();
    e.delete_item(&blob_owner.id).unwrap();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    db.execute(
        "UPDATE items SET updated_at=? WHERE id=?",
        rusqlite::params![now - 2 * 86_400_000, link.id],
    )
    .unwrap();
    for policy in [
        RetentionPolicy::Forever,
        RetentionPolicy::Days30,
        RetentionPolicy::Days7,
    ] {
        e.update_settings(SettingsPatch {
            retention_policy: Some(policy),
            ..Default::default()
        })
        .unwrap();
        e.run_maintenance_gc().unwrap();
        assert!(path.exists());
        let ItemDetail::Link {
            url,
            domain,
            path: link_path,
            title,
            favicon_blob_hash,
        } = e.load_item_detail(&link.id).unwrap()
        else {
            panic!()
        };
        assert_eq!(
            (url.as_str(), domain.as_str(), link_path.as_str()),
            ("https://example.org/a/b?x=1", "example.org", "/a/b")
        );
        assert_eq!(title.as_deref(), Some("Title"));
        assert_eq!(favicon_blob_hash.as_deref(), Some(hash.as_str()));
    }
    e.update_settings(SettingsPatch {
        retention_policy: Some(RetentionPolicy::Hours24),
        ..Default::default()
    })
    .unwrap();
    e.run_maintenance_gc().unwrap();
    assert!(!path.exists());
    assert!(search(&e, "example").is_empty());
}

#[test]
fn custom_retention_persists_and_expires_at_the_selected_day() {
    for days in [2, 3] {
        let dir = tempfile::tempdir().unwrap();
        let open = || PasteEngine::open(dir.path(), "device", None).unwrap();
        let engine = open();
        for text in ["recent", "expired"] {
            engine.ingest(snapshot(text, "Notes")).unwrap();
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
        let cutoff = now - i64::from(days) * 86_400_000;
        db.execute(
            "UPDATE items SET updated_at = ?1 + CASE inline_text WHEN 'recent' THEN 60000 ELSE 0 END",
            [cutoff],
        )
        .unwrap();

        let policy = RetentionPolicy::CustomDays { days };
        assert_eq!(
            engine.get_settings().unwrap().retention_policy,
            RetentionPolicy::Days30
        );
        engine
            .update_settings(SettingsPatch {
                retention_policy: Some(policy),
                ..Default::default()
            })
            .unwrap();
        drop(engine);

        let reopened = open();
        assert_eq!(reopened.get_settings().unwrap().retention_policy, policy);
        reopened.run_maintenance_gc().unwrap();
        let cards = reopened.query_cards(QueryFilter::default()).unwrap().items;
        assert_eq!(cards.len(), 1);
        assert_eq!(cards[0].preview_text, "recent");
    }
}

#[test]
fn custom_retention_validates_days_and_preserves_legacy_settings_values() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    for (days, expected, stored) in [
        (1, RetentionPolicy::Hours24, "Hours24"),
        (7, RetentionPolicy::Days7, "Days7"),
        (30, RetentionPolicy::Days30, "Days30"),
        (365, RetentionPolicy::Days365, "Days365"),
    ] {
        let result = engine.update_settings(SettingsPatch {
            retention_policy: Some(RetentionPolicy::CustomDays { days }),
            ..Default::default()
        });
        assert_eq!(result.unwrap().retention_policy, expected);
        let value: String = db
            .query_row(
                "SELECT json_extract(settings, '$.retention_policy') FROM config",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(value, stored);
        assert_eq!(engine.get_settings().unwrap().retention_policy, expected);
    }
    let before = engine.get_settings().unwrap();
    for days in [0, 366] {
        let result = engine.update_settings(SettingsPatch {
            retention_policy: Some(RetentionPolicy::CustomDays { days }),
            sound_enabled: Some(true),
            ..Default::default()
        });
        assert!(matches!(result, Err(PasteError::InvalidInput(_))));
        assert_eq!(engine.get_settings().unwrap(), before);
    }
}

#[test]
fn pasting_refreshes_retention_for_live_items() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let pasted = inserted(engine.ingest(snapshot("pasted item", "Mail")).unwrap());
    let expired = inserted(engine.ingest(snapshot("expired item", "Notes")).unwrap());
    let deleted = inserted(engine.ingest(snapshot("deleted item", "Notes")).unwrap());
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute("UPDATE items SET updated_at=0", []).unwrap();
    engine.delete_item(&deleted.id).unwrap();

    engine.record_item_pasted(&pasted.id).unwrap();
    engine.record_item_pasted(&deleted.id).unwrap();
    engine.run_maintenance_gc().unwrap();

    let cards = engine.query_cards(QueryFilter::default()).unwrap().items;
    assert_eq!(cards.len(), 1);
    assert_eq!(cards[0].id, pasted.id);
    assert_eq!(cards[0].created_at, pasted.created_at);
    assert_eq!(cards[0].source_app_id, pasted.source_app_id);
    for id in [expired.id, deleted.id] {
        assert!(matches!(
            engine.load_item_detail(&id),
            Err(PasteError::NotFound)
        ));
    }
}

#[test]
fn search_treats_fts_punctuation_as_literal_text() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let c = inserted(e.ingest(snapshot("SQL \"A\" OR B* #123", "App")).unwrap());
    for term in ["\"A\"", "B* #", "#123"] {
        assert_eq!(search(&e, term)[0].id, c.id);
    }
    assert!(search(&e, "OR missing").is_empty());
}

#[test]
fn link_summary_is_bounded_and_detail_preserves_the_original_url() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let domain = "longhost.".repeat(90) + "example.com";
    let path = "/".to_owned() + &"segment/".repeat(3000);
    let url = format!("https://{domain}{path}");
    let card = inserted(e.ingest(snapshot(&url, "Browser")).unwrap());
    let CardMetadata::Link {
        domain: label,
        path: summary_path,
        ..
    } = card.metadata
    else {
        panic!()
    };
    assert!(label.chars().count() <= 512 && summary_path.chars().count() <= 512);
    let ItemDetail::Link {
        url: loaded,
        path: full_path,
        domain: full_domain,
        ..
    } = e.load_item_detail(&card.id).unwrap()
    else {
        panic!()
    };
    assert_eq!((loaded, full_path, full_domain), (url, path, domain));
}

#[test]
fn long_link_search_bounds_body_and_preserves_source_and_title() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    let mut url = String::from("https://example.org/");
    let marker = "in-bounds";
    url.push_str(&"x".repeat(32 * 1024 - 1 - url.len() - marker.len()));
    url.push_str(marker);
    url.push_str("界外部-tailmarker");
    let card = inserted(e.ingest(snapshot(&url, "初始来源")).unwrap());
    let check_index = || {
        assert_eq!(search(&e, marker)[0].id, card.id);
        assert!(search(&e, "界").is_empty());
        assert!(search(&e, "tailmarker").is_empty());
    };
    check_index();
    assert!(search(&e, "初始来源").is_empty());
    e.update_link_metadata(&card.id, Some("异步标题".into()), None)
        .unwrap();
    check_index();
    assert_eq!(search(&e, "异步标题")[0].id, card.id);
    assert!(matches!(
        e.ingest(snapshot(&url, "新来源")).unwrap(),
        IngestResult::Bumped(_)
    ));
    check_index();
    assert_eq!(search(&e, "异步标题")[0].id, card.id);
    assert!(search(&e, "新来源").is_empty());
    assert!(search(&e, "初始来源").is_empty());
    let apps = e.list_source_apps().unwrap();
    assert_eq!(apps.len(), 1);
    assert_eq!(apps[0].name, "新来源");
    assert!(
        matches!(e.load_item_detail(&card.id).unwrap(), ItemDetail::Link {url: original,..} if original == url)
    );
}

#[test]
fn title_only_hits_use_the_indexed_url_and_respect_pagination() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    e.update_settings(SettingsPatch {
        link_previews: Some(false),
        ..Default::default()
    })
    .unwrap();
    let add = |prefix: usize| {
        let url = format!("https://example.org/{}orchard", "a".repeat(prefix));
        let card = inserted(e.ingest(snapshot(&url, "browser")).unwrap());
        e.update_link_metadata(&card.id, Some("Orchard 果园".into()), None)
            .unwrap();
        card.id
    };
    let title_only = add(33 * 1024);
    let also_in_url = add(600);
    let query = |text: &str, cursor| {
        e.query_cards(QueryFilter {
            query: Some(text.into()),
            limit: 1,
            cursor,
            ..Default::default()
        })
        .unwrap()
    };
    let first = query("ORCHARD", None);
    assert_eq!(first.items[0].id, also_in_url);
    assert!(first.title_only_hit_ids.is_empty());
    let second = query("orchard", first.next_cursor);
    assert_eq!(second.title_only_hit_ids, [title_only]);
    assert_eq!(query("果园", None).title_only_hit_ids, [also_in_url]);
    assert!(
        e.query_cards(Default::default())
            .unwrap()
            .title_only_hit_ids
            .is_empty()
    );
}

#[test]
fn normalized_body_index_obeys_byte_limit_after_case_expansion() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    // Lowercase İ expands from two UTF-8 bytes to three.
    let body = "İ".repeat(16 * 1024) + "尾部标记";
    let card = inserted(e.ingest(snapshot(&body, "Editor")).unwrap());
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    let index: String = db
        .query_row(
            "SELECT search_text FROM items WHERE id=?",
            [&card.id],
            |r| r.get(0),
        )
        .unwrap();
    let indexed_body = index.as_str();
    assert!(indexed_body.len() <= 32 * 1024);
    assert!(indexed_body.len() >= 32 * 1024 - 3);
    assert!(search(&e, "尾部标记").is_empty());
    assert!(search(&e, "editor").is_empty());
    assert_eq!(
        e.load_item_detail(&card.id).unwrap(),
        ItemDetail::Text {
            text: body,
            rich: None
        }
    );
}

#[test]
fn vacuum_preserves_fts_identity_after_deletions() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let insert = |text| inserted(e.ingest(snapshot(text, "Editor")).unwrap()).id;
    let first = insert("first entry");
    let second = insert("deleted second");
    let third = insert("third entry");
    e.delete_item(&second).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute("DELETE FROM items WHERE id=?", [&first])
        .unwrap();
    db.execute_batch("VACUUM").unwrap();
    assert_eq!(search(&e, "third")[0].id, third);
    assert!(search(&e, "first").is_empty());
    assert!(search(&e, "second").is_empty());
    assert_eq!(
        e.load_item_detail(&third).unwrap(),
        ItemDetail::Text {
            text: "third entry".into(),
            rich: None
        }
    );
}

#[test]
fn corrupt_empty_and_oversized_images_have_defined_outcomes() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "test", None).unwrap();
    for (body, kind, image) in [
        ("hello", ItemKind::Text, vec![]),
        ("https://example.org", ItemKind::Link, vec![1]),
        ("#fff", ItemKind::Color, vec![2]),
    ] {
        let card = inserted(
            e.ingest(RawClipboardSnapshot {
                image: Some(image),
                ..snapshot(body, "App")
            })
            .unwrap(),
        );
        assert_eq!(card.kind, kind);
    }
    for (image, reason) in [
        (vec![], IgnoreReason::Empty),
        (vec![1], IgnoreReason::Unsupported),
    ] {
        assert_eq!(
            e.ingest(RawClipboardSnapshot {
                image: Some(image),
                ..Default::default()
            })
            .unwrap(),
            IngestResult::Ignored(reason)
        );
    }
    let mut png = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(16385, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    assert_eq!(
        e.ingest(RawClipboardSnapshot {
            image: Some(png.into_inner()),
            ..Default::default()
        })
        .unwrap(),
        IngestResult::Ignored(IgnoreReason::TooLarge)
    );
}

#[test]
fn image_bump_repairs_missing_thumbnail_and_updates_source_search() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "test", None).unwrap();
    let mut png = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(2, 3)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let mut snap = RawClipboardSnapshot {
        image: Some(png.into_inner()),
        ..snapshot("", "OldCamera")
    };
    let card = inserted(e.ingest(snap.clone()).unwrap());
    let path = card.thumbnail_path.unwrap();
    std::fs::remove_file(&path).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute(
        "UPDATE items SET thumb_blob_hash=NULL WHERE id=?",
        [&card.id],
    )
    .unwrap();
    snap.source_app_name = "NewCamera".into();
    assert!(
        matches!(e.ingest(snap).unwrap(),IngestResult::Bumped(c) if c.id == card.id && c.thumbnail_path.as_ref() == Some(&path))
    );
    assert!(path.is_file());
    assert!(search(&e, "newcamera").is_empty());
    assert!(search(&e, "oldcamera").is_empty());
    let apps = e.list_source_apps().unwrap();
    assert_eq!(apps.len(), 1);
    assert_eq!(apps[0].name, "NewCamera");
}

#[test]
fn committed_gc_changes_notify_even_when_blob_root_is_unreadable() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    #[derive(Default)]
    struct Changes(AtomicUsize);
    impl EngineEventListener for Changes {
        fn on_item_updated(&self, _: CardSummary, _: ItemUpdateCause) {}
        fn on_history_changed(&self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }
    for clear in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let changes = Arc::new(Changes::default());
        let e = PasteEngine::open(dir.path(), "device", Some(changes.clone())).unwrap();
        let card = inserted(e.ingest(snapshot("doomed", "App")).unwrap());
        if !clear {
            e.delete_item(&card.id).unwrap();
        }
        let before = changes.0.load(Ordering::SeqCst);
        std::fs::rename(dir.path().join("blobs"), dir.path().join("unavailable")).unwrap();
        let result = if clear {
            e.clear_history()
        } else {
            e.run_maintenance_gc()
        };
        assert!(result.is_err());
        assert_eq!(changes.0.load(Ordering::SeqCst), before + 1);
        let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
        assert_eq!(
            db.query_row("SELECT count(*) FROM items", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
}

#[test]
fn storage_stats_tracks_history_excludes_app_icons_and_compacts_on_clear() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();

    let baseline = e.get_storage_stats().unwrap();
    assert_eq!(baseline.item_count, 0);
    assert!(baseline.total_bytes > 0);

    // Unrelated files under the data directory (such as macOS app-icons cache) must not be counted.
    let icons_dir = dir.path().join("app-icons");
    std::fs::create_dir_all(&icons_dir).unwrap();
    std::fs::write(icons_dir.join("cached.bin"), vec![7u8; 512 * 1024]).unwrap();
    assert_eq!(e.get_storage_stats().unwrap(), baseline);

    // Ingest many inline texts to grow SQLite pages + a large image stored in blobs/.
    let mut first_id = None;
    for i in 0..80 {
        let payload = format!("item-{i:03}-{}", "x".repeat(6000));
        let card = inserted(e.ingest(snapshot(&payload, "Editor")).unwrap());
        if first_id.is_none() {
            first_id = Some(card.id);
        }
    }
    let mut png = std::io::Cursor::new(Vec::new());
    image::DynamicImage::new_rgba8(64, 64)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let image_card = inserted(
        e.ingest(RawClipboardSnapshot {
            source_app_id: "com.example.preview".into(),
            source_app_name: "Preview".into(),
            image: Some(png.into_inner()),
            ..Default::default()
        })
        .unwrap(),
    );
    assert_eq!(image_card.kind, ItemKind::Image);

    let populated = e.get_storage_stats().unwrap();
    assert_eq!(populated.item_count, 81);
    assert!(
        populated.total_bytes > baseline.total_bytes + 400_000,
        "expected populated storage ({}) to grow significantly past baseline ({})",
        populated.total_bytes,
        baseline.total_bytes
    );

    e.delete_item(first_id.as_deref().unwrap()).unwrap();
    assert_eq!(e.get_storage_stats().unwrap().item_count, 80);

    e.clear_history().unwrap();
    let cleared = e.get_storage_stats().unwrap();
    assert_eq!(cleared.item_count, 0);
    assert!(
        cleared.total_bytes < baseline.total_bytes + 128 * 1024,
        "expected clear_history to reclaim SQLite pages and blobs (cleared={}, baseline={})",
        cleared.total_bytes,
        baseline.total_bytes
    );
}

#[test]
fn pinned_content_survives_clear_and_paste_until_last_membership_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let card = inserted(engine.ingest(snapshot("payload", "Editor")).unwrap());
    let board = engine
        .create_pinboard(" Work ", PinboardColor::Blue)
        .unwrap();
    assert_eq!(board.name, "Work");
    assert!(engine.pin_item(&board.id, &card.id).unwrap());
    assert!(!engine.pin_item(&board.id, &card.id).unwrap());
    engine
        .rename_item(&card.id, Some(" 客户资料 ".into()))
        .unwrap();
    engine.clear_history().unwrap();
    engine.record_item_pasted(&card.id).unwrap();
    assert_eq!(engine.get_storage_stats().unwrap().item_count, 0);
    for term in ["客", "资料", "户资料"] {
        let page = engine
            .query_cards(QueryFilter {
                scope: QueryScope::Pinboard {
                    id: board.id.clone(),
                },
                query: Some(term.into()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(page.items.len(), 1);
        assert_eq!(page.items[0].pinboard_ids, std::slice::from_ref(&board.id));
        assert!(!page.items[0].in_history);
        assert_eq!(page.items[0].custom_title.as_deref(), Some("客户资料"));
    }
    engine.unpin_item(&board.id, &card.id).unwrap();
    assert!(matches!(
        engine.load_item_detail(&card.id),
        Err(PasteError::NotFound)
    ));
}

#[test]
fn protected_removal_checks_the_last_reference_at_commit() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let other = PasteEngine::open(dir.path(), "writer", None).unwrap();
    let card = inserted(engine.ingest(snapshot("retained", "Editor")).unwrap());
    let first = engine
        .create_pinboard("原分组", PinboardColor::Teal)
        .unwrap();
    let second = engine
        .create_pinboard("新分组", PinboardColor::Red)
        .unwrap();
    // The UI already showed a pin which could not be saved.
    assert!(engine.remove_item_reference(&card.id, None, true).is_err());
    assert_eq!(search(&engine, "retained").len(), 1);
    engine.pin_item(&first.id, &card.id).unwrap();
    engine.remove_item_reference(&card.id, None, true).unwrap();
    engine.pin_item(&second.id, &card.id).unwrap();
    other.unpin_item(&second.id, &card.id).unwrap();
    assert!(
        engine
            .remove_item_reference(&card.id, Some(&first.id), true)
            .is_err()
    );
    engine.run_maintenance_gc().unwrap();
    let page = engine
        .query_cards(QueryFilter {
            scope: QueryScope::Pinboard {
                id: first.id.clone(),
            },
            query: Some("retained".into()),
            ..Default::default()
        })
        .unwrap();
    assert_eq!(page.items.len(), 1);
    assert_eq!(page.items[0].pinboard_ids, std::slice::from_ref(&first.id));
    engine.pin_item(&second.id, &card.id).unwrap();
    engine
        .remove_item_reference(&card.id, Some(&first.id), true)
        .unwrap();
    engine
        .remove_item_reference(&card.id, Some(&second.id), false)
        .unwrap();
    assert!(matches!(
        engine.load_item_detail(&card.id),
        Err(PasteError::NotFound)
    ));
}

#[test]
fn reopening_preserves_manual_order_hidden_items_and_normalized_titles() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let a = inserted(e.ingest(snapshot("first", "Editor")).unwrap()).id;
    let b = inserted(e.ingest(snapshot("second", "Editor")).unwrap()).id;
    let order = [a, b];
    let board = e
        .create_pinboard_with_items("资料", PinboardColor::Blue, &order)
        .unwrap();
    for id in &order {
        e.rename_item(id, Some("İx".into())).unwrap();
    }
    e.delete_item(&order[0]).unwrap();
    drop(e);

    let e = PasteEngine::open(dir.path(), "mac", None).unwrap();
    assert_eq!(e.list_pinboards().unwrap()[0].item_count, 2);
    let hits = search(&e, "İx");
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].id, order[1]);
    assert_eq!(hits[0].custom_title.as_deref(), Some("İx"));
    let group = e
        .query_cards(QueryFilter {
            scope: QueryScope::Pinboard { id: board.id },
            query: Some("İx".into()),
            ..Default::default()
        })
        .unwrap();
    assert_eq!(
        group.items.into_iter().map(|c| c.id).collect::<Vec<_>>(),
        order
    );
    e.rename_item(&order[1], None).unwrap();
    assert!(search(&e, "İx").is_empty());
    e.rename_item(&order[1], Some("İstanbul".into())).unwrap();
    assert_eq!(search(&e, "İstanbul").len(), 1);
}

#[test]
fn short_title_search_uses_the_same_unicode_case_as_the_body_after_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let card = inserted(engine.ingest(snapshot("original", "Editor")).unwrap());
    let board = engine
        .create_pinboard_with_item("收藏", PinboardColor::Purple, Some(&card.id))
        .unwrap();
    engine
        .rename_item(&card.id, Some("ÉCOLE ДОМ".into()))
        .unwrap();
    engine.clear_history().unwrap();
    drop(engine);
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    for term in ["é", "Éc", "éco", "до", "дом"] {
        assert!(search(&engine, term).is_empty());
        for scope in [
            QueryScope::All,
            QueryScope::Pinboard {
                id: board.id.clone(),
            },
        ] {
            let page = engine
                .query_cards(QueryFilter {
                    scope,
                    query: Some(term.into()),
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(page.items.len(), 1, "{term}");
            assert_eq!(page.items[0].custom_title.as_deref(), Some("ÉCOLE ДОМ"));
        }
    }
    assert_eq!(
        engine.load_item_detail(&card.id).unwrap(),
        ItemDetail::Text {
            text: "original".into(),
            rich: None
        }
    );
}

#[test]
fn board_order_membership_pagination_and_reingest() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    assert!(e.create_pinboard("  ", PinboardColor::Red).is_err());
    assert!(
        e.create_pinboard(&"蓝".repeat(25), PinboardColor::Red)
            .is_err()
    );
    let a = e.create_pinboard("甲", PinboardColor::Red).unwrap();
    let b = e.create_pinboard("乙", PinboardColor::Blue).unwrap();
    let c = e.create_pinboard("丙", PinboardColor::Purple).unwrap();
    assert!(e.update_pinboard(&b.id, Some(" ".into()), None).is_err());
    let updated = e
        .update_pinboard(&b.id, Some(" 测试 ".into()), Some(PinboardColor::Pink))
        .unwrap();
    assert_eq!(
        (updated.name.as_str(), updated.color),
        ("测试", PinboardColor::Pink)
    );
    e.reorder_pinboards(vec![b.id.clone(), "absent".into(), b.id.clone()])
        .unwrap();
    let boards = e.list_pinboards().unwrap();
    assert_eq!(
        boards
            .iter()
            .map(|b| (&b.id, b.position))
            .collect::<Vec<_>>(),
        [(&b.id, 0), (&a.id, 1), (&c.id, 2)]
    );
    let first = inserted(e.ingest(snapshot("one", "Editor")).unwrap());
    let second = inserted(e.ingest(snapshot("two", "Editor")).unwrap());
    assert!(e.pin_item("absent", &first.id).is_err());
    assert!(e.pin_item(&a.id, "absent").is_err());
    for id in [&first.id, &second.id] {
        e.pin_item(&a.id, id).unwrap();
    }
    e.pin_item(&b.id, &first.id).unwrap();
    let group = |cursor| {
        e.query_cards(QueryFilter {
            scope: QueryScope::Pinboard { id: a.id.clone() },
            limit: 1,
            cursor,
            ..Default::default()
        })
        .unwrap()
    };
    assert_eq!(group(None).items[0].id, second.id);
    e.move_pinboard_item(&a.id, &second.id, u32::MAX).unwrap();
    let page = group(None);
    assert_eq!(page.items[0].id, first.id);
    assert_eq!(page.items[0].pinboard_ids, [b.id.clone(), a.id.clone()]);
    assert!(matches!(
        page.next_cursor,
        Some(CardCursor::Pinboard { .. })
    ));
    let last = group(page.next_cursor);
    assert_eq!(last.items[0].id, second.id);
    assert!(last.next_cursor.is_none());
    assert_eq!(
        e.rename_item(&first.id, Some("名".repeat(130)))
            .unwrap()
            .custom_title,
        Some("名".repeat(120))
    );
    e.delete_item(&first.id).unwrap();
    assert_eq!(
        e.query_cards(QueryFilter {
            scope: QueryScope::All,
            ..Default::default()
        })
        .unwrap()
        .items
        .len(),
        2
    );
    let IngestResult::Bumped(back) = e.ingest(snapshot("one", "Notes")).unwrap() else {
        panic!("expected bump")
    };
    assert_eq!(back.pinboard_ids, [b.id.clone(), a.id.clone()]);
    assert!(back.in_history);
    assert_eq!(back.custom_title, Some("名".repeat(120)));
    assert_eq!(
        e.query_cards(QueryFilter::default()).unwrap().items[0].id,
        first.id
    );
    assert_eq!(
        e.rename_item(&first.id, Some("  ".into()))
            .unwrap()
            .custom_title,
        None
    );
    e.clear_history().unwrap();
    e.delete_pinboard(&a.id).unwrap();
    assert!(e.load_item_detail(&first.id).is_ok());
    assert!(matches!(
        e.load_item_detail(&second.id),
        Err(PasteError::NotFound)
    ));
    assert_eq!(e.list_pinboards().unwrap()[0].item_count, 1);
    e.delete_item_permanently(&first.id).unwrap();
    assert_eq!(e.list_pinboards().unwrap()[0].item_count, 0);
    assert!(
        e.query_cards(QueryFilter {
            scope: QueryScope::All,
            ..Default::default()
        })
        .unwrap()
        .items
        .is_empty()
    );
}

#[test]
fn expiry_protects_pinned_blobs_until_the_last_membership_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    let data = "payload".repeat(25000);
    let card = inserted(e.ingest(snapshot(&data, "Mail")).unwrap());
    let b = e.create_pinboard("永久", PinboardColor::Green).unwrap();
    e.pin_item(&b.id, &card.id).unwrap();
    let hash: String = db
        .query_row(
            "SELECT payload_blob_hash FROM items WHERE id=?",
            [&card.id],
            |r| r.get(0),
        )
        .unwrap();
    let path = dir.path().join("blobs").join(&hash[..2]).join(&hash);
    db.execute("UPDATE items SET updated_at=1", []).unwrap();
    e.run_maintenance_gc().unwrap();
    assert_eq!(e.get_storage_stats().unwrap().item_count, 0);
    assert!(path.exists());
    assert_eq!(e.list_source_apps().unwrap()[0].name, "Mail");
    e.unpin_item(&b.id, &card.id).unwrap();
    e.run_maintenance_gc().unwrap();
    assert!(!path.exists());
}

#[test]
fn creating_a_board_with_a_missing_card_rolls_back() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "device", None).unwrap();
    assert!(
        e.create_pinboard_with_item("草稿", PinboardColor::Pink, Some("missing"))
            .is_err()
    );
    assert!(e.list_pinboards().unwrap().is_empty());
    let card = inserted(e.ingest(snapshot("draft", "Editor")).unwrap());
    let board = e
        .create_pinboard_with_item("草稿", PinboardColor::Pink, Some(&card.id))
        .unwrap();
    assert_eq!(board.item_count, 1);
    assert_eq!(
        e.query_cards(QueryFilter::default()).unwrap().items[0].pinboard_ids,
        [board.id]
    );
}

fn assert_tombstone_recapture_forgets_title(snap: RawClipboardSnapshot, remove_thumbnail: bool) {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "test", None).unwrap();
    let card = inserted(e.ingest(snap.clone()).unwrap());
    e.rename_item(&card.id, Some("旧收藏标题".into())).unwrap();
    assert_eq!(search(&e, "收藏标").len(), 1);
    e.delete_item_permanently(&card.id).unwrap();
    if remove_thumbnail {
        std::fs::remove_file(card.thumbnail_path.as_ref().unwrap()).unwrap();
    }
    let recaptured = inserted(e.ingest(snap).unwrap());
    assert_eq!(recaptured.id, card.id);
    assert!(recaptured.content_revision > card.content_revision);
    assert_eq!(recaptured.custom_title, None);
    assert!(search(&e, "收藏标").is_empty());
    if let Some(path) = recaptured.thumbnail_path {
        assert!(path.is_file());
    }
}

fn tombstone_image() -> RawClipboardSnapshot {
    let mut png = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(2, 3)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    RawClipboardSnapshot {
        image: Some(png.into_inner()),
        ..Default::default()
    }
}

#[test]
fn tombstone_recapture_text_forgets_title() {
    assert_tombstone_recapture_forgets_title(snapshot("正文", "Editor"), false);
}

#[test]
fn tombstone_recapture_reused_thumbnail_forgets_title() {
    assert_tombstone_recapture_forgets_title(tombstone_image(), false);
}

#[test]
fn tombstone_recapture_rebuilt_thumbnail_forgets_title() {
    assert_tombstone_recapture_forgets_title(tombstone_image(), true);
}

#[test]
fn delete_if_empty_observes_other_handle_and_preserves_pinned_only_card() {
    let dir = tempfile::tempdir().unwrap();
    let reader = PasteEngine::open(dir.path(), "reader", None).unwrap();
    let writer = PasteEngine::open(dir.path(), "writer", None).unwrap();
    let target = reader.create_pinboard("目标", PinboardColor::Pink).unwrap();
    let source = reader.create_pinboard("临时", PinboardColor::Red).unwrap();
    assert_eq!(target.item_count, 0);
    let card = inserted(writer.ingest(snapshot("原文", "Editor")).unwrap());
    writer.pin_item(&source.id, &card.id).unwrap();
    writer.delete_item(&card.id).unwrap();
    writer.pin_item(&target.id, &card.id).unwrap();
    writer.unpin_item(&source.id, &card.id).unwrap();

    let result = reader.delete_pinboard_if_empty(&target.id).unwrap();
    let expected = Pinboard {
        item_count: 1,
        ..target.clone()
    };
    assert_eq!(
        result,
        DeletePinboardResult::NotEmpty {
            board: expected.clone()
        }
    );
    assert_eq!(reader.list_pinboards().unwrap(), [expected, source.clone()]);
    assert_eq!(
        reader.load_item_detail(&card.id).unwrap(),
        ItemDetail::Text {
            text: "原文".into(),
            rich: None
        }
    );
    assert_eq!(
        reader.delete_pinboard_if_empty(&source.id).unwrap(),
        DeletePinboardResult::Deleted
    );
    assert!(matches!(
        reader.delete_pinboard_if_empty(&source.id),
        Err(PasteError::NotFound)
    ));
    reader.delete_pinboard(&target.id).unwrap();
    assert!(matches!(
        reader.load_item_detail(&card.id),
        Err(PasteError::NotFound)
    ));
}

#[test]
fn batch_pins_preserve_selection_order_existing_positions_and_gray_color() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "batch", None).unwrap();
    let ids = ["a", "b", "c", "d"]
        .map(|value| inserted(engine.ingest(snapshot(value, "Editor")).unwrap()).id);
    let a = engine
        .create_pinboard_with_items("A", PinboardColor::Gray, &ids[2..])
        .unwrap();
    let b = engine.create_pinboard("B", PinboardColor::Green).unwrap();
    let pin = || CardBatchAction::SetPinboards {
        add_to: vec![a.id.clone(), b.id.clone()],
        remove_from: vec![],
        require_retained: vec![],
    };
    let ordered = |scope| {
        engine
            .query_cards(QueryFilter {
                scope,
                ..Default::default()
            })
            .unwrap()
            .items
            .into_iter()
            .map(|c| c.id)
            .collect::<Vec<_>>()
    };
    let scope = |board: &Pinboard| QueryScope::Pinboard {
        id: board.id.clone(),
    };
    assert!(engine.apply_card_batch(&ids, pin()).unwrap());
    assert!(!engine.apply_card_batch(&ids, pin()).unwrap());
    assert_eq!(ordered(scope(&a)), ids);
    assert_eq!(ordered(scope(&b)), ids);
    let moved = [ids[2].clone(), ids[0].clone()];
    engine
        .apply_card_batch(
            &moved,
            CardBatchAction::Move {
                pinboard_id: a.id.clone(),
                to_index: 1,
            },
        )
        .unwrap();
    assert_eq!(ordered(scope(&a)), [1, 2, 0, 3].map(|i| ids[i].clone()));
    engine.record_items_pasted(&ids).unwrap();
    assert_eq!(ordered(QueryScope::History), ids);
    assert_eq!(ordered(scope(&a)), [1, 2, 0, 3].map(|i| ids[i].clone()));
    assert_eq!(
        engine.list_pinboards().unwrap()[0].color,
        PinboardColor::Gray
    );
}

#[test]
fn batch_failures_roll_back_titles_references_and_permanent_deletions() {
    let dir = tempfile::tempdir().unwrap();
    let e = PasteEngine::open(dir.path(), "batch", None).unwrap();
    let ids = ["one", "two"].map(|value| inserted(e.ingest(snapshot(value, "App")).unwrap()).id);
    let missing = ["gone".to_owned(), ids[0].clone()];
    assert!(
        e.create_pinboard_with_items("Bad", PinboardColor::Red, &missing)
            .is_err()
    );
    assert!(e.list_pinboards().unwrap().is_empty());
    let a = e.create_pinboard("A", PinboardColor::Blue).unwrap();
    let pin = |to: Vec<String>, from: Vec<String>, protected: Vec<String>| {
        CardBatchAction::SetPinboards {
            add_to: to,
            remove_from: from,
            require_retained: protected,
        }
    };
    assert!(
        e.apply_card_batch(&missing, pin(vec![a.id.clone()], vec![], vec![]))
            .is_err()
    );
    assert_eq!(e.list_pinboards().unwrap()[0].item_count, 0);
    e.apply_card_batch(&ids, pin(vec![a.id.clone()], vec![], vec![]))
        .unwrap();
    e.apply_card_batch(
        &ids,
        CardBatchAction::RemoveFromHistory {
            require_retained: ids.to_vec(),
        },
    )
    .unwrap();
    assert!(
        e.query_cards(QueryFilter::default())
            .unwrap()
            .items
            .is_empty()
    );
    assert!(
        e.apply_card_batch(&ids, pin(vec![], vec![a.id.clone()], vec![ids[0].clone()]))
            .is_err()
    );
    assert_eq!(e.list_pinboards().unwrap()[0].item_count, 2);
    let b = e.create_pinboard("B", PinboardColor::Orange).unwrap();
    e.apply_card_batch(
        &ids,
        pin(vec![b.id.clone()], vec![a.id.clone()], ids.to_vec()),
    )
    .unwrap();
    assert_eq!(e.list_pinboards().unwrap()[1].item_count, 2);
    assert!(
        e.apply_card_batch(
            &[ids[0].clone(), "gone".into()],
            CardBatchAction::DeletePermanently
        )
        .is_err()
    );
    assert_eq!(e.list_pinboards().unwrap()[1].item_count, 2);
    e.apply_card_batch(&ids, CardBatchAction::DeletePermanently)
        .unwrap();
    assert!(e.load_item_detail(&ids[0]).is_err());
    assert_eq!(e.list_pinboards().unwrap()[1].item_count, 0);
}

#[test]
fn edit_preserves_identity_and_membership_and_replaces_every_representation() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let original = "old content ".repeat(3000);
    let card = inserted(engine.ingest(snapshot(&original, "Notes")).unwrap());
    let draft = engine.load_editable(&card.id).unwrap();
    assert_eq!(
        draft.detail,
        ItemDetail::Text {
            text: original.clone(),
            rich: None
        }
    );
    let pin = engine
        .create_pinboard_with_item("Pin", PinboardColor::Teal, Some(&card.id))
        .unwrap();
    engine
        .rename_item(&card.id, Some("saved title".into()))
        .unwrap();
    let rich = RichPayload {
        format: RichFormat::Rtf,
        data: br"{\rtf1\b new}".to_vec(),
    };
    let text = format!("new content\n{}", "好".repeat(9000));
    let saved = engine
        .edit_item(&draft.version, &text, Some(&rich))
        .unwrap();
    assert_eq!(saved.id, card.id);
    assert_eq!(saved.created_at, card.created_at);
    assert_eq!(saved.updated_at, card.updated_at);
    assert_eq!(saved.custom_title.as_deref(), Some("saved title"));
    assert_eq!(saved.pinboard_ids, [pin.id]);
    assert_eq!(saved.source_app_name, "Notes");
    assert_eq!(saved.byte_size, (text.len() + rich.data.len()) as u64);
    assert_eq!(
        saved.preview_text,
        text.chars().take(512).collect::<String>()
    );
    assert_eq!(
        saved.metadata,
        CardMetadata::Text {
            characters: 9012,
            lines: 2,
            rich_format: Some(RichFormat::Rtf)
        }
    );
    assert!(search(&engine, "old content").is_empty());
    assert_eq!(search(&engine, "new content"), std::slice::from_ref(&saved));
    assert_eq!(search(&engine, "saved title"), std::slice::from_ref(&saved));
    engine.run_maintenance_gc().unwrap();
    drop(engine);
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let draft = engine.load_editable(&card.id).unwrap();
    assert_eq!(
        draft.detail,
        ItemDetail::Text {
            text: text.clone(),
            rich: Some(rich.clone())
        }
    );
    assert_eq!(engine.get_storage_stats().unwrap().item_count, 1);
    let plain = engine.edit_item(&draft.version, &text, None).unwrap();
    assert_eq!(plain.updated_at, card.updated_at);
    assert_eq!(
        engine.load_item_detail(&card.id).unwrap(),
        ItemDetail::Text {
            text: text.clone(),
            rich: None
        }
    );
    assert!(
        matches!(engine.ingest(snapshot(&text, "Notes")).unwrap(), IngestResult::Bumped(c) if c.id == card.id)
    );
    assert_ne!(
        inserted(engine.ingest(snapshot(&original, "Notes")).unwrap()).id,
        card.id
    );
}

#[test]
fn edit_rejects_stale_drafts_even_after_aba_revival_and_pinned_clear() {
    let dir = tempfile::tempdir().unwrap();
    let a = PasteEngine::open(dir.path(), "a", None).unwrap();
    let b = PasteEngine::open(dir.path(), "b", None).unwrap();
    let card = inserted(a.ingest(snapshot("first", "Notes")).unwrap());
    let load = || a.load_editable(&card.id).unwrap().version;
    let stale = load();
    b.edit_item(&stale, "other", None).unwrap();
    b.edit_item(&load(), "first", None).unwrap();
    let conflict = |v: &ContentVersion| {
        assert!(matches!(
            a.edit_item(v, "late", None),
            Err(PasteError::EditConflict)
        ))
    };
    conflict(&stale);
    let before_delete = load();
    b.delete_item_permanently(&card.id).unwrap();
    assert!(a.edit_item(&before_delete, "late", None).is_err());
    assert_eq!(
        inserted(b.ingest(snapshot("first", "Notes")).unwrap()).id,
        card.id
    );
    conflict(&before_delete);
    b.create_pinboard_with_item("保留", PinboardColor::Red, Some(&card.id))
        .unwrap();
    let before_clear = load();
    b.clear_history().unwrap();
    conflict(&before_clear);
    assert_eq!(
        a.load_item_detail(&card.id).unwrap(),
        ItemDetail::Text {
            text: "first".into(),
            rich: None
        }
    );
    assert!(!a.edit_item(&load(), "new", None).unwrap().in_history);
    assert!(a.query_cards(Default::default()).unwrap().items.is_empty());
}

#[test]
fn edit_rejects_empty_oversize_unsupported_and_conflicting_content_without_writes() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let add = |s| inserted(engine.ingest(snapshot(s, "Notes")).unwrap());
    let color = add("#aabbcc");
    assert!(engine.load_editable(&color.id).is_err());
    let card = add("alpha");
    let dup = add("other");
    let draft = engine.load_editable(&card.id).unwrap();
    let edit = |s: &str| engine.edit_item(&draft.version, s, None);
    assert!(matches!(edit("other"), Err(PasteError::DuplicateContent)));
    assert!(edit("alpha").is_err());
    assert!(edit(" \n\t ").is_err());
    let mut fake = draft.version.clone();
    fake.id = color.id.clone();
    assert!(engine.edit_item(&fake, "bad", None).is_err());
    engine
        .update_settings(SettingsPatch {
            max_item_bytes: Some(5),
            ..Default::default()
        })
        .unwrap();
    assert!(matches!(edit("123456"), Err(PasteError::ContentTooLarge)));
    assert!(matches!(
        engine.edit_item(
            &draft.version,
            "12345",
            Some(&RichPayload {
                format: RichFormat::Rtf,
                data: vec![1]
            })
        ),
        Err(PasteError::ContentTooLarge)
    ));
    assert_eq!(engine.load_editable(&card.id).unwrap(), draft);
    assert_eq!(
        engine.query_cards(Default::default()).unwrap().items,
        [dup.clone(), card.clone(), color]
    );
    engine.delete_item(&dup.id).unwrap();
    assert_eq!(edit("other").unwrap().id, card.id);
}

#[test]
fn edit_link_is_strict_and_drops_stale_metadata_and_search_terms() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    engine
        .update_settings(SettingsPatch {
            link_previews: Some(false),
            ..Default::default()
        })
        .unwrap();
    let card = inserted(
        engine
            .ingest(snapshot("https://old.example/a", "Safari"))
            .unwrap(),
    );
    let draft = engine.load_editable(&card.id).unwrap();
    engine
        .update_link_metadata(&card.id, Some("legacy".into()), None)
        .unwrap();
    for invalid in [
        "file:///tmp/foo",
        "paste",
        "https://",
        "https:///a",
        "https://a b",
        "https://abc:65536",
        "http://a\nb",
    ] {
        assert!(
            engine.edit_item(&draft.version, invalid, None).is_err(),
            "{invalid}"
        );
    }
    let new = "https://new.example/b?q=a#c";
    let rich = RichPayload {
        format: RichFormat::Rtf,
        data: vec![1],
    };
    assert!(engine.edit_item(&draft.version, new, Some(&rich)).is_err());
    assert_eq!(search(&engine, "legacy").len(), 1);
    let edited = engine
        .edit_item(&draft.version, &format!(" {new} "), None)
        .unwrap();
    assert_eq!(edited.preview_text, new);
    assert_eq!(edited.updated_at, card.updated_at);
    assert_eq!(
        engine.load_item_detail(&card.id).unwrap(),
        ItemDetail::Link {
            url: new.into(),
            domain: "new.example".into(),
            path: "/b".into(),
            title: None,
            favicon_blob_hash: None
        }
    );
    assert!(search(&engine, "legacy").is_empty());
    assert!(search(&engine, "old.example").is_empty());
    assert_eq!(search(&engine, "new.example"), [edited]);
}

#[test]
fn edit_loads_the_original_image_but_excludes_file_references() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let image = inserted(engine.ingest(tombstone_image()).unwrap());
    let file = inserted(
        engine
            .ingest(RawClipboardSnapshot {
                files: vec![Some("/tmp/image.png".into())],
                ..tombstone_image()
            })
            .unwrap(),
    );
    assert!(engine.load_editable(&file.id).is_err());
    let draft = engine.load_editable(&image.id).unwrap();
    assert_eq!(draft.detail, engine.load_item_detail(&image.id).unwrap());
    assert!(engine.edit_item(&draft.version, "text", None).is_err());
}

fn corner_image() -> RawClipboardSnapshot {
    let mut image = image::RgbaImage::new(960, 640);
    image.put_pixel(0, 0, image::Rgba([200, 10, 20, 128]));
    let mut png = std::io::Cursor::new(Vec::new());
    image.write_to(&mut png, image::ImageFormat::Png).unwrap();
    RawClipboardSnapshot {
        image: Some(png.into_inner()),
        ..Default::default()
    }
}

#[test]
fn edit_image_rotates_full_pixels_in_place_and_renews_ocr() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    engine
        .update_settings(SettingsPatch {
            image_text_search: Some(true),
            ..Default::default()
        })
        .unwrap();
    let card = inserted(engine.ingest(corner_image()).unwrap());
    let job = engine.next_image_text_job().unwrap().unwrap();
    assert!(engine.finish_image_text(&job, Some("oldcaption")).unwrap());
    assert_eq!(search(&engine, "oldcaption").len(), 1);
    let board = engine
        .create_pinboard_with_item("Pinned", PinboardColor::Blue, Some(&card.id))
        .unwrap();
    let newer = inserted(engine.ingest(snapshot("newer", "Notes")).unwrap());
    engine.pin_item(&board.id, &newer.id).unwrap();
    let ids = |scope| {
        engine
            .query_cards(QueryFilter {
                scope,
                ..Default::default()
            })
            .unwrap()
            .items
            .into_iter()
            .map(|c| c.id)
            .collect::<Vec<_>>()
    };
    let scope = QueryScope::Pinboard {
        id: board.id.clone(),
    };
    let before = ids(scope.clone());
    let version = engine.load_editable(&card.id).unwrap().version;
    let indexed = engine.monitor_state().unwrap().image_text_revision;
    let saved = engine.rotate_image(&version, 1).unwrap();
    assert!(engine.monitor_state().unwrap().image_text_revision > indexed);
    assert_eq!(saved.id, card.id);
    assert_eq!(saved.updated_at, card.updated_at);
    assert_eq!(saved.content_revision, 1);
    assert_eq!(saved.pinboard_ids, [board.id]);
    assert_eq!(ids(scope), before);
    assert_eq!(ids(QueryScope::History), [newer.id, card.id.clone()]);
    assert_eq!(saved.preview_text, "640 × 960");
    assert_ne!(saved.thumbnail_path, card.thumbnail_path);
    let thumb = std::fs::read(saved.thumbnail_path.as_ref().unwrap()).unwrap();
    assert_eq!(
        image::load_from_memory(&thumb)
            .unwrap()
            .into_rgba8()
            .dimensions(),
        (320, 480)
    );
    assert!(search(&engine, "oldcaption").is_empty());
    let fresh = engine.next_image_text_job().unwrap().unwrap();
    assert!(fresh.item_generation > job.item_generation);
    assert!(!engine.finish_image_text(&job, Some("stale")).unwrap());
    assert!(
        engine
            .finish_image_text(&fresh, Some("newcaption"))
            .unwrap()
    );
    assert_eq!(search(&engine, "newcaption"), [saved]);
    engine.run_maintenance_gc().unwrap();
    drop(engine);
    let reopened = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let pixels = || {
        let ItemDetail::Image { path, format, .. } = reopened.load_item_detail(&card.id).unwrap()
        else {
            panic!()
        };
        assert_eq!(format, "png");
        image::load_from_memory(&std::fs::read(path).unwrap())
            .unwrap()
            .into_rgba8()
    };
    for (turns, dimensions, corner) in [
        (1, (640, 960), (639, 0)),
        (2, (640, 960), (0, 959)),
        (3, (960, 640), (959, 639)),
    ] {
        if turns != 1 {
            let version = reopened.load_editable(&card.id).unwrap().version;
            reopened.rotate_image(&version, turns).unwrap();
        }
        let image = pixels();
        assert_eq!(image.dimensions(), dimensions);
        assert_eq!(image.get_pixel(corner.0, corner.1).0, [200, 10, 20, 128]);
        assert_eq!(image.get_pixel(1, 1).0, [0; 4]);
    }
    reopened.record_item_pasted(&card.id).unwrap();
    assert_eq!(
        reopened.query_cards(Default::default()).unwrap().items[0].id,
        card.id
    );
}

#[test]
fn edit_image_rejects_invalid_stale_duplicate_and_oversize_without_changes() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let text = inserted(engine.ingest(snapshot("text", "Notes")).unwrap());
    let text = engine.load_editable(&text.id).unwrap();
    assert!(matches!(
        engine.rotate_image(&text.version, 1),
        Err(PasteError::InvalidInput(_))
    ));
    let card = inserted(engine.ingest(corner_image()).unwrap());
    let first = engine.load_editable(&card.id).unwrap().version;
    for invalid in [0, 4, 255] {
        assert!(matches!(
            engine.rotate_image(&first, invalid),
            Err(PasteError::InvalidInput(_))
        ));
    }
    let revision = engine.monitor_state().unwrap().image_text_revision;
    engine.rotate_image(&first, 1).unwrap();
    assert_eq!(
        engine.monitor_state().unwrap().image_text_revision,
        revision
    );
    assert!(matches!(
        engine.rotate_image(&first, 1),
        Err(PasteError::EditConflict)
    ));
    let fresh = engine.load_editable(&card.id).unwrap();
    let original = inserted(engine.ingest(corner_image()).unwrap());
    assert!(matches!(
        engine.rotate_image(&fresh.version, 3),
        Err(PasteError::DuplicateContent)
    ));
    engine
        .update_settings(SettingsPatch {
            max_item_bytes: Some(1),
            ..Default::default()
        })
        .unwrap();
    assert!(matches!(
        engine.rotate_image(&fresh.version, 2),
        Err(PasteError::ContentTooLarge)
    ));
    assert_eq!(engine.load_editable(&card.id).unwrap(), fresh);
    engine.delete_item_permanently(&original.id).unwrap();
    engine.clear_history().unwrap();
    assert!(matches!(
        engine.rotate_image(&fresh.version, 1),
        Err(PasteError::EditConflict)
    ));
}

#[test]
fn edit_image_applies_exif_before_the_requested_turn() {
    use image::ImageEncoder;
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let mut png = Vec::new();
    let mut encoder = image::codecs::png::PngEncoder::new(&mut png);
    // Little-endian TIFF, one orientation entry (6 = 90° clockwise).
    encoder
        .set_exif_metadata(vec![
            73, 73, 42, 0, 8, 0, 0, 0, 1, 0, 18, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0,
        ])
        .unwrap();
    let pixels = [255, 0, 0, 255, 0, 0, 255, 255];
    encoder
        .write_image(&pixels, 2, 1, image::ExtendedColorType::Rgba8)
        .unwrap();
    let card = inserted(
        engine
            .ingest(RawClipboardSnapshot {
                image: Some(png),
                ..Default::default()
            })
            .unwrap(),
    );
    assert_eq!(card.preview_text, "1 × 2");
    let version = engine.load_editable(&card.id).unwrap().version;
    let rotated = engine.rotate_image(&version, 3).unwrap();
    assert_eq!(rotated.preview_text, "2 × 1");
    let ItemDetail::Image { path, .. } = engine.load_item_detail(&card.id).unwrap() else {
        panic!()
    };
    assert_eq!(
        image::load_from_memory(&std::fs::read(path).unwrap())
            .unwrap()
            .as_bytes(),
        pixels
    );
}

fn rotation_images(data: Vec<u8>) -> [image::DynamicImage; 3] {
    rotation_pngs(data).map(|data| image::load_from_memory(&data).unwrap())
}

fn rotation_pngs(data: Vec<u8>) -> [Vec<u8>; 3] {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "mac", None).unwrap();
    let card = inserted(
        engine
            .ingest(RawClipboardSnapshot {
                image: Some(data),
                ..Default::default()
            })
            .unwrap(),
    );
    let version = engine.load_editable(&card.id).unwrap().version;
    let saved = engine.rotate_image(&version, 1).unwrap();
    let ItemDetail::Image { path, .. } = engine.load_item_detail(&card.id).unwrap() else {
        panic!("missing image")
    };
    [
        card.thumbnail_path.unwrap(),
        path,
        saved.thumbnail_path.unwrap(),
    ]
    .map(|p| std::fs::read(p).unwrap())
}

#[test]
fn edit_image_tiff_distinguishes_associated_and_straight_alpha() {
    use tiff::{
        encoder::{TiffEncoder, colortype},
        tags::{ExtraSamples, Tag},
    };
    for alpha in [
        ExtraSamples::UnassociatedAlpha,
        ExtraSamples::AssociatedAlpha,
    ] {
        let mut bytes = std::io::Cursor::new(Vec::new());
        let mut encoder = TiffEncoder::new(&mut bytes).unwrap();
        let mut page = encoder.new_image::<colortype::RGBA8>(3, 1).unwrap();
        page.encoder()
            .write_tag(Tag::ExtraSamples, alpha.to_u16())
            .unwrap();
        let sample = match alpha {
            ExtraSamples::AssociatedAlpha => [43, 102, 34, 128],
            _ => [86, 203, 68, 128],
        };
        page.write_data(&[sample, [0; 4], [1, 2, 3, 255]].concat())
            .unwrap();
        for img in rotation_images(bytes.into_inner()) {
            assert_eq!(
                img.to_rgba8().as_raw(),
                &[86, 203, 68, 128, 0, 0, 0, 0, 1, 2, 3, 255]
            );
        }
    }
}

#[test]
fn edit_image_tiff_keeps_sixteen_bit_samples() {
    use tiff::{
        encoder::{TiffEncoder, colortype},
        tags::{ExtraSamples, Tag},
    };
    let mut bytes = std::io::Cursor::new(Vec::new());
    let mut encoder = TiffEncoder::new(&mut bytes).unwrap();
    let mut page = encoder.new_image::<colortype::RGBA16>(2, 1).unwrap();
    page.encoder()
        .write_tag(Tag::ExtraSamples, ExtraSamples::AssociatedAlpha.to_u16())
        .unwrap();
    page.write_data(&[12345, 0, 32768, 32768, 0, 0, 0, 0])
        .unwrap();
    let [_, rotated, _] = rotation_images(bytes.into_inner());
    assert_eq!(
        rotated.as_rgba16().unwrap().as_raw(),
        &[24690, 0, 65535, 32768, 0, 0, 0, 0]
    );
}

#[test]
fn edit_image_apng_first_frame_can_share_idat_or_follow_a_cover() {
    for separate in [false, true] {
        let mut bytes = Vec::new();
        let mut png = png::Encoder::new(&mut bytes, 4, 2);
        png.set_color(png::ColorType::Rgba);
        png.set_animated(2, 0).unwrap();
        png.set_sep_def_img(separate).unwrap();
        let mut writer = png.write_header().unwrap();
        let red = [255, 0, 0, 255];
        let blue = [0, 0, 255, 128];
        writer.write_image_data(&red.repeat(8)).unwrap();
        if separate {
            writer.set_frame_dimension(2, 1).unwrap();
            writer.set_frame_position(1, 1).unwrap();
            writer.write_image_data(&blue.repeat(2)).unwrap();
            writer.reset_frame_position().unwrap();
            writer.reset_frame_dimension().unwrap();
        }
        writer.write_image_data(&[255; 32]).unwrap();
        writer.finish().unwrap();
        let [original, rotated, thumb] = rotation_images(bytes);
        let first = original.into_rgba8();
        assert_eq!(first.get_pixel(1, 1).0, if separate { blue } else { red });
        for image in [rotated, thumb] {
            let frame = image.into_rgba8();
            assert_eq!(frame.dimensions(), (2, 4));
            for (x, y, pixel) in frame.enumerate_pixels() {
                let expected = if !separate {
                    red
                } else if x == 0 && (1..=2).contains(&y) {
                    blue
                } else {
                    [0; 4]
                };
                assert_eq!(pixel.0, expected);
            }
        }
    }
}

#[test]
fn edit_image_apng_keeps_sixteen_bit_first_frame() {
    let mut bytes = Vec::new();
    let mut png = png::Encoder::new(&mut bytes, 2, 1);
    png.set_color(png::ColorType::Rgba);
    png.set_depth(png::BitDepth::Sixteen);
    png.set_animated(2, 0).unwrap();
    png.set_sep_def_img(true).unwrap();
    let mut writer = png.write_header().unwrap();
    writer.write_image_data(&[0; 16]).unwrap();
    let sample = [12345u16, 0, 34567, 32768];
    let frame = sample
        .into_iter()
        .flat_map(u16::to_be_bytes)
        .collect::<Vec<_>>();
    writer.write_image_data(&frame.repeat(2)).unwrap();
    writer.write_image_data(&[255; 16]).unwrap();
    writer.finish().unwrap();
    let [_, rotated, _] = rotation_images(bytes);
    assert_eq!(rotated.as_rgba16().unwrap().as_raw(), &sample.repeat(2));
}

#[test]
fn edit_image_transparent_edges_do_not_darken_a_reduced_thumbnail() {
    let mut bytes = std::io::Cursor::new(Vec::new());
    let pixels = image::RgbaImage::from_fn(960, 2, |x, _| {
        image::Rgba(if x % 2 == 0 {
            [240, 60, 96, 128]
        } else {
            [0; 4]
        })
    });
    pixels
        .write_to(&mut bytes, image::ImageFormat::Png)
        .unwrap();
    let [original, rotated, thumb] = rotation_images(bytes.into_inner());
    assert_eq!(rotated.into_rgba8(), image::imageops::rotate90(&pixels));
    for image in [original, thumb] {
        let p = image.into_rgba8().get_pixel(0, 0).0;
        assert!(p[0].abs_diff(240) <= 1 && p[3].abs_diff(64) <= 1, "{p:?}");
    }
}

#[test]
fn edit_image_png_color_fallbacks_survive_first_frame_and_rotation() {
    use png::{ScaledFloat, SrgbRenderingIntent};
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, 600, 2);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_source_srgb(SrgbRenderingIntent::Perceptual);
    encoder.set_source_gamma(ScaledFloat::from_scaled(45455));
    let mut writer = encoder.write_header().unwrap();
    writer
        .write_chunk(png::chunk::cICP, &[1, 13, 0, 1])
        .unwrap();
    writer
        .write_image_data(&[87, 204, 69].repeat(1200))
        .unwrap();
    writer.finish().unwrap();

    let check = |data: &[u8]| {
        let decoder = png::Decoder::new(std::io::Cursor::new(data))
            .read_info()
            .unwrap();
        let info = decoder.info();
        assert_eq!(info.color_type, png::ColorType::Rgb);
        assert_eq!(info.gama_chunk, Some(ScaledFloat::from_scaled(45455)));
        assert_eq!(info.srgb, Some(SrgbRenderingIntent::Perceptual));
        let cicp = info.coding_independent_code_points.unwrap();
        assert_eq!((cicp.color_primaries, cicp.transfer_function), (1, 13));
        assert!(cicp.is_video_full_range_image);
    };
    check(&first_frame_png(&bytes).unwrap());
    for png in rotation_pngs(bytes) {
        check(&png);
    }
}

#[test]
fn paired_images_preserve_file_identity_and_follow_blob_lifetime() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let mut png = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(2, 2)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let bytes = png.into_inner();
    let mut snap = RawClipboardSnapshot {
        files: vec![Some("/missing/a.png".into()), Some("/missing/b.png".into())],
        ..Default::default()
    };
    let original = inserted(engine.ingest(snap.clone()).unwrap());
    snap.file_images = vec![None, Some(bytes.clone())];
    let card = inserted(engine.ingest(snap.clone()).unwrap());
    assert_ne!(card.id, original.id);
    assert!(
        matches!(engine.ingest(snap.clone()).unwrap(), IngestResult::Bumped(c) if c.id == card.id)
    );
    snap.file_images.reverse();
    let other = inserted(engine.ingest(snap).unwrap());
    drop(engine);
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let ItemDetail::Files { files } = engine.load_item_detail(&card.id).unwrap() else {
        panic!()
    };
    assert!(files[0].image.is_none());
    let image = files[1].image.as_ref().unwrap();
    assert_eq!(image.format, "png");
    assert_eq!(std::fs::read(&image.blob_path).unwrap(), bytes);
    engine.delete_item_permanently(&card.id).unwrap();
    engine.run_maintenance_gc().unwrap();
    assert!(image.blob_path.exists());
    engine.delete_item_permanently(&other.id).unwrap();
    engine.run_maintenance_gc().unwrap();
    assert!(!image.blob_path.exists());
}

#[test]
fn image_only_sibling_survives_without_a_path_and_respects_the_size_limit() {
    let dir = tempfile::tempdir().unwrap();
    let engine = PasteEngine::open(dir.path(), "device", None).unwrap();
    let mut png = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(1, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let bytes = png.into_inner();
    let snap = RawClipboardSnapshot {
        files: vec![None, Some("/a.gif".into()), Some("/b.png".into())],
        file_images: vec![Some(bytes.clone()), Some(bytes.clone()), Some(vec![0])],
        ..Default::default()
    };
    let card = inserted(engine.ingest(snap.clone()).unwrap());
    let ItemDetail::Files { files } = engine.load_item_detail(&card.id).unwrap() else {
        panic!()
    };
    assert_eq!(files.len(), 3);
    assert_eq!(files[0].path, None);
    assert!(!files[0].exists);
    assert_eq!(files[0].image.as_ref().unwrap().format, "png");
    // Keep the preview's actual encoding separate from the original GIF path.
    assert_eq!(files[1].image.as_ref().unwrap().format, "png");
    assert!(files[2].image.is_none());
    assert_eq!(card.byte_size, 2 * bytes.len() as u64 + 12);
    engine
        .update_settings(SettingsPatch {
            max_item_bytes: Some(bytes.len() as u64),
            ..Default::default()
        })
        .unwrap();
    assert_eq!(
        engine.ingest(snap).unwrap(),
        IngestResult::Ignored(IgnoreReason::TooLarge)
    );
}
