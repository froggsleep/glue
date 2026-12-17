use super::*;
use registry as reg;
const KEYS: [&str; 21] = [
    "AXRole",
    "AXSubrole",
    "AXTitle",
    "AXDescription",
    "AXValue",
    "AXHidden",
    "AXPosition",
    "AXSize",
    "AXEnabled",
    "AXSelected",
    "AXSelectedChildren",
    "AXFocused",
    "AXPlaceholderValue",
    "AXURL",
    "AXHelp",
    "AXRoleDescription",
    "AXExpanded",
    "AXChildren",
    "AXMenuItemMarkChar",
    "AXDateTimeComponents",
    "AXEdited",
];
fn keys(qt: bool, tab: bool, window: bool) -> Obj {
    let mut a: Vec<_> = KEYS
        .iter()
        .enumerate()
        .map(|(i, k)| {
            s(match i {
                10 if qt => "AXRole",
                4 if tab => "AXVisibleChildren",
                17 if tab => "AXContents",
                _ => k,
            })
        })
        .collect();
    if window {
        a.extend([s("AXMinimized"), s("AXFullScreen")]);
    }
    list(&a.iter().map(|v| v.0).collect::<Vec<_>>())
}
pub fn short_field(v: &str) -> String {
    let g: Vec<_> = v.graphemes(true).collect();
    let n = g.len();
    if n <= 2000 {
        return v.into();
    }
    format!("{}\n… {} of {n} characters not shown; glue text with a word from it reads the lines around that word …\n{}",g[..500].concat(),n-2000,g[n-1500..].concat())
}
fn role(r: &str, sub: &str, label: &str) -> &'static str {
    match r {
        "AXWindow" => "window",
        "AXSheet" => "sheet",
        "AXButton" if sub == "AXSwitch" => "checkbox",
        "AXButton" | "AXMenuButton" => "button",
        "AXLink" => "link",
        "AXTextField" | "AXSecureTextField" => "textfield",
        "AXTextArea" => "textarea",
        "AXComboBox" => "combobox",
        "AXDisclosureTriangle" => "disclosure",
        "AXCheckBox" => "checkbox",
        "AXRadioButton" if sub == "AXTabButton" => "tab",
        "AXRadioButton" => "radio",
        "AXPopUpButton" => "popup",
        "AXMenu" => "menu",
        "AXMenuItem" => "menuitem",
        "AXSlider" => "slider",
        "AXIncrementor" => "stepper",
        "AXColorWell" => "colorwell",
        "AXDateTimeArea" => "datetime",
        "AXProgressIndicator" | "AXLevelIndicator" => "progress",
        "AXCell" if !label.is_empty() => "cell",
        "AXRow" if !label.is_empty() => "row",
        "AXHeading" => "heading",
        "AXStaticText" => "text",
        "AXImage" if !label.is_empty() => "image",
        "AXScrollArea" => "scrollarea",
        "AXGroup" if !label.is_empty() => "group",
        "AXTab" => "tab",
        _ => "",
    }
}
#[derive(Debug, Clone, PartialEq)]
pub struct Entry {
    pub e: Obj,
    pub id: i64,
    pub parent: i64,
    pub depth: usize,
    pub role: String,
    pub kind: &'static str,
    pub label: String,
    pub value: Option<String>,
    pub secure: bool,
    pub frame: Rect,
    pub content: String,
    pub props: Vec<(&'static str, Option<String>)>,
    pub generation: String,
    pub selection: Option<Range>,
}
impl Entry {
    pub(super) fn mark_row(&mut self, selected: String) {
        let already_selected = self
            .props
            .iter()
            .any(|(k, x)| *k == "selected" && matches!(x.as_deref(), Some("true" | "1")));
        if !already_selected && matches!(selected.as_str(), "true" | "1") {
            self.content.push_str(" selected");
        }
        self.props.push(("rowSelected", Some(selected)));
    }
    pub fn line(&self) -> String {
        format!("{}[{}] {}", "  ".repeat(self.depth), self.id, self.content)
    }
    pub fn modal(&self) -> bool {
        matches!(self.kind, "dialog" | "sheet")
            || self.role == "AXDialog"
            || self.props.iter().any(|(k, v)| {
                *k == "subrole"
                    && matches!(
                        v.as_deref(),
                        Some("AXApplicationDialog" | "AXApplicationAlertDialog")
                    )
            })
    }
    pub fn named(&self) -> String {
        cut(self.line().trim(), 100)
    }
    // Use the same comparison for the state diff and the diagnostic counts.
    pub fn changed_since(&self, old: &Entry) -> bool {
        self.content != old.content
            || self.props != old.props
            || self.parent != old.parent
            || self.depth != old.depth
    }
    pub fn matches(&self, b: &Entry) -> bool {
        self.e == b.e
            && self.role == b.role
            && self.label == b.label
            && self.value == b.value
            && self.frame.close(b.frame)
            && self.props == b.props
            && self.selection == b.selection
    }
}
pub const LISTING_LIMIT: usize = 400;

#[derive(Debug, Default, Clone)]
pub struct View {
    pub frame: Rect,
    pub minimized: Option<bool>,
    pub full_screen: Option<bool>,
    pub focused: Option<Obj>,
    pub web_controls: HashSet<Obj>,
    pub popover_controls: HashSet<Obj>,
    pub rows: Vec<Entry>,
    pub token: String,
    pub title: String,
    pub above: usize,
    pub below: usize,
    pub cut: bool,
    pub omitted: usize,
    pub off: bool,
    pub web: bool,
    pub partial: bool,
    pub text: Vec<String>,
    pub search_lines: Vec<String>,
    pub lost: Vec<(Entry, bool)>,
}
impl View {
    #[track_caller]
    pub fn get(&self, id: i64) -> R<&Entry> {
        // A closure here would hide the caller from track_caller.
        match self.rows.iter().find(|r| r.id == id) {
            Some(row) => Ok(row),
            None => Err(err(
                "stale_element",
                format!("element {id} was replaced or is not currently observed; read state before acting"),
            ).reason("The app replaced element … or no longer shows it.").vanished()),
        }
    }
    // Never guess from a substring, a field value, an offscreen search or a partial list.
    pub fn button_id(&self, label: &str) -> R<i64> {
        if self.cut || self.partial || self.off || self.omitted != 0 {
            return Err(err(
                "incomplete_state",
                "read glue state --full before using button labels",
            ));
        }
        let mut matches = self
            .rows
            .iter()
            .filter(|e| e.kind == "button" && e.label == label);
        let button = matches.next().ok_or_else(|| {
            err(
                "not_found",
                "no button with that exact label in the observed window",
            )
        })?;
        if matches.next().is_some() {
            return Err(err(
                "ambiguous_target",
                "more than one button has that label. Choose an element number",
            ));
        }
        if button.secure {
            return Err(err("secure_field", "secure field is not exposed"));
        }
        if button
            .props
            .iter()
            .any(|(k, v)| *k == "enabled" && matches!(v.as_deref(), Some("false" | "0")))
        {
            return Err(err("disabled", "button is disabled"));
        }
        Ok(button.id)
    }
    pub fn same(&self, b: &Self) -> bool {
        self.rows.len() == b.rows.len()
            && self
                .rows
                .iter()
                .zip(&b.rows)
                .all(|(x, y)| x.id == y.id && x.content == y.content && x.value == y.value)
    }
    fn number(&mut self, old: &Self, next: &mut i64, full: bool) {
        let known: HashMap<_, _> = old
            .lost
            .iter()
            .filter(|(_, dead)| !*dead)
            .map(|(e, _)| e)
            .chain(old.rows.iter())
            .map(|e| (&e.e, e))
            .collect();
        let mut labels = HashMap::new();
        let mut pack = |r: &Entry| {
            let n = labels.len() as i64 + 1;
            let text = *labels.entry(r.content.clone()).or_insert(n);
            let n = labels.len() as i64 + 1;
            let role = *labels.entry(r.role.clone()).or_insert(n);
            let Rect { x, y, w, h } = r.frame;
            reg::Node {
                id: r.id,
                parent: r.parent,
                text,
                role,
                frame: reg::Rect { x, y, w, h },
                framed: 1,
            }
        };
        let a: Vec<_> = old.rows.iter().map(&mut pack).collect();
        for e in &mut self.rows {
            if let Some(o) = known.get(&e.e) {
                e.id = o.id;
                e.generation = o.generation.clone()
            } else {
                e.generation = uuid()
            }
        }
        let b: Vec<_> = self.rows.iter().map(&mut pack).collect();
        let mut pairs = vec![reg::Pair::default(); b.len()];
        reg::assign(&a, &b, &mut pairs, *next);
        for (row, p) in self.rows.iter_mut().zip(pairs) {
            row.id = p.id;
            row.parent = p.parent;
            *next = (*next).max(row.id + 1)
        }
        let alive: HashSet<_> = self.rows.iter().map(|r| r.id).collect();
        self.lost = old
            .rows
            .iter()
            .map(|r| (r, false))
            .chain(old.lost.iter().map(|(r, d)| (r, *d)))
            .filter(|(r, _)| !alive.contains(&r.id))
            .take(512)
            .map(|(r, d)| (r.clone(), d))
            .collect();
        // Keep every observed AX identity for the next walk and edit readback.
        // The 400-row limit belongs to the listing, not the registry.
        self.omitted = if full {
            0
        } else {
            self.rows.len().saturating_sub(LISTING_LIMIT)
        };
    }
    // An action refreshes targets this reader already saw (including find and
    // --full). It must not grant access to unseen numbers beyond the listing.
    pub fn listing(&self, previous: Option<&View>) -> Self {
        let mut shown = self.clone();
        let known: HashSet<_> = previous
            .into_iter()
            .flat_map(|v| &v.rows)
            .map(|r| (r.id, &r.generation))
            .collect();
        let mut index = 0;
        shown.rows.retain(|r| {
            index += 1;
            index <= LISTING_LIMIT || known.contains(&(r.id, &r.generation))
        });
        shown.omitted = self.rows.len() - shown.rows.len();
        shown
    }
    pub fn render(&self, before: Option<&Self>) -> String {
        let mut z = vec![format!("state-token: {}", self.token)];
        let rows = if self.omitted > 0 && self.rows.len() > LISTING_LIMIT {
            &self.rows[..LISTING_LIMIT]
        } else {
            &self.rows[..]
        };
        let n = rows.len();
        if let Some(b) = before {
            let prev: HashMap<_, _> = b.rows.iter().map(|r| (r.id, r)).collect();
            let past: HashMap<_, _> = b.lost.iter().map(|(r, d)| (r.id, (r, d))).collect();
            for r in rows {
                match prev.get(&r.id) {
                    Some(o) if o.generation == r.generation => {
                        if r.changed_since(o) {
                            z.push(format!("~ {}", r.line()))
                        }
                    }
                    None if past
                        .get(&r.id)
                        .is_some_and(|(old, dead)| !**dead && old.generation == r.generation) =>
                    {
                        z.push(format!("~ {}", r.line()))
                    }
                    _ => z.push(format!("+ {}", r.line())),
                }
            }
            for (r, d) in &self.lost {
                if prev
                    .get(&r.id)
                    .is_some_and(|p| p.generation == r.generation)
                    || past
                        .get(&r.id)
                        .is_some_and(|(old, dead)| old.generation == r.generation && *dead != d)
                {
                    z.push(format!(
                        "~ {} [{}]",
                        r.line(),
                        if *d { "destroyed" } else { "unobserved" }
                    ))
                }
            }
            let k = z.len() - 1;
            z.push(if k == 0 {
                format!("unchanged · {n} accessibility elements; visual content may have changed")
            } else {
                format!("changed · {k} lines (--full for everything)")
            });
        } else {
            z.extend(rows.iter().map(|e| e.line()));
            z.push(format!("full · {n} elements"))
        }
        if self.cut {
            z.push("cut short · further elements unobserved".into())
        }
        if self.omitted > 0 {
            z.push(format!("… {} omitted (use --full)", self.omitted))
        }
        if self.above + self.below > 0 {
            z.push(format!(
                "out of view · {} above, {} below{}",
                self.above,
                self.below,
                if self.partial { " (lower bounds)" } else { "" }
            ))
        }
        z.join("\n")
    }
    pub fn hits(&self, q: &str) -> R<HashSet<i64>> {
        for folded in [false, true] {
            let fix = |v: &str| {
                if folded {
                    v.split_whitespace()
                        .collect::<Vec<_>>()
                        .join(" ")
                        .to_lowercase()
                } else {
                    v.to_lowercase()
                }
            };
            let query = fix(q);
            if query.is_empty() {
                break;
            }
            let mut ids = HashSet::new();
            for r in &self.rows {
                if fix(&r.line()).contains(&query)
                    || r.value.as_ref().is_some_and(|v| fix(v).contains(&query))
                {
                    let mut id = r.id;
                    while id >= 0 && ids.insert(id) {
                        id = self.get(id)?.parent
                    }
                }
            }
            if !ids.is_empty() {
                return Ok(ids);
            }
        }
        Err(err(
            "not_found",
            "no observed element matches, coverage may be incomplete",
        ))
    }
    pub fn find(&self, q: &str) -> R<String> {
        let ids = self.hits(q)?;
        Ok(format!(
            "state-token: {}\n{}",
            self.token,
            self.rows
                .iter()
                .filter(|r| ids.contains(&r.id))
                .map(Entry::line)
                .collect::<Vec<_>>()
                .join("\n")
        ))
    }
    pub fn limits(&self, missing: bool, more: bool, omitted: usize) -> Vec<&'static str> {
        let mut limits = vec![];
        if missing {
            limits.push("page_missing_covered");
        }
        if self.cut {
            limits.push("cut_short");
        }
        if omitted > 0 {
            limits.push("elements_omitted");
        }
        if self.partial || self.above > 0 || self.below > 0 {
            limits.push("partial_coverage");
        }
        if more {
            limits.push("text_truncated");
        }
        limits
    }

