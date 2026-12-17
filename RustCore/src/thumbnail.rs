//! Some native navigators expose titled, passive children with no press action.
//! Focusing the group can replace every child, so bind the ordered titles to
//! the original group and check the focused selection before each arrow.
use super::*;

#[track_caller]
fn changed() -> Error {
    err(
        "selection_unverified",
        "Could not confirm the focused list and its single selection.",
    )
}
fn unique(names: &[String]) -> bool {
    (2..=64).contains(&names.len())
        && names.iter().all(|s| !s.trim().is_empty())
        && names.iter().collect::<HashSet<_>>().len() == names.len()
}
fn member(e: &Obj) -> bool {
    e.text("AXRole").as_deref() == Some("AXUnknown")
        && e.get("AXSelected").is_some()
        && e.actions().is_empty()
        && e.yes("AXEnabled")
}

pub fn candidate(e: &Obj) -> bool {
    member(e)
        && e.get("AXParent").and_then(Obj::elem).is_some_and(|p| {
            p.settable("AXFocused")
                && p.get("AXSelectedChildren").is_some()
                && p.children("AXSelectedChildren").len() == 1
        })
}
struct List {
    titles: Vec<String>,
    selected: usize,
    items: Vec<Obj>,
}
impl List {
    fn read(group: &Obj) -> R<Self> {
        let items = group.children("AXChildren");
        if !(2..=64).contains(&items.len())
            || group.text("AXRole").as_deref() != Some("AXGroup")
            || !group.yes("AXEnabled")
            || !group.actions().is_empty()
        {
            return Err(changed());
        }
        let mut titles = Vec::new();
        let mut selected = None;
        let mut last = None;
        for (i, e) in items.iter().enumerate() {
            let frame = e.frame().ok_or_else(|| changed())?;
            if !member(e)
                || e.get("AXParent").as_ref() != Some(group)
                || frame.h < 2.
                || frame.w < 2.
                || last.is_some_and(|p: Rect| p.end().y > frame.y || (p.x - frame.x).abs() > 2.)
            {
                return Err(changed());
            }
            last = Some(frame);
            titles.push(e.text("AXTitle").ok_or_else(|| changed())?);
            if e.yes("AXSelected") && selected.replace(i).is_some() {
                return Err(changed());
            }
        }
        let selected = selected.ok_or_else(|| changed())?;
        if !unique(&titles) || group.children("AXSelectedChildren") != [items[selected].clone()] {
            return Err(changed());
        }
        Ok(Self {
            titles,
            selected,
            items,
        })
    }
}
pub struct Receipt {
    group: Obj,
    names: Vec<String>,
    index: usize,
}
impl Receipt {
    fn verify_at(&self, i: usize) -> R<Obj> {
        let list = List::read(&self.group)?;
        if list.titles != self.names || list.selected != i {
            return Err(changed());
        }
        Ok(list.items[i].clone())
    }
    pub fn verify(&self, v: &View) -> R<()> {
        let child = self.verify_at(self.index)?;
        if !v
            .rows
            .iter()
            .any(|x| x.e == child && x.kind == "thumbnail" && x.label == self.names[self.index])
        {
            return Err(changed());
        }
        Ok(())
    }
}
impl Session {
    pub fn select_thumbnail(&self, r: &Entry) -> R<Action> {
        if self.t.browser.is_some()
            || self.view.web
            || !self.started_front()
            || self.view.rows.iter().any(Entry::modal)
        {
            return Err(changed());
        }
        let group =
            r.e.get("AXParent")
                .and_then(Obj::elem)
                .ok_or_else(|| changed())?;
        let list = List::read(&group)?;
        let index = list
            .items
            .iter()
            .position(|x| *x == r.e)
            .ok_or_else(|| changed())?;
        if list.titles[index] != r.label
            || !group.in_window(&self.t.win)
            || !self.t.frame()?.contains(r.frame.center())
            || !group.settable("AXFocused")
            || index.abs_diff(list.selected) > 16
        {
            return Err(changed());
        }
        let receipt = Receipt {
            group,
            names: list.titles,
            index,
        };
        let mut current = list.selected;
        let started = Instant::now();
        if current != index {
            self.uninterrupted(started)?;
            receipt.group.write("AXFocused", Some(&boolean(true)))?;
            self.pause(ms(110))?;
        }
        while current != index {
            let focused = receipt.verify_at(current)?;
            self.uninterrupted(started)?;
            if !receipt.group.in_window(&self.t.win) || self.t.focus().as_ref() != Some(&focused) {
                return Err(changed());
            }
            let down = current < index;
            self.key(if down { "down" } else { "up" })?;
            current = if down { current + 1 } else { current - 1 };
            self.pause(ms(110))?;
            self.quiet(260)?;
        }
        // The document view can trail the list highlight.
        self.pause(ms(550))?;
        self.guard()?;
        let mut action = Action::new(format!("selected thumbnail {}", quote(&r.label)), false);
        action.effect = Some(effect::Effect::Thumbnail(receipt));
        Ok(action)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rebuilt_lists_need_distinct_titles() {
        assert!(unique(&["red".into(), "blue".into()]));
        assert!(!unique(&["red".into(), "red".into()]));
        assert!(!unique(&["a".into(), " ".into()]));
        assert!(!unique(&["only".into()]));
    }
}
