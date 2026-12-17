//! Verify the object an edit affects, independently of the control used to edit it.
use super::*;

pub enum Effect {
    Renamed(rename::Receipt),
    Line(line::Receipt),
    Number(number::Receipt),
    Thumbnail(thumbnail::Receipt),
    TextSelection {
        field: Obj,
        value: String,
        selection: Range,
    },
    Row {
        field: Obj,
        image: bool,
        name: String,
        row: Obj,
        table: Obj,
    },
    Tab {
        tab: Obj,
        title: String,
    },
}
impl Effect {
    pub fn description(&self) -> &'static str {
        match self {
            Self::Line(_) => "Go to line",
            Self::Number(_) => "Set numeric value",
            Self::Thumbnail(_) => "Select thumbnail",
            Self::TextSelection { .. } => "Set text selection",
            Self::Row { .. } => "Select item row",
            Self::Tab { .. } | Self::Renamed(_) => "Confirm tab title",
        }
    }
    pub fn verify(&self, view: &View) -> R<()> {
        match self {
            Self::Line(r) => r.verify(view)?,
            Self::Number(r) => r.verify(view)?,
            Self::Thumbnail(r) => r.verify(view)?,
            Self::TextSelection {
                field,
                value,
                selection,
            } => {
                if view.focused.as_ref() != Some(field)
                    || !view.rows.iter().any(|r| {
                        r.e == *field
                            && !r.secure
                            && r.value.as_ref() == Some(value)
                            && r.selection == Some(*selection)
                    })
                {
                    return Err(text::unverified());
                }
            }
            Self::Row {
                field,
                image,
                name,
                row,
                table,
            } => {
                if !view.rows.iter().any(|x| {
                    x.e == *field
                        && if *image {
                            x.role == "AXImage" && x.label == *name
                        } else {
                            x.value.as_ref() == Some(name)
                        }
                }) || item_row(field, *image).as_ref() != Some(row)
                    || row.get("AXParent").as_ref() != Some(table)
                    || !row.yes("AXSelected")
                    || table.children("AXSelectedRows").as_slice() != std::slice::from_ref(row)
                {
                    return Err(err(
                        "selection_unverified",
                        "could not confirm the requested row as the only selection",
                    ));
                }
            }
            Self::Renamed(receipt) => {
                if !receipt.matches() {
                    return Err(err(
                        "commit_unverified",
                        "Could not verify the selected tab and its neighbors after renaming.",
                    ));
                }
            }
            Self::Tab { tab, title } => {
                if !view.tab_matches(tab, title) || !live_tab(tab, title) {
                    return Err(err(
                        "commit_unverified",
                        "could not verify the new title on the selected tab. Check it before retrying",
                    ));
                }
            }
        }
        Ok(())
    }
}

fn item_row(field: &Obj, image: bool) -> Option<Obj> {
    let cell = field.get("AXParent")?.elem()?;
    if image && cell.text("AXRole")? == "AXRow" {
        return Some(cell);
    }
    if cell.text("AXRole")? != "AXCell" {
        return None;
    }
    let row = cell.get("AXParent")?.elem()?;
    (row.text("AXRole")? == "AXRow").then_some(row)
}
fn item_actions(actions: &[String]) -> bool {
    actions.iter().any(|x| x == "AXOpen") && !actions.iter().any(|x| x == "AXPress")
}

fn passive_image(actions: &[String]) -> bool {
    actions.iter().all(|a| a == "AXShowMenu")
}
fn image_name(e: &Obj) -> Option<String> {
    e.text("AXDescription")
        .filter(|v| !v.is_empty())
        .or_else(|| e.text("AXTitle"))
        .map(|v| v.trim().to_owned())
}
impl Session {
    // A single click on an openable label means selection. Never invoke AXOpen.
    pub fn select_item_row(&self, x: &Entry) -> R<Option<Action>> {
        let image = x.role == "AXImage";
        if self.t.browser.is_some()
            || self.view.web
            || x.secure
            || !matches!(x.role.as_str(), "AXTextField" | "AXImage")
            || x.e.yes("AXFocused")
        {
            return Ok(None);
        }
        let actions = x.e.actions();
        let selectable = if image {
            passive_image(&actions)
        } else {
            item_actions(&actions)
        };
        if !selectable {
            return Ok(None);
        }
        let Some(row) = item_row(&x.e, image) else {
            return Ok(None);
        };
        let table = row.get("AXParent").and_then(Obj::elem).ok_or_else(|| stale())?;
        if !matches!(
            table.text("AXRole").as_deref(),
            Some("AXOutline" | "AXTable")
        ) {
            return Ok(None);
        }
        // Some outlines expose a read-only selection list but editable rows.
        // Never fall back to a second write after a failed selection.
        let whole = table.settable("AXSelectedRows");
        if !whole && !(image && row.settable("AXSelected")) {
            return Ok(None);
        }
        if image
            && (!passive_image(&row.actions())
                || !table.children("AXRows").contains(&row)
                || table.get("AXSelectedRows").is_none()
                || row.get("AXSelected").is_none()
                || !self.t.frame()?.contains(x.frame.center()))
        {
            return Ok(None);
        }
        let name = if image {
            Some(x.label.clone())
        } else {
            x.value.clone()
        }
        .filter(|v| !v.is_empty())
        .ok_or_else(|| stale())?;
        self.guard()?;
        if image && (image_name(&x.e).as_ref() != Some(&name) || !passive_image(&x.e.actions())) {
            return Err(stale());
        }
        if !table.in_window(&self.t.win)
            || !row.in_window(&self.t.win)
            || !x.e.in_window(&self.t.win)
            || !image && x.e.text("AXValue") != x.value
            || item_row(&x.e, image).as_ref() != Some(&row)
            || row.get("AXParent").as_ref() != Some(&table)
            || [&table, &row]
                .iter()
                .any(|e| matches!(e.text("AXEnabled").as_deref(), Some("false" | "0")))
        {
            return Err(stale());
        }
        input::resting()?;
        self.guard()?;
        if whole {
            table.write("AXSelectedRows", Some(&list(&[row.0])))?;
        } else {
            row.write("AXSelected", Some(&boolean(true)))?;
        }
        let mut a = Action::new(format!("selected row of {}", x.named()), false);
        a.effect = Some(Effect::Row {
            field: x.e.clone(),
            image,
            name,
            row,
            table,
        });
        Ok(Some(a))
    }
}

