use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use std::{
    fs,
    os::unix::fs::{DirBuilderExt, MetadataExt},
    process::{Command, Stdio},
};
pub fn b64(bytes: &[u8]) -> String {
    STANDARD.encode(bytes)
}
#[track_caller]
pub fn dict(key: &str) -> R<&'static str> {
    static DATA: OnceLock<V> = OnceLock::new();
    DATA.get_or_init(|| serde_json::from_str(include_str!("../assets/dictionaries.json")).unwrap())
        [key]
        .as_str()
        .ok_or(err(
            "unsupported_target",
            "no matching scripting dictionary",
        ))
}
struct Files(PathBuf);
impl Drop for Files {
    fn drop(&mut self) {
        for n in ["out", "error", "input", "append.rtf"] {
            let _ = fs::remove_file(self.0.join(n));
        }
        let _ = fs::remove_dir(&self.0);
    }
}
#[track_caller]
fn failure(e: &str) -> Error {
    // osascript appends the error number in parentheses. Ignore offsets
    // and numbers elsewhere in its diagnostic.
    let e = e.trim_end();
    let number = e
        .strip_suffix(')')
        .and_then(|v| v.rsplit_once('('))
        .and_then(|(_, n)| n.parse::<i32>().ok())
        .filter(|&n| n != 0);
    script_failure(e).script(number)
}
#[track_caller]
fn script_failure(e: &str) -> Error {
    let guard = |n: i32, msg: &str| {
        let suffix = format!("glue: {msg} ({n})");
        e == suffix || e.ends_with(&format!(": {suffix}"))
    };
    if e.ends_with("(-1743)") {
        return err("automation_denied", "Automation permission refused");
    }
    if e.to_lowercase().contains("javascript")
        && (e.contains("turned off") || e.contains("Allow JavaScript"))
    {
        return err(
            "script_disabled",
            "this browser does not accept JavaScript from Apple Events",
        );
    }
    if guard(1001, "no window of this browser shows the attached tab")
        || guard(1002, "ambiguous browser window")
    {
        return err(
            "tab_unavailable",
            "the attached browser tab cannot be identified",
        );
    }
    if guard(1013, "save identity changed after dispatch")
        || guard(1013, "document still modified after save")
    {
        return err(
            "save_unverified",
            "the save was sent but could not be verified",
        );
    }
    if guard(1017, "Pages body selection would collapse") {
        return err(
            "selection_would_collapse",
            "Pages would collapse the selected body text, so glue did not write",
        );
    }
    for (code, name) in [
        (1001, "no window"),
        (1004, "person in document"),
        (1007, "same caption"),
        (1008, "no sheet"),
        (1009, "no table"),
        (1012, "save file changed"),
        (1012, "save file missing"),
        (1012, "save identity mismatch"),
        (1012, "save source changed"),
        (1014, "append source changed"),
        (1015, "append style changed"),
    ] {
        if guard(code, name) {
            return err("document_changed", format!("{name}, no write was sent")).reason(name);
        }
    }
    err(
        "script_failed",
        "script did not complete, inspect the result before retrying",
    )
}
#[track_caller]
fn run(
    s: &Session,
    script: &str,
    source: Option<&str>,
    args: &[String],
    limit: Duration,
) -> R<String> {
    process(s, script, source, args, limit, true)
}
#[track_caller]
fn process(
    s: &Session,
    script: &str,
    source: Option<&str>,
    args: &[String],
    limit: Duration,
    dispatch: bool,
) -> R<String> {
    s.guard()?;
    let folder = std::env::temp_dir().join(format!("glue-{}", uuid()));
    fs::DirBuilder::new().mode(0o700).create(&folder)?;
    let _files = Files(folder.clone());
    let mut cmd = Command::new("/usr/bin/osascript");
    cmd.arg("-e").arg(script);
    if let Some(text) = source {
        fs::write(folder.join("input"), text.as_bytes())?;
        cmd.arg(folder.join("input"));
    }
    let out = folder.join("out");
    let log = folder.join("error");
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(fs::File::create(&out)?)
        .stderr(fs::File::create(log)?);
    let start = Instant::now();
    s.guard()?;
    if dispatch {
        diagnostics::route(if source.is_some() {
            "pageScript"
        } else {
            "documentScript"
        });
    }
    let mut child = cmd.spawn()?;
    if dispatch {
        sending()
    }
    mark("input_returned");
    loop {
        if let Some(status) = child.try_wait()? {
            if !status.success() {
                let e = fs::read_to_string(folder.join("error")).unwrap_or_default();
                return Err(failure(&e));
            }
            if fs::metadata(&out)?.len() > 16 * 1024 * 1024 {
                return Err(err("script_failed", "output too large"));
            }
            return Ok(fs::read_to_string(&out)?);
        }
        if start.elapsed() >= limit
            || s.stop.load(Ordering::Acquire)
            || fs::metadata(&out).is_ok_and(|m| m.len() > 16 * 1024 * 1024)
        {
            let _ = child.kill();
            let _ = child.wait();
            if s.stop.load(Ordering::Acquire) {
                return Err(err("stopped", "stopped, the script may already have run"));
            }
            if fs::metadata(&out).is_ok_and(|m| m.len() > 16 * 1024 * 1024) {
                return Err(err(
                    "script_failed",
                    "script output limit exceeded, inspect before retrying",
                ));
            }
            if let Err(reason) = consent::preflight(&s.t.bundle) {
                return Err(err(
                    "script_timeout",
                    format!(
                        "{} after dispatch, check the result before retrying",
                        reason.code
                    ),
                ));
            }
            return Err(err(
                "script_timeout",
                "the script may still finish; verify before retrying",
            ));
        }
        pump(ms(30))
    }
}
fn document_guard(s: &Session) -> R<&'static str> {
    let family = dict(&s.t.bundle)?;
    if !s.t.win.children("AXSheets").is_empty()
        || s.t.win.yes("AXModal")
        || s.menu_active()
        || instances(&s.t.bundle) != 1
        || s.view
            .rows
            .iter()
            .any(|r| matches!(r.kind, "sheet" | "dialog" | "menu"))
    {
        return Err(stale());
    }
    if family == "numbers"
        && s.t.focus().is_some_and(|e| {
            matches!(
                e.text("AXRole").as_deref(),
                Some("AXTextField" | "AXTextArea")
            )
        })
    {
        return Err(err("busy", "cell editor open"));
    }
    Ok(family)
}
pub fn table(s: &Session, path: &str) -> R<Option<Action>> {
    if dict(&s.t.bundle).ok() != Some("numbers") {
        return Ok(None);
    }
    let p = path
        .rsplit(['>', '›'])
        .next()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let action = match p.as_str() {
        "add row above" | "add row below" | "add column before" | "add column after"
        | "autofill down" | "autofill up" | "autofill left" | "autofill right" => p.as_str(),
        "merge cells" => "merge",
        "unmerge cells" => "unmerge",
        "transpose rows and columns" => "transpose",
        _ => return Ok(None),
    };
    document_guard(s)?;
    let reply = run(
        s,
        &dict("table")?.replace("__GLUE_APP__", &s.t.bundle),
        None,
        &[s.t.id.to_string(), action.into()],
        ms(15000),
    )?;
    Ok(Some(Action::new(reply, false)))
}
fn cell(text: &str) -> R<Vec<String>> {
    let mut parts: Vec<_> = text.split("::").map(str::trim).collect();
    if parts.len() > 3 || parts.iter().any(|s| s.is_empty()) {
        return Err(invalid("invalid cell"));
    }
    let cell = parts.pop().unwrap();
    let n = cell.bytes().take_while(u8::is_ascii_alphabetic).count();
    if !(1..=3).contains(&n)
        || !(1..=6).contains(&(cell.len() - n))
        || !cell[n..].bytes().all(|x| x.is_ascii_digit())
    {
        return Err(invalid("invalid cell"));
    }
    Ok(vec![
        cell.into(),
        parts.pop().unwrap_or_default().into(),
        parts.pop().unwrap_or_default().into(),
    ])
}
fn document_args(op: &str, a: &[String], data: impl Fn(&str) -> String) -> R<Vec<String>> {
    let mut args = Vec::new();
    match (op, &a[1..]) {
        ("text" | "append", [v]) => args.push(data(v)),
        ("paragraph", [n, v]) if n.parse::<usize>().is_ok_and(|n| n > 0) => {
            args.extend([n.clone(), data(v)])
        }
        ("cell", [address, v]) => {
            let mut parts = cell(address)?;
            parts.insert(1, data(v));
            args.extend(parts)
        }
        ("objects", []) => args.push("".into()),
        ("size" | "move", [n, p]) if n.parse::<usize>().is_ok_and(|n| n > 0) => {
            let parts = p
                .split(',')
                .map(|s| s.trim().parse::<i32>())
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| invalid("invalid coordinates"))?;
            if parts.len() != 2 || op == "size" && parts.iter().any(|n| *n <= 0) {
                return Err(invalid("invalid size"));
            }
            args.push(n.clone());
            args.extend(parts.iter().map(|n| n.to_string()))
        }
        _ => return Err(invalid("invalid doc arguments")),
    }
    Ok(args)
}

