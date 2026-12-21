#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

#[cfg(target_os = "linux")]
mod xwayland {
    use std::env;
    use std::ffi::OsStr;
    use std::os::unix::process::CommandExt as _;
    use std::process::Command;

    pub(super) fn prefer_xwayland() {
        let wayland_display = env::var_os("WAYLAND_DISPLAY");
        let x11_display = env::var_os("DISPLAY");
        let gdk_backend = env::var_os("GDK_BACKEND");
        if !should_reexec(
            wayland_display.as_deref(),
            x11_display.as_deref(),
            gdk_backend.as_deref(),
        ) {
            return;
        }

        let executable = match env::current_exe() {
            Ok(path) => path,
            Err(error) => {
                eprintln!("failed to locate executable for XWayland: {error}");
                return;
            }
        };

        let error = Command::new(executable)
            .args(env::args_os().skip(1))
            .env("GDK_BACKEND", "x11")
            .exec();
        eprintln!("failed to relaunch under XWayland: {error}");
    }

    fn should_reexec(
        wayland_display: Option<&OsStr>,
        x11_display: Option<&OsStr>,
        gdk_backend: Option<&OsStr>,
    ) -> bool {
        has_value(wayland_display) && has_value(x11_display) && !has_value(gdk_backend)
    }

    fn has_value(value: Option<&OsStr>) -> bool {
        value.is_some_and(|text| !text.is_empty())
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn prefers_xwayland_when_wayland_and_x11_are_available() {
            let wayland = Some(OsStr::new("wayland-1"));
            let x11 = Some(OsStr::new(":0"));

            assert!(should_reexec(wayland, x11, None));
        }

        #[test]
        fn skips_reexec_when_gdk_backend_is_already_set() {
            let wayland = Some(OsStr::new("wayland-1"));
            let x11 = Some(OsStr::new(":0"));

            assert!(!should_reexec(wayland, x11, Some(OsStr::new("x11"))));
            assert!(!should_reexec(wayland, x11, Some(OsStr::new("wayland"))));
        }

        #[test]
        fn treats_empty_gdk_backend_as_unset() {
            let wayland = Some(OsStr::new("wayland-1"));
            let x11 = Some(OsStr::new(":0"));

            assert!(should_reexec(wayland, x11, Some(OsStr::new(""))));
        }

        #[test]
        fn skips_reexec_without_wayland_or_xwayland_display() {
            let wayland = Some(OsStr::new("wayland-1"));
            let x11 = Some(OsStr::new(":0"));

            assert!(!should_reexec(None, x11, None));
            assert!(!should_reexec(wayland, None, None));
            assert!(!should_reexec(wayland, Some(OsStr::new("")), None));
        }
    }
}

fn main() {
    #[cfg(target_os = "linux")]
    xwayland::prefer_xwayland();

    lumadesk_lib::run();
}
