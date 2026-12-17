//! One menu-driven line jump. A separate modal is valid only inside this
//! operation. It never becomes a keyboard destination or the panel's window.
use super::*;

#[track_caller]
fn refused() -> Error {
    err(
        "line_unverified",
        "Could not verify the line dialog or the caret in the original document.",
    )
}

pub fn step(words: &[String]) -> R<Request> {
    if words.len() != 2
        || !words[1].bytes().all(|x| x.is_ascii_digit())
        || !words[1]
            .parse::<usize>()
            .is_ok_and(|n| n > 0 && n.to_string() == words[1])
    {
        return Err(invalid(
            "use go-line followed by a positive line number alone in glue do",
        ));
    }
    Ok(Request {
        name: "go-line".into(),
        args: words[1..].to_vec(),
        acts: true,
        ..Default::default()
    })
}

pub struct Receipt {
    document: Obj,
    win: Obj,
    editor: Obj,
    body: String,
    target: Range,
}
impl Receipt {
    fn intact(&self) -> bool {
        self.win.get("AXDocument").as_ref() == Some(&self.document)
            && self.editor.in_window(&self.win)
            && self.editor.text("AXValue").as_ref() == Some(&self.body)
    }
    pub fn verify(&self, v: &View) -> R<()> {
        if !self.intact()
            || self.editor.selected() != Some(self.target)
            || !v
                .rows
                .iter()
                .any(|r| r.e == self.editor && r.selection == Some(self.target))
        {
            return Err(refused());
        }
        Ok(())
    }
}
#[derive(PartialEq)]
struct Dialog {
    window: Obj,
    field: Obj,
}
impl Dialog {
    fn read(s: &Session, receipt: &Receipt, began: Instant) -> R<Self> {
        s.check()?;
        let t = &s.t;
        let window = t
            .root
            .get("AXFocusedWindow")
            .and_then(Obj::elem)
            .ok_or_else(|| refused())?;
        let windows = t.root.children("AXWindows");
        if window == t.win
            || windows.len() != 2
            || !windows.contains(&window)
            || !windows.contains(&t.win)
            || window.pid() != t.pid
            || !window.yes("AXModal")
            || !window.yes("AXMain")
            || window.text("AXRole").as_deref() != Some("AXWindow")
            || window.text("AXSubrole").as_deref() != Some("AXDialog")
            || !window
                .text("AXTitle")
                .is_some_and(|x| x.eq_ignore_ascii_case("go to line"))
            || window.get("AXDocument").is_some()
            || !window.children("AXSheets").is_empty()
        {
            return Err(refused());
        }
        let mut fields = window
            .children("AXChildren")
            .into_iter()
            .filter(|e| e.text("AXRole").as_deref() != Some("AXStaticText"));
        let field = fields.next().ok_or_else(|| refused())?;
        if fields.next().is_some()
            || field.pid() != t.pid
            || field.get("AXParent").as_ref() != Some(&window)
            || field.get("AXWindow").as_ref() != Some(&window)
            || field.text("AXRole").as_deref() != Some("AXTextField")
            || field.text("AXSubrole").as_deref() == Some("AXSecureTextField")
            || !field.yes("AXFocused")
            || !field.yes("AXEnabled")
            || !field.settable("AXValue")
            || !field.actions().iter().any(|a| a == "AXConfirm")
            || !receipt.intact()
            || s.menu_active()
            || !t.win.children("AXSheets").is_empty()
        {
            return Err(refused());
        }
        s.check()?;
        input::resting()?;
        if input::recent_input() < began.elapsed().as_secs_f64()
            || relay::front() != t.pid
            || t.root.get("AXFocusedWindow").as_ref() != Some(&window)
            || t.root.get("AXFocusedUIElement").as_ref() != Some(&field)
        {
            return Err(refused());
        }
        Ok(Self { window, field })
    }
}
impl Session {
    pub fn go_line(&self, n: &str) -> R<Action> {
        let t = &self.t;
        if self.view.web
            || t.browser.is_some()
            || !self.started_front()
            || self.view.rows.iter().any(Entry::modal)
            || t.root.children("AXWindows") != [t.win.clone()]
            || self.menu_active()
        {
            return Err(refused());
        }
        let document = t.win.get("AXDocument").ok_or_else(|| refused())?;
        if document.string() != self.document_at_attach || self.document_at_attach.is_none() {
            return Err(refused());
        }
        let editor = document::field(self)?;
        let body = editor.text("AXValue").ok_or_else(|| refused())?;
        let line = document::paragraph(&body, n.parse().map_err(|_| refused())?)?;
        let receipt = Receipt {
            document,
            win: t.win.clone(),
            editor,
            body,
            target: Range(line.0, 0),
        };
        let began = Instant::now();
        self.uninterrupted(began)?;
        self.choose_menu("Go > Line Number…", true)?;
        while t.front() && began.elapsed() < ms(850) {
            self.pause(ms(20))?;
        }
        self.quiet(350)?;
        let dialog = Dialog::read(self, &receipt, began)?;
        let current = dialog.field.text("AXValue").ok_or_else(|| refused())?;
        if current.is_empty()
            || !current.bytes().all(|x| x.is_ascii_digit())
            || dialog.field.selected() != Some(Range(0, current.len() as isize))
        {
            return Err(refused());
        }
        dialog.field.write("AXValue", Some(&s(n)))?;
        self.quiet(300)?;
        if Dialog::read(self, &receipt, began)? != dialog
            || dialog.field.text("AXValue").as_deref() != Some(n)
        {
            return Err(refused());
        }
        dialog.field.write("AXConfirm", None)?;
        let start = Instant::now();
        while !t.front() && start.elapsed() < ms(850) {
            if relay::front() != t.pid
                || t.root
                    .get("AXFocusedWindow")
                    .is_some_and(|w| w != dialog.window && w != t.win)
            {
                return Err(refused());
            }
            self.pause(ms(16))?;
        }
        self.guard()?;
        if t.root.children("AXWindows") != [t.win.clone()] {
            return Err(refused());
        }
        let mut action = Action::new(format!("moved to line {n} using Go > Line Number…"), false);
        action.effect = Some(effect::Effect::Line(receipt));
        Ok(action)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn parse(src: &str) -> R<Vec<Request>> {
        Request::parse(vec!["do".into(), src.into()])?.steps()
    }
    #[test]
    fn line_jump_is_a_single_number_and_a_single_step() {
        let steps = parse("go-line 42").unwrap();
        assert!(steps[0].acts);
        assert_eq!(steps[0].args, ["42"]);
        for src in [
            "go-line",
            "go-line 0",
            "go-line -1",
            "go-line 01",
            "go-line 1:2",
            "go-line 1 extra",
            "go-line 1; key return",
            "click 1; go-line 2",
            "go-line '1;key return'",
        ] {
            assert!(parse(src).is_err(), "{src}");
        }
    }
    #[test]
    fn line_start_counts_utf16_and_crlf() {
        assert_eq!(
            document::paragraph("a😀\r\n한글\n", 2).unwrap(),
            Range(5, 2)
        );
        assert!(document::paragraph("one\ntwo", 3).is_err());
    }
}
