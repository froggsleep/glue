//! Document identity, UTF-16 edits, RTF transport, and persisted readback.
use super::*;
use std::{fs, ptr::null};
pub fn local(s: &Session) -> R<PathBuf> {
    let url = s.t.win.text("AXDocument").ok_or_else(|| stale())?;
    if Some(&url) != s.document_at_attach.as_ref() {
        return Err(stale());
    }
    local_url(&url)
}
fn local_url(url: &str) -> R<PathBuf> {
    let raw = unsafe {
        let u = msg!(class("NSURL"),"URLWithString:",P,P=>s(url).0);
        if u.is_null()
            || !msg!(u, "isFileURL", bool)
            || !matches!(ns(u, "host").as_str(), "" | "localhost")
        {
            return Err(stale());
        }
        ns(u, "path")
    };
    let p = PathBuf::from(&raw);
    if !p.is_absolute()
        || !fs::symlink_metadata(&p)?.is_file()
        || fs::canonicalize(&p)?.as_os_str() != p.as_os_str()
    {
        return Err(stale());
    }
    Ok(p)
}
pub fn field(sess: &Session) -> R<Obj> {
    let mut seen = HashSet::new();
    let mut stack = vec![(sess.t.win.clone(), 0)];
    let mut found = None;
    while let Some((e, depth)) = stack.pop() {
        if !seen.insert(e.clone()) {
            continue;
        }
        if depth >= 24 || seen.len() > 1500 {
            return Err(stale());
        }
        match e.text("AXRole").as_deref() {
            Some("AXTextArea") => {
                if found.is_some()
                    || !e.in_window(&sess.t.win)
                    || e.text("AXSubrole").as_deref() == Some("AXSecureTextField")
                {
                    return Err(stale());
                }
                found = Some(e)
            }
            Some("AXWebArea" | "AXSheet" | "AXMenu") => return Err(stale()),
            _ => stack.extend(e.children("AXChildren").into_iter().map(|e| (e, depth + 1))),
        }
    }
    found.ok_or_else(|| stale())
}
fn len(text: &str) -> isize {
    text.encode_utf16().count() as isize
}
pub(super) fn paragraph(text: &str, n: usize) -> R<Range> {
    let (mut start, mut index) = (0, 1);
    for (i, c) in text.char_indices() {
        if matches!(c, '\n' | '\r' | '\u{2029}') {
            if c == '\n' && text.as_bytes()[..i].ends_with(b"\r") {
                start = i + 1;
                continue;
            }
            if index == n {
                return Ok(Range(len(&text[..start]), len(&text[start..i])));
            }
            index += 1;
            start = i + c.len_utf8();
        }
    }
    if index == n && start < text.len() {
        return Ok(Range(len(&text[..start]), len(&text[start..])));
    }
    Err(invalid("no such paragraph"))
}
fn change(before: &str, op: &str, args: &[String]) -> R<Option<(Range, String)>> {
    Ok(match (op, args) {
        ("paragraph", [n, word]) => Some((
            paragraph(
                before,
                n.parse().map_err(|_| invalid("invalid paragraph number"))?,
            )?,
            word.clone(),
        )),
        ("append", [word]) => Some((
            Range(len(before), 0),
            format!(
                "{}{word}",
                if before.is_empty() || before.ends_with('\n') {
                    ""
                } else {
                    "\n"
                }
            ),
        )),
        ("text", [after]) => {
            if before == after {
                return Ok(Some((Range(0, 0), String::new())));
            }
            if before.contains(['\r', '\u{2028}', '\u{2029}'])
                || after.contains(['\r', '\u{2028}', '\u{2029}'])
            {
                return Ok(None);
            }
            let a: Vec<_> = before.split('\n').collect();
            let b: Vec<_> = after.split('\n').collect();
            if a.len() != b.len() || a.len() < 2 {
                return Ok(None);
            }
            let diff: Vec<_> = (0..a.len()).filter(|&i| a[i] != b[i]).collect();
            let (i, j) = match diff.as_slice() {
                &[i] if i + 1 < a.len() || !a[i].is_empty() => (i, i),
                &[i, j] if j == i + 1 && i > 0 && j + 1 < a.len() => (i, j),
                _ => return Ok(None),
            };
            let (x, y) = (paragraph(before, i + 1)?, paragraph(before, j + 1)?);
            let range = Range(x.0, y.0 + y.1 - x.0);
            let value = b[i..=j].join("\n");
            if &input::replace(before, range, &value)? != after {
                return Err(stale());
            }
            Some((range, value))
        }
        _ => None,
    })
}
// Native body edits can collapse the person's selection. A missing, duplicated
// or unreadable Body element is not evidence of an empty selection.
fn body_selection(ranges: &[Option<Range>]) -> R<bool> {
    match ranges {
        [Some(Range(start, len))] if *start >= 0 && *len >= 0 => Ok(*len > 0),
        _ => Err(err(
            "selection_unverified",
            "could not read the document body selection; no edit was sent",
        )),
    }
}

