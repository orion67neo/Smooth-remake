//! The desktop picture: which it is, what it looks like, and changing it.
use crate::image::{self, Pixels};
use crate::util::take;
use windows::core::*;
use windows::Win32::Foundation::RECT;
use windows::Win32::System::Com::*;
use windows::Win32::UI::Shell::*;

fn desktop() -> Result<IDesktopWallpaper> {
    unsafe { CoCreateInstance(&DesktopWallpaper, None, CLSCTX_ALL) }
}

/// The picture shown at a point of the desktop, or a plain colour if there is none.
pub enum Picture {
    File(String),
    Colour(u8, u8, u8),
}
pub fn current(x: i32, y: i32) -> Picture {
    let read = || -> Result<Picture> {
        unsafe {
            let d = desktop()?;
            let mut path = String::new();
            for i in 0..d.GetMonitorDevicePathCount()? {
                let m = d.GetMonitorDevicePathAt(i)?;
                let r: RECT = d.GetMonitorRECT(PCWSTR(m.0)).unwrap_or_default();
                let here = x >= r.left && x < r.right && y >= r.top && y < r.bottom;
                let p = if here { d.GetWallpaper(PCWSTR(m.0)).map(take).unwrap_or_default() } else { String::new() };
                CoTaskMemFree(Some(m.0 as _));
                if here {
                    path = p;
                    break;
                }
            }
            if path.is_empty() {
                path = d.GetWallpaper(PCWSTR::null()).map(take).unwrap_or_default();
            }
            if !path.is_empty() && std::path::Path::new(&path).is_file() {
                return Ok(Picture::File(path));
            }
            // Live wallpapers leave a copy of a frame here, and so does Windows itself.
            if let Some(a) = std::env::var_os("APPDATA") {
                let p = std::path::Path::new(&a).join(r"Microsoft\Windows\Themes\TranscodedWallpaper");
                if !path.is_empty() && p.is_file() {
                    return Ok(Picture::File(p.to_string_lossy().into_owned()));
                }
            }
            let c = d.GetBackgroundColor()?.0;
            Ok(Picture::Colour(c as u8, (c >> 8) as u8, (c >> 16) as u8))
        }
    };
    read().unwrap_or(Picture::Colour(20, 22, 30))
}

/// The desktop at `w`×`h`, cropped the way Windows fills the screen.
pub fn crop_pixels(i: &Pixels, w: u32, h: u32, fx: f32, fy: f32, zoom: f32) -> Pixels {
    let zoom = zoom.max(1.0);
    let fit = (w as f32 / i.w as f32).min(h as f32 / i.h as f32);
    let scale = if zoom <= 1.001 { fit } else { (w as f32 / i.w as f32).max(h as f32 / i.h as f32) * zoom };
    let (sw, sh) = ((w as f32 / scale).min(i.w as f32) as u32, (h as f32 / scale).min(i.h as f32) as u32);
    let max_x = i.w.saturating_sub(sw);
    let max_y = i.h.saturating_sub(sh);
    let (x, y) = ((max_x as f32 * fx.clamp(0.0, 1.0)) as u32, (max_y as f32 * fy.clamp(0.0, 1.0)) as u32);
    let dw = (sw as f32 * scale) as u32;
    let dh = (sh as f32 * scale) as u32;
    let dx = (w.saturating_sub(dw)) / 2;
    let dy = (h.saturating_sub(dh)) / 2;
    let mut out = vec![0u8; (w * h * 4) as usize];
    for r in 0..dh.min(h) {
        let sy = (y + (r as f32 / scale) as u32).min(i.h - 1);
        for c in 0..dw.min(w) {
            let sx = (x + (c as f32 / scale) as u32).min(i.w - 1);
            let at = ((sy * i.w + sx) * 4) as usize;
            let to = (((r + dy) * w + c + dx) * 4) as usize;
            out[to..to + 4].copy_from_slice(&i.bgra[at..at + 4]);
        }
    }
    Pixels { w, h, bgra: out }
}

pub fn pixels(p: &Picture, w: u32, h: u32) -> Pixels {
    pixels_focused(p, w, h, 0.5, 0.5, 1.0)
}
pub fn pixels_focused(p: &Picture, w: u32, h: u32, fx: f32, fy: f32, zoom: f32) -> Pixels {
    let plain = |r: u8, g: u8, b: u8| Pixels { w, h, bgra: [b, g, r, 255].repeat((w * h) as usize) };
    match p {
        Picture::Colour(r, g, b) => plain(*r, *g, *b),
        Picture::File(f) => match image::load(f, w.max(h) * 2) {
            Ok(i) => crop_pixels(&i, w, h, fx, fy, zoom),
            Err(_) => plain(20, 22, 30),
        },
    }
}

pub fn set(path: &str) -> bool {
    unsafe { desktop().and_then(|d| d.SetWallpaper(PCWSTR::null(), &HSTRING::from(path))).is_ok() }
}

/// Pictures to choose from: next to the current one, in Pictures\Wallpapers, and the ones that come with Windows.
pub fn choices(max: usize) -> Vec<String> {
    let mut dirs = vec![];
    if let Picture::File(f) = current(0, 0) {
        dirs.extend(std::path::Path::new(&f).parent().filter(|p| !p.ends_with("Themes")).map(|p| p.to_path_buf()));
    }
    if let Some(h) = std::env::var_os("USERPROFILE") {
        dirs.push(std::path::Path::new(&h).join(r"Pictures\Wallpapers"));
    }
    if let Some(w) = std::env::var_os("WINDIR") {
        let web = std::path::Path::new(&w).join(r"Web\Wallpaper");
        dirs.extend(std::fs::read_dir(web).into_iter().flatten().flatten().map(|d| d.path()));
    }
    let mut out: Vec<String> = vec![];
    for d in dirs {
        let mut v: Vec<_> = std::fs::read_dir(d)
            .into_iter()
            .flatten()
            .flatten()
            .map(|f| f.path())
            .filter(|p| p.extension().is_some_and(|e| ["jpg", "jpeg", "png", "bmp", "webp", "jxl"].contains(&e.to_string_lossy().to_lowercase().as_str())))
            .map(|p| p.to_string_lossy().into_owned())
            .collect();
        v.sort();
        for p in v {
            if !out.contains(&p) {
                out.push(p);
            }
        }
    }
    out.truncate(max);
    out
}
