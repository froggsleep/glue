use super::*;
fn req(words: &[&str]) -> R<Request> {
    Request::parse(words.iter().map(|v| v.to_string()).collect())
}
#[test]
fn host_shapes() {
    let fixtures = include_str!("../assets/request_history.json");
    let examples: Vec<(Vec<String>, usize)> = serde_json::from_str(fixtures).unwrap();
    let mut n = [0; 4];
    for (a, count) in examples {
        let idx = if a == ["help"] {
            0
        } else {
            match Request::parse(a) {
                Ok(_) => 1,
                Err(e) if e.code == "unsupported_command" => 3,
                _ => 2,
            }
        };
        n[idx] += count
    }
    assert_eq!(n, [14, 20, 32, 2])
}
#[test]
fn capabilities_and_flags() {
    let examples = [
        ("actions", "1"),
        ("click", "1"),
        ("close-tab", ""),
        ("do", "click 1"),
        ("doc", "save"),
        ("drag", "1|2"),
        ("find", "needle"),
        ("focus", ""),
        ("hover", "1"),
        ("js", "1+1"),
        ("key", "cmd+z"),
        ("menu", "File > Save"),
        ("open", "https://example.test"),
        ("paste", "x"),
        ("press", "1|AXPress"),
        ("screenshot", ""),
        ("scroll", "1|down"),
        ("select", "1|x"),
        ("set", "1|x"),
        ("state", ""),
        ("text", ""),
        ("type", "x"),
        ("wait", "100"),
    ];
    let commands = capabilities()["commands"].as_array().unwrap();
    assert_eq!(examples.len(), commands.len());
    for (c, v) in examples {
        let mut a = vec![c];
        if !v.is_empty() {
            a.extend(v.split('|'))
        }
        let d = commands.iter().find(|e| e["name"] == c).unwrap();
        assert_eq!(req(&a).unwrap().acts, d["acts"]);
        for f in d["flags"].as_array().unwrap() {
            let flag = format!("--{}", f.as_str().unwrap());
            let mut args = a.clone();
            args.push(&flag);
            assert!(req(&args).unwrap().flag(&flag[2..]))
        }
        a.push("--bogus");
        assert!(req(&a).is_err())
    }
}
#[test]
fn refused() {
    for name in [
        "windows", "attach", "detach", "chat", "save", "log", "report", "skill", "version",
    ] {
        assert_eq!(req(&[name]).unwrap_err().code, "unsupported_command")
    }
}
#[test]
fn reject_bad() {
    for a in [
        &["click", "nan,0"][..],
        &["type", "0", "x"],
        &["scroll", "1", "up", "NaN"],
        &["state", "--window", "title"],
        &["text", "q", "--from", "1"],
        &["state", "--state-token", "x"],
        &["type", "--as", "ui", "x"],
        &["click", "--reader", "", "1"],
    ] {
        assert!(req(a).is_err())
    }
}
#[test]
fn batch() {
    let steps = req(&[
        "do",
        r#"select 8 "제주 5";type 8 "제주 5\n\uD83D\uDE00""#,
        "click 2",
    ])
    .unwrap()
    .steps()
    .unwrap();
    assert_eq!(steps.len(), 3);
    assert_eq!(steps[1].args, ["8", "제주 5\n😀"])
}
#[test]
fn escapes() {
    for src in [
        r#"type "test"#,
        r#"type "\uD8AA""#,
        "do 'click 1'",
        "state",
        "js example",
        "click 1;windows",
        "click 1;click hi",
        "select 1",
        "",
    ] {
        assert!(req(&["do", src]).unwrap().steps().is_err())
    }
}
#[test]
fn literal() {
    assert_eq!(req(&["type", "--", "--enter"]).unwrap().args, ["--enter"])
}
#[test]
fn empty_word() {
    assert_eq!(
        req(&["do", "type ''"]).unwrap().steps().unwrap()[0].args,
        [""]
    )
}
#[test]
fn hangul() {
    assert_eq!(
        compose("서울e\u{301}🇰🇷").as_bytes(),
        "서울e\u{301}🇰🇷".as_bytes()
    )
}
#[test]
fn selection_units() {
    let _p = Pool::new();
    assert_eq!(
        input::matches("😀서울 가나다", &["서울".into()]).unwrap(),
        [Range(2, 2)]
    );
    assert_eq!(input::replace("😀서울", Range(2, 2), "가").unwrap(), "😀가")
}
#[test]
fn ambiguous_text() {
    let _p = Pool::new();
    for (t, q) in [("aaaa", "aa"), ("aA", "x"), ("a", "")] {
        assert!(input::matches(t, &[q.into()]).is_err())
    }
}
#[test]
fn overlap() {
    let _p = Pool::new();
    assert!(input::matches("ABC", &["AB".into(), "BC".into()]).is_err())
}
#[test]
fn split_surrogate() {
    for r in [Range(1, 1), Range(-1, 2), Range(2, -1), Range(3, 4)] {
        assert!(input::replace("😀", r, "x").is_err())
    }
}
#[test]
fn end_kept() {
    let t = "가".repeat(2000) + "😀";
    let z = short_field(&t);
    assert!(z.contains("1 of 2001"));
    assert!(z.ends_with('😀'));
    assert_eq!(short_field("한글"), "한글")
}
#[test]
fn layout() {
    let a = Rect {
        x: 0.,
        y: 0.,
        w: 1440.,
        h: 900.,
    };
    for x in [0., 950., 1150.] {
        let f = panel::frame(
            Rect {
                x,
                y: -80.,
                w: 250.,
                h: 570.,
            },
            a,
            350.,
            280.,
            8.,
        );
        assert!(f.end().x <= 1440. && f.y == 0. && f.w == 350.)
    }
}
#[test]
fn spring() {
    let mut a = panel::Motion {
        goal: Point { x: 600., y: 100. },
        ..Default::default()
    };
    assert!((0..120).any(|_| a.step(1. / 60.)));
    assert_eq!(a.position, a.goal)
}
#[test]
fn no_self() {
    assert!(Core::attach(std::process::id() as i32, 1, ".".into()).is_err())
}
#[test]
fn unknown_id() {
    assert!(Core::attach(0, 0, ".".into()).is_err())
}
#[test]
fn cf_roundtrip() {
    let _p = Pool::new();
    for t in ["", "\0", "a\n한글😀", "e\u{301}"] {
        assert_eq!(s(t).string().unwrap().as_bytes(), t.as_bytes())
    }
}
#[test]
fn arrays() {
    let _p = Pool::new();
    let v = [s("abc"), boolean(false), number(1.25)];
    let a = list(&v.iter().map(|x| x.0).collect::<Vec<_>>());
    drop(v);
    assert_eq!(
        a.array()
            .iter()
            .map(|x| x.string().unwrap())
            .collect::<Vec<_>>(),
        ["abc", "false", "1.25"]
    )
}
#[test]
fn dictionaries() {
    for name in [
        "table",
        "help",
        "paste",
        "pasteSettle",
        "wrap",
        "poll",
        "safari",
        "chromium",
    ] {
        assert!(script::dict(name).unwrap().len() > 50)
    }
    assert!(script::dict("invalid").is_err())
}
#[test]
fn token_diff() {
    let v = View {
        token: "a:1".into(),
        ..Default::default()
    };
    assert_eq!(v.render(None), "state-token: a:1\nfull · 0 elements");
    assert!(v.render(Some(&v)).contains("unchanged · 0"))
}

