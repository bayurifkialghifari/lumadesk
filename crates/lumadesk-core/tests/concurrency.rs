use std::{error::Error, fs, io, path::Path, thread};

use image::{
    Delay, Frame, Rgba, RgbaImage,
    codecs::gif::{GifEncoder, Repeat},
};
use lumadesk_core::{FrameBatchRequest, ImportOutcome, Library, LibraryQuery};
use tempfile::TempDir;

const WORKERS: usize = 8;

fn write_gif(path: &Path) -> Result<(), Box<dyn Error>> {
    let file = fs::File::create(path)?;
    let mut encoder = GifEncoder::new(file);
    encoder.set_repeat(Repeat::Infinite)?;
    for color in [[255, 0, 0, 255], [0, 0, 255, 255], [0, 255, 0, 255]] {
        encoder.encode_frame(Frame::from_parts(
            RgbaImage::from_pixel(4, 3, Rgba(color)),
            0,
            0,
            Delay::from_numer_denom_ms(50, 1),
        ))?;
    }
    Ok(())
}

/// Runs `work` on every worker thread at once and collects each result.
fn run_concurrently<T: Send>(
    work: impl Fn() -> Result<T, lumadesk_core::CoreError> + Sync,
) -> Result<Vec<T>, Box<dyn Error>> {
    thread::scope(|scope| {
        let handles = (0..WORKERS).map(|_| scope.spawn(&work)).collect::<Vec<_>>();
        handles
            .into_iter()
            .map(|handle| {
                handle
                    .join()
                    .map_err(|_| io::Error::other("a worker thread panicked"))?
                    .map_err(Into::into)
            })
            .collect()
    })
}

#[test]
fn concurrent_batches_for_one_media_share_a_single_cache_build() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let source = temp.path().join("shared.gif");
    write_gif(&source)?;
    let data = temp.path().join("data");
    let library = Library::open(&data)?;
    let ImportOutcome::Imported { item } = library.import_file(&source)? else {
        return Err(io::Error::other("the fixture must import as new media").into());
    };
    let request = FrameBatchRequest {
        offset: 0,
        limit: 3,
    };

    let batches = run_concurrently(|| library.frame_batch(item.id, request))?;

    assert!(batches.iter().all(|batch| batch.frames.len() == 3));
    assert!(
        batches
            .iter()
            .flat_map(|batch| &batch.frames)
            .all(|frame| Path::new(&frame.path).is_file())
    );
    let cache_entries = fs::read_dir(data.join("frames"))?
        .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(cache_entries, [item.id.to_string()]);
    Ok(())
}

#[test]
fn concurrent_imports_of_one_file_keep_a_single_item() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let source = temp.path().join("same.gif");
    write_gif(&source)?;
    let data = temp.path().join("data");
    let library = Library::open(&data)?;

    let outcomes = run_concurrently(|| library.import_file(&source))?;

    let imported = outcomes
        .iter()
        .filter(|outcome| matches!(outcome, ImportOutcome::Imported { .. }))
        .count();
    assert_eq!(imported, 1);
    assert_eq!(library.list_media(&LibraryQuery::default())?.total, 1);
    assert_eq!(fs::read_dir(data.join("media"))?.count(), 1);
    Ok(())
}
