//! Local-first domain, persistence, and media import for `LumaDesk`.

mod catalog;
mod database;
mod domain;
mod editor;
mod error;
mod frame_cache;
mod frame_decoder;
mod frame_manifest;
mod frames;
mod gallery;
mod importer;
mod media;
mod migration;
mod overlays;
mod scenes;
mod settings;
mod thumbnail;
mod validation;

#[cfg(feature = "uniffi")]
uniffi::setup_scaffolding!();

pub use database::SCHEMA_VERSION;
pub use domain::{
    AppSettings, AssetKind, BackgroundRemovalMode, CacheTrimReport, CreatorChanges,
    CreatorChangesInput, CropRect, DeleteReport, DesktopScene, DesktopSceneId, DesktopSceneItem,
    DesktopSceneSummary, EditRecipe, EditRecipePatch, ImportFailure, ImportOutcome, ImportReport,
    LibraryQuery, MediaFormat, MediaId, MediaItem, MediaPage, MediaVariant, MonitorDescriptor,
    NewOverlay, OverlayBatchPatch, OverlayId, OverlayInstance, OverlayPatch, OverlayReplacement,
    SpritePlaybackMode, SpriteSequence, SpriteSequenceInput, VariantId, VariantKind,
};
pub use error::{ApiError, CoreError, ErrorCode};
pub use frames::{FrameAsset, FrameBatch, FrameBatchRequest};
pub use gallery::{
    Gallery, GalleryAsset, GalleryCatalog, GalleryCatalogSource, GalleryItem, LoadedGalleryCatalog,
};
pub use importer::Library;
pub use migration::migrate_legacy_data;

use std::sync::{Mutex, MutexGuard, PoisonError};

/// Locks shared state and recovers after a panicked holder: an open `SQLite` transaction rolls
/// back when dropped, and cached frame manifests are re-validated before use.
pub(crate) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
