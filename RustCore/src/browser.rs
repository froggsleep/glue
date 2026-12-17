//! Browser chrome is read live. Page DOM nodes never authorize an address or a close.
use super::*;
use std::cell::RefCell;
#[derive(Default)]
pub struct Tabs(RefCell<HashSet<Obj>>);
#[derive(Default)]
struct Chrome {
    tabs: Vec<Obj>,
    selected: Vec<Obj>,
    fields: Vec<Obj>,
    page: Option<Obj>,
    sheet: bool,
    dialog: bool,
    incomplete: bool,
}
impl Chrome {
    fn scan(t: &Target) -> Self {
        let mut out = Self::default();
        let mut stack = vec![(t.win.clone(), false, 0)];
        let mut seen = HashSet::new();
        let attrs = ["AXRole", "AXSubrole", "AXChildren", "AXValue"].map(s);
        let keys = list(&attrs.each_ref().map(|x| x.0));
        while let Some((e, toolbar, d)) = stack.pop() {
            if !seen.insert(e.clone()) {
                continue;
            }
            if seen.len() > 600 || d > 20 {
                out.incomplete = true;
                break;
            }
            let a = e.many(&keys);
            let get = |n: usize| a.get(n).and_then(Obj::string).unwrap_or_default();
            let (role, sub) = (get(0), get(1));
            if role == "AXWebArea" {
                out.page.get_or_insert(e);
                continue;
            }
            if role == "AXSheet" {
                out.sheet = true
            }
            if d <= 5
                && (role == "AXGroup"
                    && matches!(
                        sub.as_str(),
                        "AXApplicationDialog" | "AXApplicationAlertDialog"
                    )
                    || matches!(
                        sub.as_str(),
                        "AXDialog" | "AXSystemDialog" | "AXAlertDialog"
                    ) && e.yes("AXModal"))
            {
                out.dialog = true
            }
            if sub == "AXTabButton" {
                if matches!(get(3).as_str(), "true" | "1") {
                    out.selected.push(e.clone())
                }
                out.tabs.push(e);
                continue;
            }
            if toolbar && role == "AXTextField" && sub != "AXSearchField" {
                out.fields.push(e.clone())
            }
            if let Some(cs) = a.get(2) {
                for c in cs.array().into_iter().rev().filter_map(Obj::elem) {
                    stack.push((c, toolbar || role == "AXToolbar", d + 1))
                }
            }
        }
        if !t.win.children("AXSheets").is_empty()
            || t.root
                .get("AXFocusedWindow")
                .and_then(Obj::elem)
                .is_some_and(|e| {
                    e.text("AXRole").as_deref() == Some("AXSheet") && e.in_window(&t.win)
                })
        {
            out.sheet = true
        }
        out
    }
    fn safe(&self) -> R<()> {
        if self.incomplete || self.sheet {
            return Err(err(
                "tab_unavailable",
                "browser controls unavailable or a sheet is open",
            ));
        }
        Ok(())
    }
    fn current(&self) -> R<&Obj> {
        self.safe()?;
        match self.selected.as_slice() {
            [e] => Ok(e),
            _ => Err(err(
                "tab_unavailable",
                "cannot identify exactly one selected tab",
            )),
        }
    }
    fn url(&self) -> Option<String> {
        let u = self.page.as_ref()?.get("AXURL")?;
        u.url_string()
    }
    fn ready(&self) -> bool {
        self.page.as_ref().is_some_and(|p| {
            !p.yes("AXElementBusy") && !matches!(p.text("AXLoaded").as_deref(), Some("0" | "false"))
        })
    }
}
pub fn has_page(t: &Target) -> bool {
    Chrome::scan(t).page.is_some()
}
pub fn guard_script(t: &Target) -> R<bool> {
    let c = Chrome::scan(t);
    c.safe()?;
    if c.dialog
        || t.root.get("AXMenuBar").is_some_and(|bar| {
            bar.children("AXChildren")
                .iter()
                .any(|item| item.yes("AXSelected"))
        })
    {
        return Err(err(
            "tab_unavailable",
            "dismiss the open dialog or menu before running a script",
        ));
    }
    Ok(t.root.yes("AXHidden")
        || t.root.children("AXWindows").iter().any(|w| {
            w != &t.win
                && (w.yes("AXModal")
                    || matches!(
                        w.text("AXSubrole").as_deref(),
                        Some("AXDialog" | "AXSystemDialog")
                    ))
        }))
}
fn components(url: &str) -> Option<(String, String, String, String)> {
    unsafe {
        let c = msg!(class("NSURLComponents"),"componentsWithString:",P,P=>s(url).0);
        if c.is_null() {
            return None;
        }
        let host = ns(c, "host").to_lowercase();
        if host.is_empty() {
            return None;
        }
        let port = ns(c, "port");
        let decoded = |k: &str| {
            let v = ns(c, k);
            let n = msg!(s(&v).0, "stringByRemovingPercentEncoding", P);
            if n.is_null() {
                v
            } else {
                ns(n, "precomposedStringWithCanonicalMapping")
            }
        };
        Some((
            host.strip_prefix("www.").unwrap_or(&host).into(),
            if matches!(port.as_str(), "80" | "443") {
                String::new()
            } else {
                port
            },
            decoded("path").trim_end_matches('/').into(),
            decoded("query"),
        ))
    }
}
pub(super) fn address(raw: &str) -> R<String> {
    let url = raw.trim();
    if url.is_empty() || url.chars().any(char::is_control) {
        return Err(invalid("invalid address"));
    }
    if url.starts_with("about:") {
        return Ok(url.into());
    }
    let url = if url.contains("://") {
        url.to_owned()
    } else {
        format!("https://{url}")
    };
    if !matches!(
        url.split_once("://")
            .unwrap()
            .0
            .to_ascii_lowercase()
            .as_str(),
        "https" | "http"
    ) || components(&url).is_none()
    {
        return Err(invalid("expected a browser address"));
    }
    Ok(url)
}
fn same(want: &str, got: &str) -> bool {
    if want == got {
        return true;
    }
    match (components(want), components(got)) {
        (Some((h, p, path, q)), Some((h2, p2, path2, q2))) => {
            h == h2 && p == p2 && path == path2 && (q.is_empty() || q == q2)
        }
        _ => false,
    }
}
fn added<T: Eq>(old: &[T], now: &[T], selected: &T) -> bool {
    !old.is_empty()
        && now.len() == old.len() + 1
        && !old.contains(selected)
        && now.contains(selected)
        && old.iter().all(|e| now.contains(e))
}
fn removed<T: Eq>(old: &[T], now: &[T], tab: &T) -> bool {
    old.len() > 1
        && old.len() == now.len() + 1
        && old.contains(tab)
        && !now.contains(tab)
        && now.iter().all(|e| old.contains(e))
}
fn close_item(t: &Target) -> Option<Obj> {
    let bar = t.root.get("AXMenuBar")?.elem()?;
    for top in bar.children("AXChildren") {
        for menu in top.children("AXChildren") {
            if menu.text("AXRole").as_deref() != Some("AXMenu") {
                continue;
            }
            let mut plain = vec![];
            let mut shift = false;
            for item in menu.children("AXChildren") {
                if !item
                    .text("AXMenuItemCmdChar")
                    .is_some_and(|v| v.eq_ignore_ascii_case("w"))
                {
                    continue;
                }
                match item.text("AXMenuItemCmdModifiers").as_deref() {
                    Some("0") => plain.push(item),
                    Some("1") => shift = true,
                    _ => {}
                }
            }
            if shift && plain.len() == 1 && plain[0].yes("AXEnabled") && plain[0].pid() == t.pid {
                return plain.pop();
            }
        }
    }
    None
}
impl Session {
    pub fn navigate(&self, req: &Request) -> R<Action> {
        self.guard()?;
        let close = req.name == "close-tab";
        let new = req.flag("new-tab");
        if self.t.browser.is_none() || (close || new || !self.started_front()) && !self.t.chromium {
            return Err(err(
                "unsupported",
                "this browser does not support the requested navigation",
            ));
        }
        let before = Chrome::scan(&self.t);
        before.safe()?;
        if close {
            let tab = before.current()?.clone();
            if !self.tabs.0.borrow().contains(&tab) {
                return Err(err(
                    "foreign_tab",
                    "the tab in front is not one glue opened; no tab was closed. Tabs the person opened stay theirs",
                ));
            }
            if before.tabs.len() < 2 {
                return Err(err("tab_unavailable", "cannot close the last tab"));
            }
            let title = tab.text("AXDescription").unwrap_or_default();
            let mut hold = self.borrow_window()?;
            let mut item = None;
            for _ in 0..30 {
                self.check_window(&hold)?;
                item = close_item(&self.t);
                if item.is_some() {
                    break;
                }
                self.pause(ms(50))?
            }
            let item = item.ok_or(err(
                "unsupported",
                "cannot distinguish Close Tab from Close Window",
            ))?;
            let now = Chrome::scan(&self.t);
            if now.current()? != &tab || now.tabs != before.tabs || !item.yes("AXEnabled") {
                return Err(stale());
            }
            self.check_window(&hold)?;
            self.tabs.0.borrow_mut().remove(&tab);
            item.write("AXPress", None)?;
            if let Some(r) = &mut hold {
                r.finish()?
            }
            for _ in 0..40 {
                self.guard()?;
                let now = Chrome::scan(&self.t);
                if now.current().is_ok() && removed(&before.tabs, &now.tabs, &tab) {
                    return Ok(Action::new(
                        format!("closed tab {} · verified", quote(&title)),
                        true,
                    ));
                }
                self.pause(ms(50))?
            }
            return Err(err(
                "tab_unavailable",
                "close was sent but the tab removal was not confirmed",
            ));
        }
        let url = address(&req.args[0])?;
        let field = before.fields.first().ok_or(err(
            "address_field_missing",
            "no address field in the attached browser toolbar",
        ))?;
        if new {
            before.current()?;
        }
        let mut hold = self.borrow_window()?;
        self.check_window(&hold)?;
        if !field.in_window(&self.t.win) {
            return Err(stale());
        }
        if self.started_front() {
            field.write("AXFocused", Some(&boolean(true)))?
        }
        field.write("AXValue", Some(&s(&url)))?;
        if !self.started_front() {
            field.write("AXPress", None)?
        }
        self.pause(ms(60))?;
        self.check_window(&hold)?;
        if !field.yes("AXFocused")
            || field.text("AXValue").as_ref() != Some(&url)
            || !field.in_window(&self.t.win)
        {
            return Err(err(
                "address_input_unverified",
                "the address field lost focus or changed before Return",
            ));
        }
        let now = Chrome::scan(&self.t);
        now.safe()?;
        if now.tabs != before.tabs || now.selected != before.selected {
            return Err(stale());
        }
        self.held_key(if new { "alt+return" } else { "return" }, &hold)?;
        if let Some(r) = &mut hold {
            r.finish()?
        }
        let start = Instant::now();
        let mut last = None;
        let mut seen = false;
        let mut opened = None;
        while start.elapsed() < ms(8000) {
            self.pause(ms(if last.is_some() { 300 } else { 90 }))?;
            self.guard()?;
            let now = Chrome::scan(&self.t);
            now.safe()?;
            if new {
                let tab = now.current()?;
                if now.tabs == before.tabs && opened.is_none() {
                    continue;
                }
                if !added(&before.tabs, &now.tabs, tab) || opened.as_ref().is_some_and(|x| x != tab)
                {
                    return Err(err(
                        "tab_unavailable",
                        "ambiguous tab change, no ownership assumed",
                    ));
                }
                opened = Some(tab.clone());
                self.tabs.0.borrow_mut().insert(tab.clone());
            } else if !before.selected.is_empty() && now.selected != before.selected {
                return Err(err("foreign_tab", "the selected tab changed"));
            }
            let shown = now.url();
            if let Some(ref got) = shown {
                seen = true;
                if same(&url, got) {
                    return Ok(Action::new(format!("opened {got} · verified"), true));
                }
                if now.ready() && shown != before.url() && shown == last {
                    last = shown;
                    break;
                }
            }
            last = shown;
        }
        if new && opened.is_none() {
            return Err(err("tab_unavailable", "no new selected tab was confirmed"));
        }
        if !seen {
            return Ok(Action::new(format!("sent navigation for {url}; the window's address could not be read, so inspect the page to confirm"),false));
        }
        Err(err(
            "address_mismatch",
            format!(
                "asked for {url}, but the window shows {}. Do not read this page as {url}; a redirect you expected can be read as what it is",
                last.as_deref().unwrap_or("no address yet")
            ),
        ))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn address_parity() {
        let _p = Pool::new();
        assert!(same(
            "https://example.org/in/café",
            "http://www.example.org:80/in/cafe%CC%81/?src=x"
        ));
        assert!(!same("https://a.co/q?id=1", "https://a.co/q?id=2"));
        assert!(!same("https://a.co/q", "https://a.co:81/q"));
        assert_eq!(address("example.org").unwrap(), "https://example.org");
        assert!(address("javascript://bad").is_err());
    }
    #[test]
    fn tab_ownership() {
        assert!(added(&[1, 2], &[1, 3, 2], &3));
        assert!(!added(&[1, 2], &[1, 2, 3], &2));
        assert!(!added(&[1, 2], &[1, 3, 4], &3));
        assert!(!added(&[1], &[1, 2, 3], &3));
        assert!(removed(&[1, 2, 3], &[1, 3], &2));
        assert!(!removed(&[1, 2, 3], &[1, 2], &2));
        assert!(!removed(&[1], &[], &1))
    }
}

// Check the actual page, not the address field. A navigation can start after
// the action has already returned, even when AX reports no new events.
pub struct Watch {
    url: Option<String>,
    grace: Duration,
    epoch: u64,
}
impl Session {
    pub fn watch_page(&self, r: &Request) -> Option<Watch> {
        if !self.t.chromium {
            return None;
        }
        let grace = match r.name.as_str() {
            "open" => 3000,
            "type" if r.flag("enter") => 1500,
            "key"
                if matches!(
                    r.args[0].to_lowercase().as_str(),
                    "return"
                        | "enter"
                        | "cmd+r"
                        | "cmd+["
                        | "cmd+]"
                        | "cmd+left"
                        | "cmd+right"
                        | "alt+left"
                        | "alt+right"
                ) =>
            {
                1500
            }
            "click" if !r.flag("right") => {
                if r.args[0]
                    .parse()
                    .ok()
                    .and_then(|n| self.view.get(n).ok())
                    .is_some_and(|e| e.kind == "link")
                {
                    1500
                } else {
                    800
                }
            }
            "select" | "press" | "menu" => 800,
            _ => return None,
        };
        let before = Chrome::scan(&self.t);
        before.ready().then(|| Watch {
            url: before.url(),
            grace: ms(grace),
            epoch: self.obs.changes().0,
        })
    }
    pub fn follow_page(
        &mut self,
        watch: Option<Watch>,
        action: &Action,
        command: &str,
    ) -> R<Option<String>> {
        let Some(w) = watch else { return Ok(None) };
        let start = Instant::now();
        loop {
            self.guard()?;
            let page = Chrome::scan(&self.t);
            if !page.ready() || page.url() != w.url {
                break;
            }
            let (epoch, changed) = self.obs.changes();
            if start.elapsed() >= w.grace
                || epoch > w.epoch && changed.is_some_and(|ts| ts.elapsed() > ms(300))
                || command == "click" && action.confirmed
            {
                return Ok(None);
            }
            self.pause(ms(60))?;
        }
        diagnostics::page_loading(true);
        self.last = None;
        let mut asked = Instant::now();
        loop {
            self.guard()?;
            let now = Chrome::scan(&self.t);
            if now.ready() {
                diagnostics::page_loading(false);
                return Ok(Some(format!(
                    "page loaded in {:.1} s",
                    start.elapsed().as_secs_f64()
                )));
            }
            if start.elapsed() >= ms(10000) {
                return Ok(Some(format!(
                    "the page was still loading after {:.1} s, read glue state again in a moment",
                    start.elapsed().as_secs_f64()
                )));
            }
            if now.page.is_none() && asked.elapsed() > ms(1500) {
                self.prepare_web();
                asked = Instant::now()
            }
            self.pause(ms(100))?;
        }
    }
}

/// The entire document title must come from the attached AXWebArea. A
/// profile name in the window title is never used as a tab identifier.
fn decorated_page(window: &str, app: &str, page: &str) -> bool {
    if page.is_empty() || app.is_empty() {
        return false;
    }
    [" - ", " – ", " — "].iter().any(|sep| {
        let stem = format!("{page}{sep}{app}");
        window == format!("{stem} (Incognito)")
            || window
                .strip_prefix(&format!("{stem}{sep}"))
                .is_some_and(|tail| !tail.trim().is_empty() && !tail.contains(['\n', '\r']))
    })
}
pub fn exact_page(t: &Target, window: &str) -> Option<String> {
    if !t.chromium {
        return None;
    }
    let c = Chrome::scan(t);
    c.safe().ok()?;
    if !c.ready() || c.url()?.is_empty() {
        return None;
    }
    let page = c.page.as_ref()?.text("AXTitle")?;
    decorated_page(window, &t.name, &page).then_some(page)
}
#[cfg(test)]
mod title_tests {
    use super::*;
    #[test]
    fn exact_title_only() {
        let matched = |w: &str, p: &str| decorated_page(w, "Google Chrome", p);
        assert!(matched("Orders - Google Chrome (Incognito)", "Orders"));
        assert!(matched("Orders – Google Chrome – Profile A", "Orders"));
        for w in [
            "Orders 2 - Google Chrome (Incognito)",
            "Orders - Google Chrome (Other)",
            "Orders - Google Chrome - ",
        ] {
            assert!(!matched(w, "Orders"));
        }
        assert!(!matched("Orders - Google Chrome - A", ""));
        assert!(!matched(
            "Orders - Google Chrome - A",
            "Orders - Google Chrome - A"
        ));
    }
}
