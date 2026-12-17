//! One worker thread owns one session. Capture only observations already made
//! by the action. In particular, do not query AX to fill an absent property.
use super::*;
use std::cell::RefCell;

#[derive(Default)]
struct Trace {
    fields: V,
    target: Option<Obj>,
    routes: Vec<&'static str>,
    public_text: bool,
}
thread_local! { static TRACE: RefCell<Trace> = RefCell::default(); }

pub fn reset() {
    TRACE.replace(Trace::default());
}
pub fn route(name: &'static str) {
    TRACE.with_borrow_mut(|t| {
        if t.routes.len() < 16 && t.routes.last() != Some(&name) {
            t.routes.push(name)
        }
    })
}
pub fn actions(e: &Obj, names: &[String]) {
    TRACE.with_borrow_mut(|t| {
        if t.target.as_ref() == Some(e) {
            t.fields["actions"] = json!(&names[..names.len().min(24)])
        }
    })
}
pub fn settable(e: &Obj, yes: bool) {
    TRACE.with_borrow_mut(|t| {
        if t.target.as_ref() == Some(e) {
            t.fields["settable"] = json!(yes)
        }
    })
}
pub fn incomplete() {
    TRACE.with_borrow_mut(|t| t.fields["complete"] = json!(false))
}
pub fn page_loading(loading: bool) {
    TRACE.with_borrow_mut(|t| t.fields["pageLoading"] = json!(loading))
}
pub fn public_text() {
    TRACE.with_borrow_mut(|t| t.public_text = true)
}
pub fn elapsed(key: &'static str, start: Instant) {
    TRACE.with_borrow_mut(|t| t.fields[key] = json!(start.elapsed().as_millis()))
}
fn property<'a>(entry: &'a Entry, key: &str) -> Option<&'a str> {
    entry.props.iter().find(|p| p.0 == key)?.1.as_deref()
}
fn flag(entry: &Entry, key: &str) -> Option<bool> {
    match property(entry, key)? {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}
pub fn focused(view: &View) -> Option<&Entry> {
    let mut rows = view
        .rows
        .iter()
        .filter(|e| flag(e, "focused") == Some(true));
    let first = rows.next()?;
    rows.next().is_none().then_some(first)
}
pub fn control(view: &View, entry: &Entry) {
    TRACE.with_borrow_mut(|t| {
        t.target = Some(entry.e.clone());
        let d = &mut t.fields;
        d["role"] = json!(entry.role);
        d["subrole"] = json!(property(entry, "subrole"));
        d["enabled"] = json!(flag(entry, "enabled"));
        d["focused"] = json!(flag(entry, "focused"));
        d["web"] = json!(view.web_controls.contains(&entry.e));
        let mut parents = vec![];
        let mut parent = entry.parent;
        let mut sheet = false;
        for _ in 0..40 {
            if parent < 0 {
                break;
            }
            let Ok(row) = view.get(parent) else { break };
            sheet |= row.role == "AXSheet";
            if parents.len() < 4 {
                parents.push(&row.role)
            }
            parent = row.parent;
        }
        d["ancestors"] = json!(parents);
        d["sheet"] = json!(sheet);
        d["popover"] = json!(view.popover_controls.contains(&entry.e));
    })
}
pub fn observed(before: &View, after: &View, result: &R<(Action, bool)>, front: i32) {
    TRACE.with_borrow_mut(|t| {
        let d = &mut t.fields;
        if let Ok((a, verified)) = result {
            if !verified {
                d["verification"] = json!("unverified");
            } else if a.expected.is_some() {
                d["verification"] = json!("readback");
            } else if a.effect.is_some() {
                d["verification"] = json!("effect");
            } else {
                d["verification"] = json!("direct");
            }
        }
        if front > 0 {
            let now = relay::front();
            if now > 0 {
                d["frontChanged"] = json!(front != now);
            }
        }
        // A shared view means there was no post-action read. Distinct views
        // with equal content are evidence too: all three counts should be zero.
        if std::ptr::eq(before, after) {
            return;
        }
        let mut prior: HashMap<_, _> = before
            .rows
            .iter()
            .map(|r| ((r.id, &r.generation), r))
            .collect();
        let (mut added, mut changed) = (0, 0);
        for row in &after.rows {
            if let Some(old) = prior.remove(&(row.id, &row.generation)) {
                if row.changed_since(old) {
                    changed += 1
                }
            } else {
                added += 1
            }
        }
        d["appeared"] = json!(added);
        d["disappeared"] = json!(prior.len());
        d["changed"] = json!(changed);
        if before.focused.is_some() || after.focused.is_some() {
            d["focusChanged"] = json!(before.focused != after.focused);
        } else {
            let focus = |v: &View| focused(v).map(|e| e.id);
            let (a, b) = (focus(before), focus(after));
            if a.is_some() || b.is_some() {
                d["focusChanged"] = json!(a != b);
            }
        }
        d["windowChanged"] = json!(before.frame != after.frame || before.title != after.title);
    })
}

pub fn receipt(s: &Session, error: Option<&Error>) -> V {
    TRACE.with_borrow(|t| {
        let mut d = t.fields.clone();
        d["foreground"] = json!(s.pointer);
        if let Some(e) = error {
            e.details(&mut d);
        }
        if !t.routes.is_empty() {
            d["routes"] = json!(t.routes);
        }
        let traits = [
            (s.t.chromium, "Chromium"),
            (s.t.qt, "Qt"),
            (s.t.java, "Java"),
        ];
        let toolkits: Vec<_> = traits.iter().filter(|v| v.0).map(|v| v.1).collect();
        if !toolkits.is_empty() {
            d["toolkits"] = json!(toolkits);
        }
        let v = &s.view;
        let mut reply = json!({});
        if !v.token.is_empty() && (!d["readMS"].is_null() || t.target.is_some()) {
            d["minimized"] = json!(v.minimized);
            d["fullScreen"] = json!(v.full_screen);
            d["elements"] = json!(v.rows.len());
            if d["complete"].is_null() {
                d["complete"] = json!(!v.cut && !v.partial && v.omitted == 0);
            }
            if let Some(window) = v.rows.first().filter(|r| r.role == "AXWindow") {
                d["windowRole"] = json!(window.role);
                d["windowSubrole"] = json!(property(window, "subrole"));
            }
            let f = v.frame;
            reply["windowFrame"] = json!([f.x, f.y, f.w, f.h]);
            d["width"] = json!((f.w / 10.).round() as i64 * 10);
            d["height"] = json!((f.h / 10.).round() as i64 * 10);
        }
        reply["diagnostics"] = d;
        reply["publicText"] = json!(t.public_text);
        reply
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caller_is_the_raise_site_even_inside_a_closure() {
        let line = line!() + 1;
        let error = None::<u8>.ok_or_else(|| stale()).unwrap_err();
        assert_eq!(error.origin, format!("diagnostics.rs:{line}"));
        let line = line!() + 1;
        assert_eq!(invalid("x").origin, format!("diagnostics.rs:{line}"));
    }

    #[test]
    fn runtime_strings_never_become_templates() {
        assert_eq!(err("busy", "busy").reason, Some("busy"));
        assert_eq!(invalid("bad key").reason, Some("bad key"));
        assert!(stale().reason.is_some());
        assert_eq!(invalid("CANARY".to_owned()).reason, None);
        let error = err("invalid_request", format!("bad key {}", "CANARY"));
        assert!(error.message.contains("CANARY"));
        assert_eq!(error.reason, None);
    }

    #[test]
    fn shared_errors_and_wrappers_keep_the_call_site() {
        let view = View::default();
        let at = line!() + 1;
        let mut error = view.get(987654321).unwrap_err();
        assert_eq!(error.origin, format!("diagnostics.rs:{at}"));
        assert_eq!(error.property_status, Some("vanished"));
        assert!(!error.reason.unwrap().contains("987654321"));
        error.message = format!("step 2 CANARY: {}", error.message);
        let v = host::failure("test", error);
        assert_eq!(v["diagnostics"]["origin"], format!("diagnostics.rs:{at}"));
        assert!(!v["diagnostics"].to_string().contains("CANARY"));
        let at = line!() + 1;
        let ax = ax_failure("CANARY", -25206);
        assert_eq!(ax.origin, format!("diagnostics.rs:{at}"));
        let v = host::failure("test", ax);
        assert_eq!(v["diagnostics"]["axError"], -25206);
        assert!(!v["diagnostics"].to_string().contains("CANARY"));
    }

    fn fixture() -> View {
        let row = Entry {
            e: s("CANARY"),
            id: 1,
            parent: -1,
            depth: 0,
            role: "AXTextField".into(),
            kind: "textfield",
            label: "CANARY label".into(),
            value: Some("CANARY value".into()),
            secure: false,
            frame: Rect::default(),
            content: "CANARY".into(),
            props: vec![
                ("focused", Some("true".into())),
                ("name", Some("CANARY".into())),
            ],
            generation: "CANARY".into(),
            selection: None,
        };
        View {
            title: "CANARY".into(),
            token: "a".into(),
            rows: vec![row],
            ..Default::default()
        }
    }

    #[test]
    fn stale_property_without_its_value() {
        let _pool = Pool::new();
        let before = fixture();
        let mut after = before.clone();
        after.rows[0].props[1].1 = Some("new CANARY".into());
        let request = Request::parse(vec!["click".into(), "1".into()]).unwrap();
        let error = after.validate(&before, &request).unwrap_err();
        let mut details = V::Null;
        error.details(&mut details);
        assert_eq!(details["changedProperty"], "name");
        assert_eq!(details["propertyStatus"], "changed");
        assert!(!details.to_string().contains("CANARY"));
    }

    #[test]
    fn successful_actions_report_observed_changes_including_zero() {
        let _pool = Pool::new();
        for cmd in ["key", "click", "set", "type"] {
            reset();
            let before = fixture();
            let mut after = before.clone();
            let mut action = Action::new("CANARY", false);
            let proof = match cmd {
                "key" => "unverified",
                "click" => {
                    after.title = "new title".into();
                    after.rows[0].props[0].1 = Some("false".into());
                    action.effect = Some(effect::Effect::Tab {
                        tab: s("CANARY"),
                        title: "CANARY".into(),
                    });
                    "effect"
                }
                _ => {
                    let row = &mut after.rows[0];
                    row.props.push(("value", Some("new CANARY".into())));
                    row.value = Some("new CANARY".into());
                    action.expected = Some((row.e.clone(), "new CANARY".into()));
                    "readback"
                }
            };
            let verified = if cmd == "click" {
                true
            } else {
                action.check(&after).unwrap()
            };
            elapsed("settleMS", Instant::now());
            observed(&before, &after, &Ok((action, verified)), 0);
            TRACE.with_borrow(|t| {
                let d = &t.fields;
                assert_eq!(d["verification"], proof, "{cmd}");
                assert_eq!(d["appeared"], 0);
                assert_eq!(d["disappeared"], 0);
                assert_eq!(d["changed"], usize::from(cmd != "key"));
                assert_eq!(d["windowChanged"], cmd == "click");
                assert_eq!(d["focusChanged"], cmd == "click");
                assert!(d["settleMS"].is_number());
                assert!(!d.to_string().contains("CANARY"));
            });
        }
        reset();
    }

    #[test]
    fn only_control_metadata_survives_a_step() {
        let _pool = Pool::new();
        reset();
        let before = fixture();
        control(&before, &before.rows[0]);
        route("axValue");
        route("axValue");
        route("keyEvent");
        let mut after = before.clone();
        after.token = "b".into();
        after.rows[0].content = "changed CANARY".into();
        observed(&before, &after, &Ok((Action::new("CANARY", true), true)), 0);
        TRACE.with_borrow(|t| {
            assert_eq!(t.fields["role"], "AXTextField");
            assert_eq!(t.fields["changed"], 1);
            assert_eq!(t.fields["verification"], "direct");
            assert!(!t.fields.to_string().contains("CANARY"));
            assert_eq!(t.routes, ["axValue", "keyEvent"]);
            assert!(!t.public_text);
        });
        reset();
        TRACE.with_borrow(|t| assert!(t.routes.is_empty() && t.fields.is_null()));
    }
}