pub(super) fn fixture_editor() -> Entry {
    Entry {
        e: s("editor"),
        id: 5,
        parent: -1,
        depth: 0,
        role: "AXTextArea".into(),
        kind: "textarea",
        label: "".into(),
        value: Some("active".into()),
        secure: false,
        frame: Rect::default(),
        content: "textarea".into(),
        props: vec![],
        generation: "same".into(),
        selection: Some(Range(0, 0)),
    }
}

#[test]
fn paragraph_display_is_independent_of_internal_selection() {
    let _pool = Pool::new();
    let row = fixture_editor();
    let old = View {
        rows: vec![row],
        ..Default::default()
    };
    let mut hidden = old.clone();
    hidden.lost.push((hidden.rows.pop().unwrap(), false));
    assert!(old.render(Some(&hidden)).contains("~ [5]"));
    hidden.lost[0].1 = true;
    assert!(old.render(Some(&hidden)).contains("+ [5]"));
    let mut now = old.clone();
    now.rows[0].selection = Some(Range(0, 6));
    assert!(now.render(Some(&old)).contains("unchanged"));
    assert!(now
        .validate(&old, &req(&["type", "5", "edited"]).unwrap())
        .is_err());
    let mut modal = old.clone();
    modal.rows[0]
        .props
        .push(("subrole", Some("AXApplicationDialog".into())));
    assert!(modal.rows[0].modal());
    assert!(now
        .validate(&modal, &req(&["type", "5", "edited"]).unwrap())
        .is_err());
}

#[test]
fn batch_checks_before_dispatch() {
    for step in [
        "state",
        "wait -1",
        "wait 999999999999999",
        "press 1",
        "scroll 1 down nan",
        "menu bad",
        "focus",
        "press 1 AXRaise",
        "drag 1 2 --pointer",
    ] {
        let plan =
            Request::parse(vec!["do".into(), "press 2 AXPress".into(), step.into()]).unwrap();
        assert!(
            plan.steps()
                .and_then(|steps| steps.iter().try_for_each(|s| s.check_control(false)))
                .is_err(),
            "{step}"
        );
    }
    let f = Request::parse(vec!["focus".into()]).unwrap();
    assert!(f.check_control(true).is_ok());
    assert_eq!(
        f.check_control(false).unwrap_err().code,
        "foreground_required"
    );
}

