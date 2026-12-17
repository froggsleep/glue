use super::*;
use std::rc::Rc;
thread_local! {static SENT:std::cell::Cell<u64>=const{std::cell::Cell::new(0)};}
pub fn sending() {
    SENT.set(SENT.get() + 1);
    mark("input_sent")
}
fn delivery(sent: bool, ok: bool) -> &'static str {
    if !sent {
        "not_delivered"
    } else if ok {
        "delivered_verified"
    } else {
        "delivered_unverified"
    }
}
fn retry(sent: bool) -> &'static str {
    if sent {
        "unsafe"
    } else {
        "safe"
    }
}
pub struct Action {
    pub note: String,
    pub confirmed: bool,
    pub expected: Option<(Obj, String)>,
    pub effect: Option<effect::Effect>,
}
impl Action {
    pub fn new(n: impl Into<String>, confirmed: bool) -> Self {
        Self {
            note: n.into(),
            confirmed,
            expected: None,
            effect: None,
        }
    }
    #[track_caller]
    pub(super) fn check(&self, v: &View) -> R<bool> {
        if let Some((e, x)) = &self.expected {
            if let Some(o) = v
                .rows
                .iter()
                .find(|r| &r.e == e)
                .and_then(|r| r.value.as_ref())
            {
                if o != x {
                    return Err(err(
                        "text_mismatch",
                        "the original field does not contain the expected text",
                    ));
                }
                return Ok(true);
            }
            return Ok(false);
        }
        if let Some(effect) = &self.effect {
            effect.verify(v)?;
            return Ok(true);
        }
        Ok(self.confirmed)
    }
}
// A focused sheet is part of the attached window only when both sides
// confirm the relationship. Some windows expose it through AXChildren alone.
#[derive(PartialEq)]
enum Focus {
    Window,
    Sheet(Obj),
    Other(Option<Obj>),
}
impl Focus {
    fn read(t: &Target, pid: i32) -> Self {
        if pid != t.pid || t.win.yes("AXMinimized") {
            return Self::Other(None);
        }
        let focused = t.root.get("AXFocusedWindow").and_then(Obj::elem);
        match focused {
            Some(e) if e == t.win => Self::Window,
            Some(e)
                if e.pid() == pid
                    && e.text("AXRole").as_deref() == Some("AXSheet")
                    && e.get("AXParent").as_ref() == Some(&t.win)
                    && (t.win.children("AXSheets").contains(&e)
                        || t.win.children("AXChildren").contains(&e)) =>
            {
                Self::Sheet(e)
            }
            other => Self::Other(other),
        }
    }
    fn permits(&self, current: &Self, after_input: bool) -> bool {
        self == current
            || after_input
                && matches!(
                    (self, current),
                    (Self::Window, Self::Sheet(_)) | (Self::Sheet(_), Self::Window)
                )
    }
}
pub struct Session {
    // Embedded sessions return step results to the host's redacting audit writer.
    pub embedded: bool,
    action_notes: Vec<String>,
    step_receipts: Vec<V>,
    pub events: host::Events,
    actor: String,
    last_agent: Option<Instant>,
    last_wire: Option<String>,
    clock: Option<evidence::InputClock>,
    host_name: String,
    request_id: String,
    request_meta: V,
    last_action: Option<V>,
    shot_epoch: u64,
    max_size: usize,
    readers: HashMap<String, Rc<View>>,
    edits: HashMap<(Obj, String), (Instant, usize, &'static str, Option<String>, Option<u128>)>,
    last_idle: u64,
    pub t: Target,
    pub obs: Observer,
    pub stop: Arc<AtomicBool>,
    pub owner: String,
    pub dir: PathBuf,
    pub view: Rc<View>,
    pub origin: Rc<View>,
    pub picture_window: Option<Rect>,
    pub picture: Option<(PathBuf, Rect, f64)>,
    pub pointer: bool,
    pub history: VecDeque<(String, Rc<View>)>,
    pub last: Option<Instant>,
    pub epoch: u64,
    pub next: i64,
    pub revision: u64,
    pub counts: [usize; 3],
    pub destination: std::cell::RefCell<Option<Obj>>,
    pub tabs: browser::Tabs,
    pub popup: std::cell::RefCell<Option<popup::Retained>>,
    pub start_pid: i32,
    pub document_at_attach: Option<String>,
    web: web::Lease,
    cache: ReadCache,
    refresh: Vec<Obj>,
    start_focus: Focus,
}
impl Session {
    pub fn new(pid: i32, id: u32, dir: PathBuf, stop: Arc<AtomicBool>) -> R<Self> {
        let t = Target::bind(pid, id)?;
        let obs = Observer::new(pid, &t.root, &t.win);
        let web = web::Lease::new(&t);
        Ok(Self {
            embedded: false,
            action_notes: vec![],
            step_receipts: vec![],
            destination: Default::default(),
            tabs: Default::default(),
            popup: Default::default(),
            start_pid: 0,
            document_at_attach: t.win.text("AXDocument"),
            t,
            obs,
            stop,
            events: host::Events::default(),
            actor: "Host".into(),
            last_agent: None,
            last_wire: None,
            clock: evidence::InputClock::new(pid),
            host_name: "glue".into(),
            request_id: String::new(),
            request_meta: V::Null,
            last_action: None,
            shot_epoch: 0,
            max_size: 1600,
            readers: HashMap::new(),
            edits: HashMap::new(),
            last_idle: 0,
            owner: uuid(),
            dir,
            view: Rc::default(),
            origin: Rc::default(),
            picture: None,
            picture_window: None,
            pointer: false,
            history: VecDeque::new(),
            last: None,
            epoch: 0,
            next: 0,
            revision: 0,
            counts: [0; 3],
            web,
            cache: ReadCache::default(),
            refresh: vec![],
            start_focus: Focus::Other(None),
        })
    }
    pub fn idle(&mut self) {
        if self.embedded {
            return;
        }
        let n = self.obs.changes().0;
        if n != self.last_idle {
            let pending = self.obs.pending();
            let delta = n.saturating_sub(self.last_idle) as usize;
            self.last_idle = n;
            for (e, note) in pending.into_iter().rev().take(delta) {
                let name = match note.as_str() {
                    "AXWindowMoved" | "AXWindowResized" => "moved",
                    "AXFocusedUIElementChanged" => "focusChanged",
                    "AXWindowMiniaturized" => "hidden",
                    "AXWindowDeminiaturized" => "shown",
                    "AXTitleChanged" => "title",
                    "AXValueChanged" => "value",
                    "AXSelectedChildrenChanged" => "selection",
                    _ => continue,
                };
                if matches!(name, "value" | "selection" | "title") {
                    let Some(proof) = evidence::source(
                        Instant::now(),
                        self.last_agent,
                        self.clock.as_ref().and_then(|c| c.last()),
                        self.clock.as_ref().is_some_and(|c| c.observed()),
                    ) else {
                        continue;
                    };
                    if !e.in_window(&self.t.win) {
                        continue;
                    }
                    let entry = self.edits.entry((e, name.to_owned())).or_insert((
                        Instant::now(),
                        0,
                        proof,
                        self.last_wire.clone(),
                        self.last_agent.map(|t| t.elapsed().as_millis()),
                    ));
                    entry.0 = Instant::now();
                    entry.1 += 1;
                } else {
                    self.events.send(&json!({"event":name}))
                }
            }
        }
        let events = &self.events;
        self.edits.retain(|(e, kind), (at, n,proof,after,delay)| {
            if at.elapsed() < ms(1500) {
                return true;
            }
            let v=json!({"event":"edit","command":"human","actor":"human","kind":kind,"role":e.text("AXRole"),"count":n,"evidence":proof,"afterWireID":after,"afterMS":delay,"targetPID":self.t.pid,"panelID":self.owner,"host":self.host_name,"timestamp":api::iso(),"requestID":uuid()});
            events.send(&v);
            if let Err(error)=append_log(&self.dir,&v){eprintln!("edit audit failed: {error:?}")}
            false
        });
    }
    #[track_caller]
    pub fn check(&self) -> R<()> {
        if self.stop.load(Ordering::Acquire) {
            return Err(err("stopped", "stopped"));
        }
        self.t.valid()
    }
    fn covered(&self) -> bool {
        if self.t.browser.is_none() || self.t.front() {
            return false;
        }
        self.t
            .frame()
            .map_or(true, |f| !ax::any_visible(self.t.pid, self.t.id, f))
    }
    pub(super) fn started_front(&self) -> bool {
        self.start_focus == Focus::Window
    }
    pub(super) fn anchor_focus(&mut self, pid: i32) {
        self.start_pid = pid;
        self.start_focus = Focus::read(&self.t, pid);
    }
    #[track_caller]
    pub fn guard(&self) -> R<()> {
        self.check_focus(false)
    }
    // Only the readback of delivered input may cross a sheet boundary.
    // The next step always runs the strict guard against the original focus.
    #[track_caller]
    fn guard_result(&self) -> R<()> {
        self.check_focus(SENT.get() > 0)
    }
    #[track_caller]
    fn check_focus(&self, after_input: bool) -> R<()> {
        self.check()?;
        if self.start_pid <= 0
            || relay::front() != self.start_pid
            || !self
                .start_focus
                .permits(&Focus::read(&self.t, self.start_pid), after_input)
        {
            return Err(err("foreground_changed", "focus changed during action"));
        }
        Ok(())
    }
    #[track_caller]
    pub fn pause(&self, d: Duration) -> R<()> {
        let start = Instant::now();
        loop {
            let left = d.saturating_sub(start.elapsed());
            if left.is_zero() {
                return Ok(());
            }
            if self.stop.load(Ordering::Acquire) {
                return Err(err("stopped", "stopped"));
            }
            pump(left.min(ms(10)))
        }
    }
    // A change is a cue to read, never permission to replay an input.
    fn observe_step(&mut self, prior: u64, next: i64) -> R<bool> {
        let start = Instant::now();
        let old = self.view.clone();
        let Ok(button) = old.get(next) else {
            return Ok(false);
        };
        if button.kind != "button" || old.partial || old.cut || old.web {
            return Ok(false);
        }
        while start.elapsed() < ms(120) {
            self.pause(ms(8))?;
            self.guard()?;
            if self.obs.changes().0 == prior {
                continue;
            }
            self.read(true, false, false)?;
            let now = self.view.clone();
            if now.same(&old)
                || now.rows.len() != old.rows.len()
                || now.partial
                || now.cut
                || now.rows.iter().any(|r| r.modal() || r.kind == "menu")
                || !now.get(next).is_ok_and(|r| button.matches(r))
            {
                return Ok(false);
            }
            // Keep only the newest observation; require a second stable sample.
            self.pause(ms(36))?;
            self.guard()?;
            self.read(true, false, false)?;
            pump(Duration::ZERO);
            return Ok(self.view.same(&now)
                && self.obs.changes().0 == self.epoch
                && !self.view.cut
                && !self.view.partial
                && self
                    .view
                    .rows
                    .iter()
                    .zip(&now.rows)
                    .all(|(a, b)| a.matches(b)));
        }
        Ok(false)
    }
    pub(super) fn quiet(&self, cap: u64) -> R<()> {
        self.quiet_after(Instant::now(), cap)
    }
    fn quiet_after(&self, start: Instant, cap: u64) -> R<()> {
        loop {
            let since = self.obs.changes().1.unwrap_or(start).max(start);
            if start.elapsed() >= ms(cap) || start.elapsed() >= ms(60) && since.elapsed() >= ms(120)
            {
                return Ok(());
            }
            self.pause(ms(10))?
        }
    }
    pub fn prepare_web(&mut self) {
        self.web.prepare(&self.t, &self.stop)
    }
    pub fn read(&mut self, force: bool, full: bool, off: bool) -> R<()> {
        self.check()?;
        let began = Instant::now();
        mark("read_begin");
        pump(Duration::ZERO);
        let epoch = self.obs.changes().0;
        if self.obs.active()
            && !force
            && self.view.off == off
            && (!full || self.view.omitted == 0)
            && self.last.is_some_and(|v| v.elapsed() < ms(2000))
            && self.epoch == epoch
        {
            self.counts[2] += 1;
            diagnostics::elapsed("readMS", began);
            mark("read_finished");
            return Ok(());
        }
        self.web.prepare(&self.t, &self.stop);
        self.check()?;
        let epoch = self.obs.changes().0;
        let mut dirty = self.obs.dirty();
        if self.last.is_none() || epoch.saturating_sub(self.epoch) != dirty.len() as u64 {
            self.cache.clear()
        }
        if self.obs.active() {
            dirty.extend(self.refresh.drain(..).map(|e| (e, "AXValueChanged".into())))
        } else {
            self.refresh.clear()
        }
        self.revision += 1;
        let mut view = collect(
            &self.t,
            &self.view,
            &mut self.next,
            format!("{}:{}", self.owner, self.revision),
            full,
            off,
            &self.stop,
            &mut self.cache,
            &dirty,
        )?;
        for (r, d) in &mut view.lost {
            *d |= dirty
                .iter()
                .any(|(e, n)| e == &r.e && n == "AXUIElementDestroyed")
        }
        self.check()?;
        self.epoch = epoch;
        self.last = Some(Instant::now());
        self.counts[usize::from(self.cache.incremental)] += 1;
        self.view = Rc::new(view);
        diagnostics::elapsed("readMS", began);
        mark("read_finished");
        Ok(())
    }
    fn settled(&mut self, action: &Action, new_tab: bool) -> R<()> {
        mark("settle_begin");
        let changes = self.obs.changes().0;
        let available = self.obs.active();
        if available {
            self.quiet(1500)?
        } else {
            self.pause(ms(300))?
        }
        mark("quiet_finished");
        self.guard_result()?;
        self.read(true, false, false)?;
        let web = self.t.browser == Some("chromium");
        let same = self.obs.changes().0 == changes;
        if !available
            || new_tab
            || same
            || !web
                && (!action.check(&self.view).unwrap_or(false)
                    || self.view.rows.iter().any(|e| e.kind == "menu"))
        {
            let start = Instant::now();
            while start.elapsed() < ms(1500) {
                let before = self.view.clone();
                mark("confirm_sleep_begin");
                self.pause(ms(if web && available { 150 } else { 300 }))?;
                mark("confirm_sleep_finished");
                self.guard_result()?;
                self.read(true, false, false)?;
                if self.view.same(&before) && (!new_tab || self.view.rows == before.rows) {
                    break;
                }
            }
        }
        mark("settle_finished");
        Ok(())
    }
    fn remember(&mut self, reader: &str) {
        let view = if self.view.omitted > 0 {
            Rc::new(self.view.listing(self.readers.get(reader).map(Rc::as_ref)))
        } else {
            self.view.clone()
        };
        self.remember_part(reader, view)
    }
    fn remember_part(&mut self, reader: &str, view: Rc<View>) {
        if self.readers.len() >= 32 && !self.readers.contains_key(reader) {
            self.readers.clear()
        }
        self.readers.insert(reader.to_owned(), view.clone());
        self.history
            .retain(|(k, v)| k != reader || v.token != view.token);
        self.history.push_back((reader.into(), view));
        if self.history.len() > 32 {
            self.history.pop_front();
        }
    }
    pub fn shot(&mut self, max: usize) -> R<String> {
        self.check()?;
        let window = self.t.frame()?;
        let x = capture::capture(Some(&self.t), Rect::default(), &self.dir, max)?;
        self.check()?;
        let path = x.0.to_string_lossy().into_owned();
        self.shot_epoch = self.obs.changes().0;
        if !self.t.frame()?.close(window) {
            return Err(stale());
        }
        self.picture_window = Some(window);
        self.picture = Some(x);
        Ok(path)
    }
    pub fn log(
        &self,
        id: &str,
        command: &str,
        i: Option<usize>,
        ok: bool,
        proof: &str,
        sent: bool,
        elapsed: Duration,
        receipt: &V,
    ) -> R<()> {
        if self.embedded {
            return Ok(());
        }
        let mut v = json!({"timestamp":api::iso(),"requestID":self.request_id,"wireID":id,"stepIndex":i,"command":command,"args":self.request_meta["args"],"flags":self.request_meta["flags"],"outcome":if ok{"ok"}else{"error"},"retry":retry(sent),"delivery":proof,"host":self.host_name,"actor":self.actor,"panelID":self.owner,"pid":self.t.pid,"targetPID":self.t.pid,"appName":self.t.name,"bundleID":self.t.bundle,"elapsedMs":elapsed.as_secs_f64()*1000.,"durationMS":elapsed.as_secs_f64()*1000.,"time":std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs_f64()});
        v["diagnostics"] = receipt["diagnostics"].clone();
        v["code"] = receipt["code"].clone();
        v["engine"] = json!("rust");
        v["reply"] = json!("");
        v["replyOriginalLength"] = json!(0);
        append_log(&self.dir, &v)
    }
    fn wait_selection_layout(&self) -> R<()> {
        let Some(field) = self.destination.borrow().clone() else {
            return Ok(());
        };
        let selection = field.selected();
        let mut frame = field.frame();
        for _ in 0..12 {
            self.pause(ms(25))?;
            self.guard()?;
            if !field.in_window(&self.t.win) || field.selected() != selection {
                return Err(stale());
            }
            let now = field.frame();
            if now == frame {
                return Ok(());
            }
            frame = now;
        }
        Err(err("stale_element", "the selected field is still moving"))
    }
    fn observation(&self, r: &Request, reader: &str) -> R<Option<Rc<View>>> {
        Ok(if let Some(token) = &r.token {
            Some(
                self.history
                    .iter()
                    .rev()
                    .find(|(k, v)| k == reader && &v.token == token)
                    .ok_or_else(|| stale())?
                    .1
                    .clone(),
            )
        } else {
            self.readers.get(reader).cloned()
        })
    }
    fn preflight(&mut self, r: &Request, reader: &str) -> R<()> {
        mark("preflight_begin");
        let old = self.observation(r, reader)?;
        let n = match r.name.as_str() {
            "click" | "set" | "press" | "select" | "hover" | "scroll" => 1,
            "drag" => 2,
            "type" if r.args.len() == 2 => 1,
            _ => 0,
        };
        let ids = r
            .args
            .iter()
            .take(n)
            .filter_map(|w| w.parse::<i64>().ok())
            .collect::<Vec<_>>();
        if let Some(entry) = ids.first().and_then(|id| self.view.get(*id).ok()) {
            diagnostics::control(&self.view, entry);
        }
        self.refresh.clear();
        if !ids.is_empty() {
            let b = old.as_ref().ok_or_else(|| stale())?;
            self.refresh.push(self.t.win.clone());
            for id in &ids {
                self.refresh.push(b.get(*id)?.e.clone())
            }
        }
        let ignores = matches!(
            r.name.as_str(),
            "open" | "close-tab" | "doc" | "js" | "paste" | "wait"
        );
        if matches!(r.name.as_str(), "open" | "close-tab") && self.t.browser.is_some() {
            // Collect the previous page even when its URL was unexpected.
            // Its tab and page still exist and need identities for the next diff.
            self.last = None;
            self.read(true, self.view.omitted == 0, self.view.off)?;
        }
        if !ignores {
            if ids.len() != n || n == 0 {
                self.last = None
            }
            let full = self.view.omitted == 0;
            let off = self.view.off;
            self.read(true, full, off)?;
            if let Some(b) = old {
                let first = self.view.validate(&b, r);
                if first.is_err()
                    && r.token.is_none()
                    && SENT.get() == 0
                    && !ids.is_empty()
                    && ids.len() == n
                {
                    self.last = None;
                    self.read(true, full, off)?;
                    self.view.validate(&b, r)?;
                } else {
                    first?
                }
            }
            let sheets = match &self.start_focus {
                Focus::Sheet(e) => vec![e.clone()],
                _ => self.t.win.children("AXSheets"),
            };
            if !sheets.is_empty() {
                for id in ids {
                    let mut e = self.view.get(id)?.e.clone();
                    for _ in 0..48 {
                        if e == self.t.win || sheets.contains(&e) {
                            break;
                        }
                        e = e
                            .get("AXParent")
                            .and_then(Obj::elem)
                            .ok_or_else(|| stale())?;
                    }
                    if !sheets.contains(&e) {
                        return Err(err("outside_dialog", "element is outside the active sheet"));
                    }
                }
            }
        }
        if self.view.agreement_dialog() && r.name != "wait" {
            return Err(err(
                "consent_required",
                "An agreement is open. Leave the decision to the person.",
            ));
        }
        self.guard()?;
        mark("preflight_finished");
        Ok(())
    }
    pub fn execute(
        &mut self,
        r: &Request,
        reader: &str,
        id: &str,
        enabled: bool,
        panel: bool,
        notes: &mut Vec<String>,
        evidence: &mut Vec<String>,
    ) -> R<String> {
        self.check()?;
        let c = r.name.as_str();
        if r.acts && !enabled {
            return Err(err("hands_off", "actions disabled for this binding"));
        }
        if c == "screenshot" {
            let path = self.shot(self.max_size)?;
            let (_, area, scale) = self.picture.as_ref().ok_or_else(|| stale())?;
            let f = self.t.content(self.t.frame()?);
            let stale = self.covered();
            if r.flag("json") {
                return Ok(json!({"path":path,"pixelsPerPoint":scale,"contentOffset":[f.x-area.x,f.y-area.y],"mayBeStale":stale,"stateToken":self.view.token}).to_string());
            }
            let mapping = geometry::mapping(
                *scale,
                Point {
                    x: f.x - area.x,
                    y: f.y - area.y,
                },
            );
            let note = if stale {
                "\nThe covered page may show an old picture."
            } else {
                ""
            };
            return Ok(format!("{path}\n{mapping}{note}"));
        }
        if !r.acts && c != "wait" {
            if c == "text" {
                // A text query must not replace the reader's element registry with
                // offscreen or hidden nodes.
                if self.view.rows.is_empty() {
                    self.read(false, false, false)?
                }
                self.prepare_web();
                let page = collect(
                    &self.t,
                    &View::default(),
                    &mut 0,
                    String::new(),
                    true,
                    true,
                    &self.stop,
                    &mut ReadCache::default(),
                    &[],
                )?;
                self.check()?;
                let from = r.from.unwrap_or(0);
                let text = page.page(r.args.first(), from);
                if !r.flag("json") {
                    return Ok(text);
                }
                let next = from.saturating_add(20000);
                let more = r.args.first().is_none_or(String::is_empty)
                    && page.text.join("\n").graphemes(true).nth(next).is_some();
                let covered = self.covered();
                let mut limits = page.limits(covered && !page.web, more, 0);
                let complete = limits.is_empty();
                if !complete {
                    diagnostics::incomplete();
                }
                if covered {
                    limits.push("picture_may_be_stale")
                }
                let mut result = json!({"text":text,"stateToken":self.view.token,"complete":complete,"limits":limits,"truncated":more});
                if let Some(q) = r.args.first() {
                    result["query"] = json!(q)
                }
                if more {
                    result["nextFrom"] = json!(next)
                }
                return Ok(result.to_string());
            }
            self.read(false, r.flag("full") || c == "find", c == "find")?;
            let covered = self.covered();
            let capped = c == "state" && !r.flag("full");
            let omitted = self.view.listing_omitted(capped);
            let mut limits = self.view.limits(!self.view.web && covered, false, omitted);
            let complete = limits.is_empty();
            if !complete {
                diagnostics::incomplete();
            }
            if covered {
                limits.push("picture_may_be_stale")
            }
            let as_json = r.flag("json");
            match c {
                "actions" => {
                    let n = r.args[0].parse().map_err(|_| invalid("invalid number"))?;
                    let a = self.view.get(n)?.e.actions();
                    return Ok(if as_json {
                        json!({"element":n,"actions":a,"stateToken":self.view.token}).to_string()
                    } else {
                        a.join("\n")
                    });
                }
                "state" | "find" => {}
                _ => return Err(invalid("read command")),
            }
            let mut ids = None;
            let mut z = if c == "find" {
                let hits = self.view.hits(&r.args[0])?;
                let mut shown = (*self.view).clone();
                shown.rows.retain(|x| hits.contains(&x.id) || x.modal());
                self.remember_part(reader, Rc::new(shown));
                ids = Some(hits);
                self.view.find(&r.args[0])?
            } else {
                let prev = self.readers.get(reader).map(Rc::as_ref);
                let shown = if capped && self.view.rows.len() > LISTING_LIMIT {
                    Rc::new(self.view.listing(None))
                } else {
                    self.view.clone()
                };
                let rendered = shown.render(if r.flag("full") { None } else { prev });
                self.remember_part(reader, shown);
                rendered
            };
            if r.flag("screenshot") {
                let path = self.shot(self.max_size)?;
                z = format!("screenshot: {path}\n{z}")
            }
            if as_json {
                let mut j = self
                    .view
                    .json(self.t.pid, &self.t.name, self.counts, capped);
                j["collection"]["reusedElements"] = json!(self.cache.reused);
                j["complete"] = json!(complete);
                j["limits"] = json!(limits);
                if let Some(ref action) = self.last_action {
                    j["lastAction"] = action.clone()
                }
                if let Some(hits) = ids {
                    j.as_object_mut().unwrap().remove("collection");
                    if let Some(arr) = j["elements"].as_array_mut() {
                        arr.retain(|e| e["id"].as_i64().is_some_and(|n| hits.contains(&n)))
                    }
                    let mut sorted = hits.into_iter().collect::<Vec<_>>();
                    sorted.sort_unstable();
                    j["matches"] = json!(sorted);
                    j["query"] = json!(r.args[0]);
                }
                if let Some((path, f, scale)) = &self.picture {
                    if path.exists() {
                        j["picture"] = json!({"path":path,"screenRect":[f.x,f.y,f.w,f.h],"pixelsPerPoint":scale,"needsRefresh":self.obs.changes().0!=self.shot_epoch,"observedAt":api::iso()})
                    }
                }
                return Ok(j.to_string());
            }
            return Ok(z);
        }
        let mut steps = r.steps()?;
        for (i, step) in steps.iter().enumerate() {
            step.check_control(self.pointer).map_err(|e| {
                if c == "do" {
                    step_error(e, i + 1)
                } else {
                    e
                }
            })?;
        }
        // Resolve the entire plan against what this reader actually saw, before sending
        // any input. Other readers and earlier steps may advance the shared window view.
        let button_origin = if steps.iter().any(|step| step.button_label.is_some()) {
            let view = self.observation(r, reader)?.ok_or_else(|| stale())?;
            for step in &mut steps {
                if let Some(label) = &step.button_label {
                    step.args[0] = view.button_id(label)?.to_string();
                }
            }
            Some(view)
        } else {
            None
        };
        let observe_clicks = self.embedded && c == "do";
        self.anchor_focus(relay::front());
        if self.view.rows.is_empty() {
            self.read(false, false, false)?
        }
        self.origin = self.view.clone();
        let mut before = self.view.clone();
        let mut observations = String::new();
        let mut navigation = None;
        let mut last = None;
        let mut rename = None;
        for (i, mut step) in steps.iter().cloned().enumerate() {
            if panel && matches!(step.name.as_str(), "type" | "set") {
                if let Some(s) = step.args.last_mut() {
                    *s = compose(s)
                }
            }
            let start = Instant::now();
            let step_time = std::time::SystemTime::now();
            if i > 0 {
                diagnostics::reset();
            }
            let mut baseline = None;
            let n = SENT.get();
            let last_step = i + 1 == steps.len();
            let result = (|| -> R<(Action, bool)> {
                // A different button may have acquired the same label without an AX event.
                if step.button_label.is_some() {
                    self.last = None;
                }
                self.preflight(&step, reader)?;
                baseline = Some(self.view.clone());
                if step.name == "key" {
                    if let Some(x) = diagnostics::focused(&self.view) {
                        diagnostics::control(&self.view, x);
                    }
                }
                if let (Some(label), Some(origin)) = (&step.button_label, &button_origin) {
                    self.view.validate(origin, &step)?;
                    if self.view.button_id(label)?.to_string() != step.args[0] {
                        return Err(stale());
                    }
                }
                // A refreshed reader is not a new plan. Keep the identity seen
                // before the batch as well as the most recent preflight.
                if observe_clicks && i > 0 && step.name == "click" && step.args.len() == 1 {
                    if let Ok(id) = step.args[0].parse::<i64>() {
                        let intent = self.origin.get(id)?;
                        let live = self.view.get(id)?;
                        if intent.kind == "button"
                            && (!intent.matches(live)
                                || intent.generation != live.generation
                                || intent.parent != live.parent)
                        {
                            return Err(stale());
                        }
                    }
                }
                let watch = self.watch_page(&step);
                let prior = self.obs.changes().0;
                let a = if let Some(edit) = rename.take() {
                    if step.name == "key" {
                        input::resting()?;
                    }
                    self.confirm_tab(edit)?
                } else if step.name == "go-line" {
                    self.go_line(&step.args[0])?
                } else if step.name == "rename-tab" {
                    let title = if panel {
                        compose(&step.args[1])
                    } else {
                        step.args[1].clone()
                    };
                    self.rename_tab(&step.args[0], &title, &step.args[2])?
                } else if step.name == "focus" {
                    self.focus_action()?
                } else {
                    rename = self.tab_edit(&step, steps.get(i + 1))?;
                    self.action(&step)?
                };
                if a.effect.is_some() {
                    // AX may invalidate the field without invalidating the row or tab.
                    self.last = None;
                }
                navigation = self.follow_page(watch, &a, &step.name)?;
                // A selected range can scroll its editor asynchronously. Refresh the
                // editor and geometry before establishing the next step's baseline.
                if step.name == "select" && self.destination.borrow().is_some() {
                    self.last = None;
                    self.wait_selection_layout()?;
                }
                let note = if let Some(effect) = &a.effect {
                    effect.description().to_owned()
                } else {
                    match step.name.as_str() {
                        "click" => {
                            if let Ok(id) = step.args[0].parse::<i64>() {
                                self.view
                                    .get(id)
                                    .map(|r| format!("Clicked {}", quote(&r.label)))
                                    .unwrap_or("Clicked".into())
                            } else {
                                "Clicked point".into()
                            }
                        }
                        "type" => "Inserted text".into(),
                        "select" => format!("Selected {}", quote(&step.args[1])),
                        _ => step.name.clone(),
                    }
                };
                if self.embedded {
                    self.action_notes.push(note.clone())
                }
                self.events.send(&json!({"event":"action","text":note}));
                self.guard_result()?;
                let settle_start = Instant::now();
                let newtab = step.flag("new-tab");
                if c == "do" {
                    if last_step || newtab {
                        self.settled(&a, newtab)?
                    } else if self.obs.active() {
                        let next = if observe_clicks
                            && self.t.browser.is_none()
                            && step.name == "click"
                            && step.args.len() == 1
                            && a.expected.is_none()
                            && steps[i + 1].name == "click"
                            && steps[i + 1].args.len() == 1
                        {
                            steps[i + 1].args[0].parse::<i64>().ok()
                        } else {
                            None
                        };
                        if let Some(id) = next {
                            let began = Instant::now();
                            let ready = self.observe_step(prior, id)?;
                            mark(if ready { "button_ready" } else { "button_wait" });
                            if !ready {
                                self.quiet_after(began, 400)?;
                            }
                        } else {
                            self.quiet(400)?;
                        }
                        if a.expected.is_some() {
                            self.read(true, false, false)?;
                            a.check(&self.view)?;
                        }
                    } else {
                        let start = Instant::now();
                        let old = self.view.clone();
                        while start.elapsed() < ms(400) {
                            self.pause(ms(30))?;
                            self.read(true, false, false)?;
                            if !old.same(&self.view) {
                                break;
                            }
                        }
                    }
                    if !last_step {
                        self.read(true, false, false)?;
                        self.remember(reader)
                    }
                } else if !matches!(c, "js" | "doc" | "paste") {
                    self.settled(&a, newtab)?
                }
                if !matches!(c, "js" | "doc" | "paste") {
                    diagnostics::elapsed("settleMS", settle_start);
                }
                let verified =
                    a.check(&self.view)? && !matches!(step.name.as_str(), "doc" | "js" | "paste");
                Ok((a, verified))
            })();
            if let Some(b) = baseline {
                diagnostics::observed(&b, &self.view, &result, self.start_pid);
            }
            let proof = delivery(n != SENT.get(), result.as_ref().is_ok_and(|x| x.1));
            evidence.push(proof.into());
            if c == "do" {
                let mut receipt = diagnostics::receipt(self, result.as_ref().err());
                receipt["delivery"] = json!(proof);
                receipt["ok"] = json!(result.is_ok());
                receipt["duration"] = json!(start.elapsed().as_secs_f64());
                receipt["code"] = json!(result.as_ref().err().map(|e| e.code));
                if let Err(error) = &result {
                    receipt["origin"] = json!(error.origin);
                    receipt["reason"] = json!(error.reason);
                }
                if self.embedded {
                    receipt["started"] = json!(step_time
                        .duration_since(std::time::UNIX_EPOCH)
                        .ok()
                        .map(|d| d.as_secs_f64()));
                    self.step_receipts.push(receipt.clone());
                }
                let original = std::mem::replace(&mut self.request_meta, evidence::request(&step));
                if let Err(e) = self.log(
                    id,
                    &step.name,
                    Some(i + 1),
                    result.is_ok(),
                    proof,
                    SENT.get() != n,
                    start.elapsed(),
                    &receipt,
                ) {
                    eprintln!("step audit failed: {e:?}")
                }
                self.request_meta = original;
            }
            let (a, verified) = result.map_err(|mut e| {
                if c == "do" {
                    e.message = format!("step {} ({}) failed: {}", i + 1, step.name, e.message);
                }
                e
            })?;
            if !last_step {
                before = self.view.clone()
            }
            if a.expected.is_some() {
                observations += if verified {
                    "\ntext verified in the original field"
                } else {
                    "\noriginal field unavailable; text unverified"
                }
            }
            notes.push(a.note.clone());
            last = Some(a);
        }
        let last = last.ok_or(invalid("missing step"))?;
        if matches!(c, "js" | "doc" | "paste") {
            self.last = None;
            return Ok(last.note);
        }
        if c == "do" {
            self.last = None;
            self.settled(&Action::new("", false), false)?;
            last.check(&self.view)?;
        }
        self.guard_result()?;
        let diff = self.view.render(Some(&before));
        self.remember(reader);
        let mut z =
            cut(&format!("ok · {}", notes.join("; ")), 400) + &observations + &format!("\n{diff}");
        if let Some(line) = navigation {
            z.push('\n');
            z += &line
        }
        if diff.contains("\nunchanged ·") && matches!(c, "click" | "type") {
            match self.shot(self.max_size) {
                Ok(p) => z += &format!("\nInspect screenshot before retrying: {p}"),
                Err(e) => z += &format!("\nscreenshot unavailable: {}", e.message),
            }
        }
        Ok(z)
    }
    pub fn handle(&mut self, body: &V, enabled: bool) -> V {
        let id = body["id"].as_str().unwrap_or("");
        let mut notes = vec![];
        let mut proof = vec![];
        let start = Instant::now();
        SENT.set(0);
        diagnostics::reset();
        let mut cmd = "invalid".to_string();
        let mut acting = false;
        let based = self.revision;
        self.max_size = body["max"].as_u64().unwrap_or(1600).clamp(1, 16384) as usize;
        self.host_name = body["host"].as_str().unwrap_or("glue").into();
        self.request_id = body["requestID"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(uuid);
        self.request_meta = V::Null;
        let result = (|| -> R<String> {
            if body["protocol"] != 1 {
                return Err(err("unsupported_protocol", "this glue answers 1...1"));
            }
            let args: Vec<String> = serde_json::from_value(body["args"].clone())
                .map_err(|_| invalid("invalid protocol arguments"))?;
            if args.len() == 1 && matches!(args[0].as_str(), "help" | "-h" | "--help") {
                cmd = "help".into();
                return Ok(script::dict("help")?.into());
            }
            let r = Request::parse(args)?;
            self.request_meta = evidence::request(&r);
            cmd = r.name.clone();
            acting = r.acts;
            let reader = r
                .reader
                .as_deref()
                .or(body["reader"].as_str())
                .unwrap_or("Host");
            // A panel submission needs a new control tree even when the application
            // did not post an accessibility notification for a changed label.
            if self.embedded && cmd == "state" && body["fresh"] == true {
                self.last = None;
            }
            self.actor = reader.to_owned();
            self.pointer = body["foreground"].as_bool() == Some(true);
            self.execute(
                &r,
                reader,
                id,
                enabled,
                body["compose"] == true,
                &mut notes,
                &mut proof,
            )
        })();
        if acting {
            self.last_agent = Some(Instant::now());
            self.last_wire = Some(id.into());
            self.last_idle = self.obs.changes().0;
        }
        let sent = SENT.get() > 0;
        let delivery = delivery(
            sent,
            result.is_ok()
                && proof.iter().any(|s| s == "delivered_verified")
                && !proof.iter().any(|s| s == "delivered_unverified"),
        );
        if acting && enabled && !matches!(cmd.as_str(), "doc" | "js" | "paste") {
            let outcome = match &result {
                Ok(_) => "commandReturned",
                Err(error) if error.code == "foreground_changed" => "foregroundChanged",
                Err(_) => "unverifiedAfterError",
            };
            self.last_action = Some(
                json!({"command":cmd,"basedOnRevision":based,"outcome":outcome,"requestedChangeObserved":delivery=="delivered_verified","taskResultVerified":false}),
            )
        }
        let mut receipt = diagnostics::receipt(self, result.as_ref().err());
        diagnostics::reset();
        receipt["code"] = json!(result.as_ref().err().map(|e| e.code));
        if let Err(e) = self.log(
            id,
            &cmd,
            None,
            result.is_ok(),
            delivery,
            sent,
            start.elapsed(),
            &receipt,
        ) {
            eprintln!("action audit failed: {e:?}");
        }
        let mut v = json!({"protocol":1,"id":id,"ok":result.is_ok()});
        if acting {
            v["delivery"] = json!(delivery)
        }
        if acting || result.is_err() {
            v["retry"] = json!(retry(sent))
        }
        let tail = if cmd == "do" && !proof.is_empty() {
            format!(
                "\nsteps · {}",
                proof
                    .iter()
                    .enumerate()
                    .map(|(i, x)| format!("{} {x}", i + 1))
                    .collect::<Vec<_>>()
                    .join(", ")
            )
        } else {
            String::new()
        };
        match result {
            Ok(z) => v["text"] = json!(z + &tail),
            Err(e) => {
                self.last = None;
                self.destination.take();
                v["origin"] = json!(e.origin);
                v["reason"] = json!(e.reason);
                let mut msg = e.message;
                if matches!(
                    e.code,
                    "option_not_found"
                        | "options_unavailable"
                        | "ambiguous_option"
                        | "option_unverified"
                ) {
                    match self.shot(self.max_size) {
                        Ok(path) => msg += &format!("\nscreenshot: {path}"),
                        Err(error) => {
                            msg += &format!("\nscreenshot unavailable: {}", error.message)
                        }
                    }
                }
                v["error"] = json!(msg + &tail);
                v["code"] = json!(e.code)
            }
        }
        v["diagnostics"] = receipt["diagnostics"].take();
        if body["panel"] == true {
            v["windowFrame"] = receipt["windowFrame"].take();
            v["publicText"] = receipt["publicText"].take();
            v["notes"] = json!(notes);
            if self.embedded {
                v["actionNotes"] = json!(std::mem::take(&mut self.action_notes));
                v["steps"] = json!(std::mem::take(&mut self.step_receipts));
            }
        } else if let Some((path, _, _)) = &self.picture {
            if v["text"]
                .as_str()
                .is_some_and(|s| s.contains(path.to_string_lossy().as_ref()))
            {
                if let Ok(b) = std::fs::read(path) {
                    v["files"] = json!([{"path":path,"type":"image/png","base64":script::b64(&b)}])
                }
            }
        }
        v
    }
}
impl Session {
    pub fn menu_active(&self) -> bool {
        self.t.root.get("AXMenuBar").is_some_and(|bar| {
            bar.children("AXChildren")
                .iter()
                .any(|item| item.yes("AXSelected"))
        })
    }
}

fn append_log(folder: &Path, v: &V) -> R<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = folder.join("audit");
    std::fs::create_dir_all(&dir)?;
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .mode(0o600)
        .append(true)
        .open(dir.join("core.jsonl"))?;
    writeln!(f, "{v}")?;
    Ok(())
}

#[cfg(test)]
mod focus_tests {
    use super::*;

    #[test]
    fn sheet_transitions_only_allow_readback() {
        let _pool = Pool::new();
        let window = Focus::Window;
        let sheet = Focus::Sheet(s("attached"));
        for (before, after) in [(&window, &sheet), (&sheet, &window)] {
            assert!(!before.permits(after, false));
            assert!(before.permits(after, true));
            assert!(before.permits(before, false));
        }
    }

    #[test]
    fn a_foreign_window_or_replacement_sheet_still_interrupts_the_action() {
        let _pool = Pool::new();
        let sheet = Focus::Sheet(s("attached"));
        let other = Focus::Other(Some(s("other window")));
        let missing = Focus::Other(None);
        for foreign in [&other, &missing] {
            assert!(!Focus::Window.permits(foreign, true));
            assert!(!sheet.permits(foreign, true));
            assert!(!foreign.permits(&Focus::Window, true));
            assert!(!foreign.permits(&sheet, true));
        }
        assert!(!sheet.permits(&Focus::Sheet(s("replacement")), true));
    }
}
