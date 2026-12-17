//! A window-bound Rust engine. Every session and its AX run loop live on a dedicated thread.
mod ax;
mod browser;
mod capture;
mod geometry;
mod host;
mod input;
pub mod panel;
mod registry;
mod request;
mod script;
mod session;
mod state;
use ax::*;
pub use ax::{Point, Rect};
pub use host::Core;
pub use request::capabilities;
use request::*;
use serde_json::{json, Value as V};
use session::*;
use state::*;
use std::{
    collections::{HashMap, HashSet, VecDeque},
    io::Write,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};
use unicode_segmentation::UnicodeSegmentation;
#[derive(Debug)]
pub struct Error {
    pub code: &'static str,
    pub message: String,
    pub origin: String,
    pub reason: Option<&'static str>,
    pub changed_property: Option<&'static str>,
    pub property_status: Option<&'static str>,
    pub ax_error: Option<i32>,
    pub script_error: Option<i32>,
}
impl Error {
    fn reason(mut self, reason: &'static str) -> Self {
        self.reason = Some(reason);
        self
    }
    fn changed(mut self, key: &'static str) -> Self {
        self.property_status = Some("changed");
        self.changed_property = match key {
            "subrole" => Some("role"),
            "role" | "name" | "value" | "selected" | "rowSelected" | "focused" | "enabled"
            | "expanded" | "screenRect" => Some(key),
            _ => None,
        };
        self
    }
    fn vanished(mut self) -> Self {
        self.property_status = Some("vanished");
        self
    }
    fn ax(mut self, status: i32) -> Self {
        self.ax_error = (status != 0).then_some(status);
        self
    }
    fn script(mut self, number: Option<i32>) -> Self {
        self.script_error = number;
        self
    }
    fn details(&self, d: &mut V) {
        d["origin"] = json!(self.origin);
        if let Some(reason) = self.reason {
            d["reason"] = json!(reason);
        }
        if let Some(key) = self.changed_property {
            d["changedProperty"] = json!(key);
        }
        if let Some(status) = self.property_status {
            d["propertyStatus"] = json!(status);
        }
        if let Some(code) = self.ax_error {
            d["axError"] = json!(code);
        }
        if let Some(code) = self.script_error {
            d["scriptError"] = json!(code);
        }
    }
}

