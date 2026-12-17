//! AX selections are UTF-16 ranges. A few views show a line break that
//! the indexed string omits. Never guess an offset at that boundary.
use super::*;
fn shift(r: Range, at: isize, d: isize) -> R<Range> {
    let end =
        r.0.checked_add(r.1)
            .filter(|_| r.0 >= 0 && r.1 >= 0)
            .ok_or_else(|| stale())?;
    let adjust = |v: isize| -> R<isize> {
        let next = if v > at {
            v.checked_add(d).ok_or_else(|| stale())?
        } else {
            v
        };
        if v == at || next == at {
            return Err(err("text_mismatch", "ambiguous line break offset"));
        }
        Ok(next)
    };
    let start = adjust(r.0)?;
    Ok(Range(start, adjust(end)? - start))
}
pub fn offsets(e: &Obj, text: &str) -> Option<isize> {
    let (a, b) = text.split_once('\n')?;
    if b.is_empty() || b.contains('\n') || text.contains('\r') {
        return None;
    }
    let n = text.encode_utf16().count() as isize;
    if e.param_result("AXStringForRange", Range(0, n)).0 != -25212 {
        return None;
    }
    let short = e.param("AXStringForRange", Range(0, n - 1))?.string()?;
    (short == format!("{a}{b}")).then(|| a.encode_utf16().count() as isize)
}
pub fn indexed(r: Range, offset: Option<isize>) -> R<Range> {
    offset.map_or(Ok(r), |p| shift(r, p, -1))
}
pub fn logical(r: Range, offset: Option<isize>) -> R<Range> {
    offset.map_or(Ok(r), |p| shift(r, p, 1))
}
pub fn delete_span(text: &str, selection: Range) -> R<Range> {
    let n = text.encode_utf16().count() as isize;
    if selection.0 < 0 || selection.1 < 0 || selection.0 > n || selection.1 > n - selection.0 {
        return Err(stale());
    }
    if selection.1 != 0 || selection.0 == 0 {
        return Ok(selection);
    }
    let mut at = 0;
    for g in text.graphemes(true) {
        let size = g.encode_utf16().count() as isize;
        if at + size == selection.0 {
            return Ok(Range(at, size));
        }
        at += size;
    }
    Err(stale())
}
pub fn same_number(a: f64, b: f64) -> bool {
    a.is_finite()
        && b.is_finite()
        && (a - b).abs() <= 4. * f32::EPSILON as f64 * a.abs().max(b.abs()).max(1.)
}
pub fn formatted(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    let Some(k) = a.find(|c: char| !c.is_ascii_digit() && !matches!(c, '.' | '-')) else {
        return false;
    };
    let unit = a[k..].trim();
    let Ok(v) = b.trim().parse::<f64>() else {
        return false;
    };
    v.is_finite()
        && a[..k].parse::<f64>() == Ok(v)
        && (1..=4).contains(&unit.chars().count())
        && unit
            .chars()
            .all(|c| c.is_alphabetic() || "%°\"′″".contains(c))
}
#[track_caller]
pub(super) fn unverified() -> Error {
    err("text_unverified", "the app did not confirm the expected text or selection; inspect the field before retrying because it may have changed")
}
fn select_all_range(value: &str, offset: Option<isize>) -> R<Range> {
    indexed(Range(0, value.encode_utf16().count() as isize), offset)
}
fn selection_action(field: &Obj, value: &str, selection: Range, note: String) -> Action {
    let mut action = Action::new(note, false);
    action.effect = Some(effect::Effect::TextSelection {
        field: field.clone(),
        value: value.to_owned(),
        selection,
    });
    action
}