pub fn protect_body(sess: &Session) -> R<bool> {
    sess.guard()?;
    let confirm = || -> R<()> {
        let t = &sess.t;
        if t.front()
            || t.win
                .text("AXDocument")
                .as_deref()
                .is_none_or(str::is_empty)
            || t.win.text("AXDocument") != sess.document_at_attach
            || t.root
                .children("AXWindows")
                .iter()
                .filter(|w| w.wid() == t.id)
                .collect::<Vec<_>>()
                != vec![&t.win]
        {
            return Err(err(
                "document_unverified",
                "could not confirm the background document; no edit was sent",
            ));
        }
        Ok(())
    };
    confirm()?;
    let mut seen = HashSet::new();
    let mut stack = vec![(sess.t.win.clone(), 0)];
    let mut ranges = Vec::new();
    while let Some((e, depth)) = stack.pop() {
        if !seen.insert(e.clone()) {
            continue;
        }
        if depth >= 24 || seen.len() > 1500 {
            return Err(stale());
        }
        if e.text("AXRole").as_deref() == Some("AXTextArea")
            && e.text("AXDescription").as_deref() == Some("Body")
        {
            if !e.in_window(&sess.t.win) {
                return Err(stale());
            }
            ranges.push(e.selected());
        } else {
            stack.extend(e.children("AXChildren").into_iter().map(|e| (e, depth + 1)));
        }
    }
    sess.guard()?;
    confirm()?;
    body_selection(&ranges)
}

#[cfg(test)]
#[test]
fn unknown_body_selection_must_not_allow_a_write() {
    let caret = Some(Range(5, 0));
    assert!(!body_selection(&[caret]).unwrap());
    assert!(body_selection(&[Some(Range(5, 3))]).unwrap());
    for ranges in [
        vec![],
        vec![None],
        vec![caret, caret],
        vec![Some(Range(-1, 0))],
        vec![Some(Range(1, -1))],
    ] {
        assert!(body_selection(&ranges).is_err())
    }
}