    pub fn listing_omitted(&self, capped: bool) -> usize {
        if capped {
            self.omitted
                .max((self.rows.len() + self.lost.len()).saturating_sub(LISTING_LIMIT))
        } else {
            self.omitted
        }
    }

    pub fn page(&self, q: Option<&String>, from: usize) -> String {
        if let Some(q) = q.filter(|x| !x.is_empty()) {
            let l = &self.search_lines;
            let mut ids = std::collections::BTreeSet::new();
            let query = q.to_lowercase();
            for (i, line) in l.iter().enumerate() {
                if line.to_lowercase().contains(&query) {
                    ids.extend(i.saturating_sub(2)..(i + 3).min(l.len()))
                }
            }
            if ids.is_empty() {
                return format!("nothing matches {} in the page text", quote(q));
            }
            let mut last = None;
            let mut out = vec![];
            for i in ids {
                if last != Some(i) {
                    out.push("…")
                }
                out.push(l[i].as_str());
                last = Some(i + 1)
            }
            return out.join("\n");
        }
        let text = self.text.join("\n");
        let mut it = text.graphemes(true).skip(from);
        let mut z = it.by_ref().take(20000).collect::<String>();
        if z.is_empty() {
            return if from == 0 {
                "no readable text".into()
            } else {
                format!("no readable text after character {from}")
            };
        }
        if it.next().is_some() {
            let next = from.saturating_add(20000);
            z += &format!("\n… [cut at character {next}; continue with glue text --from {next}]")
        }
        z
    }
    pub fn json(&self, pid: i32, app: &str, counts: [usize; 3], capped: bool) -> V {
        let date = api::iso();
        let prop = |x: Option<String>, lost: bool| match x {
            None => json!({"status":"unknown","evidence":[]}),
            Some(v) => {
                json!({"status":if lost{"needsRefresh"}else{"observed"},"evidence":[{"source":"AX","value":v,"observedAt":date}]})
            }
        };
        let mut entries = vec![];
        for (r, status) in self.rows.iter().map(|r| (r, "present")).chain(
            self.lost
                .iter()
                .map(|(r, d)| (r, if *d { "destroyed" } else { "unobserved" })),
        ) {
            if capped && entries.len() == LISTING_LIMIT {
                break;
            }
            let mut props = json!({});
            for (k, v) in &r.props {
                props[*k] = prop(v.clone(), status != "present")
            }
            let mut entry = json!({"id":r.id,"generation":r.generation,"presence":status,"properties":props,"line":r.line()});
            if r.parent >= 0 {
                entry["parent"] = json!(r.parent)
            }
            entries.push(entry)
        }
        let (id, n) = self.token.split_once(':').unwrap_or(("", "0"));
        json!({"schemaVersion":1,"attachmentID":id,"pid":pid,"app":app,"title":prop(Some(self.title.clone()),false),"revision":n.parse::<u64>().unwrap_or(0),"publishedAt":date,"stateToken":self.token,"elements":entries,"coverage":{"offscreenRequested":self.off,"cutShort":self.cut,"omitted":self.listing_omitted(capped),"above":self.above,"below":self.below,"partial":self.partial},"collection":{"fullReads":counts[0],"partialReads":counts[1],"reusedReads":counts[2]}})
    }
}
#[derive(Default)]
pub struct ReadCache {
    nodes: HashMap<Obj, Vec<Obj>>,
    last: Option<Instant>,
    pub reused: usize,
    pub incremental: bool,
}
impl ReadCache {
    pub fn clear(&mut self) {
        self.nodes.clear();
        self.last = None
    }
    fn plan(
        &self,
        old: &View,
        dirty: &[(Obj, String)],
        off: bool,
        full: bool,
    ) -> Option<HashSet<Obj>> {
        if old.off != off
            || old.cut
            || (full && old.omitted != 0)
            || self.last?.elapsed() >= ms(10000)
            || dirty.is_empty()
            || dirty.len() >= 1024
        {
            return None;
        }
        let mut skip = HashSet::new();
        for (e, key) in dirty {
            if !self.nodes.contains_key(e) {
                return None;
            }
            skip.insert(e.clone());
            if !matches!(key.as_str(), "AXTitleChanged" | "AXValueChanged") {
                if old.partial
                    || !matches!(
                        key.as_str(),
                        "AXLayoutChanged" | "AXRowCountChanged" | "AXSelectedChildrenChanged"
                    )
                {
                    return None;
                }
                let mut stack = vec![e.clone()];
                while let Some(n) = stack.pop() {
                    if let Some(kids) = self.nodes.get(&n).and_then(|v| v.get(17)) {
                        for child in kids.array().into_iter().filter_map(Obj::elem) {
                            if skip.insert(child.clone()) {
                                stack.push(child)
                            }
                        }
                    }
                }
            }
        }
        Some(skip)
    }
}
fn secure_field(role: &str, subrole: &str) -> bool {
    role == "AXSecureTextField" || subrole == "AXSecureTextField"
}