#[test]
fn button_labels_are_explicit_and_literal() {
    assert!(req(&["click", "7"]).unwrap().button_label.is_none());
    assert!(req(&["click", "7,8"]).unwrap().button_label.is_none());
    let batch = req(&[
        "do",
        r#"click @7; click "@Next step"; click "@A;B"; click @확인"#,
    ])
    .unwrap()
    .steps()
    .unwrap();
    let labels: Vec<_> = batch
        .iter()
        .map(|r| r.button_label.as_deref().unwrap())
        .collect();
    assert_eq!(labels, ["7", "Next step", "A;B", "확인"]);
    for label in ["@", "@  ", "@a\nb", "Next", "3x"] {
        assert!(req(&["click", label]).is_err());
    }
    for flag in ["--double", "--right", "--pointer"] {
        assert!(req(&["click", "@7", flag]).is_err());
    }
    assert!(req(&["click", "@7", "--json"]).is_ok());
    assert!(req(&["type", "@7"]).unwrap().button_label.is_none());
}

fn fixture_button() -> Entry {
    Entry {
        e: s("control"),
        id: 24,
        parent: 4,
        depth: 1,
        role: "AXButton".into(),
        kind: "button",
        label: "2".into(),
        value: None,
        secure: false,
        frame: Rect::default(),
        content: "button".into(),
        props: vec![],
        generation: "first".into(),
        selection: None,
    }
}

#[test]
fn json_caps_a_cached_full_listing() {
    let _pool = Pool::new();
    let view = View {
        rows: vec![fixture_button(); 625],
        ..Default::default()
    };
    for (capped, count, omitted) in [(true, 400, 225), (false, 625, 0)] {
        let json = view.json(1, "fixture", [0; 3], capped);
        assert_eq!(json["elements"].as_array().unwrap().len(), count);
        assert_eq!(json["coverage"]["omitted"], omitted);
        let limits = view.limits(false, false, view.listing_omitted(capped));
        assert_eq!(limits.contains(&"elements_omitted"), capped);
    }
}

#[test]
fn unique_button_uses_the_original_identity() {
    let _pool = Pool::new();
    let button = fixture_button();
    let mut field = button.clone();
    field.id = 2;
    field.kind = "textfield";
    let old = View {
        rows: vec![field, button.clone()],
        ..Default::default()
    };
    assert_eq!(old.button_id("2").unwrap(), 24);
    assert_eq!(old.button_id("02").unwrap_err().code, "not_found");
    let mut now = old.clone();
    now.rows[0].kind = "button";
    assert_eq!(now.button_id("2").unwrap_err().code, "ambiguous_target");
    now.rows[0].label = "22".into();
    assert_eq!(now.button_id("2").unwrap(), 24);
    let click = req(&["click", "24"]).unwrap();
    now.validate(&old, &click).unwrap();
    now.rows[1].generation = "replacement".into();
    assert_eq!(
        now.validate(&old, &click).unwrap_err().code,
        "stale_element"
    );
    now.rows[1].props.push(("enabled", Some("false".into())));
    assert_eq!(now.button_id("2").unwrap_err().code, "disabled");
    for v in [
        View {
            cut: true,
            ..old.clone()
        },
        View {
            off: true,
            ..old.clone()
        },
        View {
            partial: true,
            ..old.clone()
        },
        View { omitted: 1, ..old },
    ] {
        assert_eq!(v.button_id("2").unwrap_err().code, "incomplete_state");
    }
}

#[test]
fn static_errors_name_the_step_before_input() {
    for bad in [
        "type 8 text --enter",
        "key notakey",
        "key magic+a",
        "key cmd++",
        "click -1",
        "scroll -1 up",
        "hover NaN,0",
        "drag 1 1,inf",
        "wait 60001",
        "press -1 AXPress",
        "select no title",
        "set 4294967296 value",
        "click 1 --reader --json",
        "type 'unclosed",
        "click 12 --wrong",
        "scroll 2 down -9",
        "key return extra",
        "type -h",
        "type --help",
    ] {
        let e = req(&["do", "type 8 AAA", bad])
            .unwrap()
            .steps()
            .unwrap_err();
        assert_eq!(e.code, "invalid_request", "{bad}");
        assert!(
            e.message.contains("step 2") && e.message.contains("Nothing ran"),
            "{bad}: {e:?}"
        );
    }
    for good in [
        "key cmd+F1",
        "key ctrl+comma",
        "key option+shift+a",
        "type hello --enter",
        "type 8 -h",
        "type -- --help",
        "click 0",
        "scroll -1,2 down 1e308",
        "wait 60000",
    ] {
        req(&["do", good]).unwrap().steps().unwrap();
    }
    for args in [
        &["doc", "save", "extra"][..],
        &["type", "8", "AAA", "--enter"],
        &["state", "--reader", "--json"],
        &["actions", "-1"],
        &["wait", "18446744073709551615"],
        &["key", "bogus+a"],
    ] {
        assert_eq!(req(args).unwrap_err().code, "invalid_request");
    }
    let step = req(&["do", "type --state-token=--json -- --json"])
        .unwrap()
        .steps()
        .unwrap()
        .remove(0);
    assert_eq!(step.token.as_deref(), Some("--json"));
    assert!(!step.flag("json"));
    assert_eq!(step.args, ["--json"]);
}
