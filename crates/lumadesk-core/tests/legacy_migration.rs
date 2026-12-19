use std::{error::Error, fs, path::Path};

use image::{Rgba, RgbaImage};
use lumadesk_core::{
    ImportOutcome, Library, LibraryQuery, NewOverlay, SCHEMA_VERSION, VariantKind,
    migrate_legacy_data,
};
use sha2::{Digest, Sha256};
use tempfile::TempDir;

fn data_fingerprint(dir: &Path) -> Result<Vec<(String, String)>, Box<dyn Error>> {
    let mut files = Vec::new();
    for entry in fs::read_dir(dir)? {
        let path = entry?.path();
        // `-shm` is SQLite's shared-memory WAL index: every reader, LumaDesk included, writes to it.
        // It holds no data, so only the database and WAL bytes must stay identical.
        if path.is_file() && !path.to_string_lossy().ends_with("-shm") {
            let name = path
                .file_name()
                .ok_or("file name")?
                .to_string_lossy()
                .into_owned();
            files.push((name, format!("{:x}", Sha256::digest(fs::read(&path)?))));
        }
    }
    files.sort();
    Ok(files)
}

fn legacy_library(root: &Path) -> Result<Library, Box<dyn Error>> {
    let library = Library::open(root)?;
    let source = root.with_extension("source.png");
    RgbaImage::from_pixel(5, 4, Rgba([200, 10, 10, 255])).save(&source)?;
    let ImportOutcome::Imported { item } = library.import_file(&source)? else {
        return Err("expected a new import".into());
    };
    library.create_overlay(&NewOverlay {
        media_id: item.id,
        monitor_id: None,
        x: 42.0,
        y: 24.0,
    })?;
    let mask = format!("masks/fast/{}/key/00000000.png", item.id);
    fs::create_dir_all(root.join(&mask).parent().ok_or("mask parent")?)?;
    fs::write(root.join(&mask), b"mask")?;
    library.upsert_media_variant(item.id, VariantKind::SegmentationMask, &mask, 5, 4)?;
    Ok(library)
}

#[test]
fn migrates_wal_data_and_media_while_leaving_the_legacy_folder_untouched()
-> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let legacy = temp.path().join("app.lumadesk.desktop");
    let data = temp.path().join("app.mumodesk.desktop");
    // Still open: its rows live in the WAL, as on a Mac where LumaDesk is running.
    let running = legacy_library(&legacy)?;
    assert!(fs::metadata(legacy.join("lumadesk.sqlite3-wal"))?.len() > 0);
    let before = data_fingerprint(&legacy)?;

    assert!(migrate_legacy_data(&legacy, &data)?);

    assert_eq!(data_fingerprint(&legacy)?, before);
    let migrated = Library::open(&data)?;
    let page = migrated.list_media(&LibraryQuery::default())?;
    assert_eq!(page.total, 1);
    let item = &page.items[0];
    assert_eq!(
        running.list_media(&LibraryQuery::default())?.items[0].id,
        item.id
    );
    assert!(migrated.managed_media_path(item.id)?.is_file());
    let overlays = migrated.list_overlays()?;
    assert_eq!(
        (overlays.len(), overlays[0].x, overlays[0].y),
        (1, 42.0, 24.0)
    );
    assert_eq!(migrated.media_variants(item.id)?.len(), 0);
    assert!(!data.join("masks/fast").join(item.id.to_string()).exists());
    let leftovers = fs::read_dir(temp.path())?
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(".mumodesk-migration-")
        })
        .count();
    assert_eq!(leftovers, 0);
    Ok(())
}

#[test]
fn does_nothing_without_legacy_data_or_when_the_new_library_exists() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let legacy = temp.path().join("legacy");
    let data = temp.path().join("data");

    assert!(!migrate_legacy_data(&legacy, &data)?);
    assert!(!data.exists());

    drop(legacy_library(&legacy)?);
    drop(Library::open(&data)?);
    assert!(!migrate_legacy_data(&legacy, &data)?);
    assert_eq!(
        Library::open(&data)?
            .list_media(&LibraryQuery::default())?
            .total,
        0
    );
    Ok(())
}

#[test]
fn refuses_newer_legacy_schemas_without_leaving_a_partial_folder() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let legacy = temp.path().join("legacy");
    let data = temp.path().join("data");
    drop(legacy_library(&legacy)?);
    rusqlite::Connection::open(legacy.join("lumadesk.sqlite3"))?.execute(
        "UPDATE schema_version SET version = ?1",
        [SCHEMA_VERSION + 1],
    )?;

    let result = migrate_legacy_data(&legacy, &data);

    assert!(
        matches!(result, Err(lumadesk_core::CoreError::SchemaTooNew { .. })),
        "{result:?}"
    );
    assert!(!data.exists());
    assert_eq!(
        fs::read_dir(temp.path())?.count(),
        2,
        "only legacy and its source image"
    );
    Ok(())
}
