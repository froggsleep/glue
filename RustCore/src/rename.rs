//! A rename is a single operation. Never bind a panel, a keyboard event, or
//! a later request to a second window, even one belonging to the same process.
use super::*;
use effect::Effect;

#[track_caller]
fn refused() -> Error {
    err("rename_unverified", "Cannot verify the selected tab and its rename dialog. Inspect the window before continuing.")
}

fn dialog_title(path: &str) -> Option<String> {
    let (menu, leaf) = path.split_once(['>', '›'])?;
    let name = input::menu_title(menu);
    let title = input::menu_title(leaf);
    (!name.is_empty() && title == format!("rename {name}")).then_some(title)
}

fn valid_title(text: &str) -> bool {
    !text.trim().is_empty() && text.trim() == text && !text.contains(char::is_control)
}

pub fn step(words: &[String]) -> R<Request> {
    if words.len() != 4
        || !valid_title(&words[1])
        || !valid_title(&words[2])
        || words[1] == words[2]
        || dialog_title(&words[3]).is_none()
    {
        return Err(invalid(
            "use rename-tab \"old\" \"new\" \"Menu > Rename Menu…\" alone in glue do",
        ));
    }
    Ok(Request {
        name: "rename-tab".into(),
        args: words[1..].to_vec(),
        acts: true,
        ..Default::default()
    })
}

#[derive(PartialEq, Debug)]
struct Tabs {
    titles: Vec<String>,
    selected: usize,
}

impl Tabs {
    fn read(group: &Obj) -> Option<Self> {
        let mut titles = vec![];
        let mut selected = None;
        for tab in group.children("AXChildren") {
            if tab.text("AXSubrole")? != "AXTabButton"
                || tab.get("AXParent").as_ref() != Some(group)
            {
                return None;
            }
            if tab.yes("AXSelected") || tab.yes("AXValue") {
                if selected.replace(titles.len()).is_some() {
                    return None;
                }
            }
            titles.push(tab.text("AXTitle")?);
        }
        Some(Self {
            titles,
            selected: selected?,
        })
    }
    fn renamed(&self, old: &str, new: &str) -> Option<Self> {
        if self.titles.get(self.selected)?.as_str() != old
            || self.titles.iter().filter(|s| *s == old).count() != 1
            || self.titles.iter().any(|v| v == new)
        {
            return None;
        }
        let mut titles = self.titles.clone();
        titles[self.selected] = new.into();
        Some(Self {
            titles,
            selected: self.selected,
        })
    }
}

// A rename can recreate the individual tab. Keep the group identity, order,
// complete list of titles and selected index instead.
pub struct Receipt {
    window: Obj,
    document: Obj,
    group: Obj,
    expected: Tabs,
}
impl Receipt {
    pub fn matches(&self) -> bool {
        self.window.get("AXDocument").as_ref() == Some(&self.document)
            && self.group.in_window(&self.window)
            && Tabs::read(&self.group).as_ref() == Some(&self.expected)
    }
}

fn single(mut items: impl Iterator<Item = Obj>) -> R<Obj> {
    let first = items.next().ok_or_else(|| refused())?;
    if items.next().is_some() {
        return Err(refused());
    }
    Ok(first)
}

