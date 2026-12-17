use super::*;
use std::ptr::null;
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGEventCreateKeyboardEvent(src: P, k: u16, down: bool) -> P;
    fn CGEventKeyboardSetUnicodeString(event: P, count: usize, text: *const u16);
    fn CGEventSetFlags(event: P, flags: u64);
    fn CGEventSetLocation(event: P, p: Point);
    fn CGEventSetIntegerValueField(event: P, field: u32, x: i64);
    fn CGEventSetDoubleValueField(event: P, field: u32, x: f64);
    fn CGEventSetType(event: P, kind: u32);
    fn CGEventPost(tap: u32, event: P);
    fn CGEventPostToPid(pid: i32, event: P);
    fn CGEventSourceSecondsSinceLastEventType(src: i32, t: u32) -> f64;
    fn CGEventSourceButtonState(src: i32, button: u32) -> bool;
}
pub fn recent_input() -> f64 {
    unsafe {
        [1, 3, 10, 12, 22]
            .iter()
            .map(|&ty| CGEventSourceSecondsSinceLastEventType(1, ty))
            .fold(f64::INFINITY, f64::min)
    }
}
#[track_caller]
pub fn resting() -> R<()> {
    if recent_input() < 0.35
        || unsafe { CGEventSourceButtonState(1, 0) || CGEventSourceButtonState(1, 1) }
    {
        return Err(err("busy", "the person is using the keyboard or pointer"));
    }
    Ok(())
}
pub fn show_date(v: &Obj, parts: Option<String>) -> Option<String> {
    unsafe {
        if !msg!(v.0,"isKindOfClass:",bool,P=>class("NSDate")) {
            return None;
        }
        let n = parts.and_then(|x| x.parse::<u32>().ok()).unwrap_or(0);
        let template = format!(
            "{}{}",
            if n == 0 || n & 224 > 0 { "yMd" } else { "" },
            if n & 2 != 0 {
                "jmmss"
            } else if n == 0 || n & 12 != 0 {
                "jmm"
            } else {
                ""
            }
        );
        let f = msg!(class("NSDateFormatter"), "new", P);
        msg!(f,"setLocalizedDateFormatFromTemplate:",(),P=>s(&template).0);
        let z = Obj::borrow(msg!(f,"stringFromDate:",P,P=>v.0)).and_then(|z| z.string());
        msg!(f, "release", ());
        z.map(|x| x.replace('\u{202f}', " "))
    }
}
fn date(e: &Obj, v: &str) -> R<Obj> {
    unsafe {
        let base = e.get("AXValue").ok_or_else(|| stale())?;
        if show_date(&base, None).is_none() {
            return Err(stale());
        }
        for format in [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd",
            "M/d/yyyy",
            "M/d/yyyy h:mm a",
            "HH:mm:ss",
            "HH:mm",
            "h:mm a",
            "h:mm:ss a",
        ] {
            let f = msg!(class("NSDateFormatter"), "new", P);
            msg!(f,"setDefaultDate:",(),P=>base.0);
            msg!(f,"setDateFormat:",(),P=>s(format).0);
            let z = Obj::borrow(msg!(f,"dateFromString:",P,P=>s(v).0));
            msg!(f, "release", ());
            if let Some(d) = z {
                for (k, sign) in [("AXMinValue", -1), ("AXMaxValue", 1)] {
                    if let Some(b) = e.get(k) {
                        if msg!(b.0,"isKindOfClass:",bool,P=>class("NSDate"))
                            && msg!(d.0,"compare:",isize,P=>b.0) == sign
                        {
                            return Err(invalid("date outside allowed range"));
                        }
                    }
                }
                return Ok(d);
            }
        }
        Err(invalid("invalid date"))
    }
}
pub fn replace(old: &str, r: Range, v: &str) -> R<String> {
    let a: Vec<u16> = old.encode_utf16().collect();
    let start = r.0 as usize;
    let end = start
        .checked_add(r.1 as usize)
        .filter(|&x| x <= a.len())
        .ok_or_else(|| stale())?;
    let mut out = String::from_utf16(&a[..start]).map_err(|_| stale())?;
    out += v;
    out += &String::from_utf16(&a[end..]).map_err(|_| stale())?;
    Ok(out)
}
pub fn matches(text: &str, wanted: &[String]) -> R<Vec<Range>> {
    let mut all = vec![];
    for w in wanted {
        if w.is_empty() {
            return Err(invalid("empty selection"));
        }
        let mut hits = vec![];
        let h = s(text);
        let needle = s(w);
        for opt in [0usize, 1] {
            let n = text.encode_utf16().count() as isize;
            let mut from = 0;
            while from < n {
                let r = unsafe {
                    msg!(h.0,"rangeOfString:options:range:",Range,P=>needle.0,usize=>opt,Range=>Range(from,n-from))
                };
                if r.0 >= n || r.0 < from || r.1 <= 0 {
                    break;
                }
                hits.push(r);
                if hits.len() > 1 {
                    break;
                }
                from = r.0 + 1
            }
            if !hits.is_empty() {
                break;
            }
        }
        if hits.len() != 1 {
            return Err(err("text_mismatch", "expected one matching passage"));
        }
        all.push(hits[0])
    }
    all.sort_by_key(|x| x.0);
    if all.windows(2).any(|x| x[0].0 + x[0].1 > x[1].0) {
        return Err(invalid("overlapping passages"));
    }
    Ok(all)
}
pub fn unique(items: &[Obj], name: &str) -> R<Obj> {
    let name = name.trim().to_lowercase();
    if name.is_empty() {
        return Err(invalid("empty item"));
    }
    for exact in [true, false] {
        let mut found = vec![];
        for e in items {
            let s = e
                .text("AXTitle")
                .filter(|x| !x.is_empty())
                .or_else(|| e.text("AXDescription"))
                .unwrap_or_default()
                .to_lowercase();
            if if exact { s == name } else { s.contains(&name) } {
                found.push(e)
            }
        }
        if found.len() == 1 {
            return Ok(found[0].clone());
        }
        if found.len() > 1 {
            return Err(err("ambiguous", "more than one matching item"));
        }
    }
    Err(err("no_match", "item not found"))
}
// A substring is not a menu item (e.g. "Save" and "Save As").
pub(super) fn menu_title(s: &str) -> String {
    let s = s
        .trim()
        .to_lowercase()
        .replace(['“', '”'], "\"")
        .replace(['‘', '’'], "'");
    s.strip_suffix('…')
        .or_else(|| s.strip_suffix("..."))
        .unwrap_or(&s)
        .trim()
        .to_string()
}
fn ellipsis(name: &str) -> bool {
    let name = name.trim_end();
    name.ends_with('…') || name.ends_with("...")
}

