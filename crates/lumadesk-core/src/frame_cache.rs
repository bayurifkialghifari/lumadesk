use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

use scopeguard::{ScopeGuard, guard};

use crate::{
    CoreError, FrameAsset, FrameBatch, FrameBatchRequest, MediaId, MediaItem, SpriteSequence,
    frame_decoder,
    frame_manifest::{FrameManifest, frame_path},
    lock,
};

const MAX_BATCH_SIZE: u32 = 64;

/// One lock per media: a media's cache is built once even under concurrent requests, while
/// different media build in parallel.
type ManifestSlot = Arc<Mutex<Option<FrameManifest>>>;

#[derive(Debug)]
pub(crate) struct FrameCache {
    root: PathBuf,
    slots: Mutex<HashMap<MediaId, ManifestSlot>>,
}

impl FrameCache {
    pub(crate) fn open(root: PathBuf) -> Result<Self, CoreError> {
        fs::create_dir_all(&root)?;
        remove_stale_directories(&root)?;
        Ok(Self {
            root,
            slots: Mutex::new(HashMap::new()),
        })
    }

    pub(crate) fn batch(
        &self,
        item: &MediaItem,
        source: &Path,
        sequence: Option<&SpriteSequence>,
        request: FrameBatchRequest,
    ) -> Result<FrameBatch, CoreError> {
        validate_request(request)?;
        let cache_dir = self.root.join(item.id.to_string());
        let configuration = frame_configuration(sequence);
        // A warm manifest only re-checks this batch's files; a missing one still triggers a rebuild.
        let requested = request.offset.min(item.frame_count)
            ..request
                .offset
                .saturating_add(request.limit)
                .min(item.frame_count);
        let slot = self.slot(item.id);
        let mut manifest = lock(&slot);
        let manifest_is_current = manifest
            .as_ref()
            .map(|manifest| manifest.is_valid_for(&cache_dir, item, &configuration, requested))
            .transpose()?
            .unwrap_or(false);
        if !manifest_is_current {
            *manifest = None;
            *manifest = Some(self.load_or_build(item, source, sequence, &configuration)?);
        }
        let manifest = manifest
            .as_ref()
            .ok_or_else(|| CoreError::InvalidData("The frame manifest is unavailable.".into()))?;
        build_batch(&self.root, item, manifest, request)
    }

    pub(crate) fn remove(&self, id: MediaId) -> Result<(), CoreError> {
        let slot = self.slot(id);
        let mut manifest = lock(&slot);
        *manifest = None;
        let path = self.root.join(id.to_string());
        if path.exists() {
            fs::remove_dir_all(path)?;
        }
        Ok(())
    }

    pub(crate) fn clear_all(&self) -> Result<(), CoreError> {
        // Holding the map lock blocks new builds; holding every slot waits out running ones.
        let slots = lock(&self.slots);
        let mut manifests = slots.values().map(|slot| lock(slot)).collect::<Vec<_>>();
        for manifest in &mut manifests {
            **manifest = None;
        }
        if self.root.exists() {
            fs::remove_dir_all(&self.root)?;
        }
        fs::create_dir_all(&self.root)?;
        Ok(())
    }

    fn slot(&self, id: MediaId) -> ManifestSlot {
        Arc::clone(lock(&self.slots).entry(id).or_default())
    }

    fn load_or_build(
        &self,
        item: &MediaItem,
        source: &Path,
        sequence: Option<&SpriteSequence>,
        configuration: &str,
    ) -> Result<FrameManifest, CoreError> {
        let cache_dir = self.root.join(item.id.to_string());
        if let Some(manifest) = FrameManifest::read(&cache_dir)?
            && manifest.is_valid_for(&cache_dir, item, configuration, 0..item.frame_count)?
        {
            return Ok(manifest);
        }
        if cache_dir.exists() {
            fs::remove_dir_all(&cache_dir)?;
        }
        self.build(item, source, sequence, configuration.to_owned(), &cache_dir)
    }

    fn build(
        &self,
        item: &MediaItem,
        source: &Path,
        sequence: Option<&SpriteSequence>,
        configuration: String,
        cache_dir: &Path,
    ) -> Result<FrameManifest, CoreError> {
        let temporary = self
            .root
            .join(format!(".frames-{}-{}", item.id, uuid::Uuid::new_v4()));
        fs::create_dir(&temporary)?;
        let cleanup = guard(temporary, |path| drop(fs::remove_dir_all(path)));
        let decoded = sequence.map_or_else(
            || frame_decoder::decode_to(source, item.media_format, &cleanup),
            |value| frame_decoder::decode_sprite_sheet_to(source, value, &cleanup),
        )?;
        let manifest = FrameManifest::from_decoded(
            item,
            configuration,
            decoded.width,
            decoded.height,
            decoded.durations_ms,
        )?;
        manifest.write(&cleanup)?;
        fs::rename(&*cleanup, cache_dir)?;
        drop(ScopeGuard::into_inner(cleanup));
        Ok(manifest)
    }
}

fn frame_configuration(sequence: Option<&SpriteSequence>) -> String {
    sequence.map_or_else(
        || "source".into(),
        |value| {
            format!(
                "sprite:{}:{}:{}:{}:{}",
                value.columns,
                value.rows,
                value.frame_count,
                value.frame_duration_ms,
                value.playback_mode.as_str()
            )
        },
    )
}

fn validate_request(request: FrameBatchRequest) -> Result<(), CoreError> {
    if request.limit == 0 || request.limit > MAX_BATCH_SIZE {
        return Err(CoreError::InvalidInput(format!(
            "Frames per batch must be between 1 and {MAX_BATCH_SIZE}."
        )));
    }
    Ok(())
}

fn build_batch(
    root: &Path,
    item: &MediaItem,
    manifest: &FrameManifest,
    request: FrameBatchRequest,
) -> Result<FrameBatch, CoreError> {
    let offset = usize::try_from(request.offset)
        .map_err(|_| CoreError::InvalidInput("The frame offset is too large.".into()))?;
    let limit = usize::try_from(request.limit)
        .map_err(|_| CoreError::InvalidInput("The frame count is too large.".into()))?;
    let cache_dir = root.join(item.id.to_string());
    let mut frames = Vec::with_capacity(limit.min(manifest.durations_ms.len()));
    for (index, duration_ms) in manifest
        .durations_ms
        .iter()
        .copied()
        .enumerate()
        .skip(offset)
        .take(limit)
    {
        let index = u32::try_from(index)
            .map_err(|_| CoreError::InvalidData("The frame index is invalid.".into()))?;
        frames.push(FrameAsset {
            index,
            duration_ms,
            path: frame_path(&cache_dir, index).to_string_lossy().into_owned(),
        });
    }
    Ok(FrameBatch {
        media_id: item.id,
        width: manifest.width,
        height: manifest.height,
        total_frames: item.frame_count,
        total_duration_ms: manifest.total_duration_ms,
        frames,
    })
}

fn remove_stale_directories(root: &Path) -> Result<(), CoreError> {
    for entry in root.read_dir()? {
        let entry = entry?;
        if entry.file_name().to_string_lossy().starts_with(".frames-") {
            let path = entry.path();
            if entry.file_type()?.is_dir() {
                fs::remove_dir_all(path)?;
            } else {
                fs::remove_file(path)?;
            }
        }
    }
    Ok(())
}