#[derive(PartialEq)]
struct Dialog {
    window: Obj,
    field: Obj,
    ok: Obj,
}
impl Dialog {
    fn read(session: &Session, title: &str, value: &str, initial: bool) -> R<Self> {
        let t = &session.t;
        session.check()?;
        let window = t
            .root
            .get("AXFocusedWindow")
            .and_then(Obj::elem)
            .ok_or_else(|| refused())?;
        let wins = t.root.children("AXWindows");
        if window == t.win
            || window.pid() != t.pid
            || !window.yes("AXMain")
            || window.text("AXRole").as_deref() != Some("AXWindow")
            || window.get("AXDocument").is_some()
            || window
                .text("AXTitle")
                .map(|v| input::menu_title(&v))
                .as_deref()
                != Some(title)
            || wins.len() != 2
            || !wins.contains(&t.win)
            || !wins.contains(&window)
            || !window.children("AXSheets").is_empty()
        {
            return Err(refused());
        }
        let kids = window.children("AXChildren");
        let field = single(
            kids.iter()
                .filter(|e| {
                    matches!(
                        e.text("AXRole").as_deref(),
                        Some("AXTextArea" | "AXTextField" | "AXSecureTextField" | "AXComboBox")
                    )
                })
                .cloned(),
        )?;
        if !matches!(
            field.text("AXRole").as_deref(),
            Some("AXTextArea" | "AXTextField")
        ) || field.text("AXSubrole").as_deref() == Some("AXSecureTextField")
            || !field.yes("AXFocused")
            || !field.settable("AXSelectedText")
            || window.get("AXFocusedUIElement").as_ref() != Some(&field)
            || t.root.get("AXFocusedUIElement").as_ref() != Some(&field)
            || field.text("AXValue").as_deref() != Some(value)
            || initial && field.text("AXSelectedText").as_deref() != Some(value)
        {
            return Err(refused());
        }
        let button = |id: &str| {
            single(
                kids.iter()
                    .filter(|e| {
                        e.text("AXRole").as_deref() == Some("AXButton")
                            && e.text("AXIdentifier").as_deref() == Some(id)
                    })
                    .cloned(),
            )
        };
        let ok = button("ok")?;
        let cancel = button("cancel")?;
        for e in [&field, &ok, &cancel] {
            if e.pid() != t.pid
                || e.get("AXWindow").as_ref() != Some(&window)
                || e.get("AXParent").as_ref() != Some(&window)
                || !e.yes("AXEnabled")
            {
                return Err(refused());
            }
        }
        if !ok.actions().iter().any(|a| a == "AXPress") {
            return Err(refused());
        }
        Ok(Self { window, field, ok })
    }
    fn guard(&self, session: &Session, prior: &Receipt, started: Instant) -> R<()> {
        if !prior.matches() || session.menu_active() {
            return Err(refused());
        }
        session.check()?;
        input::resting()?;
        if input::recent_input() < started.elapsed().as_secs_f64() {
            return Err(err("busy", "Input interrupted the tab rename."));
        }
        if relay::front() != session.t.pid
            || session.t.root.get("AXFocusedWindow").as_ref() != Some(&self.window)
            || session.t.root.get("AXFocusedUIElement").as_ref() != Some(&self.field)
        {
            return Err(refused());
        }
        Ok(())
    }
}
impl Session {
    pub fn rename_tab(&mut self, old: &str, new: &str, path: &str) -> R<Action> {
        let title = dialog_title(path).ok_or_else(|| refused())?;
        let document = self.t.win.get("AXDocument").ok_or_else(|| refused())?;
        if !self.started_front()
            || self.t.browser.is_some()
            || self.view.web
            || self.t.root.children("AXWindows") != [self.t.win.clone()]
            || self
                .document_at_attach
                .as_ref()
                .is_some_and(|url| document.string().as_ref() != Some(url))
            || self.menu_active()
        {
            return Err(refused());
        }
        // A large table may push the tab strip beyond the usual 400 elements.
        self.last = None;
        self.read(true, true, false)?;
        if self.view.web || self.view.cut || self.view.rows.iter().any(Entry::modal) {
            return Err(refused());
        }
        let tab = single(
            self.view
                .rows
                .iter()
                .filter(|x| {
                    x.kind == "tab"
                        && x.label == old
                        && (x.e.yes("AXSelected") || x.e.yes("AXValue"))
                })
                .map(|x| x.e.clone()),
        )?;
        let group = tab
            .get("AXParent")
            .and_then(Obj::elem)
            .ok_or_else(|| refused())?;
        if group.text("AXRole").as_deref() != Some("AXTabGroup") || !tab.in_window(&self.t.win) {
            return Err(refused());
        }
        let tabs = Tabs::read(&group).ok_or_else(|| refused())?;
        let expected = tabs.renamed(old, new).ok_or_else(|| refused())?;
        let prior = Receipt {
            group,
            document,
            window: self.t.win.clone(),
            expected: tabs,
        };
        self.guard()?;
        if !prior.matches() || self.t.root.children("AXWindows") != [self.t.win.clone()] {
            return Err(refused());
        }
        let started = Instant::now();
        self.menu(path)?;
        let opened = Instant::now();
        while self.t.front() && opened.elapsed() < ms(700) {
            self.pause(ms(16))?;
        }
        self.quiet(350)?;
        let dialog = Dialog::read(self, &title, old, true)?;
        dialog.guard(self, &prior, started)?;
        dialog.field.write("AXSelectedText", Some(&s(new)))?;
        self.quiet(300)?;
        if Dialog::read(self, &title, new, false)? != dialog {
            return Err(refused());
        }
        dialog.guard(self, &prior, started)?;
        dialog.ok.write("AXPress", None)?;
        let pressed = Instant::now();
        while !self.t.front() && pressed.elapsed() < ms(850) {
            if relay::front() != self.t.pid
                || self
                    .t
                    .root
                    .get("AXFocusedWindow")
                    .is_some_and(|f| f != dialog.window && f != self.t.win)
            {
                return Err(refused());
            }
            self.pause(ms(16))?;
        }
        self.guard()?;
        if self.t.root.children("AXWindows") != [self.t.win.clone()] {
            return Err(refused());
        }
        let mut a = Action::new(
            format!(
                "verified selected tab {} renamed to {}, other titles unchanged",
                quote(old),
                quote(new)
            ),
            false,
        );
        a.effect = Some(Effect::Renamed(Receipt { expected, ..prior }));
        Ok(a)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(src: &str) -> R<Vec<Request>> {
        Request::parse(vec!["do".into(), src.into()])?.steps()
    }

    #[test]
    fn rename_is_one_explicit_operation() {
        let steps = parse(r#"rename-tab "Draft A" "봄; 초안" "Sheet > Rename Sheet…""#).unwrap();
        assert_eq!(steps.len(), 1);
        assert!(steps[0].acts);
        assert_eq!(
            steps[0].args,
            ["Draft A", "봄; 초안", "Sheet > Rename Sheet…"]
        );
        assert_eq!(
            dialog_title(&steps[0].args[2]).as_deref(),
            Some("rename sheet")
        );
        assert_eq!(
            dialog_title("Group › Rename Group..."),
            Some("rename group".into())
        );
        assert!(!evidence::request(&steps[0]).to_string().contains("봄"));
    }

    #[test]
    fn invalid_rename_never_starts_a_batch() {
        for src in [
            "rename-tab",
            "rename-tab a b",
            "rename-tab a b 'File > Save'",
            "rename-tab a b 'Group > Rename Something Else…'",
            "rename-tab a b 'Group > Rename Group…' extra",
            "rename-tab a a 'Group > Rename Group…'",
            "rename-tab a ' ' 'Group > Rename Group…'",
            "rename-tab a \"new\\nline\" 'Group > Rename Group…'",
            "key return; rename-tab a b 'Group > Rename Group…'",
            "rename-tab a b 'Group > Rename Group…'; click 3",
        ] {
            assert!(parse(src).is_err(), "{src}");
        }
        let mut request = Request::parse(vec![
            "do".into(),
            "rename-tab a b 'Group > Rename Group…'".into(),
        ])
        .unwrap();
        request.args.push("key return".into());
        assert!(request.steps().is_err());
    }

    #[test]
    fn tab_receipt_preserves_index_and_all_other_titles() {
        let mut original = Tabs {
            titles: vec!["A".into(), "B".into(), "C".into()],
            selected: 1,
        };
        assert!(original.renamed("A", "Another").is_none());
        assert!(original.renamed("B", "C").is_none());
        let after = original.renamed("B", "D").unwrap();
        assert_eq!(after.titles, ["A", "D", "C"]);
        assert_eq!(after.selected, 1);
        assert_ne!(after, original);
        original.titles[1] = "D".into();
        assert_eq!(after, original);
        original.selected = 2;
        assert_ne!(after, original);
        original.titles[1] = "C".into();
        assert!(original.renamed("C", "E").is_none());
    }
}