// Keep an exact title ahead of an omitted ellipsis or a dynamic undo label.
// Two candidates at the best rank are still ambiguous, even if one is disabled.
fn menu_index(name: &str, titles: &[String], strict: bool) -> R<Option<usize>> {
    let wanted = menu_title(name);
    if wanted.is_empty() {
        return Err(invalid("empty menu item"));
    }
    let mut best = None;
    let mut rank = 3;
    let mut tied = false;
    for (i, label) in titles.iter().enumerate() {
        let title = menu_title(label);
        let score = if title == wanted && ellipsis(label) == ellipsis(name) {
            0
        } else if strict {
            continue;
        } else if title == wanted {
            1
        } else if matches!(wanted.as_str(), "undo" | "redo")
            && title.starts_with(&format!("{wanted} "))
        {
            2
        } else {
            continue;
        };
        if score < rank {
            best = Some(i);
            rank = score;
            tied = false;
        } else if score == rank {
            tied = true;
        }
    }
    if tied {
        return Err(err("ambiguous", "more than one matching menu item"));
    }
    Ok(best)
}
fn menu_item(root: &Obj, name: &str, strict: bool) -> R<Option<Obj>> {
    let items = root.children("AXChildren");
    let titles = items
        .iter()
        .map(|item| item.text("AXTitle").unwrap_or_default())
        .collect::<Vec<_>>();
    Ok(menu_index(name, &titles, strict)?.map(|i| items[i].clone()))
}
#[derive(Default)]
struct OpenedMenus(Vec<Obj>);
impl Drop for OpenedMenus {
    fn drop(&mut self) {
        for menu in self.0.iter().rev() {
            let _ = menu.write("AXCancel", None);
        }
    }
}
pub(super) fn keycode(k: &str) -> R<(Vec<(u16, u64)>, u16)> {
    let key = k.to_ascii_lowercase();
    let mut keys = key.split('+').collect::<Vec<_>>();
    let code = match keys.pop().unwrap() {
        "return" | "enter" => 36,
        "tab" => 48,
        "space" => 49,
        "backspace" | "delete" => 51,
        "esc" | "escape" => 53,
        "forwarddelete" => 117,
        "f1" => 122,
        "f2" => 120,
        "f3" => 99,
        "f4" => 118,
        "f5" => 96,
        "f6" => 97,
        "f7" => 98,
        "f8" => 100,
        "f9" => 101,
        "f10" => 109,
        "f11" => 103,
        "f12" => 111,
        "minus" => 27,
        "equal" => 24,
        "leftbracket" => 33,
        "rightbracket" => 30,
        "semicolon" => 41,
        "quote" => 39,
        "comma" => 43,
        "period" => 47,
        "slash" => 44,
        "backslash" => 42,
        "grave" => 50,
        "left" => 123,
        "right" => 124,
        "up" => 126,
        "down" => 125,
        "home" => 115,
        "end" => 119,
        "pageup" => 116,
        "pagedown" => 121,
        c => {
            let a = "asdfhgzxcv§bqweryt123465=97-80]ou[ip_lj'k;\\,/nm.\u{60}";
            if c.chars().count() != 1 || matches!(c, "_" | "§") {
                return Err(invalid("unknown key"));
            }
            a.chars()
                .position(|x| Some(x) == c.chars().next())
                .ok_or(invalid("unknown key"))? as u16
        }
    };
    let mut mods = vec![];
    for k in keys {
        let m = match k {
            "cmd" | "command" => (55, 1 << 20),
            "alt" | "opt" | "option" => (58, 1 << 19),
            "ctrl" | "control" => (59, 1 << 18),
            "shift" => (56, 1 << 17),
            _ => return Err(invalid("unknown modifier")),
        };
        if !mods.contains(&m) {
            mods.push(m)
        }
    }
    // Match the modifier order used by Hands, regardless of spelling order.
    mods.sort_by_key(|m| match m.0 {
        55 => 0,
        59 => 1,
        58 => 2,
        _ => 3,
    });
    Ok((mods, code))
}
fn send_combo(
    combo: &str,
    front: bool,
    pid: i32,
    mut send: impl FnMut(u16, bool, u64, Option<i32>) -> R<()>,
) -> R<()> {
    let (mods, key) = keycode(combo)?;
    // Process-directed shortcuts can bypass the front window's key equivalents.
    let target = (!front || mods.is_empty()).then_some(pid);
    let mut flags = 0;
    let mut held = vec![];
    let mut result = (|| {
        for (code, mask) in mods {
            flags |= mask;
            send(code, true, flags, target)?;
            held.push((code, mask));
        }
        send(key, true, flags, target)?;
        send(key, false, flags, target)
    })();
    // Even a shortcut that changes focus must release every held modifier.
    for (code, mask) in held.into_iter().rev() {
        flags &= !mask;
        result = result.and(send(code, false, flags, target));
    }
    result
}
fn post(k: u16, d: bool, flags: u64, pid: Option<i32>) -> R<()> {
    unsafe {
        let evt = Obj::owned(CGEventCreateKeyboardEvent(null(), k, d)).ok_or_else(|| stale())?;
        CGEventSetFlags(evt.0, flags);
        diagnostics::route("keyEvent");
        sending();
        match pid {
            Some(pid) => CGEventPostToPid(pid, evt.0),
            None => CGEventPost(0, evt.0), // kCGHIDEventTap
        }
        mark("input_returned");
        Ok(())
    }
}
fn sent_key(combo: &str, front: bool) -> Action {
    let title = combo.to_uppercase();
    let note = if front {
        format!("sent {title} to the front window; inspect its state to confirm the result")
    } else {
        format!("sent {title} to the background window; inspect its state to confirm the result")
    };
    Action::new(note, false)
}
#[track_caller]
fn focus_error() -> Error {
    err(
        "foreground_required",
        "this action needs the attached window in front",
    )
}
impl Entry {
    #[track_caller]
    fn check_text(&self) -> R<()> {
        let mut status = 0;
        if self
            .e
            .get_status("AXValue", &mut status)
            .and_then(|v| v.string())
            != self.value
        {
            return Err(stale().changed("value").ax(status));
        }
        if self.e.selected() != self.selection {
            return Err(stale().changed("selected"));
        }
        Ok(())
    }
}
impl Session {
    #[track_caller]
    pub fn target(&self, word: &str) -> R<&Entry> {
        let id = word
            .parse::<i64>()
            .map_err(|_| invalid("expected an element number"))?;
        let r = self.view.get(id)?;
        diagnostics::control(&self.view, r);
        if !r.e.in_window(&self.t.win) {
            return Err(stale().vanished());
        }
        let mut status = 0;
        let role =
            r.e.get_status("AXRole", &mut status)
                .and_then(|v| v.string());
        if role.as_deref() != Some(&r.role) {
            return Err(stale().changed("role").ax(status));
        }
        if r.e
            .frame_status(&mut status)
            .is_none_or(|f| !f.close(r.frame))
        {
            return Err(stale().changed("screenRect").ax(status));
        }
        if matches!(r.e.text("AXEnabled").as_deref(), Some("false" | "0")) {
            return Err(err("disabled", "element is disabled"));
        }
        if r.secure {
            return Err(err("secure_field", "secure field is not exposed"));
        }
        if matches!(r.kind, "textfield" | "textarea" | "combobox") {
            r.check_text()?;
        }
        if r.kind == "button" {
            let n =
                r.e.text("AXTitle")
                    .filter(|s| !s.is_empty())
                    .or_else(|| r.e.text("AXDescription"))
                    .unwrap_or_default();
            if !n.is_empty() && n.trim() != r.label {
                return Err(stale().changed("name"));
            }
        }
        Ok(r)
    }
    pub fn focus_action(&mut self) -> R<Action> {
        if !self.pointer {
            return Err(focus_error());
        }
        self.destination.take();
        self.guard()?;
        self.t.win.write("AXRaise", None)?;
        let denied = || {
            err(
                "activation_failed",
                "the attached window did not become active",
            )
        };
        if !self.t.front() {
            self.check()?;
            let current = relay::front();
            if current != self.start_pid && current != self.t.pid {
                return Err(err("foreground_changed", "another app took focus"));
            }
            if self.t.root.get("AXFocusedWindow").as_ref() != Some(&self.t.win) {
                return Err(denied());
            }
            // A successful return is not evidence of actual activation.
            let _ = self.t.root.write("AXFrontmost", Some(&boolean(true)));
        }
        let start = Instant::now();
        while !self.t.front() {
            self.check()?;
            let current = relay::front();
            if current != self.start_pid && current != self.t.pid {
                return Err(err("foreground_changed", "another app took focus"));
            }
            if start.elapsed() >= ms(800) {
                return Err(denied());
            }
            self.pause(ms(20))?
        }
        // This is the only intentional change to the foreground anchor.
        self.anchor_focus(self.t.pid);
        if !self.started_front() {
            return Err(denied());
        }
        self.guard()?;
        Ok(Action::new("focused the attached window", true))
    }
    pub(super) fn mouse(
        &self,
        kind: usize,
        p: Point,
        count: isize,
        scroll: Option<(f64, f64)>,
    ) -> R<()> {
        self.guard()?;
        let f = self.t.frame()?;
        if !f.contains(p) {
            return Err(stale());
        }
        if self.started_front() {
            let top = top_window(p, false);
            let hit = Obj::under(p);
            let owner = top.is_some_and(|(pid, id, _)| pid == self.t.pid && id == self.t.id);
            let ax = hit.as_ref().is_some_and(|e| e.in_window(&self.t.win));
            if !owner || !ax {
                return Err(err("obscured", "point is covered"));
            }
        }
        unsafe {
            static SERIAL: std::sync::atomic::AtomicIsize =
                std::sync::atomic::AtomicIsize::new(0x4000);
            let uptime = msg!(
                msg!(class("NSProcessInfo"), "processInfo", P),
                "systemUptime",
                f64
            );
            let ns = msg!(class("NSEvent"),"mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",P,usize=>kind,Point=>Point{x:p.x-f.x,y:f.end().y-p.y},usize=>0,f64=>uptime,isize=>self.t.id as isize,P=>null(),isize=>SERIAL.fetch_add(1,Ordering::Relaxed),isize=>count,f32=>if kind==1||kind==3{1.}else{0.});
            let e = msg!(ns, "CGEvent", P);
            if e.is_null() {
                return Err(stale());
            }
            CGEventSetLocation(e, p);
            for (k, v) in [
                (3, i64::from(kind == 3 || kind == 4)),
                (7, 3),
                (91, self.t.id as i64),
                (92, self.t.id as i64),
            ] {
                CGEventSetIntegerValueField(e, k, v)
            }
            let set = libc::dlsym(libc::RTLD_DEFAULT, c"CGEventSetWindowLocation".as_ptr());
            if !set.is_null() {
                let func: unsafe extern "C" fn(P, Point) = std::mem::transmute(set);
                func(
                    e,
                    Point {
                        x: p.x - f.x,
                        y: p.y - f.y,
                    },
                )
            }
            if let Some((y, x)) = scroll {
                CGEventSetType(e, 22);
                CGEventSetIntegerValueField(e, 88, 1);
                for (i, d) in [(0, y), (1, x)] {
                    CGEventSetIntegerValueField(e, 11 + i, (d / 30.) as i64);
                    CGEventSetIntegerValueField(e, 96 + i, d.round() as i64);
                    CGEventSetDoubleValueField(e, 93 + i, d)
                }
            }
            diagnostics::route(match kind {
                5 => "pointerMove",
                6 | 7 | 27 => "pointerDrag",
                22 => "scroll",
                _ => "pointerClick",
            });
            sending();
            CGEventPostToPid(self.t.pid, e);
            mark("input_returned");
            Ok(())
        }
    }
    pub(super) fn drag_points(
        &self,
        p: Point,
        end: Point,
        check_start: impl FnOnce() -> R<()>,
        check_point: impl Fn(Point) -> R<()>,
    ) -> R<()> {
        if !self.pointer || !self.started_front() {
            return Err(focus_error());
        }
        // Hover can reveal or move a control. Recheck both ends before pressing.
        self.mouse(5, p, 0, None)?;
        self.pause(ms(40))?;
        check_start()?;
        self.mouse(1, p, 1, None)?;
        let mut last = p;
        let res = (|| {
            self.pause(ms(120))?;
            for i in 1..=16 {
                let t = i as f64 / 16.;
                let q = Point {
                    x: p.x + (end.x - p.x) * t,
                    y: p.y + (end.y - p.y) * t,
                };
                check_point(q)?;
                self.mouse(6, q, 1, None)?;
                last = q;
                self.pause(ms(20))?;
            }
            self.pause(ms(80))
        })();
        let up = self.mouse(2, last, 1, None);
        res.and(up)
    }
    pub(crate) fn key(&self, combo: &str) -> R<()> {
        let (mods, key) = keycode(combo)?;
        self.guard()?;
        resting()?;
        let mut relay = None;
        if !self.started_front() {
            if matches!(key, 12 | 13 | 45 | 46) && mods.iter().any(|m| m.0 == 55)
                || self.t.browser.is_some() && !matches!(key, 51 | 117 | 123..=126)
            {
                return Err(focus_error());
            }
            let focused = self.t.focus();
            let borrowed = relay::Relay::begin(self)?;
            if focused.is_some() && self.t.focus() != focused {
                return Err(stale().changed("focused"));
            }
            relay = Some(borrowed);
        }
        if self.t.root.get("AXFocusedWindow").as_ref() != Some(&self.t.win) {
            return Err(focus_error());
        }
        let result = self.held_key(combo, &relay);
        if let Some(r) = &mut relay {
            return result.and(r.finish());
        }
        result
    }
    pub fn borrow_window(&self) -> R<Option<relay::Relay<'_>>> {
        self.guard()?;
        resting()?;
        if self.started_front() {
            Ok(None)
        } else {
            relay::Relay::begin(self).map(Some)
        }
    }
    #[track_caller]
    pub fn check_window(&self, hold: &Option<relay::Relay<'_>>) -> R<()> {
        self.guard()?;
        if let Some(r) = hold {
            r.check()?
        } else if !self.t.front() {
            return Err(focus_error());
        }
        Ok(())
    }
    pub fn held_key(&self, combo: &str, relay: &Option<relay::Relay<'_>>) -> R<()> {
        let front = self.started_front() && relay.is_none();
        send_combo(combo, front, self.t.pid, |code, down, flags, pid| {
            if down {
                self.check_window(relay)?;
                if self.t.root.get("AXFocusedWindow").as_ref() != Some(&self.t.win) {
                    return Err(focus_error());
                }
                if pid.is_none() {
                    if self
                        .t
                        .root
                        .get("AXFocusedUIElement")
                        .is_some_and(|e| e.elem().is_none_or(|e| !e.in_window(&self.t.win)))
                    {
                        return Err(err(
                            "focus_lost",
                            "keyboard focus moved away from the attached window; input stopped",
                        ));
                    }
                    self.guard()?;
                }
            }
            post(code, down, flags, pid)
        })
    }
    fn select(&self, r: &Entry, wanted: &[String]) -> R<Action> {
        if !matches!(r.kind, "textfield" | "textarea" | "combobox") {
            if wanted.len() != 1 {
                return Err(invalid("select one option"));
            }
            if r.value.as_ref() == Some(&wanted[0]) {
                return Ok(Action::new("already selected", true));
            }
            if r.kind == "popup" {
                return self.popup_select(r, &wanted[0]);
            }
            let kids = r.e.children("AXChildren");
            let found = unique(&kids, &wanted[0]);
            let item = found?;
            self.guard()?;
            if item.pid() != self.t.pid {
                return Err(stale());
            }
            item.write("AXPress", None)?;
            self.pause(ms(45))?;
            return Ok(Action::new(
                format!("chose {} in {}", quote(&wanted[0]), r.named()),
                r.e.text("AXValue").as_ref() == Some(&wanted[0]) || item.yes("AXSelected"),
            ));
        }
        let text = r.value.as_deref().ok_or_else(|| stale())?;
        if self.menu_active() {
            return Err(err("menu_open", "close the menu before selecting text"));
        }
        let spans = matches(text, wanted)?;
        let offset = text::offsets(&r.e, text);
        let indexed = spans
            .iter()
            .map(|r| text::indexed(*r, offset))
            .collect::<R<Vec<_>>>()?;
        let values: Vec<_> = indexed.iter().map(|v| range(*v)).collect();
        self.guard()?;
        r.check_text()?;
        if spans.len() == 1 {
            r.e.write("AXSelectedTextRange", Some(&values[0]))?
        } else {
            r.e.write(
                "AXSelectedTextRanges",
                Some(&list(&values.iter().map(|v| v.0).collect::<Vec<_>>())),
            )?
        }
        for _ in 0..10 {
            if !r.e.in_window(&self.t.win) || r.e.text("AXValue") != r.value {
                return Err(stale());
            }
            let ok = if spans.len() == 1 {
                r.e.selected() == Some(indexed[0])
            } else {
                r.e.get("AXSelectedTextRanges").map(|v| {
                    v.array()
                        .iter()
                        .filter_map(|x| x.decode::<Range>(4))
                        .collect::<Vec<_>>()
                }) == Some(indexed.clone())
            };
            if ok {
                return Ok(Action::new(
                    format!(
                        "selected {} at {} in {} · verified",
                        wanted
                            .iter()
                            .map(|x| quote(x))
                            .collect::<Vec<_>>()
                            .join(", "),
                        spans
                            .iter()
                            .map(|x| format!("{}–{}", x.0, x.0 + x.1))
                            .collect::<Vec<_>>()
                            .join(", "),
                        r.named()
                    ),
                    true,
                ));
            }
            self.pause(ms(20))?
        }
        Err(err("text_mismatch", "selection was not applied"))
    }
    pub fn edit(&self, r: &Entry, v: &str, set: bool) -> R<Action> {
        if r.secure || !r.e.in_window(&self.t.win) {
            return Err(stale());
        }
        if set && r.kind == "datetime" {
            let d = date(&r.e, v)?;
            r.e.write("AXValue", Some(&d))?;
            return Ok(Action::new(
                "date set",
                r.e.get("AXValue").as_ref() == Some(&d),
            ));
        }
        if set && matches!(r.kind, "slider" | "stepper") {
            let x = v
                .parse::<f64>()
                .ok()
                .filter(|v| v.is_finite())
                .ok_or(invalid("number required"))?;
            return self.set_number(r, x);
        }
        if !matches!(r.kind, "textfield" | "textarea" | "combobox" | "cell") {
            return Err(invalid("not an editable field"));
        }
        if self.t.qt && set {
            return Err(err(
                "unsupported_target",
                "direct value assignment is unreliable in this toolkit",
            ));
        }
        let old = r.value.as_deref().ok_or_else(|| stale())?;
        let expected = if set {
            v.to_owned()
        } else {
            replace(
                old,
                text::logical(
                    r.selection.ok_or_else(|| stale())?,
                    text::offsets(&r.e, old),
                )?,
                v,
            )?
        };
        if expected == old {
            return Ok(Action::new("text already matches", true));
        }
        self.guard()?;
        r.check_text()?;
        let began = Instant::now();
        r.e.write(if set { "AXValue" } else { "AXSelectedText" }, Some(&s(v)))?;
        let mut unchanged = true;
        for _ in 0..10 {
            if !r.e.in_window(&self.t.win) {
                return Err(stale());
            }
            let actual = r.e.text("AXValue");
            unchanged &= actual == r.value;
            if actual.is_some_and(|actual| {
                actual == expected
                    || set && r.kind == "textfield" && text::formatted(&actual, &expected)
            }) {
                return Ok(Action {
                    note: if set {
                        format!("set {} · verified", r.named())
                    } else {
                        format!(
                            "inserted {} characters into {} · verified",
                            v.graphemes(true).count(),
                            r.named()
                        )
                    },
                    confirmed: true,
                    effect: None,
                    expected: Some((
                        r.e.clone(),
                        if set {
                            r.e.text("AXValue")
                                .filter(|a| text::formatted(a, &expected))
                                .ok_or_else(|| stale())?
                        } else {
                            expected
                        },
                    )),
                });
            }
            self.pause(ms(20))?
        }
        if unchanged
            && self.view.web
            && r.role == "AXTextField"
            && self.started_front()
            && web_text(v)
            && in_page(&r.e, &self.t.win)
        {
            return self.web_keys(r, v, expected, set, began);
        }
        Err(err(
            "text_mismatch",
            "text readback did not match; inspect the field before retrying",
        ))
    }
    pub(super) fn menu(&self, path: &str) -> R<Action> {
        self.choose_menu(path, false)
    }
    pub(super) fn choose_menu(&self, path: &str, strict: bool) -> R<Action> {
        let mut held = self.borrow_window()?;
        if self.menu_active() {
            return Err(err("menu_open", "another menu owns keyboard input"));
        }
        let mut root = self
            .t
            .root
            .get("AXMenuBar")
            .and_then(Obj::elem)
            .ok_or_else(|| stale())?;
        let parts: Vec<_> = path.split(['>', '›']).map(str::trim).collect();
        if parts.len() < 2 {
            return Err(invalid("use Menu > Item"));
        }
        let mut ancestors: Vec<(Obj, Obj)> = vec![];
        let mut opened = OpenedMenus::default();
        for (i, name) in parts.iter().enumerate() {
            let mut found = menu_item(&root, name, strict)?;
            // Dynamic menus can populate only after their ancestors open.
            // Never open one in a background application. Every real AX
            // action, including the probe and its cancellation, is audited.
            if self.started_front()
                && !ancestors.is_empty()
                && (found.is_none() || matches!(menu_title(name).as_str(), "undo" | "redo"))
            {
                for (parent, menu) in ancestors.iter().skip(opened.0.len()) {
                    self.check_window(&held)?;
                    resting()?;
                    if parent.pid() != self.t.pid || !parent.children("AXChildren").contains(menu) {
                        return Err(stale());
                    }
                    parent.write("AXPress", None)?;
                    opened.0.push(menu.clone());
                    self.pause(ms(300))?;
                    self.check_window(&held)?;
                }
                found = menu_item(&root, name, strict)?;
            }
            let item = found.ok_or_else(|| {
                err(
                    "menu_item_not_found",
                    "no matching menu item; no item was chosen",
                )
            })?;
            if item.pid() != self.t.pid || item.text("AXEnabled").as_deref() == Some("false") {
                return Err(stale());
            }
            self.guard()?;
            if i + 1 == parts.len() {
                self.check_window(&held)?;
                if !item.yes("AXEnabled")
                    || !self.started_front()
                        && (ellipsis(name) || ellipsis(&item.text("AXTitle").unwrap_or_default()))
                {
                    return Err(focus_error());
                }
                if item
                    .children("AXChildren")
                    .iter()
                    .any(|x| x.text("AXRole").as_deref() == Some("AXMenu"))
                {
                    return Err(err("submenu_required", "name the item inside the submenu"));
                }
                if menu_item(&root, name, strict)?.as_ref() != Some(&item) {
                    return Err(stale());
                }
                self.check_window(&held)?;
                item.write("AXPress", None)?;
                opened.0.clear();
                if let Some(r) = &mut held {
                    r.finish()?
                }
                return Ok(Action::new(format!("chose {path}"), false));
            }
            root = item
                .children("AXChildren")
                .into_iter()
                .find(|c| c.text("AXRole").as_deref() == Some("AXMenu"))
                .ok_or_else(|| stale())?;
            ancestors.push((item, root.clone()));
        }
        Err(invalid("invalid menu path"))
    }
    pub fn action(&self, r: &Request) -> R<Action> {
        let a = &r.args;
        let cmd = r.name.as_str();
        if r.flag("pointer") && (!self.pointer || !self.started_front()) {
            return Err(focus_error());
        }
        if !matches!(cmd, "select" | "type" | "key" | "wait") {
            self.destination.take();
        }
        match cmd {
            "wait" => {
                let n = a
                    .first()
                    .map(|v| v.parse())
                    .unwrap_or(Ok(500u64))
                    .map_err(|_| invalid("invalid milliseconds"))?;
                self.pause(ms(n))?;
                Ok(Action::new(format!("Waited {n} ms"), false))
            }
            "click" if !r.flag("pointer") && !r.flag("double") && point(&a[0]).is_none() => {
                let x = self.target(&a[0])?;
                let name = self
                    .origin
                    .get(x.id)
                    .map(Entry::named)
                    .unwrap_or_else(|_| x.named());
                if r.flag("right") && !self.started_front() {
                    return Err(focus_error());
                }
                let k = if r.flag("right") {
                    "AXShowMenu"
                } else {
                    "AXPress"
                };
                self.guard()?;
                if !x.e.in_window(&self.t.win) {
                    return Err(stale());
                }
                if k == "AXPress" {
                    if x.kind == "thumbnail" {
                        return self.select_thumbnail(x);
                    }
                    if let Some(selection) = self.select_item_row(x)? {
                        return Ok(selection);
                    }
                }
                let text = k == "AXPress" && matches!(x.kind, "textarea" | "textfield");
                if text && !x.e.actions().iter().any(|action| action == "AXPress") {
                    return self.click_text(x, &name);
                }
                if let Err(error) = x.e.write(k, None) {
                    if text && error.ax_error == Some(-25206) {
                        return self.click_text(x, &name);
                    }
                    return Err(error);
                }
                let confirmed = matches!(x.kind, "radio" | "checkbox")
                    && x.e.text("AXValue").is_some_and(|v| Some(v) != x.value);
                Ok(Action::new(format!("clicked {name}"), confirmed))
            }
            "click" | "drag" | "hover" | "scroll" => {
                let (p, height) = self.location(&a[0])?;
                if cmd == "drag" && !self.pointer {
                    let (end, _) = self.location(&a[1])?;
                    return self.select_drag(p, end);
                }
                if !self.started_front()
                    && cmd != "scroll"
                    && (r.flag("right") || cmd == "drag" || self.would_cover_front()?)
                {
                    return Err(focus_error());
                }
                resting()?;
                match cmd {
                    "click" => {
                        let down = if r.flag("right") { 3 } else { 1 };
                        for i in 1..=if r.flag("double") { 2 } else { 1 } {
                            self.mouse(down, p, i, None)?;
                            self.mouse(down + 1, p, i, None)?
                        }
                    }
                    "drag" => {
                        let (end, _) = self.location(&a[1])?;
                        self.drag_points(
                            p,
                            end,
                            || {
                                if self.location(&a[0])?.0 != p || self.location(&a[1])?.0 != end {
                                    return Err(stale());
                                }
                                Ok(())
                            },
                            |_| Ok(()),
                        )?;
                    }
                    "hover" => {
                        let near = Point {
                            x: p.x - 2.,
                            y: p.y,
                        };
                        if self.t.frame()?.contains(near) {
                            self.mouse(5, near, 0, None)?;
                            self.pause(ms(40))?;
                        }
                        self.mouse(5, p, 0, None)?;
                        self.pause(ms(40))?;
                    }
                    _ => {
                        let pages = a.get(2).and_then(|s| s.parse::<f64>().ok()).unwrap_or(1.);
                        let d = geometry::page_distance(height, pages);
                        let delta = match a[1].as_str() {
                            "up" => (d, 0.),
                            "down" => (-d, 0.),
                            "left" => (0., d),
                            _ => (0., -d),
                        };
                        self.mouse(5, p, 0, Some(delta))?
                    }
                }
                Ok(Action::new(cmd, false))
            }
            "select" => {
                let x = self.target(&a[0])?;
                let mut result = self.select(x, &a[1..])?;
                self.destination.replace(
                    matches!(x.kind, "textarea" | "textfield" | "combobox").then(|| x.e.clone()),
                );
                if let Ok(initial) = self.origin.get(x.id) {
                    result.note = result.note.replace(&x.named(), &initial.named())
                }
                Ok(result)
            }
            "type" | "set" => {
                let x = if a.len() == 2 {
                    self.target(&a[0])?
                } else {
                    let e = self
                        .destination
                        .borrow()
                        .clone()
                        .or_else(|| self.t.focus())
                        .ok_or_else(|| stale())?;
                    let row = self
                        .view
                        .rows
                        .iter()
                        .find(|r| r.e == e)
                        .ok_or_else(|| stale())?;
                    self.target(&row.id.to_string())?
                };
                if r.flag("enter") && self.t.focus().as_ref() != Some(&x.e) {
                    return Err(stale());
                }
                diagnostics::public_text();
                let mut z = self.edit(x, a.last().unwrap(), cmd == "set")?;
                self.destination.replace(Some(x.e.clone()));
                if r.flag("enter") {
                    if self.t.focus().as_ref() != Some(&x.e) {
                        return Err(stale());
                    }
                    self.key("return")?;
                    z.confirmed = false;
                    z.expected = None
                }
                if let Ok(original) = self.origin.get(x.id) {
                    z.note = z.note.replace(&x.named(), &original.named())
                }
                Ok(z)
            }
            "press" => {
                let e = &self.target(&a[0])?.e;
                if !e.actions().contains(&a[1]) {
                    return Err(invalid("action not supported"));
                }
                self.guard()?;
                e.write(&a[1], None)?;
                Ok(Action::new(format!("pressed {}", a[1]), false))
            }
            "menu" => {
                if let Some(q) = script::table(self, &a[0])? {
                    return Ok(q);
                }
                self.menu(&a[0])
            }
            "key" => {
                if let Some(action) = self.text_key(&a[0])? {
                    return Ok(action);
                }
                self.destination.take();
                self.key(&a[0])?;
                Ok(sent_key(&a[0], self.started_front()))
            }
            "doc" => script::document(self, a),
            "open" | "close-tab" => self.navigate(r),
            "js" | "paste" => script::browser(self, r),
            _ => Err(invalid("unsupported action")),
        }
    }
}

