use std::{
    fs, io,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

use image::{DynamicImage, ImageFormat};
use scopeguard::{ScopeGuard, guard};

use crate::{CoreError, MediaFormat, frame_decoder, media};

/// Longest edge of a catalog poster, in pixels.
pub(crate) const THUMBNAIL_MAX_PX: u32 = 320;
pub(crate) const THUMBNAIL_FILE: &str = "poster.png";

/// Writes a poster of the first frame to `destination` unless one already exists.
// shortcut: sprite sheets get a poster of the whole sheet, not their first cell; crop in the UI
// if that ever looks wrong.
pub(crate) fn ensure(
    source: &Path,
    format: MediaFormat,
    destination: &Path,
) -> Result<(), CoreError> {
    if destination.is_file() {
        return Ok(());
    }
    let frame = frame_decoder::decode_first_frame(source, format)?;
    let poster = if frame.width() <= THUMBNAIL_MAX_PX && frame.height() <= THUMBNAIL_MAX_PX {
        frame
    } else {
        DynamicImage::ImageRgba8(frame)
            .thumbnail(THUMBNAIL_MAX_PX, THUMBNAIL_MAX_PX)
            .into_rgba8()
    };
    let parent = destination
        .parent()
        .ok_or_else(|| CoreError::InvalidData("The thumbnail location is invalid.".into()))?;
    fs::create_dir_all(parent)?;
    let temporary = parent.join(format!(".poster-{}.part", uuid::Uuid::new_v4()));
    let cleanup = guard(temporary, |path| drop(fs::remove_file(path)));
    poster
        .save_with_format(&*cleanup, ImageFormat::Png)
        .map_err(media::image_error)?;
    // rename replaces atomically, so concurrent requests for one poster both end up valid.
    fs::rename(&*cleanup, destination)?;
    drop(ScopeGuard::into_inner(cleanup));
    Ok(())
}

/// Total bytes under `path` and the newest modification time found there. Entries removed while
/// scanning (a concurrent rebuild) count as empty instead of failing the scan.
pub(crate) fn disk_usage(path: &Path) -> io::Result<(u64, SystemTime)> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok((0, UNIX_EPOCH)),
        Err(error) => return Err(error),
    };
    let mut bytes = if metadata.is_file() {
        metadata.len()
    } else {
        0
    };
    let mut newest = metadata.modified()?;
    if metadata.is_dir() {
        let entries = match fs::read_dir(path) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok((0, UNIX_EPOCH)),
            Err(error) => return Err(error),
        };
        for entry in entries {
            let (entry_bytes, entry_newest) = disk_usage(&entry?.path())?;
            bytes += entry_bytes;
            newest = newest.max(entry_newest);
        }
    }
    Ok((bytes, newest))
}