// An empty editor has a single possible insertion point even when it
// doesn't return a character range for the centre of its frame.
fn place_caret(
    row: &Entry,
    name: &str,
    value: &str,
    hit: Option<isize>,
    set: impl FnOnce(Range) -> R<()>,
) -> R<Action> {
    let at = if value.is_empty() { Some(0) } else { hit };
    let e = &row.e;
    if let Some(at) = at {
        let caret = Range(at, 0);
        input::replace(value, logical(caret, offsets(e, value))?, "")?;
        set(caret)?;
        return Ok(selection_action(
            e,
            value,
            caret,
            format!("moved text cursor in {name} · verified"),
        ));
    }
    // The centre can be a margin. Do not guess a position in the text.
    let kept = row.selection.ok_or_else(|| {
        err(
            "selection_unavailable",
            "the field does not expose a text selection; no keys were sent",
        )
    })?;
    if e.selected() != Some(kept) {
        return Err(unverified());
    }
    let end = if kept.1 > 0 {
        format!("–{}", kept.0.saturating_add(kept.1))
    } else {
        String::new()
    };
    Ok(selection_action(e, value, kept, format!("focused {name} keeping its selection at {}{end} · verified. Click a point on the text to move the cursor", kept.0)))
}

impl Session {
    fn set_selection(&self, row: &Entry, selection: Range) -> R<()> {
        self.guard()?;
        let e = &row.e;
        if self.t.focus().as_ref() != Some(e) || e.text("AXValue") != row.value {
            return Err(stale());
        }
        e.write("AXSelectedTextRange", Some(&range(selection)))
            .map_err(|error| unverified().ax(error.ax_error.unwrap_or_default()))?;
        for _ in 0..10 {
            self.guard()?;
            if self.t.focus().as_ref() != Some(e) || e.text("AXValue") != row.value {
                return Err(unverified());
            }
            if e.selected() == Some(selection) {
                return Ok(());
            }
            self.pause(ms(20))?;
        }
        Err(unverified())
    }

    pub(super) fn click_text(&self, row: &Entry, name: &str) -> R<Action> {
        if self.menu_active() {
            return Err(err("menu_open", "a menu is open; no text cursor was moved"));
        }
        let e = &row.e;
        let value = row.value.as_deref().ok_or_else(|| {
            err(
                "not_a_field",
                "this field does not support background text editing",
            )
        })?;
        let (point, _) = self.location(&row.id.to_string())?;
        self.guard()?;
        if self.t.focus().as_ref() != Some(e) || !e.yes("AXFocused") {
            e.write("AXFocused", Some(&boolean(true)))
                .map_err(|error| unverified().ax(error.ax_error.unwrap_or_default()))?;
            for _ in 0..10 {
                self.pause(ms(20))?;
                self.guard()?;
                if self.t.focus().as_ref() == Some(e) && e.yes("AXFocused") {
                    break;
                }
            }
        }
        if self.t.focus().as_ref() != Some(e)
            || !e.yes("AXFocused")
            || e.text("AXValue") != row.value
        {
            return Err(unverified());
        }
        let hit = e.caret_at(point);
        let action = place_caret(row, name, value, hit, |caret| {
            self.set_selection(row, caret)
        })?;
        self.destination.replace(Some(e.clone()));
        Ok(action)
    }

