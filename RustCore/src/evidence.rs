//! Scoped to the attached PID. We only keep the instant of a physical input.
//! No input monitoring prompt, key codes, text, or pointer locations.
use super::*;
use std::{cell::Cell, ptr::null};
extern "C" {
    fn CGPreflightListenEventAccess() -> bool;
    fn CGEventTapCreateForPid(
        pid: i32,
        place: u32,
        options: u32,
        mask: u64,
        callback: unsafe extern "C" fn(P, u32, P, P) -> P,
        ctx: P,
    ) -> P;
    fn CGEventTapIsEnabled(port: P) -> bool;
    fn CGEventGetIntegerValueField(e: P, k: u32) -> i64;
    fn CFMachPortCreateRunLoopSource(a: P, port: P, order: isize) -> P;
    fn CFMachPortInvalidate(port: P);
    fn CFRunLoopGetCurrent() -> P;
    fn CFRunLoopAddSource(r: P, s: P, m: P);
    fn CFRunLoopRemoveSource(r: P, s: P, m: P);
    static kCFRunLoopDefaultMode: P;
}
pub struct InputClock {
    last: Box<Cell<Option<Instant>>>,
    port: Obj,
    source: Obj,
}
unsafe extern "C" fn tick(_: P, ty: u32, e: P, ctx: P) -> P {
    if matches!(ty, 1 | 3 | 10 | 22 | 25) && CGEventGetIntegerValueField(e, 41) == 0 {
        (&*(ctx as *const Cell<Option<Instant>>)).set(Some(Instant::now()))
    }
    e
}
impl InputClock {
    pub fn new(pid: i32) -> Option<Self> {
        unsafe {
            if !CGPreflightListenEventAccess() {
                return None;
            }
            let last = Box::new(Cell::new(None));
            let port = Obj::owned(CGEventTapCreateForPid(
                pid,
                1,
                1,
                (1 << 1) | (1 << 3) | (1 << 10) | (1 << 22) | (1 << 25),
                tick,
                (&*last) as *const Cell<Option<Instant>> as P,
            ))?;
            let source = Obj::owned(CFMachPortCreateRunLoopSource(null(), port.0, 0))?;
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source.0, kCFRunLoopDefaultMode);
            Some(Self { last, port, source })
        }
    }
    pub fn observed(&self) -> bool {
        unsafe { CGEventTapIsEnabled(self.port.0) }
    }
    pub fn last(&self) -> Option<Instant> {
        self.last.get()
    }
}
impl Drop for InputClock {
    fn drop(&mut self) {
        unsafe {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), self.source.0, kCFRunLoopDefaultMode);
            CFMachPortInvalidate(self.port.0);
        }
    }
}
pub fn source(
    now: Instant,
    last: Option<Instant>,
    input: Option<Instant>,
    watching: bool,
) -> Option<&'static str> {
    if watching {
        let ts = input?;
        if ts > now + ms(500)
            || now.saturating_duration_since(ts) > ms(3000)
            || last.is_some_and(|t| ts < t)
        {
            return None;
        }
        return Some("input");
    }
    if last.is_some_and(|t| now.saturating_duration_since(t) < ms(1500)) {
        None
    } else {
        Some("unknown")
    }
}
pub fn request(r: &Request) -> V {
    let flags = r
        .flags
        .iter()
        .map(|k| (k.clone(), V::Bool(true)))
        .collect::<serde_json::Map<_, _>>();
    let args: Vec<String> = if r.name == "do" {
        r.steps()
            .unwrap_or_default()
            .into_iter()
            .map(|v| v.name)
            .collect()
    } else {
        r.args
            .iter()
            .enumerate()
            .map(|(i, a)| {
                if (i == 0
                    && matches!(
                        r.name.as_str(),
                        "select"
                            | "click"
                            | "actions"
                            | "press"
                            | "set"
                            | "hover"
                            | "scroll"
                            | "drag"
                    )
                    || i == 0 && r.name == "type" && r.args.len() == 2)
                    && a.parse::<u32>().is_ok()
                {
                    a.clone()
                } else {
                    "[redacted]".into()
                }
            })
            .collect()
    };
    json!({"args":args,"flags":flags})
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn change_source() {
        let t = Instant::now();
        assert_eq!(source(t, None, None, false), Some("unknown"));
        assert!(source(t, Some(t), None, false).is_none());
        assert_eq!(source(t, Some(t - ms(100)), Some(t), true), Some("input"));
        assert!(source(t, Some(t), Some(t - ms(10)), true).is_none());
        assert!(source(t, None, Some(t - ms(3001)), true).is_none());
    }
    #[test]
    fn input_not_logged() {
        for words in [
            vec!["type", "12345"],
            vec!["do", "set 3 12345"],
            vec!["js", "12345"],
            vec!["paste", "12345"],
        ] {
            let r = Request::parse(words.into_iter().map(String::from).collect()).unwrap();
            assert!(!request(&r).to_string().contains("12345"))
        }
    }
}