// Even a short outline can recycle its offscreen cells. Asking for their
// children can itself fire layout and destruction events on every read.
// Search and explicit offscreen requests still need the entire tree.
fn use_visible_rows(role: &str, count: usize, offscreen: bool, web: bool) -> bool {
    !offscreen
        && ((role == "AXOutline" && !web)
            || (count > 80 && matches!(role, "AXTable" | "AXOutline" | "AXList")))
}

struct Walk<'a> {
    old_nodes: &'a HashMap<Obj, Vec<Obj>>,
    dirty: Option<HashSet<Obj>>,
    fresh: HashMap<Obj, Vec<Obj>>,
    reused: usize,
    t: &'a Target,
    seen: HashSet<Obj>,
    text_seen: HashSet<String>,
    v: View,
    keys: Obj,
    deadline: Instant,
    budget: usize,
    in_popover: bool,
    focused: Option<Obj>,
    cancel: &'a AtomicBool,
}
impl Walk<'_> {
    fn visit(
        &mut self,
        e: Obj,
        depth: usize,
        parent: Option<usize>,
        clip: Rect,
        in_dialog: bool,
        in_web: bool,
        container: &str,
    ) {
        if depth >= 40
            || self.seen.len() >= self.budget
            || Instant::now() > self.deadline
            || self.cancel.load(Ordering::Relaxed)
        {
            self.v.cut = true;
            return;
        }
        if !self.seen.insert(e.clone()) {
            return;
        }
        let tab = self.t.java && e.text("AXRole").as_deref() == Some("AXTabGroup");
        let cached = self
            .dirty
            .as_ref()
            .filter(|set| !set.contains(&e))
            .and_then(|_| self.old_nodes.get(&e));
        let a = if let Some(previous) = cached {
            self.reused += 1;
            previous.clone()
        } else if tab || depth == 0 {
            e.many(&keys(self.t.qt, tab, depth == 0))
        } else {
            e.many(&self.keys)
        };
        if !a.is_empty() {
            self.fresh.insert(e.clone(), a.clone());
        }
        let val = |i: usize| a.get(i).and_then(Obj::string);
        let yes = |i| matches!(val(i).as_deref(), Some("true" | "1"));
        if depth == 0 {
            let flag = |i| match val(i).as_deref() {
                Some("true" | "1") => Some(true),
                Some("false" | "0") => Some(false),
                _ => None,
            };
            self.v.minimized = flag(21);
            self.v.full_screen = flag(22);
        }
        if yes(5) {
            return;
        }
        let raw = val(0).unwrap_or_default();
        let r = raw.as_str();
        if r == "AXWebArea" {
            self.v.web = true
        }
        let in_web = in_web || r == "AXWebArea";
        let sub = val(1).unwrap_or_default();
        let dialog = in_dialog
            || matches!(
                sub.as_str(),
                "AXDialog"
                    | "AXSystemDialog"
                    | "AXAlertDialog"
                    | "AXApplicationDialog"
                    | "AXApplicationAlertDialog"
            );
        let title = val(2).unwrap_or_default();
        let desc = val(3).unwrap_or_default();
        let mut label = if title.trim().is_empty() || r == "AXImage" && !desc.is_empty() {
            desc.trim().to_owned()
        } else {
            title.trim().to_owned()
        };
        let kind = match r {
            "AXGroup"
                if in_web
                    && matches!(
                        sub.as_str(),
                        "AXApplicationDialog" | "AXApplicationAlertDialog"
                    ) =>
            {
                "dialog"
            }
            "AXUnknown"
                if !self.v.web
                    && !dialog
                    && container == "AXGroup"
                    && !title.trim().is_empty()
                    && desc.is_empty()
                    && val(9).is_some()
                    && thumbnail::candidate(&e) =>
            {
                "thumbnail"
            }
            "AXUnknown" if !self.v.web && !desc.trim().is_empty() => {
                if e.actions().iter().any(|a| a == "AXPress") {
                    "button"
                } else {
                    "text"
                }
            }
            "AXRow" if title.is_empty() && e.actions().iter().any(|a| a == "AXPress") => "row",
            "AXRadioButton" if container == "AXTabGroup" => "tab",
            "AXIncrementor" if container == "AXDateTimeArea" => "",
            _ => role(r, &sub, &label),
        };
        let mut value = if tab { None } else { val(4) };
        let secure = secure_field(r, &sub);
        if secure {
            value = None
        }
        if r == "AXDateTimeArea" {
            value = a.get(4).and_then(|v| input::show_date(v, val(19)))
        }
        if matches!(kind, "text" | "heading") {
            if let Some(x) = value.as_deref().map(str::trim).filter(|x| !x.is_empty()) {
                label = if kind == "text"
                    && !label.is_empty()
                    && !label.contains(x)
                    && !x.contains(&label)
                {
                    format!("{label} · {x}")
                } else {
                    x.to_owned()
                }
            }
        }
        if matches!(kind, "button" | "link") && label.is_empty() {
            label = [value.clone(), val(14), val(15)]
                .into_iter()
                .flatten()
                .find(|v| !v.is_empty() && v.to_lowercase() != kind)
                .unwrap_or_default()
        }
        if !secure {
            let field = matches!(
                r,
                "AXStaticText" | "AXTextArea" | "AXTextField" | "AXHeading"
            );
            let help = (r == "AXCell").then(|| val(14)).flatten();
            let readable = if field {
                vec![value.as_deref()]
            } else if matches!(
                r,
                "AXButton" | "AXLink" | "AXCell" | "AXRow" | "AXTab" | "AXImage"
            ) {
                vec![Some(title.as_str()), Some(desc.as_str()), help.as_deref()]
            } else {
                vec![]
            };
            for x in readable
                .into_iter()
                .flatten()
                .map(str::trim)
                .filter(|x| !x.is_empty())
            {
                if self.text_seen.insert(x.to_owned()) {
                    self.v.text.push(x.to_owned())
                }
            }
            if self.v.off {
                let line = if field {
                    value.clone()
                } else {
                    val(2).or_else(|| val(3))
                };
                for x in [line, help].into_iter().flatten() {
                    self.v.search_lines.extend(
                        x.lines()
                            .map(str::trim)
                            .filter(|x| !x.is_empty())
                            .map(str::to_owned),
                    );
                }
            }
        }
        let frame = a
            .get(6)
            .and_then(|x| x.point(1))
            .zip(a.get(7).and_then(|x| x.point(2)))
            .map(|(p, z)| Rect {
                x: p.x,
                y: p.y,
                w: z.x,
                h: z.y,
            });
        let mut clip = clip;
        let mut parent = parent;
        let repeats = parent.is_some_and(|p| {
            let b = &self.v.rows[p];
            kind == "text"
                && matches!(
                    b.kind,
                    "button" | "link" | "tab" | "menuitem" | "radio" | "checkbox"
                )
                && b.label == label
        });
        if let Some(f) =
            frame.filter(|_| !kind.is_empty() && !repeats && !(kind == "text" && label.is_empty()))
        {
            let vis = clip.intersect(f);
            let shown = (vis.w > 0.5 && vis.h > 0.5)
                || dialog
                || matches!(kind, "sheet" | "menu" | "menuitem");
            if !shown && !self.v.off {
                if f.w >= 0.5 && f.h >= 0.5 && !matches!(kind, "group" | "scrollarea") {
                    if f.end().y <= clip.y + 1.5 {
                        self.v.above += 1
                    } else {
                        self.v.below += 1
                    }
                }
            } else {
                let mut z = kind.to_owned();
                if !label.is_empty() {
                    z.push(' ');
                    z += &quote(&if kind == "text" {
                        cut(&label, 201)
                    } else {
                        label.clone()
                    })
                }
                let field = matches!(kind, "textarea" | "textfield" | "combobox");
                let v = value.as_deref().unwrap_or_default();
                if field {
                    let disp = if secure {
                        format!(
                            "[secret: {} chars]",
                            val(4).unwrap_or_default().graphemes(true).count()
                        )
                    } else {
                        short_field(v)
                    };
                    z += &format!(" value={}", quote(&disp));
                    if v.is_empty() {
                        if let Some(p) = val(12).filter(|p| !p.is_empty()) {
                            z += &format!(" placeholder={}", quote(&p))
                        }
                    }
                } else if matches!(
                    kind,
                    "slider" | "stepper" | "progress" | "colorwell" | "datetime"
                ) && value.is_some()
                    || matches!(kind, "button" | "popup")
                        && !v.is_empty()
                        && v != label
                        && !matches!(v, "0" | "1" | "true" | "false")
                {
                    z += &format!(" value={}", quote(v))
                }
                if yes(9) || kind == "tab" && yes(4) {
                    z += " selected"
                }
                if kind == "checkbox" && v == "2" {
                    z += " mixed"
                } else if matches!(kind, "checkbox" | "radio") && yes(4) {
                    z += " checked"
                } else if kind == "menuitem" && val(18).is_some_and(|m| !m.is_empty()) {
                    z += " checked"
                }
                if yes(11) && self.focused.as_ref() == Some(&e) {
                    z += " focused"
                }
                if yes(16) {
                    z += " expanded"
                } else if val(16).is_some()
                    && matches!(kind, "disclosure" | "popup" | "combobox" | "row")
                {
                    z += " collapsed"
                }
                if val(8).is_some() && !yes(8) {
                    z += " disabled"
                }
                if let Some(edited) = val(20) {
                    z += &format!(" edited={edited}")
                }
                if !shown {
                    z += " offscreen"
                }
                let props = vec![
                    ("role", Some(raw.clone())),
                    ("subrole", val(1)),
                    ("name", Some(label.clone())),
                    ("value", value.clone()),
                    ("editing", None),
                    ("actions", None),
                    ("edited", val(20)),
                    ("selected", val(9)),
                    ("focused", val(11)),
                    ("enabled", val(8)),
                    ("expanded", val(16)),
                    (
                        "screenRect",
                        Some(format!("{:?},{:?},{:?},{:?}", f.x, f.y, f.w, f.h)),
                    ),
                ];
                let row = Entry {
                    e: e.clone(),
                    id: -1,
                    parent: parent.map_or(-1, |p| p as i64),
                    depth: parent.map_or(0, |p| self.v.rows[p].depth + 1),
                    role: raw.clone(),
                    kind,
                    label,
                    value,
                    secure,
                    frame: f,
                    content: z,
                    props,
                    generation: String::new(),
                    selection: if field { e.selected() } else { None },
                };
                if in_web {
                    self.v.web_controls.insert(e.clone());
                }
                if self.in_popover {
                    self.v.popover_controls.insert(e.clone());
                }
                parent = Some(self.v.rows.len());
                self.v.rows.push(row);
                if kind == "scrollarea" && !dialog {
                    clip = vis
                }
            }
        }
        let mut kids = a
            .get(17)
            .map(Obj::array)
            .unwrap_or_default()
            .into_iter()
            .filter_map(Obj::elem)
            .collect::<Vec<_>>();
        if tab {
            kids.extend(
                a.get(4)
                    .map(Obj::array)
                    .unwrap_or_default()
                    .into_iter()
                    .filter_map(Obj::elem),
            )
        }
        if r == "AXScrollArea" && kids.is_empty() {
            kids = e.children("AXContents")
        }
        if matches!(
            r,
            "AXStaticText"
                | "AXImage"
                | "AXSlider"
                | "AXCheckBox"
                | "AXRadioButton"
                | "AXTextField"
                | "AXTextArea"
                | "AXPopUpButton"
                | "AXDisclosureTriangle"
        ) {
            let small = kids.len() <= 4;
            kids.retain(|c| {
                if !small && r != "AXTextField" {
                    return false;
                }
                let k = c.text("AXRole").unwrap_or_default();
                matches!(k.as_str(), "AXMenu" | "AXPopover")
                    || r == "AXTextField"
                        && (matches!(
                            k.as_str(),
                            "AXButton"
                                | "AXCheckBox"
                                | "AXRadioButton"
                                | "AXPopUpButton"
                                | "AXMenuButton"
                        ) || k == "AXStaticText" && sub == "AXSearchField")
            })
        }
        if r == "AXMenu" {
            let visible = e.children("AXVisibleChildren");
            let frames: Vec<_> = visible.iter().filter_map(Obj::frame).collect();
            kids.retain(|c| visible.contains(c) || !c.frame().is_some_and(|r| frames.contains(&r)))
        }
        if use_visible_rows(r, kids.len(), self.v.off, in_web) {
            let show = e.children("AXVisibleRows");
            if !show.is_empty() {
                let visible: HashSet<_> = show.iter().collect();
                let mut after = false;
                kids.retain(|ch| {
                    if visible.contains(ch) {
                        after = true;
                        true
                    } else if ch.text("AXRole").as_deref() == Some("AXRow") {
                        self.v.partial = true;
                        if after {
                            self.v.below += 1
                        } else {
                            self.v.above += 1
                        }
                        false
                    } else {
                        true
                    }
                })
            }
        }
        if depth == 0
            || r == "AXSheet"
            || container == "AXSheet" && matches!(r, "AXSplitGroup" | "AXGroup")
        {
            kids.sort_by_cached_key(|k| match k.text("AXRole").as_deref() {
                Some("AXSheet") => 0,
                Some(
                    "AXToolbar" | "AXButton" | "AXTextField" | "AXPopUpButton" | "AXMenuButton",
                ) => 1,
                Some("AXScrollArea" | "AXTable" | "AXOutline") => 3,
                _ => 2,
            })
        }
        // An unnamed row can have a visible file label or thumbnail.
        // Carry the row's selection to the label, independently of keyboard focus.
        let start = self.v.rows.len();
        let previous = self.in_popover;
        self.in_popover |= r == "AXPopover";
        for c in kids {
            self.visit(c, depth + 1, parent, clip, dialog, in_web, r);
            if self.v.cut {
                break;
            }
        }
        self.in_popover = previous;
        if r == "AXRow" && kind.is_empty() && !in_web {
            if let Some(selection) = val(9) {
                let labels = &mut self.v.rows[start..];
                // Keep the filename as the primary label when an icon precedes it.
                if let Some(label) = labels
                    .iter_mut()
                    .filter(|x| !x.secure && matches!(x.role.as_str(), "AXTextField" | "AXImage"))
                    .min_by_key(|x| x.role != "AXTextField")
                {
                    label.mark_row(selection);
                }
            }
        }
    }
}
pub fn collect(
    t: &Target,
    old: &View,
    next: &mut i64,
    token: String,
    full: bool,
    off: bool,
    cancel: &AtomicBool,
    cache: &mut ReadCache,
    dirty: &[(Obj, String)],
) -> R<View> {
    let plan = if t.java {
        None
    } else {
        cache.plan(old, dirty, off, full)
    };
    let partial = plan.is_some();
    let mut walk = Walk {
        old_nodes: &cache.nodes,
        dirty: plan,
        fresh: HashMap::new(),
        reused: 0,
        t,
        seen: HashSet::new(),
        text_seen: HashSet::new(),
        v: View {
            title: t.title(),
            token,
            off,
            ..View::default()
        },
        keys: keys(t.qt, false, false),
        deadline: Instant::now() + ms(if off { 8000 } else { 2500 }),
        budget: if off { 60000 } else { 5000 },
        in_popover: false,
        focused: t.focus(),
        cancel,
    };
    let frame = t.frame()?;
    walk.v.frame = frame;
    walk.visit(t.win.clone(), 0, None, frame, false, false, "");
    for m in t.root.children("AXWindows") {
        if !walk.v.rows.is_empty()
            && m.text("AXRole").as_deref() == Some("AXMenu")
            && m.in_window(&t.win)
        {
            walk.visit(m, 1, Some(0), frame, true, false, "")
        }
    }
    // Some accessibility clients report keyboard focus outside AXChildren.
    // Insert only a verified missing parent chain, preserving preorder and parent indices.
    if !t.java {
        if let Some(focus) = walk.focused.clone().filter(|e| !walk.seen.contains(e)) {
            let mut chain = Vec::new();
            let mut e = focus;
            let mut valid = false;
            for _ in 0..40 {
                if e == t.win {
                    valid = true;
                    break;
                }
                let Some(up) = e.get("AXParent").and_then(Obj::elem) else {
                    break;
                };
                if !up.children("AXChildren").contains(&e) {
                    chain.push((e, up.clone()))
                }
                e = up;
            }
            if valid {
                for (node, p) in chain.into_iter().rev() {
                    let Some(idx) = walk.v.rows.iter().position(|x| x.e == p) else {
                        continue;
                    };
                    let at = idx + 1;
                    let end = walk.v.rows.len();
                    walk.visit(node, 1, Some(idx), frame, false, false, "");
                    let count = walk.v.rows.len() - end;
                    if count == 0 {
                        continue;
                    }
                    for r in &mut walk.v.rows {
                        if r.parent >= end as i64 {
                            r.parent += at as i64 - end as i64
                        } else if r.parent >= at as i64 {
                            r.parent += count as i64
                        }
                    }
                    walk.v.rows[at..].rotate_right(count);
                }
            }
        }
    }
    let mut v = walk.v;
    v.focused = walk.focused;
    cache.reused += walk.reused;
    cache.incremental = partial && walk.reused > 0;
    cache.nodes = walk.fresh;
    if !cache.incremental {
        cache.last = Some(Instant::now())
    }
    if v.rows.is_empty() {
        return Err(stale());
    }
    v.number(old, next, full);
    Ok(v)
}
impl View {
    fn receivers(&self) -> HashSet<i64> {
        let mut ids = HashSet::new();
        for r in self.rows.iter().filter(|r| {
            r.props.iter().any(|(k, v)| {
                matches!(*k, "selected" | "focused" | "rowSelected")
                    && matches!(v.as_deref(), Some("true" | "1"))
            })
        }) {
            let mut next = r.id;
            while next >= 0 && ids.insert(next) {
                let Ok(x) = self.get(next) else { break };
                next = x.parent;
            }
        }
        ids
    }
    fn dialogs(&self) -> HashSet<&str> {
        self.rows
            .iter()
            .filter(|r| r.modal())
            .map(|r| r.generation.as_str())
            .collect()
    }
    pub fn validate(&self, b: &View, r: &Request) -> R<()> {
        if b.dialogs() != self.dialogs() {
            return Err(stale());
        }
        let n = match r.name.as_str() {
            "click" | "set" | "press" | "scroll" | "hover" | "select" => 1,
            "drag" => 2,
            "type" if r.args.len() == 2 => 1,
            _ => 0,
        };
        let mut ids: HashSet<i64> = r
            .args
            .iter()
            .take(n)
            .filter_map(|x| x.parse().ok())
            .collect();
        if n == 0 && matches!(r.name.as_str(), "type" | "key" | "menu") {
            let old = b.receivers();
            let new = self.receivers();
            if !old.is_empty() && !new.is_empty() {
                ids.extend(old);
                ids.extend(new)
            }
        }
        if ids.is_empty() || ids.len() < n {
            ids.extend(b.rows.iter().map(|r| r.id))
        }
        for id in ids {
            let x = b.get(id)?;
            let y = self.get(id)?;
            if x.generation != y.generation || x.parent != y.parent {
                return Err(stale().vanished());
            }
            if !x.matches(y) {
                if id == 0 && r.name == "key" && r.args[0].eq_ignore_ascii_case("cmd+t") {
                    let mut a = x.clone();
                    a.label = y.label.clone();
                    for (k, v) in &mut a.props {
                        if *k == "name" {
                            *v = Some(y.label.clone())
                        }
                    }
                    if a.matches(y) {
                        continue;
                    }
                }
                let key = x
                    .props
                    .iter()
                    .zip(&y.props)
                    .find_map(|((k, a), (_, b))| (a != b).then_some(*k))
                    .unwrap_or_else(|| {
                        if x.selection != y.selection {
                            "selected"
                        } else if x.role != y.role {
                            "role"
                        } else if x.label != y.label {
                            "name"
                        } else if x.value != y.value {
                            "value"
                        } else if !x.frame.close(y.frame) {
                            "screenRect"
                        } else {
                            "identity"
                        }
                    });
                return Err(err(
                    "stale_element",
                    format!("element {id} changed ({key}); read state before acting"),
                )
                .reason("Element … changed (…). Read state before acting.")
                .changed(key));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod more_tests {
    use super::*;
    #[test]
    fn edited_text_area_survives_capped_reads_and_numbered_actions() {
        let _pool = Pool::new();
        let walk = |value: &str| {
            let mut rows = (0..636)
                .map(|i| Entry {
                    e: s(&format!("button {i}")),
                    id: -1,
                    role: "AXButton".into(),
                    kind: "button",
                    content: format!("button {i}"),
                    selection: None,
                    value: None,
                    ..checks::fixture_editor()
                })
                .collect::<Vec<_>>();
            rows.push(Entry {
                id: -1,
                content: format!("textarea value={value}"),
                value: Some(value.into()),
                selection: Some(Range(value.encode_utf16().count() as isize, 0)),
                ..checks::fixture_editor()
            });
            if !value.is_empty() {
                rows[636].frame.h = 120.;
                rows.push(Entry {
                    e: s("child"),
                    parent: 636,
                    id: -1,
                    ..checks::fixture_editor()
                });
            }
            View {
                rows,
                ..Default::default()
            }
        };
        let mut next = 0;
        let mut first = walk("");
        first.number(&View::default(), &mut next, true);
        let editor = first.get(636).unwrap();
        let edited = input::replace("", editor.selection.unwrap(), "hello").unwrap();
        let mut settled = walk(&edited);
        settled.number(&first, &mut next, false);
        assert_eq!(settled.omitted, 238);
        assert!(!settled.render(None).contains("textarea"));
        assert!(settled.listing(None).get(636).is_err());
        let reader = settled.listing(Some(&first));
        assert_eq!(reader.get(636).unwrap().value.as_deref(), Some("hello"));
        assert!(reader.get(637).is_err());
        let mut current = walk(&edited);
        current.number(&settled, &mut next, true);
        assert_eq!(current.get(636).unwrap().generation, editor.generation);
        assert_eq!(current.get(637).unwrap().parent, 636);
        assert_eq!(next, 638);
        for words in [
            &["type", "636", "!"][..],
            &["scroll", "636", "down"],
            &["click", "636"],
        ] {
            let request = Request::parse(words.iter().map(|w| w.to_string()).collect()).unwrap();
            current.validate(&reader, &request).unwrap();
            // A token from before the edit must still fail.
            assert_eq!(
                current.validate(&first, &request).unwrap_err().code,
                "stale_element"
            );
        }
    }
    #[test]
    fn short_native_outlines_do_not_materialize_hidden_cells() {
        assert!(use_visible_rows("AXOutline", 20, false, false));
        assert!(!use_visible_rows("AXOutline", 20, true, false));
        assert!(!use_visible_rows("AXOutline", 20, false, true));
        assert!(!use_visible_rows("AXTable", 20, false, false));
        assert!(!use_visible_rows("AXGroup", 100, false, false));
        for role in ["AXOutline", "AXList", "AXTable"] {
            assert!(use_visible_rows(role, 81, false, true));
            assert!(!use_visible_rows(role, 81, true, false));
        }
    }
    #[test]
    fn both_secure_field_forms_are_excluded_from_page_and_search() {
        assert!(secure_field("AXSecureTextField", ""));
        assert!(secure_field("AXTextField", "AXSecureTextField"));
        assert!(!secure_field("AXTextField", "AXSearchField"));
    }
    #[test]
    fn read_limits_include_omissions_and_pagination() {
        let mut v = View::default();
        assert!(v.limits(false, false, 0).is_empty());
        v.omitted = 225;
        assert_eq!(
            v.limits(false, false, v.listing_omitted(true)),
            ["elements_omitted"]
        );
        v.partial = true;
        v.cut = true;
        assert_eq!(
            v.limits(false, true, 0),
            ["cut_short", "partial_coverage", "text_truncated"]
        );
    }
    #[test]
    fn text_pages() {
        let mut v = View::default();
        v.text.push("가".repeat(19999) + "😀끝");
        assert!(v
            .page(None, 0)
            .ends_with("😀\n… [cut at character 20000; continue with glue text --from 20000]"));
        assert_eq!(v.page(None, 20000), "끝");
        assert_eq!(
            v.page(None, usize::MAX),
            format!("no readable text after character {}", usize::MAX)
        );
        assert_eq!(
            v.page(None, 20001),
            "no readable text after character 20001"
        );
        v.search_lines = vec!["A", "B", "C", "D", "E", "F", "G", "H", "A"]
            .into_iter()
            .map(String::from)
            .collect();
        assert_eq!(v.page(Some(&"a".into()), 0), "…\nA\nB\nC\n…\nG\nH\nA");
    }
}

#[cfg(test)]
mod cache_tests {
    use super::*;
    #[test]
    fn property_refresh_and_unsafe_updates() {
        let _pool = Pool::new();
        let field = s("field");
        let mut cache = ReadCache::default();
        let old = View::default();
        cache.nodes.insert(field.clone(), vec![]);
        cache.last = Some(Instant::now());
        let plan = |key: &str| cache.plan(&old, &[(field.clone(), key.into())], false, false);
        assert!(plan("AXValueChanged").unwrap().contains(&field));
        assert!(plan("AXUIElementDestroyed").is_none());
        assert!(plan("AXWindowMoved").is_none());
        assert!(cache
            .plan(&old, &[(s("other"), "AXValueChanged".into())], false, false)
            .is_none());
        cache.clear();
        assert!(cache
            .plan(&old, &[(field, "AXValueChanged".into())], false, false)
            .is_none())
    }
}

// Inspect the dialog's own subtree. Terms links in the page footer are common.
fn agreement<'a>(lines: impl Iterator<Item = &'a str>) -> bool {
    let mut text = String::new();
    for line in lines {
        text.push_str(line);
        text.push(' ');
    }
    let text = text.to_lowercase();
    [
        "terms of use",
        "terms of service",
        "user agreement",
        "license agreement",
        "이용약관",
        "이용 약관",
    ]
    .iter()
    .any(|x| text.contains(x))
        && (text.contains("by continuing")
            || text.contains("동의")
            || text
                .split(|c: char| !c.is_alphabetic())
                .any(|w| matches!(w, "agree" | "accept" | "agreeing" | "accepting")))
}
impl View {
    pub(super) fn agreement_dialog(&self) -> bool {
        self.rows.iter().enumerate().any(|(i, r)| {
            r.modal()
                && agreement(
                    std::iter::once(r.label.as_str()).chain(
                        self.rows[i + 1..]
                            .iter()
                            .take_while(|child| child.depth > r.depth)
                            .filter(|e| {
                                !e.secure
                                    && matches!(
                                        e.kind,
                                        "text" | "link" | "button" | "heading" | "checkbox"
                                    )
                            })
                            .map(|e| e.label.as_str()),
                    ),
                )
        })
    }
}
#[cfg(test)]
mod agreement_tests {
    use super::*;
    #[test]
    fn agreement_requires_terms_and_assent() {
        assert!(agreement(
            [
                "By continuing, you agree to the",
                "Terms of Use",
                "Continue"
            ]
            .into_iter()
        ));
        assert!(agreement(["서비스 이용약관", "동의"].into_iter()));
        assert!(!agreement(["Terms of service", "Close"].into_iter()));
        assert!(!agreement(["Continue", "Accept changes"].into_iter()));
        assert!(!agreement(["User agreement", "Close"].into_iter()));
    }
}