// One printable Unicode event only. A partial write must never trigger a replay.
fn web_text(s: &str) -> bool {
    !s.is_empty()
        && s.encode_utf16().count() <= 20
        && !s.contains(|c: char| {
            c.is_control() || matches!(c, '\u{2028}' | '\u{2029}' | '\u{f700}'..='\u{f8ff}')
        })
}
fn in_page(field: &Obj, window: &Obj) -> bool {
    let mut node = field.clone();
    for _ in 0..48 {
        if node == *window {
            break;
        }
        match node.text("AXRole").as_deref() {
            Some("AXWebArea") => return node.in_window(window),
            Some("AXSheet" | "AXMenu") => break,
            _ => {}
        }
        let Some(parent) = node.get("AXParent").and_then(Obj::elem) else {
            break;
        };
        node = parent;
    }
    false
}

impl Session {
    #[track_caller]
    pub(super) fn uninterrupted(&self, since: Instant) -> R<()> {
        self.guard()?;
        resting()?;
        if !self.started_front()
            || self.menu_active()
            || !self.t.win.children("AXSheets").is_empty()
            || recent_input() < since.elapsed().as_secs_f64()
        {
            return Err(err("busy", "input interrupted or focus changed"));
        }
        Ok(())
    }

    fn web_keys(
        &self,
        r: &Entry,
        v: &str,
        expected: String,
        set: bool,
        began: Instant,
    ) -> R<Action> {
        let old = r.value.as_deref().ok_or_else(|| stale())?;
        let initial = r.selection.ok_or_else(|| stale())?;
        let wanted = if set {
            Range(0, old.encode_utf16().count() as isize)
        } else {
            initial
        };
        let check = |sel, focused| -> R<()> {
            self.uninterrupted(began)?;
            if !r.e.in_window(&self.t.win)
                || r.e.text("AXRole").as_deref() != Some("AXTextField")
                || r.e.text("AXSubrole").as_deref() == Some("AXSecureTextField")
                || !r.e.yes("AXEnabled")
                || !in_page(&r.e, &self.t.win)
                || r.e.text("AXValue") != r.value
                || r.e.selected() != Some(sel)
                || focused && (!r.e.yes("AXFocused") || self.t.focus().as_ref() != Some(&r.e))
            {
                return Err(stale());
            }
            Ok(())
        };
        check(initial, false)?;
        if self.t.focus().as_ref() != Some(&r.e) || !r.e.yes("AXFocused") {
            r.e.write("AXFocused", Some(&boolean(true)))?;
            self.pause(ms(85))?;
        }
        check(initial, true)?;
        if initial != wanted {
            r.e.write("AXSelectedTextRange", Some(&range(wanted)))?;
            self.pause(ms(35))?;
        }
        let text: Vec<_> = v.encode_utf16().collect();
        let event = |down| unsafe {
            let e =
                Obj::owned(CGEventCreateKeyboardEvent(null(), 0, down)).ok_or_else(|| stale())?;
            CGEventSetFlags(e.0, 0);
            CGEventKeyboardSetUnicodeString(e.0, text.len(), text.as_ptr());
            Ok::<_, Error>(e)
        };
        let pair = [event(true)?, event(false)?];
        check(wanted, true)?;
        self.guard()?;
        diagnostics::route("keyEvent");
        sending();
        for e in pair {
            unsafe { CGEventPostToPid(self.t.pid, e.0) }
        }
        mark("input_returned");
        for _ in 0..12 {
            self.pause(ms(25))?;
            self.guard()?;
            if !r.e.in_window(&self.t.win) {
                return Err(stale());
            }
            if r.e.text("AXValue").as_ref() == Some(&expected) {
                let mut a = Action::new("entered text in the web field", false);
                a.expected = Some((r.e.clone(), expected));
                return Ok(a);
            }
        }
        Err(err(
            "text_mismatch",
            "Keyboard input did not match the original field. Inspect it before retrying.",
        ))
    }
}
#[cfg(test)]
mod input_tests {
    use super::*;
    #[test]
    fn front_shortcuts_use_hid_with_balanced_modifiers() {
        let cmd = 1 << 20;
        let shift = 1 << 17;
        let mut events = vec![];
        send_combo("shift+cmd+a", true, 42, |code, down, flags, pid| {
            events.push((code, down, flags, pid));
            Ok(())
        })
        .unwrap();
        assert_eq!(
            events,
            [
                (55, true, cmd, None),
                (56, true, cmd | shift, None),
                (0, true, cmd | shift, None),
                (0, false, cmd | shift, None),
                (56, false, cmd, None),
                (55, false, 0, None),
            ]
        );
        let note = sent_key("cmd+a", true);
        assert!(!note.confirmed);
        assert_eq!(
            note.note,
            "sent CMD+A to the front window; inspect its state to confirm the result"
        );
    }