fn selected_tab(e: &Entry) -> bool {
    e.kind == "tab" && matches!(e.value.as_deref(), Some("true" | "1"))
}
fn live_tab(tab: &Obj, title: &str) -> bool {
    tab.yes("AXValue") && tab.text("AXTitle").as_deref() == Some(title)
}
impl View {
    fn tab_matches(&self, tab: &Obj, title: &str) -> bool {
        let mut selected = self.rows.iter().filter(|x| selected_tab(x));
        selected
            .next()
            .is_some_and(|x| x.e == *tab && x.label == title)
            && selected.next().is_none()
    }
    fn title_field(&self) -> Option<(&Entry, &Entry)> {
        if self.web || self.cut || self.omitted > 0 || self.rows.iter().any(Entry::modal) {
            return None;
        }
        let mut tabs = self.rows.iter().filter(|x| selected_tab(x));
        let tab = tabs.next()?;
        if tabs.next().is_some() || tab.label.is_empty() {
            return None;
        }
        let mut fields = self.rows.iter().filter(|x| {
            x.role == "AXTextField"
                && !x.secure
                && x.value.as_ref() == Some(&tab.label)
                && x.props
                    .iter()
                    .any(|(k, v)| *k == "subrole" && v.as_deref().unwrap_or("").is_empty())
        });
        let field = fields.next()?;
        fields.next().is_none().then_some((field, tab))
    }
}

