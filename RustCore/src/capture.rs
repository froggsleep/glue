//! ScreenCaptureKit completion handlers run independently of the session worker.
use super::*;
use block2::RcBlock;
use std::sync::mpsc;
#[link(name = "ScreenCaptureKit", kind = "framework")]
extern "C" {}
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn CGImageRelease(p: P);
    fn CGImageRetain(p: P) -> P;
    pub fn CGMainDisplayID() -> u32;
    pub fn CGDisplayBounds(i: u32) -> Rect;
}
extern "C" {
    fn objc_retain(p: P) -> P;
    fn objc_release(p: P);
}
struct Held(P, bool);
impl Drop for Held {
    fn drop(&mut self) {
        unsafe {
            if self.1 {
                CGImageRelease(self.0)
            } else {
                objc_release(self.0)
            }
        }
    }
}
// Error and result pointers belong to the callback. Transfer a +1 copy to exactly one receiver.
unsafe fn callback(image: bool, invoke: impl FnOnce(P)) -> R<Held> {
    let (tx, rx) = mpsc::sync_channel(1);
    let b = RcBlock::new(move |v: P, e: P| {
        if v.is_null() || !e.is_null() {
            let _ = tx.send(0usize);
            return;
        }
        let val = if image {
            CGImageRetain(v)
        } else {
            objc_retain(v)
        };
        if tx.send(val as usize).is_err() {
            drop(Held(val, image))
        }
    });
    invoke(RcBlock::as_ptr(&b) as *const () as P);
    let p = rx.recv_timeout(ms(8000)).unwrap_or(0) as P;
    if p.is_null() {
        return Err(err(
            "capture_failed",
            "ScreenCaptureKit did not return a picture",
        ));
    }
    Ok(Held(p, image))
}
pub fn windows(e: &Obj, depth: usize, out: &mut Vec<Rect>, budget: &mut usize) {
    if depth > 5 || *budget == 0 {
        return;
    }
    *budget -= 1;
    let role = e.text("AXRole");
    if role.as_deref() == Some("AXWebArea") {
        return;
    }
    if (depth == 1 && matches!(role.as_deref(), Some("AXSheet" | "AXPopover")))
        || role.as_deref() == Some("AXMenu")
    {
        if let Some(r) = e.frame() {
            out.push(r)
        }
    }
    for c in e.children("AXChildren") {
        windows(&c, depth + 1, out, budget)
    }
}
unsafe fn iter(p: P) -> impl Iterator<Item = P> {
    (0..msg!(p, "count", usize)).map(move |i| msg!(p,"objectAtIndex:",P,usize=>i))
}
pub fn capture(
    target: Option<&Target>,
    screen: Rect,
    dir: &Path,
    max: usize,
) -> R<(PathBuf, Rect, f64)> {
    unsafe {
        if !CGPreflightScreenCaptureAccess() {
            return Err(err(
                "permission_required",
                "Screen Recording permission is needed; turn it on in glue Settings",
            ));
        }
        let content = callback(
            false,
            |b| msg!(class("SCShareableContent"),"getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:",(),bool=>target.is_some(),bool=>target.is_none(),P=>b),
        )?;
        let config = Held(msg!(class("SCStreamConfiguration"), "new", P), false);
        msg!(config.0,"setShowsCursor:",(),bool=>false);
        let make = || msg!(class("SCContentFilter"), "alloc", P);
        let display = |r: Rect| {
            iter(msg!(content.0, "displays", P))
                .find(|d| {
                    r.intersect(msg!(*d, "frame", Rect)).w > 0.
                        && r.intersect(msg!(*d, "frame", Rect)).h > 0.
                })
                .ok_or(err("capture_failed", "display missing"))
        };
        let (filter, area) = if let Some(t) = target {
            t.valid()?;
            let r = t.frame()?;
            let candidates: Vec<_> = iter(msg!(content.0, "windows", P))
                .filter(|w| msg!(msg!(*w, "owningApplication", P), "processID", i32) == t.pid)
                .collect();
            let w = *candidates
                .iter()
                .find(|&&w| msg!(w, "windowID", u32) == t.id && msg!(w, "frame", Rect).close(r))
                .ok_or(err("capture_failed", "window moved"))?;
            let mut others = vec![];
            windows(&t.win, 0, &mut others, &mut 600);
            let mut shown = vec![w];
            let mut area = r;
            for b in others {
                let m: Vec<_> = candidates
                    .iter()
                    .filter(|&&z| z != w && msg!(z, "frame", Rect).close(b))
                    .collect();
                if m.len() == 1 {
                    shown.push(*m[0]);
                    area = area.union(b)
                }
            }
            if area == r {
                (
                    msg!(make(),"initWithDesktopIndependentWindow:",P,P=>w),
                    area,
                )
            } else {
                let d = display(area)?;
                let df = msg!(d, "frame", Rect);
                msg!(config.0,"setSourceRect:",(),Rect=>Rect{x:area.x-df.x,y:area.y-df.y,..area});
                (
                    msg!(make(),"initWithDisplay:includingWindows:",P,P=>d,P=>list(&shown).0),
                    area,
                )
            }
        } else {
            let d = display(screen)?;
            let mine: Vec<_> = iter(msg!(content.0, "applications", P))
                .filter(|&a| msg!(a, "processID", i32) == std::process::id() as i32)
                .collect();
            (
                msg!(make(),"initWithDisplay:excludingApplications:exceptingWindows:",P,P=>d,P=>list(&mine).0,P=>list(&[]).0),
                msg!(d, "frame", Rect),
            )
        };
        if filter.is_null() {
            return Err(err("capture_failed", "filter unavailable"));
        }
        let f = Held(filter, false);
        let scale = (msg!(f.0, "pointPixelScale", f32) as f64)
            .min(max.clamp(1, 16384) as f64 / area.w.max(area.h));
        let width = (area.w * scale) as usize;
        msg!(config.0,"setWidth:",(),usize=>width);
        msg!(config.0,"setHeight:",(),usize=>(area.h*scale) as usize);
        let image = callback(
            true,
            |b| msg!(class("SCScreenshotManager"),"captureImageWithFilter:configuration:completionHandler:",(),P=>f.0,P=>config.0,P=>b),
        )?;
        let rep = Held(
            msg!(msg!(class("NSBitmapImageRep"),"alloc",P),"initWithCGImage:",P,P=>image.0),
            false,
        );
        let png = msg!(rep.0,"representationUsingType:properties:",P,usize=>4,P=>msg!(class("NSDictionary"),"dictionary",P));
        let n = msg!(png, "length", usize);
        let p = msg!(png, "bytes", P);
        if p.is_null() || n < 8 {
            return Err(err("capture_failed", "PNG encoding failed"));
        }
        if let Some(t) = target {
            t.valid()?
        }
        std::fs::create_dir_all(dir)?;
        let path = dir.join(format!("window-{}.png", uuid()));
        use std::os::unix::fs::OpenOptionsExt;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)?;
        file.write_all(std::slice::from_raw_parts(p as *const u8, n))?;
        Ok((path, area, width as f64 / area.w))
    }
}
