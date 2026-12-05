//! Keeps windows from staying tiny after the display changes. When a remote desktop session
//! starts or ends, Windows can switch the resolution and scale of the screen and shrink the
//! windows on it; they do not grow back afterwards. If a window shrinks strongly close in
//! time to such a change, it gets its previous size back (at most a bit less than the
//! screen). Sizes the user chooses by dragging are kept.

use eframe::egui::{self, Vec2, ViewportCommand, ViewportId};

use super::CuneiEditApp;

/// Smallest size of a window, in points.
pub const MIN_WINDOW_SIZE: Vec2 = Vec2::new(400.0, 300.0);

/// Seconds between a display change and a shrinking for them to count as one event.
const NEAR_SECONDS: f64 = 2.0;
/// A window shrinks strongly when its width or height falls below this share of the size
/// before.
const SHRINK: f32 = 0.7;
/// A restored window covers at most this share of the screen.
const SCREEN_SHARE: f32 = 0.9;

/// What a window looks like in one frame.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Snapshot {
    /// Inner size in points.
    pub size: Vec2,
    /// Physical pixels per point of the screen.
    pub scale: f32,
    /// Size of the screen in points, if known.
    pub screen: Option<Vec2>,
    /// Neither minimized, maximized nor in full screen.
    pub normal: bool,
}

/// The size history of one window.
#[derive(Debug, Default)]
pub struct SizeGuard {
    /// Last size the window had for a while.
    good: Option<Vec2>,
    /// Scale and screen size seen last.
    display: Option<(f32, Option<Vec2>)>,
    display_changed_at: Option<f64>,
    /// Time the window shrank strongly, until that is either undone or accepted.
    shrunk_at: Option<f64>,
}

impl SizeGuard {
    /// Takes the window's state at time `now` (in seconds) and returns the size to restore,
    /// if any.
    pub fn update(&mut self, now: f64, snapshot: Snapshot) -> Option<Vec2> {
        let display = (snapshot.scale, snapshot.screen);
        if self.display.is_some_and(|seen| seen != display) {
            self.display_changed_at = Some(now);
        }
        self.display = Some(display);
        if !snapshot.normal {
            // Maximized, minimized and full-screen windows are sized by the system.
            self.shrunk_at = None;
            return None;
        }
        let size = snapshot.size;
        let Some(good) = self.good else {
            self.good = Some(size);
            return None;
        };
        let shrunk = size.x < good.x * SHRINK || size.y < good.y * SHRINK;
        if !shrunk {
            self.good = Some(size);
            self.shrunk_at = None;
            return None;
        }
        let shrunk_at = *self.shrunk_at.get_or_insert(now);
        let near = self
            .display_changed_at
            .is_some_and(|changed| (changed - shrunk_at).abs() <= NEAR_SECONDS);
        if near {
            self.shrunk_at = None;
            self.display_changed_at = None;
            let mut target = good;
            if let Some(screen) = snapshot.screen {
                target = target.min(screen * SCREEN_SHARE);
            }
            let target = target.max(MIN_WINDOW_SIZE);
            self.good = Some(target);
            return (target.x > size.x + 1.0 || target.y > size.y + 1.0).then_some(target);
        }
        if now - shrunk_at > NEAR_SECONDS {
            // No display change came with it: the user made the window smaller.
            self.good = Some(size);
            self.shrunk_at = None;
        }
        None
    }
}

