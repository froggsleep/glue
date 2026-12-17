//! A process can host several independent attachments. Undo only the settings we set.
use super::*;
#[derive(Default)]
struct Users {
    count: usize,
    manual: bool,
    enhanced: bool,
    last: Option<Instant>,
}
static USERS: OnceLock<Mutex<HashMap<i32, Users>>> = OnceLock::new();
fn users() -> std::sync::MutexGuard<'static, HashMap<i32, Users>> {
    USERS
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}
pub struct Lease {
    pid: i32,
    root: Obj,
    web: bool,
    seen: bool,
    barren: Option<Instant>,
}
impl Lease {
    pub fn new(t: &Target) -> Self {
        users().entry(t.pid).or_default().count += 1;
        let lease = Self {
            pid: t.pid,
            root: t.root.clone(),
            web: t.browser.is_some(),
            seen: false,
            barren: None,
        };
        if lease.web {
            lease.ask()
        }
        lease
    }
    fn ask(&self) {
        let mut map = users();
        let u = map.get_mut(&self.pid).unwrap();
        if u.last
            .is_some_and(|t| t.elapsed() < ms(if self.seen { 1000 } else { 3000 }))
        {
            return;
        }
        if u.enhanced && u.last.is_some() && self.root.yes("AXEnhancedUserInterface") {
            let _ = self
                .root
                .write("AXEnhancedUserInterface", Some(&boolean(false)));
        }
        u.last = Some(Instant::now());
        if !self.root.yes("AXManualAccessibility")
            && self
                .root
                .write("AXManualAccessibility", Some(&boolean(true)))
                .is_ok()
        {
            u.manual = true;
            return;
        }
        if !self.root.yes("AXEnhancedUserInterface")
            && self
                .root
                .write("AXEnhancedUserInterface", Some(&boolean(true)))
                .is_ok()
        {
            u.enhanced = true
        }
    }
    pub fn prepare(&mut self, t: &Target, stop: &AtomicBool) {
        if !self.web || !t.win.children("AXSheets").is_empty() {
            return;
        }
        if browser::has_page(t) {
            self.seen = true;
            self.barren = None;
            return;
        }
        if self.barren.is_some_and(|t| t.elapsed() < ms(60000)) {
            return;
        }
        self.ask();
        for _ in 0..30 {
            if stop.load(Ordering::Acquire) {
                return;
            }
            pump(ms(100));
            self.ask();
            if browser::has_page(t) {
                self.seen = true;
                return;
            }
        }
        if !self.seen {
            self.barren = Some(Instant::now())
        }
    }
}
impl Drop for Lease {
    fn drop(&mut self) {
        let mut map = users();
        let Some(u) = map.get_mut(&self.pid) else {
            return;
        };
        u.count -= 1;
        if u.count != 0 {
            return;
        }
        if u.enhanced {
            let _ = self
                .root
                .write("AXEnhancedUserInterface", Some(&boolean(false)));
        }
        if u.manual {
            let _ = self
                .root
                .write("AXManualAccessibility", Some(&boolean(false)));
        }
        map.remove(&self.pid);
    }
}
