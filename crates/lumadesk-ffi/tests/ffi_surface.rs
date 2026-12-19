use std::{error::Error, path::Path};

use image::{Rgba, RgbaImage};
use lumadesk_core::{ErrorCode, ImportOutcome, LibraryQuery, MediaId, NewOverlay, OverlayPatch};
use lumadesk_ffi::{MuMoDeskCore, MuMoDeskError};
use tempfile::TempDir;

fn open(data_root: &Path) -> Result<MuMoDeskCore, MuMoDeskError> {
    MuMoDeskCore::open(data_root.to_string_lossy().into_owned())
}

#[test]
fn imports_persists_overlay_position_and_reopens() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let data = temp.path().join("data");
    let source = temp.path().join("sticker.png");
    RgbaImage::from_pixel(4, 3, Rgba([10, 20, 30, 255])).save(&source)?;

    let core = open(&data)?;
    let ImportOutcome::Imported { item } = core.import_file(source.to_string_lossy().into())?
    else {
        return Err("expected a new import".into());
    };
    let overlay = core.create_overlay(NewOverlay {
        media_id: item.id,
        monitor_id: None,
        x: 10.0,
        y: 20.0,
    })?;
    core.update_overlay(
        overlay.id,
        OverlayPatch {
            x: Some(640.5),
            y: Some(-12.0),
            ..OverlayPatch::default()
        },
    )?;
    assert!(Path::new(&core.thumbnail_path(item.id)?).is_file());
    drop(core);

    let reopened = open(&data)?;
    let page = reopened.list_media(LibraryQuery::default())?;
    assert_eq!(page.total, 1);
    assert_eq!(page.items[0].id, item.id);
    let restored = reopened.overlay(overlay.id)?;
    assert_eq!((restored.x, restored.y), (640.5, -12.0));
    assert!(Path::new(&reopened.managed_media_path(item.id)?).is_file());
    Ok(())
}

#[test]
fn core_errors_cross_with_code_message_and_detail() -> Result<(), Box<dyn Error>> {
    let temp = TempDir::new()?;
    let core = open(temp.path())?;

    let Err(MuMoDeskError::Core {
        code,
        message,
        detail,
    }) = core.media_item(MediaId::new())
    else {
        return Err("a missing item must fail".into());
    };
    assert_eq!(code, ErrorCode::NotFound);
    assert!(message.ends_with(" was not found."), "{message}");
    assert!(detail.contains(" not found: "), "{detail}");
    Ok(())
}