impl CuneiEditApp {
    /// Gives windows that the display change made tiny their size back (Windows only).
    pub(super) fn guard_window_sizes(&mut self, ctx: &egui::Context) {
        if !cfg!(windows) {
            return;
        }
        let (now, snapshots) = ctx.input(|i| {
            let snapshots: Vec<(ViewportId, Snapshot)> = i
                .raw
                .viewports
                .iter()
                .filter_map(|(id, info)| {
                    Some((
                        *id,
                        Snapshot {
                            size: info.inner_rect?.size(),
                            scale: info.native_pixels_per_point?,
                            screen: info.monitor_size,
                            normal: info.minimized != Some(true)
                                && info.maximized != Some(true)
                                && info.fullscreen != Some(true),
                        },
                    ))
                })
                .collect();
            (i.time, snapshots)
        });
        self.window_sizes
            .retain(|id, _| snapshots.iter().any(|(known, _)| known == id));
        for (id, snapshot) in snapshots {
            let guard = self.window_sizes.entry(id).or_default();
            if let Some(size) = guard.update(now, snapshot) {
                ctx.send_viewport_cmd_to(id, ViewportCommand::InnerSize(size));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn window(width: f32, height: f32, scale: f32) -> Snapshot {
        Snapshot {
            size: Vec2::new(width, height),
            scale,
            screen: Some(Vec2::new(2560.0, 1440.0) / scale),
            normal: true,
        }
    }

    #[test]
    fn restores_the_size_after_a_display_change() {
        let mut guard = SizeGuard::default();
        assert_eq!(guard.update(0.0, window(1200.0, 800.0, 1.5)), None);
        // The scale changes, and the window shrinks in the same moment.
        assert_eq!(
            guard.update(10.0, window(400.0, 300.0, 1.0)),
            Some(Vec2::new(1200.0, 800.0))
        );
        // Restored: nothing more to do.
        assert_eq!(guard.update(10.1, window(1200.0, 800.0, 1.0)), None);
    }

    #[test]
    fn also_when_the_window_shrinks_shortly_after_the_change() {
        let mut guard = SizeGuard::default();
        guard.update(0.0, window(1200.0, 800.0, 1.5));
        assert_eq!(guard.update(5.0, window(1200.0, 800.0, 1.0)), None);
        assert_eq!(
            guard.update(6.0, window(300.0, 200.0, 1.0)),
            Some(Vec2::new(1200.0, 800.0))
        );
    }

    #[test]
    fn also_when_the_display_changes_shortly_after_the_window_shrank() {
        let mut guard = SizeGuard::default();
        guard.update(0.0, window(1200.0, 800.0, 1.0));
        assert_eq!(guard.update(5.0, window(400.0, 300.0, 1.0)), None);
        assert_eq!(
            guard.update(5.5, window(400.0, 300.0, 1.25)),
            Some(Vec2::new(1200.0, 800.0))
        );
    }

    #[test]
    fn keeps_a_size_the_user_chose() {
        let mut guard = SizeGuard::default();
        guard.update(0.0, window(1200.0, 800.0, 1.0));
        assert_eq!(guard.update(1.0, window(500.0, 400.0, 1.0)), None);
        assert_eq!(guard.update(4.0, window(500.0, 400.0, 1.0)), None);
        // A display change much later does not bring back the old size.
        assert_eq!(guard.update(30.0, window(500.0, 400.0, 1.5)), None);
        // Slowly dragging smaller is accepted step by step.
        assert_eq!(guard.update(31.0, window(450.0, 350.0, 1.5)), None);
    }

    #[test]
    fn a_restored_window_fits_on_the_screen() {
        let mut guard = SizeGuard::default();
        guard.update(0.0, window(2000.0, 1200.0, 1.0));
        let small_screen = Snapshot {
            screen: Some(Vec2::new(1024.0, 768.0)),
            ..window(400.0, 300.0, 1.0)
        };
        let size = guard.update(1.0, small_screen).unwrap();
        assert!(size.x <= 1024.0 * SCREEN_SHARE && size.y <= 768.0 * SCREEN_SHARE);
        assert!(size.x >= MIN_WINDOW_SIZE.x && size.y >= MIN_WINDOW_SIZE.y);
    }

    #[test]
    fn leaves_maximized_windows_alone() {
        let mut guard = SizeGuard::default();
        guard.update(0.0, window(1200.0, 800.0, 1.5));
        let maximized = Snapshot {
            normal: false,
            ..window(400.0, 300.0, 1.0)
        };
        assert_eq!(guard.update(1.0, maximized), None);
    }
}