fn validate(sess: &Session, e: &Obj) -> R<()> {
    sess.guard()?;
    if sess.t.front()
        || !e.in_window(&sess.t.win)
        || sess.t.win.text("AXDocument") != sess.document_at_attach
        || sess.t.win.yes("AXModal")
        || !sess.t.win.children("AXSheets").is_empty()
        || sess.menu_active()
    {
        return Err(err("busy", "the editor, menu, or active document changed"));
    }
    Ok(())
}
pub fn edit_range(sess: &Session, op: &str, args: &[String]) -> R<Option<Action>> {
    if !matches!(op, "paragraph" | "append" | "text") {
        return Ok(None);
    }
    if sess.t.win.text("AXDocument") != sess.document_at_attach {
        return Err(stale());
    }
    if local(sess).is_err() {
        return Ok(None);
    }
    let Ok(e) = field(sess) else { return Ok(None) };
    let (Some(before), Some(sel)) = (e.text("AXValue"), e.selected()) else {
        return Ok(None);
    };
    if sel.1 != 0 || !e.settable("AXSelectedText") || !e.settable("AXSelectedTextRange") {
        return Ok(None);
    }
    let Some((r, text)) = change(&before, op, args)? else {
        return Ok(None);
    };
    let expected = input::replace(&before, r, &text)?;
    validate(sess, &e)?;
    if before == expected {
        return Ok(Some(Action::new(
            format!("edited the text range through accessibility (path: accessibility); the attached document's selection moved to the edited range. It now reads:\n{before}"),
            true,
        )));
    }
    if e.text("AXValue").as_ref() != Some(&before) || e.selected() != Some(sel) {
        return Err(stale());
    }
    e.write("AXSelectedTextRange", Some(&range(r)))?;
    validate(sess, &e)?;
    if e.text("AXValue").as_ref() != Some(&before) || e.selected() != Some(r) {
        return Err(stale());
    }
    e.write("AXSelectedText", Some(&s(&text)))?;
    for _ in 0..15 {
        validate(sess, &e)?;
        if e.text("AXValue").as_ref() == Some(&expected) {
            return Ok(Some(Action::new(format!("edited the text range through accessibility (path: accessibility); the attached document's selection moved to the edited range. It now reads:\n{expected}"),true)));
        }
        if e.text("AXValue").as_ref() != Some(&before) {
            return Err(err(
                "text_mismatch",
                "unexpected partial edit, no fallback attempted",
            ));
        }
        sess.pause(ms(20))?;
    }
    validate(sess, &e)?;
    if e.selected() == Some(r)
        && e.text("AXValue").as_ref() == Some(&before)
        && script::dict(&sess.t.bundle).ok() == Some("pages")
    {
        return Ok(None);
    }
    Err(err(
        "text_mismatch",
        "range edit not confirmed, inspect the document before retrying",
    ))
}
#[link(name = "AppKit", kind = "framework")]
extern "C" {
    static NSFontAttributeName: P;
    static NSForegroundColorAttributeName: P;
}
fn data(bytes: &[u8]) -> Option<Obj> {
    unsafe {
        Obj::borrow(
            msg!(class("NSData"),"dataWithBytes:length:",P,P=>bytes.as_ptr() as P,usize=>bytes.len()),
        )
    }
}
fn bytes(d: &Obj) -> Option<Vec<u8>> {
    unsafe {
        if !msg!(d.0,"isKindOfClass:",bool,P=>class("NSData")) {
            return None;
        }
        let n = msg!(d.0, "length", usize);
        let p = msg!(d.0, "bytes", *const u8);
        if p.is_null() || n == 0 || n > 64 * 1024 * 1024 {
            return None;
        }
        Some(std::slice::from_raw_parts(p, n).to_vec())
    }
}
fn decode(d: &Obj) -> Option<Obj> {
    unsafe {
        if !msg!(d.0,"isKindOfClass:",bool,P=>class("NSData")) {
            return None;
        }
        Obj::owned(
            msg!(msg!(class("NSAttributedString"),"alloc",P),"initWithRTF:documentAttributes:",P,P=>d.0,P=>null()),
        )
    }
}
fn normalized(text: &str) -> String {
    ns(s(text).0, "precomposedStringWithCanonicalMapping")
}
fn check_body(d: &Obj, expected: &str) -> Option<String> {
    let actual = ns(decode(d)?.0, "string");
    (normalized(&actual) == normalized(expected)).then_some(actual)
}
pub fn save_body(sess: &Session) -> R<String> {
    let e = field(sess)?;
    let body = e.text("AXValue").ok_or_else(|| stale())?;
    validate(sess, &e)?;
    if !body.is_empty() {
        let d = e
            .param("AXRTFForRange", Range(0, len(&body)))
            .ok_or_else(|| stale())?;
        check_body(&d, &body).ok_or(err(
            "save_source_changed",
            "the RTF export does not preserve the document text",
        ))?;
    }
    if e.text("AXValue").as_ref() != Some(&body) {
        return Err(stale());
    }
    Ok(body)
}
pub fn saved(sess: &Session, path: &Path, expected: &str) -> R<bool> {
    let bad = || {
        err(
            "save_unverified",
            "save was sent but the saved RTF could not be verified, inspect it before retrying",
        )
    };
    if local(sess).ok().as_deref() != Some(path) {
        return Err(bad());
    }
    let content = fs::read(path).map_err(|_| bad())?;
    let actual = data(&content)
        .and_then(|d| check_body(&d, expected))
        .ok_or_else(bad)?;
    Ok(actual != expected)
}
fn attr(a: &Obj, k: P, i: usize) -> Option<Obj> {
    unsafe { Obj::borrow(msg!(a.0,"attribute:atIndex:effectiveRange:",P,P=>k,usize=>i,P=>null())) }
}
fn exact_rtf(suffix: &str, font: &Obj, color: Option<&Obj>) -> Option<Vec<u8>> {
    let marker = format!("GLUERTFTEXT{}", uuid().replace('-', ""));
    unsafe {
        let d = msg!(class("NSMutableDictionary"), "dictionary", P);
        msg!(d,"setObject:forKey:",(),P=>font.0,P=>NSFontAttributeName);
        if let Some(c) = color {
            msg!(d,"setObject:forKey:",(),P=>c.0,P=>NSForegroundColorAttributeName)
        }
        let a = Obj::owned(
            msg!(msg!(class("NSAttributedString"),"alloc",P),"initWithString:attributes:",P,P=>s(&marker).0,P=>d),
        )?;
        let raw = Obj::borrow(
            msg!(a.0,"RTFFromRange:documentAttributes:",P,Range=>Range(0,len(&marker)),P=>msg!(class("NSDictionary"),"dictionary",P)),
        )?;
        let mut out = bytes(&raw)?;
        let mut hits = out
            .windows(marker.len())
            .enumerate()
            .filter(|(_, x)| *x == marker.as_bytes());
        let i = hits.next()?.0;
        if hits.next().is_some() {
            return None;
        }
        let mut controls = String::from("{\\uc0 ");
        for n in suffix.encode_utf16() {
            controls.push_str(&format!("\\u{} ", n as i16))
        }
        controls.push('}');
        out.splice(i..i + marker.len(), controls.bytes());
        let decoded = decode(&data(&out)?)?;
        if ns(decoded.0, "string") != suffix {
            return None;
        }
        for i in 0..len(suffix) as usize {
            if attr(&decoded, NSFontAttributeName, i).as_ref() != Some(font)
                || attr(&decoded, NSForegroundColorAttributeName, i).as_ref() != color
            {
                return None;
            }
        }
        Some(out)
    }
}
pub fn rich_append(sess: &Session, addition: &str) -> Option<(String, Vec<u8>)> {
    let e = field(sess).ok()?;
    let body = e.text("AXValue")?;
    let last = body.graphemes(true).next_back()?;
    let r = Range(len(&body) - len(last), len(last));
    let a = decode(&e.param("AXRTFForRange", r)?)?;
    let plain = ns(a.0, "string");
    if plain.is_empty() || normalized(&plain) != normalized(last) {
        return None;
    }
    let i = len(&plain) as usize - 1;
    let font = attr(&a, unsafe { NSFontAttributeName }, i)?;
    let color = attr(&a, unsafe { NSForegroundColorAttributeName }, i);
    if plain != last {
        let live = e.param("AXAttributedStringForRange", r)?;
        if ns(live.0, "string") != last {
            return None;
        }
        let info = attr(&live, s("AXFont").0, len(last) as usize - 1)?;
        unsafe {
            let item = |k: &str| msg!(info.0,"objectForKey:",P,P=>s(k).0);
            if Obj::borrow(item("AXFontName"))?.string()? != ns(font.0, "fontName")
                || msg!(item("AXFontSize"), "doubleValue", f64) != msg!(font.0, "pointSize", f64)
            {
                return None;
            }
        }
    }
    let suffix = format!("{}{addition}", if body.ends_with('\n') { "" } else { "\n" });
    let payload = exact_rtf(&suffix, &font, color.as_ref())?;
    if e.text("AXValue").as_ref() != Some(&body) {
        return None;
    }
    Some((body, payload))
}
pub fn receipt(op: &str, reply: &str) -> R<Action> {
    let markers: &[(&str, &str)] = match op {
        "text" => &[
            ("glue-unchanged-v1", "unchanged"),
            ("glue-paragraph-v1", "paragraph"),
        ],
        "append" => &[("glue-rich-append-v1", "rich")],
        "paragraph" => &[("glue-paragraph-unchanged-v1", "unchanged")],
        _ => return Err(invalid("invalid edit operation")),
    };
    let (kind, body) = markers
        .iter()
        .find_map(|(prefix, k)| reply.strip_prefix(&format!("{prefix}\n")).map(|v| (*k, v)))
        .unwrap_or((op, reply));
    let (header, body) = body.split_once('\n').ok_or_else(|| stale())?;
    let excerpt = header == "glue-excerpt-v1";
    if !excerpt && header != "glue-full-v1" {
        return Err(err("script_failed", "missing edit receipt"));
    }
    let body = body.strip_suffix('\n').unwrap_or(body);
    let detail=match kind{
        "unchanged"=>"The requested text already matches exactly. No write or Undo step.",
        "rich"=>"Appended with the last character's font, size and color. No separate Undo step. The caret may move.",
        "append"=>"Appended without a separate Undo step. The caret may move. Color may not be inherited.",
        "paragraph"=>"Replaced a paragraph. Other paragraphs retain formatting. No separate Undo step.",
        _=>"Whole text replacement can reset fonts, colors and the selection."
    };
    let source = if excerpt {
        "Read-back excerpt (first 20000 characters, remaining text omitted). Do not repeat the edit."
    } else {
        "It now reads:"
    };
    let warning = if normalized(body) == body {
        ""
    } else {
        "RTF save may combine accents. "
    };
    Ok(Action::new(format!("edited through the app's commands (path: apple-events). {warning}{detail}\n{source}\n{body}"),false))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_edits() {
        let before = "a😀\nb\nc\nd";
        assert_eq!(
            change(before, "text", &["a😀\n한\n글\nd".into()]).unwrap(),
            Some((Range(4, 3), "한\n글".into()))
        );
        assert!(change(before, "text", &["x\nb\nc\ny".into()])
            .unwrap()
            .is_none());
        assert!(change(before, "text", &["x\ny\nc\nd".into()])
            .unwrap()
            .is_none());
        assert_eq!(paragraph("가\r\n😀\u{2029}尾", 2).unwrap(), Range(3, 2));
        assert!(paragraph("x\n", 2).is_err());
        assert_eq!(
            change("x\n", "append", &["y".into()]).unwrap(),
            Some((Range(2, 0), "y".into()))
        );
    }
    #[test]
    fn framed_receipt() {
        let _p = Pool::new();
        assert!(receipt("text", "glue-rich-append-v1\nglue-full-v1\nx").is_err());
        assert!(
            receipt("append", "glue-rich-append-v1\nglue-full-v1\nx\n\n")
                .unwrap()
                .note
                .ends_with("x\n")
        );
        assert!(receipt("text", "glue-excerpt-v1\ntext")
            .unwrap()
            .note
            .contains("omitted"))
    }
    #[test]
    fn rtf_roundtrip() {
        let _p = Pool::new();
        let d=data(br"{\rtf1\ansi{\fonttbl\f0 Helvetica;}{\colortbl;\red255\green0\blue0;}\f0\fs28\cf1 Caf\'e9}").unwrap();
        assert_eq!(check_body(&d, "Cafe\u{301}").unwrap(), "Café");
        assert!(check_body(&d, "Cafe").is_none());
        let a = decode(&d).unwrap();
        let f = attr(&a, unsafe { NSFontAttributeName }, 0).unwrap();
        let color = attr(&a, unsafe { NSForegroundColorAttributeName }, 0).unwrap();
        let body = "\n한글😀 e\u{301} {\\}";
        let buf = exact_rtf(body, &f, Some(&color)).unwrap();
        assert_eq!(check_body(&data(&buf).unwrap(), body).unwrap(), body)
    }
    #[test]
    fn verified_path() {
        let _p = Pool::new();
        let root = fs::canonicalize(std::env::temp_dir()).unwrap().join(uuid());
        fs::create_dir(&root).unwrap();
        let file = root.join("doc");
        fs::write(&file, b"x").unwrap();
        let link = root.join("link");
        std::os::unix::fs::symlink(&file, &link).unwrap();
        for (p, ok) in [(&file, true), (&root, false), (&link, false)] {
            assert_eq!(local_url(&format!("file://{}", p.display())).is_ok(), ok)
        }
        assert!(local_url("file://other/tmp/a").is_err());
        fs::remove_file(link).unwrap();
        fs::remove_file(file).unwrap();
        fs::remove_dir(root).unwrap();
    }
}
