use std::{error::Error, fs, io, path::Path, thread, time::Duration};

use image::{
    Delay, Frame, Rgba, RgbaImage,
    codecs::gif::{GifEncoder, Repeat},
};
use lumadesk_core::{
    FrameBatchRequest, ImportOutcome, Library, MediaId, MediaItem, NewOverlay, VariantKind,
};
use tempfile::TempDir;

fn write_gif(path: &Path, width: u32, height: u32, color: [u8; 4]) -> Result<(), Box<dyn Error>> {
    let file = fs::File::create(path)?;
    let mut encoder = GifEncoder::new(file);
    encoder.set_repeat(Repeat::Infinite)?;
    for shade in [color, [0, 0, 0, 255]] {
        encoder.encode_frame(Frame::from_parts(
            RgbaImage::from_pixel(width, height, Rgba(shade)),
            0,
            0,
            Delay::from_numer_denom_ms(50, 1),
        ))?;
    }
    Ok(())
}

fn import(library: &Library, path: &Path) -> Result<MediaItem, Box<dyn Error>> {
    match library.import_file(path)? {
        ImportOutcome::Imported { item } => Ok(item),
        ImportOutcome::Duplicate { .. } => Err(io::Error::other("fixtures must be unique").into()),
    }
}

/// Imports a GIF and builds its frame cache and poster, so it owns generated data.
fn cached_media(
    library: &Library,
    dir: &Path,
    name: &str,
    color: [u8; 4],
) -> Result<MediaItem, Box<dyn Error>> {
    let source = dir.join(name);
    write_gif(&source, 8, 6, color)?;
    let item = import(library, &source)?;
    library.frame_batch(
        item.id,
        FrameBatchRequest {
            offset: 0,
            limit: 2,
        },
    )?;
    library.thumbnail_path(item.id)?;
    Ok(item)
}

fn generated_dirs(data: &Path, id: MediaId) -> [std::path::PathBuf; 2] {
    [
        data.join("frames").join(id.to_string()),
        data.join("thumbnails").join(id.to_string()),
    ]
}

#[test]
fn posters_downscale_large_media_once_and_keep_small_media_size() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let library = Library::open(temp.path().join("data"))?;
    let large_source = temp.path().join("large.gif");
    write_gif(&large_source, 640, 320, [255, 0, 0, 255])?;
    let small_source = temp.path().join("small.gif");
    write_gif(&small_source, 3, 2, [0, 255, 0, 255])?;
    let large = import(&library, &large_source)?;
    let small = import(&library, &small_source)?;

    let poster = library.thumbnail_path(large.id)?;
    let written = fs::metadata(&poster)?.modified()?;
    thread::sleep(Duration::from_millis(20));
    let again = library.thumbnail_path(large.id)?;

    assert_eq!(poster, again);
    assert_eq!(fs::metadata(&again)?.modified()?, written);
    assert_eq!(image::image_dimensions(&poster)?, (320, 160));
    assert_eq!(
        image::open(&poster)?.to_rgba8().get_pixel(0, 0),
        &Rgba([255, 0, 0, 255])
    );
    assert_eq!(
        image::image_dimensions(library.thumbnail_path(small.id)?)?,
        (3, 2)
    );
    Ok(())
}

#[test]
fn trimming_removes_oldest_generated_data_but_keeps_active_overlay_media()
-> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let data = temp.path().join("data");
    let library = Library::open(&data)?;
    let mut items = Vec::new();
    for (name, color) in [
        ("first.gif", [255, 0, 0, 255]),
        ("second.gif", [0, 255, 0, 255]),
        ("third.gif", [0, 0, 255, 255]),
    ] {
        items.push(cached_media(&library, temp.path(), name, color)?);
        thread::sleep(Duration::from_millis(20));
    }
    library.create_overlay(&NewOverlay {
        media_id: items[0].id,
        monitor_id: None,
        x: 0.0,
        y: 0.0,
    })?;

    let untouched = library.trim_generated_cache(u64::MAX)?;
    let report = library.trim_generated_cache(0)?;

    assert_eq!(untouched.removed_media, []);
    assert_eq!(report.removed_media, [items[1].id, items[2].id]);
    assert!(report.freed_bytes > 0);
    assert!(report.remaining_bytes > 0);
    assert_eq!(
        report.freed_bytes + report.remaining_bytes,
        untouched.remaining_bytes
    );
    assert!(
        generated_dirs(&data, items[0].id)
            .iter()
            .all(|dir| dir.is_dir())
    );
    for item in &items[1..] {
        assert!(
            generated_dirs(&data, item.id)
                .iter()
                .all(|dir| !dir.exists())
        );
        assert!(library.managed_media_path(item.id)?.is_file());
    }
    Ok(())
}

#[test]
fn trimming_drops_mask_records_and_directories_of_deleted_media() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let data = temp.path().join("data");
    let library = Library::open(&data)?;
    let masked = cached_media(&library, temp.path(), "masked.gif", [9, 9, 9, 255])?;
    let mask = format!("masks/fast/{}/key/00000000.png", masked.id);
    fs::create_dir_all(data.join(&mask).parent().ok_or("mask has a parent")?)?;
    fs::write(data.join(&mask), b"mask")?;
    library.upsert_media_variant(masked.id, VariantKind::SegmentationMask, &mask, 8, 6)?;
    let orphan = data.join("frames").join(MediaId::new().to_string());
    fs::create_dir_all(&orphan)?;
    fs::write(orphan.join("00000000.png"), b"stale")?;

    let report = library.trim_generated_cache(0)?;

    assert_eq!(report.removed_media.len(), 2);
    assert_eq!(report.remaining_bytes, 0);
    assert!(!orphan.exists());
    assert!(!data.join("masks/fast").join(masked.id.to_string()).exists());
    assert_eq!(library.media_variants(masked.id)?.len(), 0);
    Ok(())
}
