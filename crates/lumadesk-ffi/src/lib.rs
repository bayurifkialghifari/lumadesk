//! Swift-facing API of `MuMoDesk`: one `MuMoDeskCore` object over `lumadesk-core`.
//!
//! Every method is blocking and thread-safe. Call it from a background task, never the main actor.
//! Paths cross the boundary as `String`; domain records and enums come from `lumadesk-core`.
//! Every fallible method returns `MuMoDeskError::Core`, carrying the `lumadesk-core` error code.

#![expect(
    clippy::needless_pass_by_value,
    reason = "UniFFI passes arguments from Swift as owned values"
)]
#![expect(
    clippy::missing_errors_doc,
    reason = "every method forwards the core error unchanged; see the crate docs"
)]

use std::path::Path;

use lumadesk_core::{
    AppSettings, CacheTrimReport, CoreError, CreatorChanges, CreatorChangesInput, DeleteReport,
    DesktopScene, DesktopSceneId, DesktopSceneItem, DesktopSceneSummary, EditRecipe,
    EditRecipePatch, ErrorCode, FrameBatch, FrameBatchRequest, Gallery, ImportOutcome,
    ImportReport, Library, LibraryQuery, LoadedGalleryCatalog, MediaId, MediaItem, MediaPage,
    MediaVariant, NewOverlay, OverlayBatchPatch, OverlayId, OverlayInstance, OverlayPatch,
    OverlayReplacement, SpriteSequence, SpriteSequenceInput, VariantKind,
};

uniffi::setup_scaffolding!();
lumadesk_core::uniffi_reexport_scaffolding!();

/// The one error Swift sees. `message` is safe to show; `detail` is for logs.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum MuMoDeskError {
    #[error("{detail}")]
    Core {
        code: ErrorCode,
        message: String,
        detail: String,
    },
}

impl From<CoreError> for MuMoDeskError {
    fn from(error: CoreError) -> Self {
        Self::Core {
            code: error.code(),
            message: error.user_message(),
            detail: error.to_string(),
        }
    }
}

type Result<T> = std::result::Result<T, MuMoDeskError>;

/// One-time copy of a `LumaDesk` data folder into a new, empty `data_root`; call it before `open`.
/// Returns `false` when there was nothing to migrate. The legacy folder is never modified.
#[uniffi::export]
pub fn migrate_legacy_data(legacy_root: String, data_root: String) -> Result<bool> {
    Ok(lumadesk_core::migrate_legacy_data(
        Path::new(&legacy_root),
        Path::new(&data_root),
    )?)
}