pub fn validate_document(a: &[String]) -> R<()> {
    let op = a[0].to_lowercase();
    if op == "save" {
        if a.len() != 1 {
            return Err(invalid("use glue doc save without a destination"));
        }
    } else {
        document_args(&op, a, str::to_owned)?;
    }
    Ok(())
}

pub fn document(s: &Session, a: &[String]) -> R<Action> {
    let op = a[0].to_lowercase();
    let native_body = matches!(op.as_str(), "text" | "append" | "paragraph")
        && dict(&s.t.bundle).ok() == Some("pages");
    // A generic AX edit cannot establish which of the app's text areas is its body.
    if !native_body {
        if let Some(act) = document::edit_range(s, &op, &a[1..])? {
            return Ok(act);
        }
    }
    let family = document_guard(s)?;
    let mut save_check = None;
    let mut payload = None;
    let script = dict(&format!("{}/{}", s.t.bundle, op))?;
    if family == "textEdit" && s.started_front() {
        return Err(err("busy", "the document is being edited in front"));
    }
    let mut args = vec![
        if family == "word" {
            s.t.title()
        } else {
            s.t.id.to_string()
        },
        op.clone(),
    ];
    if args[0].is_empty() {
        return Err(stale());
    }
    let data = |v: &str| {
        if matches!(family, "textEdit" | "pages" | "numbers") {
            b64(v.as_bytes())
        } else {
            v.into()
        }
    };
    if op == "save" {
        let path = document::local(s)?;
        let m = fs::symlink_metadata(&path)?;
        args = vec![
            s.t.id.to_string(),
            path.to_str().ok_or_else(|| stale())?.into(),
            m.dev().to_string(),
            m.ino().to_string(),
        ];
        if family == "textEdit"
            && path
                .extension()
                .is_some_and(|x| x.eq_ignore_ascii_case("rtf"))
        {
            let body = document::save_body(s)?;
            args.push(data(&body));
            save_check = Some((path, body));
        }
    } else {
        args.extend(document_args(&op, a, data)?);
    }
    let protect_selection = native_body && document::protect_body(s)?;
    if protect_selection {
        match op.as_str() {
            "append" => {
                return Err(err(
                    "selection_would_collapse",
                    "appending would collapse the document selection",
                ))
            }
            "text" => args.push(String::new()),
            _ => {}
        }
        args.push("selection-protected".into());
    }
    if family == "textEdit" && op == "append" {
        let style = || -> R<String> {
            let start = script
                .find("on textEditAppendStyle(d)")
                .ok_or_else(|| stale())?;
            let end = script[start..]
                .find("end textEditAppendStyle")
                .ok_or_else(|| stale())?
                + start
                + "end textEditAppendStyle".len();
            let get=format!("{}\non run argv\nset wanted to item 1 of argv as integer\ntell application id \"{}\"\nrepeat with w in windows\nif id of w is wanted then return my textEditAppendStyle(document of w)\nend repeat\nend tell\nerror \"glue: no window\" number 1001\nend run",&script[start..end],s.t.bundle);
            Ok(
                process(s, &get, None, &[s.t.id.to_string()], ms(15000), false)?
                    .trim_end_matches(['\r', '\n'])
                    .into(),
            )
        };
        let before = style()?;
        if let Some((body, rtf)) = document::rich_append(s, &a[1]) {
            if before != style()? {
                return Err(stale());
            }
            let dir = std::env::temp_dir().join(format!("glue-append-{}", uuid()));
            fs::DirBuilder::new().mode(0o700).create(&dir)?;
            let path = dir.join("append.rtf");
            payload = Some(Files(dir));
            fs::write(&path, rtf)?;
            args.extend([
                data(&body),
                path.to_string_lossy().into_owned(),
                data(&before),
            ]);
        }
    }
    if s.t.win.text("AXDocument") != s.document_at_attach {
        return Err(stale());
    }
    document_guard(s)?;
    let output = run(s, script, None, &args, ms(15000))?;
    drop(payload);
    s.guard()?;
    if op == "save" {
        let mut reply = output.trim_end_matches(['\r', '\n']).to_owned();
        if !reply.ends_with("modified after=false") {
            return Err(err(
                "save_unverified",
                "the save did not confirm a clean document",
            ));
        }
        if let Some((path, expected)) = save_check {
            reply += &format!(
                "; normalization_changed={}",
                document::saved(s, &path, &expected)?
            );
        }
        return Ok(Action::new(reply, true));
    }
    if family == "textEdit" {
        return document::receipt(&op, &output);
    }
    let output = if matches!(family, "pages" | "word") {
        output.replace('\r', "\n")
    } else {
        output
    };
    let text = output.trim_matches(['\r', '\n']);
    if native_body {
        let (marker, body) = output.split_once('\n').ok_or_else(|| stale())?;
        let message = match marker {
            "glue-pages-unchanged-v1" => {
                "The requested text already matches exactly. No write or Undo step."
            }
            "glue-pages-written-v1" => {
                "The edit may have moved the caret or collapsed the selection."
            }
            _ => {
                return Err(err(
                    "script_failed",
                    "unrecognized edit receipt, read the document before retrying",
                ))
            }
        };
        return Ok(Action::new(
            format!(
                "(path: apple-events) {message}\n{}",
                body.trim_matches(['\r', '\n'])
            ),
            false,
        ));
    }
    Ok(Action::new(
        format!(
            "{} (path: apple-events)\n{text}",
            if op == "objects" {
                "objects read through the app's commands"
            } else {
                "edited through the app's commands"
            }
        ),
        false,
    ))
}
#[link(name = "JavaScriptCore", kind = "framework")]
extern "C" {
    fn JSGlobalContextCreate(c: P) -> P;
    fn JSGlobalContextRelease(c: P);
    fn JSStringCreateWithUTF8CString(c: *const i8) -> P;
    fn JSStringRelease(s: P);
    fn JSCheckScriptSyntax(ctx: P, script: P, url: P, start: i32, exc: P) -> bool;
}
fn function(body: &str) -> R<String> {
    unsafe {
        let n = std::ptr::null();
        let probe_body = body
            .split_inclusive(|c: char| !c.is_alphanumeric() && c != '_')
            .map(|part| {
                if part.trim_end_matches(|c: char| !c.is_alphanumeric() && c != '_') == "return" {
                    part.replacen("return", "export", 1)
                } else {
                    part.into()
                }
            })
            .collect::<String>();
        let probe =
            std::ffi::CString::new(format!("(async function(){{return (\n{probe_body}\n)}})"))
                .map_err(|_| invalid("invalid script"))?;
        let ctx = JSGlobalContextCreate(n);
        let js = JSStringCreateWithUTF8CString(probe.as_ptr());
        let expression = JSCheckScriptSyntax(ctx, js, n, 1, n);
        JSStringRelease(js);
        JSGlobalContextRelease(ctx);
        Ok(if expression {
            format!("return (\n{body}\n)")
        } else {
            body.into()
        })
    }
}
fn evaluate(s: &Session, body: &str, tab: &mut String) -> R<V> {
    let browser =
        s.t.browser
            .ok_or(err("unsupported_target", "no browser dictionary"))?;
    if instances(&s.t.bundle) != 1
        || s.t.bundle.is_empty()
        || !s
            .t
            .bundle
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".-".contains(&b))
    {
        return Err(err("tab_unavailable", "ambiguous browser"));
    }
    let script = dict(browser)?.replace("XXBUNDLE", &s.t.bundle);
    consent::preflight(&s.t.bundle)?;
    let title = s.t.title();
    let f = s.t.frame()?;
    if title.is_empty()
        || s.view
            .rows
            .iter()
            .any(|x| matches!(x.kind, "sheet" | "dialog" | "menu"))
    {
        return Err(err("tab_unavailable", "cannot identify tab or dialog open"));
    }
    let mut probe = browser::guard_script(&s.t)?;
    let page = browser::exact_page(&s.t, &title);
    let key = format!("__glue_{}", uuid());
    let mut source = dict("wrap")?
        .replace("XXKEY", &key)
        .replace("return XXBODY", &function(body)?);
    let start = Instant::now();
    let mut first = true;
    loop {
        let remaining = ms(30000).saturating_sub(start.elapsed());
        if remaining.is_zero() {
            return Err(err("script_timeout", "the script may still finish"));
        }
        if first
            && page.is_some()
            && (s.t.title() != title || browser::exact_page(&s.t, &title) != page)
        {
            return Err(err("tab_unavailable", "the attached page changed"));
        }
        let args = vec![
            if first {
                page.clone().unwrap_or_else(|| title.clone())
            } else {
                "".into()
            },
            if page.is_some() {
                String::new()
            } else {
                s.t.name.clone()
            },
            f.x.round().to_string(),
            f.y.round().to_string(),
            f.end().x.round().to_string(),
            f.end().y.round().to_string(),
            tab.clone(),
        ];
        if first && probe {
            let answer = process(s, &script, Some("1"), &args, ms(2000), false)?;
            let (who, ok) = answer.trim_end().split_once('\n').ok_or_else(|| stale())?;
            if who.is_empty() || ok != "1" || (!tab.is_empty() && who != tab) {
                return Err(err(
                    "tab_unavailable",
                    "browser did not confirm a responsive tab",
                ));
            }
            *tab = who.to_owned();
            probe = false;
            continue;
        }
        let out = process(s, &script, Some(&source), &args, remaining, first)?;
        let (token, value) = out
            .trim_end()
            .split_once('\n')
            .ok_or(err("script_no_result", "missing tab id"))?;
        if token.is_empty() || !tab.is_empty() && token != tab {
            return Err(err("foreign_tab", "tab changed"));
        }
        *tab = token.to_owned();
        if value == "missing value" || value.is_empty() {
            return Err(err("script_no_result", "the page returned no result"));
        }
        if first {
            first = false;
            source = dict("poll")?.replace("XXKEY", &key);
            continue;
        }
        if value == "pending" {
            s.pause(ms(50))?;
            continue;
        }
        let v: V = serde_json::from_str(value)
            .map_err(|_| err("script_no_result", "missing script response"))?;
        if v["ok"] != true {
            return Err(err(
                "script_exception",
                format!(
                    "the script threw: {}",
                    v["error"].as_str().unwrap_or("unknown error")
                ),
            ));
        }
        if v["nothing"] == true && v["value"].is_null() {
            return Ok(json!(
                "null\nthe script returned nothing, end it with `return <value>`"
            ));
        }
        return Ok(v["value"].clone());
    }
}
pub fn browser(s: &Session, r: &Request) -> R<Action> {
    let mut tab = String::new();
    match r.name.as_str() {
        "js" => {
            let v = evaluate(s, &r.args[0], &mut tab)?;
            Ok(Action::new(
                v.as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| v.to_string()),
                false,
            ))
        }
        "paste" => {
            if s.t.root.yes("AXFrontmost") {
                return Err(err(
                    "busy",
                    "the browser is in front, paste would move the caret",
                ));
            }
            let k = format!("__gluePaste_{}", uuid());
            let code = dict("paste")?
                .replace("XXKEY", &k)
                .replace("\"XXBODY\"", &quote(&r.args[0]));
            let mut result = evaluate(s, &code, &mut tab)?;
            if result["pending"] == true {
                s.pause(ms(400))?;
                if s.t.root.yes("AXFrontmost") {
                    return Err(err("paste_unverified", "browser came forward during paste"));
                }
                result = evaluate(s, &dict("pasteSettle")?.replace("XXKEY", &k), &mut tab)?;
            }
            paste_receipt(result, &r.args[0])
        }
        _ => Err(invalid("browser operation")),
    }
}
fn paste_receipt(result: V, text: &str) -> R<Action> {
    if let Some(reason) = result["refused"].as_str() {
        return Err(err("paste_refused", format!("paste refused: {reason}")));
    }
    if !matches!(
        result["path"].as_str(),
        Some("paste" | "setRangeText" | "textNode")
    ) || result["length"] != text.encode_utf16().count()
        || !result["uncertain"].is_null()
    {
        return Err(err(
            "paste_unverified",
            "could not confirm the paste, inspect the field before retrying",
        ));
    }
    let note = if result["path"] == "textNode" {
        "The editor did not take the paste. Text was inserted directly and may disappear after reload."
    } else {
        "Check persistence after reload. This paste may be the newest Undo step."
    };
    Ok(Action::new(format!("{result}\n{note}"), true))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn paste_requires_accepted_path_and_utf16() {
        assert!(
            paste_receipt(json!({"path":"paste","length":2}), "😀")
                .unwrap()
                .confirmed
        );
        for v in [
            json!({"path":"paste","length":1}),
            json!({"pending":true}),
            json!({"path":"x","length":2}),
            json!({"uncertain":"lost"}),
            json!({"refused":"focused"}),
        ] {
            assert!(paste_receipt(v, "😀").is_err())
        }
    }
    #[test]
    fn script_numbers_come_only_from_the_final_suffix() {
        let line = line!() + 1;
        let denied = failure("123:456: CANARY (-1743)\n");
        assert_eq!(denied.origin, format!("script.rs:{line}"));
        assert_eq!(denied.script_error, Some(-1743));
        assert!(!denied.reason.unwrap().contains("CANARY"));
        assert_eq!(
            failure("glue: Pages body selection would collapse (1017)").script_error,
            Some(1017)
        );
        for text in [
            "123:456: error",
            "(-1743) CANARY",
            "x (1234567890123456789)",
            "x (0)",
        ] {
            assert_eq!(failure(text).script_error, None);
        }
    }
    #[test]
    fn guarded_errors() {
        assert_eq!(failure("x: -1743 (1)").code, "script_failed");
        assert_eq!(failure("x (-1743)").code, "automation_denied");
        assert_eq!(
            failure("x: glue: save file changed (1012)").code,
            "document_changed"
        );
        assert_eq!(
            failure("x: glue: Pages body selection would collapse (1017)").code,
            "selection_would_collapse"
        );
        assert_eq!(failure("file changed (1012)").code, "script_failed");
        assert_eq!(failure("JavaScript is turned off").code, "script_disabled");
    }
}
