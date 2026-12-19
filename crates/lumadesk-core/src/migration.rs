use std::{fs, path::Path};

use rusqlite::{Connection, OpenFlags};
use scopeguard::{ScopeGuard, guard};

use crate::{CoreError, Library};

const DATABASE_FILE: &str = "lumadesk.sqlite3";

/// One-time import of a `LumaDesk` data folder into a new, empty data folder.
///
/// Copies only what cannot be rebuilt: the database (with its WAL contents) and `media/`.
/// Thumbnails, frames, masks, models, and the Gallery cache are regenerated on demand. The
/// legacy database is opened read-only: its data and WAL files are never written (only `SQLite`'s
/// `-shm` read index is touched, as by any reader), so the old app keeps working.
///
/// Returns `false` without changes when `data_root` already has a library or `legacy_root` has
/// none. The new folder appears in a single rename, so a failed run leaves nothing behind.
///
/// # Errors
/// Returns an error when the legacy data cannot be read or is newer than this version supports,
/// or when the new folder cannot be written. `data_root` is then still absent.
pub fn migrate_legacy_data(legacy_root: &Path, data_root: &Path) -> Result<bool, CoreError> {
    let legacy_database = legacy_root.join(DATABASE_FILE);
    if data_root.join(DATABASE_FILE).exists() || !legacy_database.is_file() {
        return Ok(false);
    }
    let parent = data_root
        .parent()
        .ok_or_else(|| CoreError::InvalidInput("The data folder location is invalid.".into()))?;
    fs::create_dir_all(parent)?;
    // A sibling of the destination is on the same volume, so the final rename is atomic.
    let staging = parent.join(format!(".mumodesk-migration-{}", uuid::Uuid::new_v4()));
    let cleanup = guard(staging, |path| drop(fs::remove_dir_all(path)));
    fs::create_dir(&*cleanup)?;

    let staged_database = cleanup.join(DATABASE_FILE);
    let staged_database_path = staged_database
        .to_str()
        .ok_or_else(|| CoreError::InvalidInput("The data folder path must be UTF-8.".into()))?;
    // VACUUM INTO reads one consistent snapshot, WAL included, even if LumaDesk is running.
    Connection::open_with_flags(&legacy_database, OpenFlags::SQLITE_OPEN_READ_ONLY)?
        .execute("VACUUM INTO ?1", [staged_database_path])?;
    copy_tree(&legacy_root.join("media"), &cleanup.join("media"))?;

    // Upgrades the schema (or refuses a newer one) and drops rows for masks left behind.
    Library::open(&*cleanup)?.clear_generated_cache()?;

    fs::rename(&*cleanup, data_root)?;
    drop(ScopeGuard::into_inner(cleanup));
    Ok(true)
}

fn copy_tree(source: &Path, destination: &Path) -> Result<(), CoreError> {
    let entries = match fs::read_dir(source) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
    };
    fs::create_dir_all(destination)?;
    for entry in entries {
        let entry = entry?;
        let target = destination.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            copy_tree(&entry.path(), &target)?;
        } else if kind.is_file() {
            fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}
