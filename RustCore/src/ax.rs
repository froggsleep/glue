//! macOS CF and AX boundary. All AX handles are retained, thread-local and released on drop.
use super::*;
use std::{
    ffi::{c_void, CString},
    hash::{Hash, Hasher},
    ptr::null,
};
pub type P = *const c_void;
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}
impl Rect {
    pub fn end(self) -> Point {
        Point {
            x: self.x + self.w,
            y: self.y + self.h,
        }
    }
    pub fn center(self) -> Point {
        Point {
            x: self.x + self.w / 2.,
            y: self.y + self.h / 2.,
        }
    }
    pub fn contains(self, p: Point) -> bool {
        p.x >= self.x && p.x < self.end().x && p.y >= self.y && p.y < self.end().y
    }
    pub fn intersect(self, b: Self) -> Self {
        let x = self.x.max(b.x);
        let y = self.y.max(b.y);
        Self {
            x,
            y,
            w: (self.end().x.min(b.end().x) - x).max(0.),
            h: (self.end().y.min(b.end().y) - y).max(0.),
        }
    }
    pub fn union(self, b: Self) -> Self {
        let x = self.x.min(b.x);
        let y = self.y.min(b.y);
        Self {
            x,
            y,
            w: self.end().x.max(b.end().x) - x,
            h: self.end().y.max(b.end().y) - y,
        }
    }
    pub fn close(self, b: Self) -> bool {
        (self.x - b.x).abs() + (self.y - b.y).abs() + (self.w - b.w).abs() + (self.h - b.h).abs()
            < 8.
    }
}
#[repr(C)]
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct Range(pub isize, pub isize);
#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFGetTypeID(p: P) -> usize;
    fn CFEqual(a: P, b: P) -> u8;
    fn CFHash(p: P) -> usize;
    fn CFRetain(p: P) -> P;
    fn CFRelease(p: P);
    fn CFStringGetTypeID() -> usize;
    fn CFStringCreateWithBytes(a: P, b: *const u8, n: isize, enc: u32, ext: u8) -> P;
    fn CFStringGetLength(s: P) -> isize;
    fn CFStringGetCharacters(p: P, r: Range, buf: *mut u16);
    fn CFArrayCreate(a: P, values: *const P, n: isize, cb: P) -> P;
    fn CFArrayGetCount(p: P) -> isize;
    fn CFArrayGetTypeID() -> usize;
    fn CFArrayGetValueAtIndex(p: P, i: isize) -> P;
    fn CFBooleanGetTypeID() -> usize;
    fn CFBooleanGetValue(p: P) -> u8;
    fn CFNumberGetTypeID() -> usize;
    fn CFNumberGetValue(p: P, kind: i32, v: *mut f64) -> u8;
    fn CFNumberCreate(a: P, kind: i32, v: *const f64) -> P;
    pub static kCFBooleanTrue: P;
    pub static kCFBooleanFalse: P;
    static kCFTypeArrayCallBacks: u8;
    static kCFRunLoopDefaultMode: P;
    fn CFRunLoopGetCurrent() -> P;
    fn CFRunLoopAddSource(r: P, s: P, mode: P);
    fn CFRunLoopRemoveSource(r: P, s: P, mode: P);
    fn CFRunLoopRunInMode(m: P, s: f64, stop: u8) -> i32;
}
#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    pub fn AXIsProcessTrusted() -> bool;
    fn AXUIElementCreateApplication(pid: i32) -> P;
    fn AXUIElementCreateSystemWide() -> P;
    fn AXUIElementGetPid(e: P, pid: *mut i32) -> i32;
    fn AXUIElementGetTypeID() -> usize;
    fn AXUIElementCopyAttributeValue(e: P, k: P, v: *mut P) -> i32;
    fn AXUIElementCopyMultipleAttributeValues(e: P, k: P, o: u32, v: *mut P) -> i32;
    fn AXUIElementCopyActionNames(e: P, v: *mut P) -> i32;
    fn AXUIElementCopyElementAtPosition(e: P, x: f32, y: f32, v: *mut P) -> i32;
    fn AXUIElementSetAttributeValue(e: P, k: P, v: P) -> i32;
    fn AXUIElementPerformAction(e: P, a: P) -> i32;
    fn AXUIElementSetMessagingTimeout(e: P, t: f32) -> i32;
    fn _AXUIElementGetWindow(e: P, n: *mut u32) -> i32;
    fn AXValueGetTypeID() -> usize;
    fn AXValueGetType(e: P) -> u32;
    fn AXValueGetValue(e: P, t: u32, out: *mut c_void) -> bool;
    fn AXValueCreate(t: u32, v: P) -> P;
    fn AXObserverCreate(pid: i32, cb: unsafe extern "C" fn(P, P, P, P), out: *mut P) -> i32;
    fn AXObserverAddNotification(o: P, e: P, n: P, p: P) -> i32;
    fn AXObserverGetRunLoopSource(o: P) -> P;
}
#[link(name = "AppKit", kind = "framework")]
extern "C" {}
#[link(name = "objc")]
extern "C" {
    fn objc_getClass(s: *const i8) -> P;
    fn sel_registerName(s: *const i8) -> P;
    pub fn objc_msgSend();
    fn objc_autoreleasePoolPush() -> P;
    fn objc_autoreleasePoolPop(p: P);
}
pub struct Pool(P);
impl Pool {
    pub fn new() -> Self {
        unsafe { Self(objc_autoreleasePoolPush()) }
    }
}
impl Drop for Pool {
    fn drop(&mut self) {
        unsafe { objc_autoreleasePoolPop(self.0) }
    }
}
pub fn class(name: &str) -> P {
    unsafe { objc_getClass(CString::new(name).unwrap().as_ptr()) }
}
pub fn sel(name: &str) -> P {
    unsafe { sel_registerName(CString::new(name).unwrap().as_ptr()) }
}
// Provide exact ABI signatures for objc_msgSend on arm64.
macro_rules! msg{($p:expr,$s:expr,$r:ty $(,$t:ty=>$arg:expr)*)=>{{
 let f:unsafe extern "C" fn(P,P $(,$t)*)->$r=std::mem::transmute(objc_msgSend as *const ());
 f($p,sel($s) $(,$arg)*)
}}}
pub(crate) use msg;
pub fn app(pid: i32) -> P {
    unsafe {
        msg!(class("NSRunningApplication"),"runningApplicationWithProcessIdentifier:",P,i32=>pid)
    }
}
pub fn ns(p: P, k: &str) -> String {
    unsafe {
        let q = msg!(p, k, P);
        Obj::borrow(q).and_then(|o| o.string()).unwrap_or_default()
    }
}
pub fn uuid() -> String {
    unsafe { ns(msg!(class("NSUUID"), "UUID", P), "UUIDString") }
}
pub fn instances(id: &str) -> usize {
    unsafe {
        msg!(
            msg!(class("NSRunningApplication"),"runningApplicationsWithBundleIdentifier:",P,P=>s(id).0),
            "count",
            usize
        )
    }
}
#[derive(Debug)]
pub struct Obj(pub P);
impl Clone for Obj {
    fn clone(&self) -> Self {
        unsafe { Self(CFRetain(self.0)) }
    }
}
impl Drop for Obj {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) }
    }
}
impl PartialEq for Obj {
    fn eq(&self, b: &Self) -> bool {
        self.0 == b.0 || unsafe { CFEqual(self.0, b.0) != 0 }
    }
}
impl Eq for Obj {}
impl Hash for Obj {
    fn hash<H: Hasher>(&self, h: &mut H) {
        unsafe { CFHash(self.0) }.hash(h)
    }
}
pub fn s(k: &str) -> Obj {
    unsafe {
        Obj::owned(CFStringCreateWithBytes(
            null(),
            k.as_ptr(),
            k.len() as isize,
            0x08000100,
            0,
        ))
        .unwrap()
    }
}
pub fn boolean(b: bool) -> Obj {
    unsafe { Obj::borrow(if b { kCFBooleanTrue } else { kCFBooleanFalse }).unwrap() }
}
pub fn number(x: f64) -> Obj {
    unsafe { Obj::owned(CFNumberCreate(null(), 6, &x)).unwrap() }
}
pub fn range(r: Range) -> Obj {
    unsafe { Obj::owned(AXValueCreate(4, &r as *const Range as P)).unwrap() }
}
pub fn list(a: &[P]) -> Obj {
    unsafe {
        Obj::owned(CFArrayCreate(
            null(),
            a.as_ptr(),
            a.len() as isize,
            &kCFTypeArrayCallBacks as *const u8 as P,
        ))
        .unwrap()
    }
}
impl Obj {
    pub unsafe fn owned(p: P) -> Option<Self> {
        if p.is_null() {
            None
        } else {
            Some(Self(p))
        }
    }
    pub unsafe fn borrow(p: P) -> Option<Self> {
        if p.is_null() {
            None
        } else {
            Self::owned(CFRetain(p))
        }
    }
    fn kind(&self) -> usize {
        unsafe { CFGetTypeID(self.0) }
    }
    pub fn string(&self) -> Option<String> {
        unsafe {
            let k = self.kind();
            if k == CFBooleanGetTypeID() {
                return Some((CFBooleanGetValue(self.0) != 0).to_string());
            }
            if k == CFNumberGetTypeID() {
                let mut x = 0.;
                CFNumberGetValue(self.0, 6, &mut x);
                return Some(x.to_string());
            }
            if k != CFStringGetTypeID() {
                return None;
            }
            let len = CFStringGetLength(self.0);
            let mut a = vec![0u16; len as usize];
            CFStringGetCharacters(self.0, Range(0, len), a.as_mut_ptr());
            Some(String::from_utf16_lossy(&a))
        }
    }
    pub fn array(&self) -> Vec<Self> {
        unsafe {
            if self.kind() != CFArrayGetTypeID() {
                return vec![];
            }
            (0..CFArrayGetCount(self.0))
                .filter_map(|i| Self::borrow(CFArrayGetValueAtIndex(self.0, i)))
                .collect()
        }
    }
    pub fn elem(self) -> Option<Self> {
        (self.kind() == unsafe { AXUIElementGetTypeID() }).then_some(self)
    }
    pub(crate) fn decode<T: Default>(&self, t: u32) -> Option<T> {
        unsafe {
            if self.kind() != AXValueGetTypeID() || AXValueGetType(self.0) != t {
                return None;
            }
            let mut v = T::default();
            AXValueGetValue(self.0, t, (&mut v as *mut T).cast()).then_some(v)
        }
    }
    pub fn point(&self, t: u32) -> Option<Point> {
        if !matches!(t, 1 | 2) {
            return None;
        }
        self.decode(t)
    }
    pub fn selected(&self) -> Option<Range> {
        self.get("AXSelectedTextRange")?.decode(4)
    }
    pub fn application(pid: i32) -> Self {
        unsafe {
            let e = Self(AXUIElementCreateApplication(pid));
            AXUIElementSetMessagingTimeout(e.0, 1.);
            e
        }
    }
    pub fn under(p: Point) -> Option<Self> {
        unsafe {
            let root = Self(AXUIElementCreateSystemWide());
            let mut v = null();
            AXUIElementCopyElementAtPosition(root.0, p.x as f32, p.y as f32, &mut v);
            Self::owned(v)?.elem()
        }
    }
    pub fn pid(&self) -> i32 {
        unsafe {
            let mut n = 0;
            AXUIElementGetPid(self.0, &mut n);
            n
        }
    }
    pub fn wid(&self) -> u32 {
        unsafe {
            let mut n = 0;
            if _AXUIElementGetWindow(self.0, &mut n) != 0 {
                0
            } else {
                n
            }
        }
    }
    pub fn get(&self, k: &str) -> Option<Self> {
        self.get_status(k, &mut 0)
    }
    // Only failures of required attributes belong on an error. Optional
    // probes routinely return AXErrorNoValue or AXErrorAttributeUnsupported.
    pub fn get_status(&self, k: &str, status: &mut i32) -> Option<Self> {
        unsafe {
            let mut v = null();
            *status = AXUIElementCopyAttributeValue(self.0, s(k).0, &mut v);
            Self::owned(v).filter(|_| *status == 0)
        }
    }
    pub fn many(&self, keys: &Self) -> Vec<Self> {
        unsafe {
            let mut v = null();
            let start = Instant::now();
            let rc = AXUIElementCopyMultipleAttributeValues(self.0, keys.0, 0, &mut v);
            if start.elapsed() > ms(250) {
                AXUIElementSetMessagingTimeout(self.0, 1.);
            }
            Self::owned(v)
                .filter(|_| rc == 0)
                .map(|a| a.array())
                .unwrap_or_default()
        }
    }
    pub fn children(&self, k: &str) -> Vec<Self> {
        self.get(k)
            .map(|a| a.array().into_iter().filter_map(Self::elem).collect())
            .unwrap_or_default()
    }
    pub fn text(&self, k: &str) -> Option<String> {
        self.get(k)?.string()
    }
    pub fn yes(&self, k: &str) -> bool {
        matches!(self.text(k).as_deref(), Some("true" | "1"))
    }
    pub fn frame(&self) -> Option<Rect> {
        self.frame_status(&mut 0)
    }
    pub fn frame_status(&self, status: &mut i32) -> Option<Rect> {
        let p = self.get_status("AXPosition", status)?.point(1)?;
        let z = self.get_status("AXSize", status)?.point(2)?;
        Some(Rect {
            x: p.x,
            y: p.y,
            w: z.x,
            h: z.y,
        })
    }
    pub fn in_window(&self, w: &Obj) -> bool {
        if self.pid() != w.pid() {
            return false;
        }
        if self == w {
            return true;
        }
        if let Some(q) = self.get("AXWindow").and_then(Self::elem) {
            return &q == w || q.get("AXParent").as_ref() == Some(w);
        }
        let mut e = self.clone();
        for _ in 0..48 {
            let Some(q) = e.get("AXParent").and_then(Self::elem) else {
                return false;
            };
            if &q == w {
                return true;
            }
            e = q;
        }
        false
    }
    pub fn actions(&self) -> Vec<String> {
        unsafe {
            let mut v = null();
            AXUIElementCopyActionNames(self.0, &mut v);
            let names: Vec<String> = Self::owned(v)
                .map(|a| a.array().iter().filter_map(Self::string).collect())
                .unwrap_or_default();
            diagnostics::actions(self, &names);
            names
        }
    }
    #[track_caller]
    pub fn write(&self, key: &str, v: Option<&Self>) -> R<()> {
        let k = s(key);
        diagnostics::route(match key {
            "AXPress" => "axPress",
            "AXRaise" => "axRaise",
            "AXFocused" | "AXFrontmost" => "axFocus",
            "AXValue" => "axValue",
            "AXSelectedText" => "axText",
            "AXSelected"
            | "AXSelectedRows"
            | "AXSelectedChildren"
            | "AXSelectedCells"
            | "AXSelectedTextRange"
            | "AXSelectedTextRanges" => "axSelection",
            _ if v.is_some() => "axWrite",
            _ => "axAction",
        });
        if key != "AXFocused" && key != "AXManualAccessibility" && key != "AXEnhancedUserInterface"
        {
            sending()
        }
        let rc = unsafe {
            match v {
                Some(x) => AXUIElementSetAttributeValue(self.0, k.0, x.0),
                None => AXUIElementPerformAction(self.0, k.0),
            }
        };
        mark("input_returned");
        if rc == 0 {
            Ok(())
        } else {
            Err(ax_failure(key, rc))
        }
    }
}
#[track_caller]
pub(super) fn ax_failure(key: &str, rc: i32) -> Error {
    err("ax_error", format!("{} returned {}", key, rc))
        .reason("Accessibility returned an error for the requested action.")
        .ax(rc)
}

