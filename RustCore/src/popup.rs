//! While one native popup is tracking, preserve the keyboard route of the
//! foreground app. The tap is limited to the menu's PID and never reads key data.
use super::*;
use std::{ptr::null, sync::mpsc, thread};
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGEventTapCreateForPid(
        pid: i32,
        place: u32,
        options: u32,
        mask: u64,
        callback: unsafe extern "C" fn(P, u32, P, P) -> P,
        ctx: P,
    ) -> P;
    fn CGEventTapIsEnabled(port: P) -> bool;
    fn CGEventTapEnable(port: P, enabled: bool);
    fn CGEventGetIntegerValueField(e: P, k: u32) -> i64;
    fn CGEventPostToPid(pid: i32, event: P);
    fn CFMachPortCreateRunLoopSource(a: P, port: P, order: isize) -> P;
    fn CFMachPortInvalidate(port: P);
    fn CFRunLoopGetCurrent() -> P;
    fn CFRunLoopAddSource(r: P, s: P, m: P);
    fn CFRunLoopRemoveSource(r: P, s: P, m: P);
    static kCFRunLoopDefaultMode: P;
}
struct Routing {
    person: i32,
    target: i32,
    active: AtomicBool,
}
fn route(person: i32, target: i32, front: i32, source: i32) -> bool {
    person > 0
        && target > 0
        && person != target
        && person == front
        && source != std::process::id() as i32
}
unsafe extern "C" fn forward(_: P, ty: u32, e: P, ctx: P) -> P {
    let data = &*(ctx as *const Routing);
    let owner = relay::front();
    if !(10..=12).contains(&ty) || owner != data.person {
        data.active.store(false, Ordering::Release);
        return e;
    }
    if data.active.load(Ordering::Acquire)
        && route(
            data.person,
            data.target,
            owner,
            CGEventGetIntegerValueField(e, 41) as i32,
        )
        && relay::front() == owner
    {
        CGEventPostToPid(owner, e);
        return null();
    }
    e
}
struct Router {
    shared: Arc<Routing>,
    worker: Option<thread::JoinHandle<()>>,
}
impl Router {
    fn new(person: i32, target: i32) -> Option<Self> {
        if person == target || person <= 0 || relay::front() != person {
            return None;
        }
        let data = Arc::new(Routing {
            person,
            target,
            active: AtomicBool::new(true),
        });
        let shared = data.clone();
        let (tx, rx) = mpsc::channel();
        let worker = thread::spawn(move || unsafe {
            let _pool = Pool::new();
            let Some(tap) = Obj::owned(CGEventTapCreateForPid(
                target,
                0,
                0,
                7 << 10,
                forward,
                Arc::as_ptr(&data) as P,
            )) else {
                return;
            };
            let Some(source) = Obj::owned(CFMachPortCreateRunLoopSource(null(), tap.0, 0)) else {
                CFMachPortInvalidate(tap.0);
                return;
            };
            let run = CFRunLoopGetCurrent();
            CFRunLoopAddSource(run, source.0, kCFRunLoopDefaultMode);
            CGEventTapEnable(tap.0, true);
            let start = Instant::now();
            let _ = tx.send(CGEventTapIsEnabled(tap.0));
            while start.elapsed() < ms(8000)
                && data.active.load(Ordering::Acquire)
                && CGEventTapIsEnabled(tap.0)
                && relay::front() == person
            {
                pump(ms(10))
            }
            data.active.store(false, Ordering::Release);
            CGEventTapEnable(tap.0, false);
            CFRunLoopRemoveSource(run, source.0, kCFRunLoopDefaultMode);
            CFMachPortInvalidate(tap.0)
        });
        let out = Self {
            shared,
            worker: Some(worker),
        };
        (rx.recv_timeout(ms(1000)) == Ok(true)).then_some(out)
    }
    fn check(&self) -> R<()> {
        if self.shared.active.load(Ordering::Acquire) && relay::front() == self.shared.person {
            Ok(())
        } else {
            Err(err(
                "focus_lost",
                "keyboard route changed during menu tracking",
            ))
        }
    }
}
impl Drop for Router {
    fn drop(&mut self) {
        self.shared.active.store(false, Ordering::Release);
        if let Some(t) = self.worker.take() {
            let _ = t.join();
        }
    }
}
pub struct Retained {
    popup: Obj,
    window: Obj,
    menu: Obj,
    document: String,
    value: String,
    label: Option<String>,
    options: Vec<(Obj, String)>,
    epoch: u64,
    at: Instant,
}
fn usable(titles: &[&str], value: &str) -> bool {
    !value.is_empty()
        && titles.len() >= 2
        && titles.contains(&value)
        && titles.iter().all(|t| !t.is_empty())
        && titles.iter().collect::<HashSet<_>>().len() == titles.len()
}
fn menu(e: &Obj) -> Option<Obj> {
    e.children("AXChildren").into_iter().find(|m| {
        m.text("AXRole").as_deref() == Some("AXMenu") && m.get("AXParent").as_ref() == Some(e)
    })
}
fn options(m: &Obj) -> Option<Vec<(Obj, String)>> {
    m.children("AXChildren")
        .into_iter()
        .map(|e| {
            if e.get("AXParent").as_ref() != Some(m)
                || e.text("AXRole").as_deref() != Some("AXMenuItem")
                || !e.actions().iter().any(|a| a == "AXPress")
            {
                return None;
            }
            let t = e.text("AXTitle")?;
            Some((e, t))
        })
        .collect()
}
impl Retained {
    fn valid(&self, s: &Session, e: &Obj) -> bool {
        s.obs.active()
            && self.at.elapsed() < ms(30000)
            && self.epoch == s.obs.changes().0
            && &self.popup == e
            && self.window == s.t.win
            && !self.document.is_empty()
            && s.t.win.text("AXDocument").as_ref() == Some(&self.document)
            && e.text("AXValue").as_ref() == Some(&self.value)
            && e.text("AXDescription") == self.label
            && e.yes("AXEnabled")
            && !e.yes("AXExpanded")
            && menu(e).is_none()
            && e.in_window(&s.t.win)
            && self.menu.get("AXParent").as_ref() == Some(e)
            && options(&self.menu).as_ref() == Some(&self.options)
    }
}
struct Tracking<'a> {
    popup: &'a Obj,
    opened: bool,
    current: Option<Obj>,
}
impl Tracking<'_> {
    fn close(&mut self) {
        if self.opened {
            if let Some(m) = menu(self.popup).or_else(|| self.current.clone()) {
                if m.get("AXParent").as_ref() == Some(self.popup)
                    && m.actions().iter().any(|a| a == "AXCancel")
                {
                    let _ = m.write("AXCancel", None);
                }
            }
            self.opened = false;
        }
    }
}
impl Drop for Tracking<'_> {
    fn drop(&mut self) {
        self.close()
    }
}
impl Session {
    pub fn popup_select(&self, r: &Entry, wanted: &str) -> R<Action> {
        let e = &r.e;
        let _lease = relay::acquire(self.t.pid)?;
        self.guard()?;
        let saved = self.popup.take().filter(|p| {
            p.valid(self, e)
                && p.options
                    .iter()
                    .any(|(item, t)| t == wanted && item.yes("AXEnabled"))
        });
        let mut router = None;
        let mut tracker = Tracking {
            popup: e,
            opened: false,
            current: None,
        };
        let m = if let Some(p) = &saved {
            p.menu.clone()
        } else {
            if menu(e).is_none() && !e.yes("AXExpanded") {
                if !self.started_front() {
                    if self.would_cover_front()? {
                        return Err(err(
                            "obscured",
                            "opening this menu could cover the active window",
                        ));
                    }
                    router = Router::new(self.start_pid, self.t.pid);
                }
                if router.is_none() {
                    input::resting()?
                }
                self.guard()?;
                if !e.in_window(&self.t.win) || e.text("AXValue") != r.value {
                    return Err(stale());
                }
                tracker.opened = true;
                let sent = e.write("AXPress", None);
                for _ in 0..20 {
                    if menu(e).is_some() {
                        break;
                    }
                    self.pause(ms(20))?;
                }
                if menu(e).is_none() {
                    sent?
                }
            }
            menu(e).ok_or(err("options_unavailable", "menu items unavailable"))?
        };
        tracker.current = Some(m.clone());
        let all = m.children("AXChildren");
        let choices = all
            .iter()
            .map(|e| {
                e.text("AXTitle")
                    .filter(|x| !x.is_empty())
                    .or_else(|| e.text("AXValue"))
                    .or_else(|| e.text("AXDescription"))
                    .unwrap_or_default()
            })
            .collect::<Vec<_>>();
        let i = pick(
            &choices,
            wanted,
            self.t.browser.is_some() && !self.started_front(),
        )?;
        let item = all[i].clone();
        let title = item.text("AXTitle").ok_or_else(|| stale())?;
        let initial = options(&m);
        self.guard()?;
        if let Some(rt) = &router {
            rt.check()?
        }
        if saved.as_ref().is_some_and(|p| !p.valid(self, e))
            || item.pid() != self.t.pid
            || !item.yes("AXEnabled")
            || !e.in_window(&self.t.win)
            || item.get("AXParent").as_ref() != Some(&m)
            || m.get("AXParent").as_ref() != Some(e)
            || e.text("AXValue") != r.value
            || item.text("AXTitle").as_ref() != Some(&title)
        {
            return Err(stale());
        }
        item.write("AXPress", None)?;
        if saved.is_some() && (e.yes("AXExpanded") || menu(e).is_some()) {
            tracker.opened = true;
            return Err(err(
                "option_unverified",
                "retained choice reopened the menu",
            ));
        }
        tracker.close();
        let mut consecutive = 0;
        for _ in 0..25 {
            self.guard()?;
            if let Some(rt) = &router {
                rt.check()?
            }
            if e.text("AXValue").as_ref() == Some(&title) && !e.yes("AXExpanded") {
                consecutive += 1
            } else {
                consecutive = 0
            }
            if consecutive >= 11 {
                break;
            }
            self.pause(ms(20))?
        }
        if consecutive < 11
            || !e.in_window(&self.t.win)
            || e.text("AXValue").as_ref() != Some(&title)
        {
            return Err(err(
                "option_unverified",
                "the popup did not retain the requested choice",
            ));
        }
        if let Some(options) = initial {
            if usable(
                &options.iter().map(|x| x.1.as_str()).collect::<Vec<_>>(),
                &title,
            ) {
                let retained = Retained {
                    popup: e.clone(),
                    window: self.t.win.clone(),
                    menu: m,
                    document: self.t.win.text("AXDocument").unwrap_or_default(),
                    value: title.clone(),
                    label: e.text("AXDescription"),
                    options,
                    epoch: self.obs.changes().0,
                    at: Instant::now(),
                };
                if retained.valid(self, e) {
                    self.popup.replace(Some(retained));
                }
            }
        }
        Ok(Action::new(
            format!("chose {} in {}", quote(&title), r.named()),
            true,
        ))
    }
    pub fn would_cover_front(&self) -> R<bool> {
        if self.started_front() {
            return Ok(false);
        }
        let front = Obj::application(self.start_pid)
            .get("AXFocusedWindow")
            .and_then(Obj::elem)
            .and_then(|w| w.frame())
            .ok_or_else(|| stale())?;
        let overlap = front.intersect(self.t.frame()?);
        Ok(overlap.w > 0.5 && overlap.h > 0.5)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn routing_ownership() {
        let own = std::process::id() as i32;
        let source = own + 1;
        assert!(route(10, 20, 10, source));
        assert!(!route(10, 20, 10, own));
        assert!(!route(10, 20, 20, source));
        assert!(!route(10, 10, 10, source))
    }
    #[test]
    fn titles() {
        assert!(usable(&["Small", "Large"], "Small"));
        assert!(!usable(&["Small", "Small"], "Small"));
        assert!(!usable(&["Small", "Large"], "None"))
    }
}

fn pick(titles: &[String], wanted: &str, exact: bool) -> R<usize> {
    let clean = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    let needle = clean(wanted);
    if needle.is_empty() {
        return Err(invalid("empty option"));
    }
    let q = needle.to_lowercase();
    let names: Vec<_> = titles.iter().map(|s| clean(s).to_lowercase()).collect();
    let mut hits: Vec<_> = (0..names.len()).filter(|&i| names[i] == q).collect();
    if hits.is_empty() && !exact {
        hits = (0..names.len())
            .filter(|&i| {
                let v = &names[i];
                if q.chars().all(char::is_numeric) {
                    !v.is_empty()
                        && v.chars().all(char::is_numeric)
                        && v.trim_start_matches('0') == q.trim_start_matches('0')
                } else {
                    v.contains(&q)
                }
            })
            .collect()
    }
    if hits.len() == 1 && (!exact || clean(&titles[hits[0]]) == needle) {
        return Ok(hits[0]);
    }
    if hits.len() > 1 {
        return Err(err(
            "ambiguous_option",
            "multiple options match, use one complete title",
        ));
    }
    if titles.is_empty() {
        return Err(err("options_unavailable", "could not read the menu items"));
    }
    let list = titles
        .iter()
        .take(40)
        .map(|v| quote(&cut(v, 96)))
        .collect::<Vec<_>>()
        .join(", ");
    Err(err(
        "option_not_found",
        format!("no match among the options read; use a complete title: {list}"),
    )
    .reason("No option matches. Use a complete title."))
}
#[cfg(test)]
mod choice_tests {
    use super::*;
    #[test]
    fn numeric_and_exact() {
        let titles = ["01", "10", "Dark  Blue", "Blue", "Blue"].map(String::from);
        assert_eq!(pick(&titles, "1", false).unwrap(), 0);
        assert_eq!(pick(&titles, "Dark Blue", true).unwrap(), 2);
        assert_eq!(
            pick(&titles, "Blue", false).unwrap_err().code,
            "ambiguous_option"
        );
        let missing = pick(&titles[1..], "1", false).unwrap_err();
        assert_eq!(
            missing.reason,
            Some("No option matches. Use a complete title.")
        );
        assert!(pick(&titles, "blue", true).is_err());
    }
}
