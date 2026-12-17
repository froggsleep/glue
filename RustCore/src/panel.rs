use super::*;
pub fn frame(window: Rect, screen: Rect, width: f64, min_h: f64, gap: f64) -> Rect {
    let w = width.min(screen.w);
    let h = window.h.min(screen.h).max(min_h);
    let y = (window.end().y - h).max(screen.y).min(screen.end().y - h);
    let right = window.end().x + gap;
    let left = window.x - gap - w;
    let x = if right + w <= screen.end().x {
        right
    } else if left >= screen.x {
        left
    } else {
        (window.end().x.min(screen.end().x) - gap - w).max(screen.x)
    };
    Rect { x, y, w, h }
}
#[derive(Default)]
pub struct Motion {
    pub position: Point,
    pub velocity: Point,
    pub goal: Point,
}
impl Motion {
    pub fn step(&mut self, dt: f64) -> bool {
        let x = self.goal.x - self.position.x;
        let y = self.goal.y - self.position.y;
        let v = &mut self.velocity;
        if x.abs() < 0.5 && y.abs() < 0.5 && v.x.abs() < 4. && v.y.abs() < 4. {
            self.position = self.goal;
            *v = Point::default();
            return true;
        }
        let k = 520f64;
        let d = 2. * 0.86 * k.sqrt();
        v.x += (k * x - d * v.x) * dt;
        v.y += (k * y - d * v.y) * dt;
        self.position.x += v.x * dt;
        self.position.y += v.y * dt;
        false
    }
}
fn flip(r: Rect) -> Rect {
    Rect {
        y: unsafe { capture::CGDisplayBounds(capture::CGMainDisplayID()) }.h - r.end().y,
        ..r
    }
}
pub fn under(p: Point) -> Option<(i32, u32, Rect, String)> {
    let f = flip(Rect {
        x: p.x,
        y: p.y,
        ..Rect::default()
    });
    let (pid, id, bounds) = top_window(Point { x: f.x, y: f.y }, true)?;
    let t = Target::bind(pid, id).ok()?;
    if !bounds.close(t.frame().ok()?) {
        return None;
    }
    Some((t.pid, t.id, flip(t.frame().ok()?), t.name))
}
pub fn screen_context(frame: Rect, dir: &Path, max: usize) -> R<V> {
    let _pool = Pool::new();
    let pid = unsafe {
        msg!(
            msg!(
                msg!(class("NSWorkspace"), "sharedWorkspace", P),
                "frontmostApplication",
                P
            ),
            "processIdentifier",
            i32
        )
    };
    let (p, _, _) = capture::capture(None, flip(frame), dir, max)?;
    let target = Obj::application(pid)
        .get("AXFocusedWindow")
        .and_then(Obj::elem)
        .and_then(|e| Target::bind(pid, e.wid()).ok());
    let mut text = String::new();
    if let Some(t) = &target {
        let mut next = 1;
        text = collect(
            t,
            &View::default(),
            &mut next,
            uuid(),
            true,
            false,
            &AtomicBool::new(false),
            &mut ReadCache::default(),
            &[],
        )?
        .page(None, 0)
    }
    Ok(json!({"path":p,"text":text,"wholeScreen":true,"app":ns(app(pid),"localizedName")}))
}
pub struct Highlight {
    win: P,
    last: Option<Rect>,
}
impl Highlight {
    pub fn new() -> Option<Self> {
        unsafe {
            if libc::pthread_main_np() == 0 {
                return None;
            }
            let win = msg!(msg!(class("NSWindow"),"alloc",P),"initWithContentRect:styleMask:backing:defer:",P,Rect=>Rect::default(),usize=>0,usize=>2,bool=>false);
            if win.is_null() {
                return None;
            }
            msg!(win,"setIgnoresMouseEvents:",(),bool=>true);
            msg!(win,"setOpaque:",(),bool=>false);
            msg!(win,"setHasShadow:",(),bool=>false);
            msg!(win,"setReleasedWhenClosed:",(),bool=>false);
            msg!(win,"setLevel:",(),isize=>3);
            msg!(win,"setBackgroundColor:",(),P=>msg!(class("NSColor"),"clearColor",P));
            msg!(msg!(win,"contentView",P),"setWantsLayer:",(),bool=>true);
            Some(Self { win, last: None })
        }
    }
    pub fn show(&mut self, r: Rect, taken: bool) -> bool {
        unsafe {
            let moved = self.last != Some(r);
            self.last = Some(r);
            let f = Rect {
                x: r.x - 3.,
                y: r.y - 3.,
                w: r.w + 6.,
                h: r.h + 6.,
            };
            let layer = msg!(msg!(self.win, "contentView", P), "layer", P);
            let color = msg!(
                class("NSColor"),
                if taken {
                    "secondaryLabelColor"
                } else {
                    "controlAccentColor"
                },
                P
            );
            msg!(layer,"setCornerRadius:",(),f64=>14.);
            msg!(layer,"setBorderWidth:",(),f64=>3.);
            msg!(layer,"setBorderColor:",(),P=>msg!(color,"CGColor",P));
            msg!(layer,"setBackgroundColor:",(),P=>msg!(msg!(color,"colorWithAlphaComponent:",P,f64=>if taken{0.}else{0.1}),"CGColor",P));
            msg!(self.win,"setFrame:display:",(),Rect=>f,bool=>true);
            if moved {
                msg!(self.win, "orderFrontRegardless", ())
            }
            moved
        }
    }
    pub fn hide(&mut self) {
        self.last = None;
        unsafe { msg!(self.win,"orderOut:",(),P=>std::ptr::null()) }
    }
}
impl Drop for Highlight {
    fn drop(&mut self) {
        self.hide();
        unsafe { msg!(self.win, "release", ()) }
    }
}
extern "C" {
    fn CGPreflightListenEventAccess() -> bool;
    fn CGRequestListenEventAccess() -> bool;
}
pub fn input_monitoring() -> bool {
    unsafe { CGPreflightListenEventAccess() }
}
pub fn request_input_monitoring() -> bool {
    unsafe { CGRequestListenEventAccess() }
}