// A formatted message can contain arbitrary app data. Only literals supply
// public wording, even when the String happens to look like a literal.
trait Message {
    fn parts(self) -> (String, Option<&'static str>);
}
impl Message for &'static str {
    fn parts(self) -> (String, Option<&'static str>) {
        (self.into(), Some(self))
    }
}
impl Message for String {
    fn parts(self) -> (String, Option<&'static str>) {
        (self, None)
    }
}
impl From<std::io::Error> for Error {
    #[track_caller]
    fn from(v: std::io::Error) -> Self {
        err("io_error", v.to_string())
    }
}
type R<T> = Result<T, Error>;
fn ms(m: u64) -> Duration {
    Duration::from_millis(m)
}
#[track_caller]
fn origin() -> String {
    let site = std::panic::Location::caller();
    let file = site.file().rsplit('/').next().unwrap_or_default();
    format!("{file}:{}", site.line())
}
#[track_caller]
fn err(code: &'static str, msg: impl Message) -> Error {
    let (message, reason) = msg.parts();
    Error {
        code,
        message,
        reason,
        changed_property: None,
        property_status: None,
        ax_error: None,
        script_error: None,
        origin: origin(),
    }
}
#[track_caller]
fn invalid(msg: impl Message) -> Error {
    err("invalid_request", msg)
}
#[track_caller]
fn stale() -> Error {
    err(
        "stale_element",
        "the attached window or element changed; read state again",
    )
}
fn quote(t: &str) -> String {
    V::String(t.into()).to_string()
}
fn cut(s: &str, n: usize) -> String {
    let mut g = s.graphemes(true);
    let v = g.by_ref().take(n).collect::<String>();
    if g.next().is_none() {
        v
    } else {
        v.graphemes(true)
            .take(n.saturating_sub(1))
            .collect::<String>()
            + "…"
    }
}
extern "C" {
    fn clock_gettime_nsec_np(id: libc::clockid_t) -> u64;
}
fn mark(stage: &str) {
    static OUT: OnceLock<Option<Mutex<std::fs::File>>> = OnceLock::new();
    if let Some(m) = OUT.get_or_init(|| {
        std::fs::OpenOptions::new()
            .append(true)
            .create(true)
            .open(std::env::var_os("GLUE_HAND_TIMING_FILE")?)
            .ok()
            .map(Mutex::new)
    }) {
        if let Ok(mut f) = m.lock() {
            let n = unsafe { clock_gettime_nsec_np(libc::CLOCK_UPTIME_RAW) };
            let _ = writeln!(f, "HAND_TIMING {n} {stage}");
        }
    }
}
pub struct Target {
    root: Obj,
    win: Obj,
    pid: i32,
    id: u32,
    name: String,
    bundle: String,
    qt: bool,
    java: bool,
    chromium: bool,
    browser: Option<&'static str>,
}
impl Target {
    fn bind(pid: i32, id: u32) -> R<Self> {
        if pid <= 0
            || pid == std::process::id() as i32
            || id == 0
            || !unsafe { AXIsProcessTrusted() }
        {
            return Err(err(
                "unavailable",
                "invalid target or no Accessibility access",
            ));
        }
        let root = Obj::application(pid);
        let mut wins = root
            .children("AXWindows")
            .into_iter()
            .filter(|w| w.wid() == id);
        let win = wins.next().ok_or_else(|| stale())?;
        if wins.next().is_some() {
            return Err(stale());
        }
        let a = app(pid);
        if a.is_null() {
            return Err(stale());
        }
        let dir = PathBuf::from(ns(unsafe { msg!(a, "bundleURL", P) }, "path")).join("Contents");
        let qt = dir.join("PlugIns/platforms/libqcocoa.dylib").exists()
            || dir.join("Frameworks/QtGui.framework").exists();
        let java = ["jbr", "runtime/Contents/Home", "Java"]
            .iter()
            .any(|z| dir.join(z).exists())
            || std::fs::read_dir(dir.join("PlugIns"))
                .into_iter()
                .flatten()
                .flatten()
                .any(|e| {
                    matches!(
                        e.path().extension().and_then(|v| v.to_str()),
                        Some("jre" | "jdk")
                    )
                });
        let mut browser = None;
        for e in std::fs::read_dir(dir.join("Resources"))
            .into_iter()
            .flatten()
            .flatten()
        {
            if e.path().extension().and_then(|s| s.to_str()) == Some("sdef") {
                let d = std::fs::read_to_string(e.path()).unwrap_or_default();
                if d.contains("command name=\"do JavaScript\"") {
                    browser = Some("safari")
                } else if d.contains("command name=\"execute\"")
                    && d.contains("parameter name=\"javascript\"")
                {
                    browser = Some("chromium")
                }
            }
        }
        fn renderer(path: &Path, depth: usize) -> bool {
            depth > 0
                && std::fs::read_dir(path)
                    .into_iter()
                    .flatten()
                    .flatten()
                    .any(|ent| {
                        ent.file_name()
                            .to_string_lossy()
                            .ends_with("Helper (Renderer).app")
                            || ent.file_type().is_ok_and(|v| v.is_dir())
                                && renderer(&ent.path(), depth - 1)
                    })
        }
        let chromium = browser == Some("chromium") || renderer(&dir.join("Frameworks"), 6);
        if chromium && browser.is_none() {
            browser = Some("web")
        }
        let t = Self {
            chromium,
            root,
            win,
            pid,
            id,
            name: ns(a, "localizedName"),
            bundle: ns(a, "bundleIdentifier"),
            qt,
            java,
            browser,
        };
        t.valid()?;
        Ok(t)
    }
    #[track_caller]
    fn valid(&self) -> R<()> {
        let mut status = 0;
        if self.win.pid() != self.pid
            || self.win.wid() != self.id
            || self
                .win
                .get_status("AXRole", &mut status)
                .and_then(|v| v.string())
                .as_deref()
                != Some("AXWindow")
            || unsafe { msg!(app(self.pid), "isTerminated", bool) }
        {
            return Err(stale().ax(status));
        }
        Ok(())
    }
    #[track_caller]
    fn frame(&self) -> R<Rect> {
        let mut status = 0;
        match self.win.frame_status(&mut status) {
            Some(frame) => Ok(frame),
            None => Err(stale().ax(status)),
        }
    }
    fn front(&self) -> bool {
        relay::front() == self.pid
            && self.root.get("AXFocusedWindow").as_ref() == Some(&self.win)
            && !self.win.yes("AXMinimized")
    }
    fn focus(&self) -> Option<Obj> {
        self.root
            .get("AXFocusedUIElement")?
            .elem()
            .filter(|e| e.in_window(&self.win))
    }
    fn title(&self) -> String {
        self.win.text("AXTitle").unwrap_or_default()
    }
}

#[cfg(test)]
mod checks;

pub mod api;

mod consent;
mod diagnostics;
mod document;
mod effect;
mod evidence;
mod line;
mod number;
mod popup;
mod relay;
mod rename;
mod text;
mod thumbnail;
mod web;