#[derive(Default)]
pub struct Change {
    pub count: u64,
    pub last: Option<Instant>,
    pub dirty: Vec<(Obj, String)>,
}
unsafe extern "C" fn notify(_: P, e: P, n: P, ctx: P) {
    let c = &mut *(ctx as *mut Change);
    c.count += 1;
    c.last = Some(Instant::now());
    if c.dirty.len() < 1024 {
        if let Some(x) = Obj::borrow(e) {
            c.dirty.push((
                x,
                Obj::borrow(n).and_then(|n| n.string()).unwrap_or_default(),
            ))
        }
    }
}
pub struct Observer {
    obj: Option<Obj>,
    pub data: Box<std::cell::UnsafeCell<Change>>,
    run: P,
}
impl Observer {
    pub fn new(pid: i32, root: &Obj, win: &Obj) -> Self {
        unsafe {
            let data = Box::new(std::cell::UnsafeCell::new(Change::default()));
            let mut p = null();
            let mut ok = false;
            let run = CFRunLoopGetCurrent();
            AXObserverCreate(pid, notify, &mut p);
            let mut obj = Obj::owned(p);
            if let Some(o) = &obj {
                for e in [root, win] {
                    for name in [
                        "AXLayoutChanged",
                        "AXValueChanged",
                        "AXUIElementDestroyed",
                        "AXCreated",
                        "AXFocusedUIElementChanged",
                        "AXTitleChanged",
                        "AXSelectedChildrenChanged",
                        "AXRowCountChanged",
                        "AXWindowResized",
                        "AXWindowMoved",
                        "AXWindowMiniaturized",
                        "AXWindowDeminiaturized",
                    ] {
                        ok |= AXObserverAddNotification(o.0, e.0, s(name).0, data.get() as P) == 0;
                    }
                }
                if ok {
                    CFRunLoopAddSource(run, AXObserverGetRunLoopSource(o.0), kCFRunLoopDefaultMode)
                } else {
                    obj = None
                }
            }
            Self { obj, data, run }
        }
    }
    pub fn active(&self) -> bool {
        self.obj.is_some()
    }
    pub fn changes(&self) -> (u64, Option<Instant>) {
        unsafe {
            let c = &*self.data.get();
            (c.count, c.last)
        }
    }
    pub fn pending(&self) -> Vec<(Obj, String)> {
        unsafe { (*self.data.get()).dirty.clone() }
    }
    pub fn dirty(&self) -> Vec<(Obj, String)> {
        unsafe { std::mem::take(&mut (*self.data.get()).dirty) }
    }
}
impl Drop for Observer {
    fn drop(&mut self) {
        if let Some(o) = &self.obj {
            unsafe {
                CFRunLoopRemoveSource(
                    self.run,
                    AXObserverGetRunLoopSource(o.0),
                    kCFRunLoopDefaultMode,
                )
            }
        }
    }
}
pub fn pump(d: Duration) {
    unsafe {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, d.as_secs_f64(), 0);
    }
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGWindowListCopyWindowInfo(options: u32, window: u32) -> P;
    fn CGRectMakeWithDictionaryRepresentation(dict: P, out: *mut Rect) -> bool;
    fn CFDictionaryGetValue(dict: P, key: P) -> P;
    static kCGWindowLayer: P;
    static kCGWindowAlpha: P;
    static kCGWindowNumber: P;
    static kCGWindowOwnerPID: P;
    static kCGWindowBounds: P;
}
// WindowServer ordering includes windows without an accessibility node.
pub fn top_window(p: Point, drop_target: bool) -> Option<(i32, u32, Rect)> {
    unsafe {
        let all = Obj::owned(CGWindowListCopyWindowInfo(1 | 16, 0))?;
        for d in all.array() {
            let get = |k: P| Obj::borrow(CFDictionaryGetValue(d.0, k)).and_then(|x| x.string());
            let layer = get(kCGWindowLayer)
                .and_then(|x| x.parse::<i32>().ok())
                .unwrap_or(0);
            let alpha = get(kCGWindowAlpha)
                .and_then(|x| x.parse::<f64>().ok())
                .unwrap_or(1.);
            if !(0..20).contains(&layer) || alpha <= 0.05 {
                continue;
            }
            let bounds = CFDictionaryGetValue(d.0, kCGWindowBounds);
            let mut r = Rect::default();
            if bounds.is_null()
                || !CGRectMakeWithDictionaryRepresentation(bounds, &mut r)
                || !r.contains(p)
            {
                continue;
            }
            let pid = get(kCGWindowOwnerPID)?.parse::<i32>().ok()?;
            if drop_target && (layer != 0 || pid == std::process::id() as i32) {
                continue;
            }
            return Some((pid, get(kCGWindowNumber)?.parse().ok()?, r));
        }
        None
    }
}
impl Obj {
    pub fn url_string(&self) -> Option<String> {
        extern "C" {
            fn CFURLGetTypeID() -> usize;
            fn CFURLGetString(url: P) -> P;
        }
        unsafe {
            if self.kind() == CFURLGetTypeID() {
                Self::borrow(CFURLGetString(self.0))?.string()
            } else {
                self.string()
            }
        }
    }
    pub fn param(&self, k: &str, r: Range) -> Option<Self> {
        self.param_result(k, r).1
    }
    pub fn param_result(&self, k: &str, r: Range) -> (i32, Option<Self>) {
        extern "C" {
            fn AXUIElementCopyParameterizedAttributeValue(e: P, k: P, r: P, v: *mut P) -> i32;
        }
        let mut v = null();
        unsafe {
            let rc = AXUIElementCopyParameterizedAttributeValue(self.0, s(k).0, range(r).0, &mut v);
            (rc, Self::owned(v).filter(|_| rc == 0))
        }
    }
}
impl Obj {
    pub fn settable(&self, k: &str) -> bool {
        extern "C" {
            fn AXUIElementIsAttributeSettable(e: P, k: P, yes: *mut u8) -> i32;
        }
        let mut yes = 0;
        let ok = unsafe { AXUIElementIsAttributeSettable(self.0, s(k).0, &mut yes) == 0 };
        if ok && k == "AXValue" {
            diagnostics::settable(self, yes != 0);
        }
        ok && yes != 0
    }
}
// Subtract every opaque front window before deciding the entire page is covered.
pub fn any_visible(pid: i32, id: u32, r: Rect) -> bool {
    unsafe {
        let Some(all) = Obj::owned(CGWindowListCopyWindowInfo(1 | 16, 0)) else {
            return false;
        };
        let mut pieces = vec![r];
        for d in all.array() {
            let get = |k: P| Obj::borrow(CFDictionaryGetValue(d.0, k)).and_then(|v| v.string());
            if get(kCGWindowNumber).and_then(|v| v.parse::<u32>().ok()) == Some(id)
                && get(kCGWindowOwnerPID).and_then(|v| v.parse::<i32>().ok()) == Some(pid)
            {
                return !pieces.is_empty();
            }
            if get(kCGWindowAlpha)
                .and_then(|v| v.parse::<f64>().ok())
                .unwrap_or(1.)
                < 0.99
            {
                continue;
            }
            let b = CFDictionaryGetValue(d.0, kCGWindowBounds);
            let mut f = Rect::default();
            if b.is_null() || !CGRectMakeWithDictionaryRepresentation(b, &mut f) {
                continue;
            }
            let mut next = vec![];
            for p in pieces {
                let q = p.intersect(f);
                if q.w <= 0. || q.h <= 0. {
                    next.push(p);
                    continue;
                }
                next.extend(
                    [
                        Rect { w: q.x - p.x, ..p },
                        Rect {
                            x: q.end().x,
                            w: p.end().x - q.end().x,
                            ..p
                        },
                        Rect {
                            y: p.y,
                            h: q.y - p.y,
                            ..q
                        },
                        Rect {
                            y: q.end().y,
                            h: p.end().y - q.end().y,
                            ..q
                        },
                    ]
                    .into_iter()
                    .filter(|a| a.w > 0.5 && a.h > 0.5),
                );
            }
            pieces = next;
            if pieces.is_empty() || pieces.len() > 2048 {
                return false;
            }
        }
        false
    }
}

impl Obj {
    pub fn caret_at(&self, p: Point) -> Option<isize> {
        extern "C" {
            fn AXUIElementCopyParameterizedAttributeValue(e: P, k: P, arg: P, out: *mut P) -> i32;
        }
        unsafe {
            let at = Self::owned(AXValueCreate(1, &p as *const Point as P))?;
            let mut v = null();
            let status = AXUIElementCopyParameterizedAttributeValue(
                self.0,
                s("AXRangeForPosition").0,
                at.0,
                &mut v,
            );
            let r = Self::owned(v).filter(|_| status == 0)?.decode::<Range>(4)?;
            (r.0 >= 0 && r.1 >= 0).then_some(r.0)
        }
    }
}
impl Obj {
    pub fn hit(&self, p: Point) -> Option<Self> {
        let mut raw = null();
        unsafe {
            let rc = AXUIElementCopyElementAtPosition(self.0, p.x as f32, p.y as f32, &mut raw);
            Self::owned(raw).filter(|_| rc == 0)?.elem()
        }
    }
}