fn path_string(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

#[derive(Debug, uniffi::Object)]
pub struct MuMoDeskCore {
    library: Library,
    gallery: Gallery,
}

#[uniffi::export]
impl MuMoDeskCore {
    /// Opens (creating and migrating if needed) the library and Gallery cache in `data_root`.
    #[uniffi::constructor]
    pub fn open(data_root: String) -> Result<Self> {
        Ok(Self {
            library: Library::open(&data_root)?,
            gallery: Gallery::open(&data_root)?,
        })
    }

    // Catalog and import

    pub fn list_media(&self, query: LibraryQuery) -> Result<MediaPage> {
        Ok(self.library.list_media(&query)?)
    }

    pub fn media_item(&self, id: MediaId) -> Result<MediaItem> {
        Ok(self.library.media_item(id)?)
    }

    pub fn import_paths(&self, paths: Vec<String>) -> ImportReport {
        self.library.import_paths(paths)
    }

    pub fn import_file(&self, path: String) -> Result<ImportOutcome> {
        Ok(self.library.import_file(Path::new(&path))?)
    }

    pub fn import_file_with_metadata(
        &self,
        path: String,
        display_name: String,
        tags: Vec<String>,
    ) -> Result<ImportOutcome> {
        Ok(self
            .library
            .import_file_with_metadata(Path::new(&path), &display_name, &tags)?)
    }

    pub fn existing_content_hashes(&self, hashes: Vec<String>) -> Result<Vec<String>> {
        Ok(self.library.existing_content_hashes(&hashes)?)
    }

    pub fn rename_media(&self, id: MediaId, name: String) -> Result<MediaItem> {
        Ok(self.library.rename_media(id, &name)?)
    }

    pub fn set_favorite(&self, id: MediaId, favorite: bool) -> Result<MediaItem> {
        Ok(self.library.set_favorite(id, favorite)?)
    }

    pub fn replace_tags(&self, id: MediaId, tags: Vec<String>) -> Result<MediaItem> {
        Ok(self.library.replace_tags(id, &tags)?)
    }

    pub fn delete_media(&self, id: MediaId) -> Result<DeleteReport> {
        Ok(self.library.delete_media(id)?)
    }

    pub fn managed_media_path(&self, id: MediaId) -> Result<String> {
        Ok(path_string(&self.library.managed_media_path(id)?))
    }

    pub fn thumbnail_path(&self, id: MediaId) -> Result<String> {
        Ok(path_string(&self.library.thumbnail_path(id)?))
    }

    pub fn frame_batch(&self, id: MediaId, request: FrameBatchRequest) -> Result<FrameBatch> {
        Ok(self.library.frame_batch(id, request)?)
    }

    // Creator Studio

    pub fn edit_recipe(&self, id: MediaId) -> Result<EditRecipe> {
        Ok(self.library.edit_recipe(id)?)
    }

    pub fn update_edit_recipe(&self, id: MediaId, patch: EditRecipePatch) -> Result<EditRecipe> {
        Ok(self.library.update_edit_recipe(id, &patch)?)
    }

    pub fn save_creator_changes(&self, input: CreatorChangesInput) -> Result<CreatorChanges> {
        Ok(self.library.save_creator_changes(&input)?)
    }

    pub fn sprite_sequence(&self, id: MediaId) -> Result<Option<SpriteSequence>> {
        Ok(self.library.sprite_sequence(id)?)
    }

    pub fn set_sprite_sequence(&self, sequence: SpriteSequenceInput) -> Result<SpriteSequence> {
        Ok(self.library.set_sprite_sequence(&sequence)?)
    }

    pub fn clear_sprite_sequence(&self, id: MediaId) -> Result<()> {
        Ok(self.library.clear_sprite_sequence(id)?)
    }

    // Variants (segmentation masks written by the Swift Vision engine)

    pub fn media_variants(&self, id: MediaId) -> Result<Vec<MediaVariant>> {
        Ok(self.library.media_variants(id)?)
    }

    pub fn upsert_media_variant(
        &self,
        id: MediaId,
        kind: VariantKind,
        relative_path: String,
        width: u32,
        height: u32,
    ) -> Result<MediaVariant> {
        Ok(self
            .library
            .upsert_media_variant(id, kind, &relative_path, width, height)?)
    }

    pub fn remove_media_variants(&self, id: MediaId, kind: VariantKind) -> Result<Vec<String>> {
        Ok(self.library.remove_media_variants(id, kind)?)
    }

    pub fn remove_variants_by_prefix(
        &self,
        kind: VariantKind,
        relative_prefix: String,
    ) -> Result<Vec<String>> {
        Ok(self
            .library
            .remove_variants_by_prefix(kind, &relative_prefix)?)
    }

    // Overlays

    pub fn list_overlays(&self) -> Result<Vec<OverlayInstance>> {
        Ok(self.library.list_overlays()?)
    }

    pub fn overlay(&self, id: OverlayId) -> Result<OverlayInstance> {
        Ok(self.library.overlay(id)?)
    }

    pub fn create_overlay(&self, input: NewOverlay) -> Result<OverlayInstance> {
        Ok(self.library.create_overlay(&input)?)
    }

    pub fn update_overlay(&self, id: OverlayId, patch: OverlayPatch) -> Result<OverlayInstance> {
        Ok(self.library.update_overlay(id, &patch)?)
    }

    pub fn patch_all_overlays(&self, patch: OverlayBatchPatch) -> Result<Vec<OverlayInstance>> {
        Ok(self.library.patch_all_overlays(&patch)?)
    }

    pub fn duplicate_overlay(&self, id: OverlayId, x: f64, y: f64) -> Result<OverlayInstance> {
        Ok(self.library.duplicate_overlay(id, x, y)?)
    }

    pub fn remove_overlay(&self, id: OverlayId) -> Result<()> {
        Ok(self.library.remove_overlay(id)?)
    }

    pub fn replace_overlays(
        &self,
        replacements: Vec<OverlayReplacement>,
    ) -> Result<Vec<OverlayInstance>> {
        Ok(self.library.replace_overlays(&replacements)?)
    }

    pub fn restore_overlays(&self, overlays: Vec<OverlayInstance>) -> Result<Vec<OverlayInstance>> {
        Ok(self.library.restore_overlays(&overlays)?)
    }

    // Desktop scenes

    pub fn list_desktop_scenes(&self) -> Result<Vec<DesktopSceneSummary>> {
        Ok(self.library.list_desktop_scenes()?)
    }

    pub fn desktop_scene(&self, id: DesktopSceneId) -> Result<DesktopScene> {
        Ok(self.library.desktop_scene(id)?)
    }

    pub fn create_desktop_scene(
        &self,
        name: String,
        items: Vec<DesktopSceneItem>,
    ) -> Result<DesktopScene> {
        Ok(self.library.create_desktop_scene(&name, &items)?)
    }

    pub fn update_desktop_scene(
        &self,
        id: DesktopSceneId,
        items: Vec<DesktopSceneItem>,
    ) -> Result<DesktopScene> {
        Ok(self.library.update_desktop_scene(id, &items)?)
    }

    pub fn rename_desktop_scene(&self, id: DesktopSceneId, name: String) -> Result<DesktopScene> {
        Ok(self.library.rename_desktop_scene(id, &name)?)
    }

    pub fn duplicate_desktop_scene(&self, id: DesktopSceneId) -> Result<DesktopScene> {
        Ok(self.library.duplicate_desktop_scene(id)?)
    }

    pub fn delete_desktop_scene(&self, id: DesktopSceneId) -> Result<()> {
        Ok(self.library.delete_desktop_scene(id)?)
    }

    // Settings and caches

    pub fn get_settings(&self) -> Result<AppSettings> {
        Ok(self.library.get_settings()?)
    }

    pub fn update_settings(&self, settings: AppSettings) -> Result<AppSettings> {
        Ok(self.library.update_settings(&settings)?)
    }

    pub fn clear_generated_cache(&self) -> Result<()> {
        Ok(self.library.clear_generated_cache()?)
    }

    pub fn trim_generated_cache(&self, max_bytes: u64) -> Result<CacheTrimReport> {
        Ok(self.library.trim_generated_cache(max_bytes)?)
    }

    // Community Gallery (network calls; can take seconds)

    pub fn gallery_catalog(&self, refresh: bool) -> Result<LoadedGalleryCatalog> {
        Ok(self.gallery.catalog(refresh)?)
    }

    pub fn gallery_preview_path(&self, item_id: String) -> Result<String> {
        Ok(path_string(&self.gallery.preview_path(&item_id)?))
    }

    pub fn import_gallery_item(&self, item_id: String) -> Result<ImportOutcome> {
        Ok(self.gallery.import_item(&self.library, &item_id)?)
    }

    pub fn import_media_url(&self, url: String, name: Option<String>) -> Result<ImportOutcome> {
        Ok(self
            .gallery
            .import_url(&self.library, &url, name.as_deref())?)
    }
}