pub struct TabEdit {
    field: Obj,
    id: i64,
    tab: Obj,
    original: String,
    title: String,
}
fn confirms(next: &Request, id: &str) -> bool {
    (next.name == "press" && next.args[0] == id && next.args[1] == "AXConfirm")
        || (next.name == "key"
            && matches!(
                next.args[0].to_ascii_lowercase().as_str(),
                "return" | "enter"
            ))
}
impl Session {
    // Only an explicit confirmation immediately following set in the same batch.
    // A plain set, a standalone key, and a normal focused editor keep their semantics.
    pub fn tab_edit(&self, step: &Request, next: Option<&Request>) -> R<Option<TabEdit>> {
        if step.name != "set"
            || self.t.browser.is_some()
            || !next.is_some_and(|n| confirms(n, &step.args[0]))
        {
            return Ok(None);
        }
        let Some((field, tab)) = self.view.title_field() else {
            return Ok(None);
        };
        if step.args[0] != field.id.to_string()
            || step.args[1] == tab.label
            || !field.e.actions().iter().any(|x| x == "AXConfirm")
            || !field.e.settable("AXValue")
            || field.e.yes("AXFocused")
            || self.t.focus().as_ref() == Some(&field.e)
        {
            return Ok(None);
        }
        if !tab.e.in_window(&self.t.win) || !live_tab(&tab.e, &tab.label) {
            return Err(stale());
        }
        Ok(Some(TabEdit {
            field: field.e.clone(),
            id: field.id,
            tab: tab.e.clone(),
            original: tab.label.clone(),
            title: step.args[1].clone(),
        }))
    }
    pub fn confirm_tab(&self, edit: TabEdit) -> R<Action> {
        let x = self.target(&edit.id.to_string())?;
        if x.e != edit.field
            || self.view.rows.iter().any(Entry::modal)
            || x.value.as_ref() != Some(&edit.title)
            || !edit.tab.in_window(&self.t.win)
            || !self.view.tab_matches(&edit.tab, &edit.original)
            || !live_tab(&edit.tab, &edit.original)
            || self.menu_active()
            || !x.e.actions().iter().any(|name| name == "AXConfirm")
        {
            return Err(stale());
        }
        self.guard()?;
        self.destination.take();
        x.e.write("AXConfirm", None)?;
        let mut a = Action::new("confirmed tab title with AXConfirm", false);
        a.effect = Some(Effect::Tab {
            tab: edit.tab,
            title: edit.title,
        });
        Ok(a)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(name: &str, id: i64, kind: &'static str, value: &str) -> Entry {
        Entry {
            e: s(name),
            id,
            parent: -1,
            depth: 0,
            role: if kind == "tab" {
                "AXRadioButton"
            } else {
                "AXTextField"
            }
            .into(),
            kind,
            label: name.into(),
            value: Some(value.into()),
            secure: false,
            frame: Rect::default(),
            content: kind.into(),
            props: vec![("subrole", None)],
            generation: name.into(),
            selection: None,
        }
    }

    #[test]
    fn selection_is_limited_to_openable_items_without_a_press_action() {
        assert!(item_actions(&["AXOpen".into(), "AXShowMenu".into()]));
        assert!(!item_actions(&["AXOpen".into(), "AXPress".into()]));
        assert!(!item_actions(&["AXConfirm".into()]));
        assert!(!item_actions(&[]));
    }

    #[test]
    fn passive_images_do_not_replace_real_actions() {
        assert!(passive_image(&[]));
        assert!(passive_image(&["AXShowMenu".into()]));
        for a in ["AXPress", "AXOpen", "AXPick", "AXConfirm"] {
            assert!(!passive_image(&[a.into()]));
        }
    }
    #[test]
    fn row_selection_survives_an_unfocused_label_and_invalidates_old_state() {
        let _pool = Pool::new();
        let field = entry("item", 1, "textfield", "item");
        let mut old = View {
            rows: vec![field.clone()],
            ..Default::default()
        };
        let mut new = old.clone();
        old.rows[0].mark_row("false".into());
        new.rows[0].mark_row("true".into());
        assert!(new.render(Some(&old)).contains("textfield selected"));
        assert!(new
            .validate(
                &old,
                &Request::parse(vec!["click".into(), "1".into()]).unwrap()
            )
            .is_err());
        let mut selected = field;
        selected.props.push(("selected", Some("1".into())));
        selected.content.push_str(" selected");
        selected.mark_row("1".into());
        assert_eq!(selected.content, "textfield selected");
    }

    #[test]
    fn tab_title_requires_one_selected_tab_and_one_plain_matching_field() {
        let _pool = Pool::new();
        let v = View {
            rows: vec![
                entry("Old", 1, "tab", "1"),
                entry("editor", 2, "textfield", "Old"),
            ],
            ..Default::default()
        };
        let (field, tab) = v.title_field().unwrap();
        assert_eq!((field.id, tab.id), (2, 1));
        for x in [
            entry("Other", 3, "tab", "1"),
            entry("editor2", 4, "textfield", "Old"),
            entry("sheet", 5, "sheet", ""),
        ] {
            let mut ambiguous = v.clone();
            ambiguous.rows.push(x);
            assert!(ambiguous.title_field().is_none());
        }
        let mut hidden = v.clone();
        hidden.rows[1].secure = true;
        assert!(hidden.title_field().is_none());
        let mut search = v.clone();
        search.rows[1].props[0].1 = Some("AXSearchField".into());
        assert!(search.title_field().is_none());
        assert!(View {
            web: true,
            ..v.clone()
        }
        .title_field()
        .is_none());
        assert!(View {
            cut: true,
            ..v.clone()
        }
        .title_field()
        .is_none());
        assert!(View { omitted: 1, ..v }.title_field().is_none());
    }

    #[test]
    fn field_readback_or_a_different_tab_cannot_prove_a_rename() {
        let _pool = Pool::new();
        let mut v = View {
            rows: vec![
                entry("Old", 1, "tab", "1"),
                entry("editor", 2, "textfield", "New"),
            ],
            ..Default::default()
        };
        let a = Effect::Tab {
            tab: s("Old"),
            title: "New".into(),
        };
        // All failures must occur before the live AX read. These are test strings.
        assert_eq!(a.verify(&v).unwrap_err().code, "commit_unverified");
        v.rows[0].label = "New".into();
        assert!(v.tab_matches(&s("Old"), "New"));
        v.rows.push(entry("New", 3, "tab", "1"));
        assert!(!v.tab_matches(&s("Old"), "New"));
        v.rows[0].value = Some("0".into());
        assert!(a.verify(&v).is_err());
    }

    #[test]
    fn tab_confirmation_only_recognizes_an_explicit_commit() {
        for (source, yes) in [
            ("key return", true),
            ("key Enter", true),
            ("press 7 AXConfirm", true),
            ("press 8 AXConfirm", false),
            ("press 7 AXPress", false),
            ("key cmd+return", false),
            ("key tab", false),
            ("wait 100", false),
        ] {
            let request = Request::parse(vec!["do".into(), source.into()]).unwrap();
            assert_eq!(confirms(&request.steps().unwrap()[0], "7"), yes, "{source}");
        }
    }
}