    #[test]
    fn interrupted_combo_releases_modifiers_on_the_original_route() {
        for (front, target) in [(true, None), (false, Some(42))] {
            let mut events = vec![];
            let result = send_combo("cmd+a", front, 42, |code, down, flags, pid| {
                assert_eq!(pid, target);
                if code == 0 {
                    return Err(focus_error());
                }
                events.push((code, down, flags));
                Ok(())
            });
            assert!(result.is_err());
            assert_eq!(events, [(55, true, 1 << 20), (55, false, 0)]);
        }
    }
    #[test]
    fn exact_menu_wins_before_ellipsis_fallback() {
        let titles = ["Line Number".into(), "Line Number…".into()];
        assert_eq!(
            menu_index("Line Number...", &titles, false).unwrap(),
            Some(1)
        );
        assert_eq!(menu_index("Line Number", &titles, false).unwrap(), Some(0));
        assert_eq!(
            menu_index("Line Number", &titles[1..], false).unwrap(),
            Some(0)
        );
        assert_eq!(
            menu_index("Line Number…", &titles[..1], true).unwrap(),
            None
        );
        assert!(menu_index(
            "Line Number…",
            &["Line Number…".into(), "Line Number...".into()],
            false
        )
        .is_err());
        assert_eq!(
            menu_index("Undo", &["Undo edit".into()], false).unwrap(),
            Some(0)
        );
        assert_eq!(
            menu_index("Save", &["Save As…".into()], false).unwrap(),
            None
        );
    }
    #[test]
    fn one_printable_event_only() {
        assert!(web_text("서울🌙"));
        assert!(web_text(&"😀".repeat(10)));
        for unsafe_text in ["", "\t", "a\n", "\u{f700}", "x\r", "x\u{2028}"] {
            assert!(!web_text(unsafe_text));
        }
        assert!(!web_text(&"😀".repeat(11)));
    }
}