    pub fn text_key(&self, combo: &str) -> R<Option<Action>> {
        let key = combo.to_ascii_lowercase();
        let all = matches!(key.as_str(), "cmd+a" | "command+a");
        let front = self.started_front();
        if !all && (front || !matches!(key.as_str(), "delete" | "backspace")) {
            return Ok(None);
        }
        let field = if front {
            self.t.focus()
        } else {
            self.destination.borrow().clone().or_else(|| self.t.focus())
        };
        let Some(e) = field else {
            return Ok(None);
        };
        let Some(entry) = self.view.rows.iter().find(|r| r.e == e) else {
            return if front { Ok(None) } else { Err(stale()) };
        };
        if !matches!(entry.kind, "textfield" | "textarea" | "combobox") {
            return Ok(None);
        }
        let row = self.target(&entry.id.to_string())?;
        if front && (row.value.is_none() || !e.settable("AXSelectedTextRange")) {
            return Ok(None);
        }
        let value = row.value.as_deref().ok_or_else(|| stale())?;
        let offset = offsets(&e, value);
        if front {
            input::resting()?;
            if self.menu_active() {
                return Err(err(
                    "menu_open",
                    "a menu is open; no text selection or deletion was made",
                ));
            }
            let selected = select_all_range(value, offset)?;
            self.set_selection(row, selected)?;
            self.destination.replace(Some(e.clone()));
            return Ok(Some(selection_action(
                &e,
                value,
                selected,
                format!("{combo} in {} · verified", row.named()),
            )));
        }
        let before = e.selected().ok_or_else(|| stale())?;
        let selected = if all {
            select_all_range(value, offset)?
        } else {
            indexed(delete_span(value, logical(before, offset)?)?, offset)?
        };
        self.guard()?;
        if self.menu_active() || e.text("AXValue") != row.value || e.selected() != Some(before) {
            return Err(stale());
        }
        if before != selected {
            e.write("AXSelectedTextRange", Some(&range(selected)))?
        }
        self.guard()?;
        if !e.in_window(&self.t.win)
            || e.selected() != Some(selected)
            || e.text("AXValue") != row.value
        {
            return Err(stale());
        }
        if all || selected.1 == 0 {
            return Ok(Some(Action::new(
                if all {
                    "selected all text"
                } else {
                    "at start of text"
                },
                true,
            )));
        }
        let mut copy = row.clone();
        copy.selection = Some(selected);
        Ok(Some(self.edit(&copy, "", false)?))
    }
}
impl Session {
    /// Non-pointer drag can select text inside one field. Never turn an
    /// unresolvable range into mouse input, even when this window is active.
    pub fn select_drag(&self, from: Point, to: Point) -> R<Action> {
        let refused = || {
            err("not_a_field","drag requires one accessible text field with foreground control off; no pointer input was sent")
        };
        let mut fields = self.view.rows.iter().filter(|e| {
            matches!(e.kind, "textfield" | "textarea" | "combobox")
                && !e.secure
                && e.frame.contains(from)
                && e.frame.contains(to)
        });
        let field = fields.next().ok_or_else(refused)?;
        if fields.next().is_some() || self.menu_active() {
            return Err(refused());
        }
        let row = self.target(&field.id.to_string())?;
        let e = &row.e;
        // Resolve against the attached application, not a window covering it.
        for p in [from, to] {
            if !self.t.root.hit(p).is_some_and(|x| x == *e) {
                return Err(refused());
            }
        }
        let value = row.value.as_deref().ok_or_else(refused)?;
        let caret = |p: Point| -> Option<isize> {
            if !self.t.chromium {
                if let Some(at) = e.caret_at(p) {
                    return Some(at);
                }
            }
            let visible = e.get("AXVisibleCharacterRange")?.decode::<Range>(4)?;
            let mut index = 0;
            let mut budget = 256;
            let mut best = None;
            for g in value.graphemes(true) {
                let start = index;
                index += g.encode_utf16().count() as isize;
                if start < visible.0 {
                    continue;
                }
                if start >= visible.0.checked_add(visible.1)? {
                    break;
                }
                if budget == 0 {
                    return None;
                }
                budget -= 1;
                let Some(r) = e
                    .param("AXBoundsForRange", Range(start, index - start))
                    .and_then(|v| v.decode::<Rect>(3))
                else {
                    continue;
                };
                if r.h > 0. && r.w > 0. && p.y >= r.y && p.y < r.end().y {
                    let edge = if p.x < r.center().x { start } else { index };
                    if r.contains(p) {
                        return Some(edge);
                    }
                    let distance = (r.center().x - p.x).abs();
                    if best.is_none_or(|(d, _)| distance < d) {
                        best = Some((distance, edge))
                    }
                }
            }
            best.map(|(_, edge)| edge)
        };
        let a = caret(from).ok_or_else(refused)?;
        let b = caret(to).ok_or_else(refused)?;
        let span = Range(a.min(b), a.abs_diff(b) as isize);
        input::replace(value, logical(span, offsets(e, value))?, "")?;
        self.guard()?;
        if !e.settable("AXSelectedTextRange") || self.menu_active() {
            return Err(refused());
        }
        self.target(&row.id.to_string())?;
        e.write("AXSelectedTextRange", Some(&range(span)))?;
        self.guard()?;
        if !e.in_window(&self.t.win) || e.selected() != Some(span) || e.text("AXValue") != row.value
        {
            return Err(err("text_mismatch", "the selection could not be confirmed"));
        }
        self.destination.replace(Some(e.clone()));
        Ok(Action::new(
            format!("selected text in {} · verified", row.named()),
            true,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn text_click_needs_focus_and_the_requested_caret() {
        let _pool = Pool::new();
        for (kind, value, hit, at) in [("textarea", "", None, 0), ("textfield", "a😀b", Some(3), 3)]
        {
            let mut row = checks::fixture_editor();
            row.kind = kind;
            if kind == "textfield" {
                row.role = "AXTextField".into();
            }
            row.value = Some(value.into());
            let name = format!("[5] {kind}");
            let mut written = None;
            let action = place_caret(&row, &name, value, hit, |r| {
                written = Some(r);
                Ok(())
            })
            .unwrap();
            assert_eq!(written, Some(Range(at, 0)));
            assert_eq!(
                action.note,
                format!("moved text cursor in {name} · verified")
            );
            row.selection = written;
            let mut view = View {
                rows: vec![row],
                ..Default::default()
            };
            assert_eq!(action.check(&view).unwrap_err().code, "text_unverified");
            view.focused = Some(view.rows[0].e.clone());
            assert!(action.check(&view).unwrap());
            view.rows[0].selection = Some(Range(0, 1));
            assert_eq!(action.check(&view).unwrap_err().code, "text_unverified");
        }
    }

    #[test]
    fn select_all_requires_the_full_utf16_range_in_the_focused_field() {
        let _pool = Pool::new();
        let mut row = checks::fixture_editor();
        let value = "a😀b";
        row.value = Some(value.into());
        let selected = select_all_range(value, None).unwrap();
        let action = selection_action(&row.e, value, selected, "cmd+a".into());
        let mut view = View {
            focused: Some(row.e.clone()),
            rows: vec![row],
            ..Default::default()
        };
        assert_eq!(action.check(&view).unwrap_err().code, "text_unverified");
        view.rows[0].selection = Some(Range(0, 4));
        assert!(action.check(&view).unwrap());
        assert_eq!(
            input::replace(value, view.rows[0].selection.unwrap(), "replaced").unwrap(),
            "replaced"
        );
    }

    #[test]
    fn newline_offsets() {
        assert_eq!(logical(Range(4, 1), Some(2)).unwrap(), Range(5, 1));
        assert_eq!(indexed(Range(0, 6), Some(2)).unwrap(), Range(0, 5));
        assert!(indexed(Range(3, 1), Some(2)).is_err());
        assert!(logical(Range(1, 1), Some(2)).is_err());
        assert!(logical(Range(isize::MAX, 1), Some(2)).is_err())
    }
    #[test]
    fn backspace() {
        let t = "a👩‍💻";
        assert_eq!(delete_span(t, Range(6, 0)).unwrap(), Range(1, 5));
        assert!(delete_span(t, Range(3, 0)).is_err());
        assert_eq!(delete_span(t, Range(0, 1)).unwrap(), Range(0, 1))
    }
    #[test]
    fn formatted_numbers() {
        assert!(formatted("40 pt", "40"));
        assert!(!formatted("41 pt", "40"));
        assert!(!formatted("40 points", "40"));
        assert!(same_number(0.9, 0.9000001));
        assert!(!same_number(1., 1.01))
    }
}
