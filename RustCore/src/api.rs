//! Rust host API and the v1 JSON boundary. The host grants actions after each bind.
use super::*;
use std::os::unix::fs::OpenOptionsExt;
pub struct GlueContext {
    pub app: String,
    pub title: String,
    pub text: String,
    pub screenshot: Option<Vec<u8>>,
    pub note: Option<String>,
    pub whole_screen: bool,
    pub truncated: bool,
}
impl GlueContext {
    pub const CHARACTER_LIMIT: usize = 20000;
    fn take(v: V) -> Self {
        let screenshot = v["path"].as_str().and_then(|path| {
            let result = std::fs::read(path).ok();
            let _ = std::fs::remove_file(path);
            result
        });
        let text = v["text"].as_str().unwrap_or_default().to_owned();
        Self {
            app: v["app"].as_str().unwrap_or_default().into(),
            title: v["title"].as_str().unwrap_or_default().into(),
            truncated: text.contains("\n… [cut at character  ") || text.ends_with("\n…"),
            text,
            screenshot,
            note: v["note"].as_str().map(str::to_owned),
            whole_screen: v["wholeScreen"] == true,
        }
    }
    pub fn screen(frame: Rect, dir: &Path, max: usize) -> R<Self> {
        panel::screen_context(frame, dir, max).map(Self::take)
    }
}
pub struct GlueSession {
    pub id: String,
    pub host_name: String,
    pub actor_name: String,
    pub max_dimension: usize,
    dir: PathBuf,
    core: Option<Core>,
    listener: Option<host::Callback>,
    enabled: bool,
    foreground: bool,
}
#[track_caller]
fn failure(id: &str, code: &'static str, text: &'static str) -> V {
    host::failure(id, err(code, text))
}
pub(crate) fn iso() -> String {
    let _pool = Pool::new();
    unsafe {
        let f = msg!(class("NSISO8601DateFormatter"), "new", P);
        let v = Obj::borrow(msg!(f,"stringFromDate:",P,P=>msg!(class("NSDate"),"date",P)))
            .and_then(|x| x.string())
            .unwrap_or_default();
        msg!(f, "release", ());
        v
    }
}
impl GlueSession {
    pub fn new(dir: PathBuf) -> Self {
        let _p = Pool::new();
        Self {
            id: uuid(),
            host_name: "host".into(),
            actor_name: "Host".into(),
            max_dimension: 1600,
            dir,
            core: None,
            listener: None,
            enabled: false,
            foreground: false,
        }
    }
    pub fn is_attached(&self) -> bool {
        self.core.as_ref().is_some_and(|c| !c.closed())
    }
    pub fn actions_enabled(&self) -> bool {
        self.enabled && self.core.as_ref().is_none_or(|c| !c.closed())
    }
    pub fn enable(&mut self, v: bool) {
        self.enabled = v;
        if let Some(c) = &self.core {
            c.enable(v)
        }
    }
    pub fn allow_foreground(&mut self, v: bool) {
        self.foreground = v;
        if let Some(c) = &self.core {
            c.allow_foreground(v)
        }
    }
    pub fn listen(&mut self, f: Option<host::Callback>) {
        self.listener = f;
        if let Some(c) = &self.core {
            c.listen(f)
        }
    }
    fn emit(&self, what: &str) {
        if let Some(cb) = self.listener {
            let body = std::ffi::CString::new(json!({"event":what}).to_string()).unwrap();
            cb(body.as_ptr())
        }
    }
    pub fn attach(&mut self, pid: i32, number: u32) -> R<()> {
        if pid == std::process::id() as i32 || number == 0 {
            return Err(stale());
        }
        let c = Core::attach(pid, number, self.dir.clone())?;
        self.detach();
        c.listen(self.listener);
        c.allow_foreground(self.foreground);
        self.core = Some(c);
        self.emit("moved");
        Ok(())
    }
    pub fn detach(&mut self) {
        self.enabled = false;
        if let Some(c) = self.core.take() {
            let closed = c.closed();
            c.enable(false);
            drop(c);
            if !closed {
                self.emit("detached")
            }
        }
    }
    pub fn stop(&self) {
        if let Some(c) = &self.core {
            c.stop_and_wait()
        }
    }
    pub fn inspect(&self) -> Option<V> {
        let c = self.core.as_ref()?;
        let v = c.handle(json!({"id":uuid(),"protocol":1,"op":"inspect"}));
        (v["ok"] == true).then_some(v)
    }
    pub fn context(&self) -> Option<GlueContext> {
        let c = self.core.as_ref()?;
        let v = c.handle(
            json!({"id":uuid(),"protocol":1,"op":"context","text":true,"max":self.max_dimension}),
        );
        (v["ok"] == true).then(|| GlueContext::take(v))
    }
    pub fn perform(&self, args: Vec<String>, actor: Option<&str>) -> V {
        self.dispatch(json!({"protocol":1,"id":uuid(),"args":args}), actor, false)
    }
    pub fn handle(&self, body: &[u8], actor: Option<&str>) -> Vec<u8> {
        let v = serde_json::from_slice(body).unwrap_or(V::Null);
        self.dispatch(v, actor, true).to_string().into_bytes()
    }
    pub fn handle_value(&self, body: V, actor: Option<&str>) -> V {
        self.dispatch(body, actor, true)
    }
    fn dispatch(&self, body: V, actor: Option<&str>, wire: bool) -> V {
        let _pool = Pool::new();
        let start = Instant::now();
        let id = body["id"].as_str().unwrap_or_default();
        let actor = actor.unwrap_or(&self.actor_name);
        let args = body.get("args").cloned().unwrap_or_else(|| json!([]));
        let parsed = serde_json::from_value::<Vec<String>>(args);
        let stop = body["stop"] == true;
        let words = parsed.as_deref().unwrap_or_default();
        let first = words.first().map(String::as_str).unwrap_or_default();
        let known = capabilities()["commands"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["name"] == first)
            || first == "help"
            || HOST_COMMANDS.contains(&first);
        let cmd = if stop {
            "stop"
        } else if known {
            first
        } else {
            "invalid"
        };
        let request_id = uuid();
        let run = || -> V {
            if !body["id"].is_string()
                || body["protocol"].as_i64().is_none()
                || parsed.is_err()
                || (!body["stop"].is_null() && !body["stop"].is_boolean())
            {
                return failure(
                    id,
                    "invalid_request",
                    "the request is not a glue protocol request",
                );
            }
            if body["protocol"] != 1 {
                return failure(id, "unsupported_protocol", "this glue answers 1...1");
            }
            if stop {
                if !words.is_empty() {
                    return failure(id, "invalid_request", "a stop request carries no args");
                }
                return match &self.core {
                    Some(c) => c.handle(json!({"id":id,"protocol":1,"stop":true})),
                    None => failure(id, "not_running", "no running request has this id"),
                };
            }
            if words.len() == 1 && matches!(first, "help" | "-h" | "--help") {
                return json!({"id":id,"protocol":1,"ok":true,"text":script::dict("help").unwrap_or_default()});
            }
            if let Err(mut e) = Request::parse(words.to_vec()) {
                if words
                    .iter()
                    .take_while(|x| x.as_str() != "--")
                    .any(|x| matches!(x.as_str(), "--window" | "--app" | "--as"))
                {
                    e.message = "flag has no meaning for a host session".into();
                }
                return host::failure(id, e);
            }
            if !self.is_attached() {
                return failure(id, "no_window", "no window attached");
            }
            let c = self.core.as_ref().unwrap();
            c.handle(json!({"protocol":1,"id":id,"args":words,"reader":actor,"requestID":request_id,"max":self.max_dimension,"host":self.host_name}))
        };
        let answer = run();
        let folder = self.dir.join("host-audit");
        let log = || -> std::io::Result<()> {
            std::fs::create_dir_all(&folder)?;
            let file = folder.join("session.jsonl");
            let mut f = std::fs::OpenOptions::new()
                .append(true)
                .create(true)
                .mode(0o600)
                .open(file)?;
            let reply = if answer["ok"] == true {
                "ok"
            } else {
                answer["code"].as_str().unwrap_or("failed")
            };
            let meta = Request::parse(words.to_vec())
                .ok()
                .map(|r| evidence::request(&r))
                .unwrap_or(json!({"args":[],"flags":{}}));
            let mut record = json!({"timestamp":iso(),"requestID":request_id,"wireID":if wire&&!id.is_empty(){Some(id)}else{None},"actor":actor,"host":self.host_name,"machine":std::env::var("HOSTNAME").unwrap_or_else(|_|"localhost".into()),"panelID":self.id,"command":cmd,"args":meta["args"],"flags":meta["flags"],"reply":reply,"replyOriginalLength":answer["text"].as_str().or(answer["error"].as_str()).unwrap_or("").graphemes(true).count(),"delivery":answer["delivery"],"retry":answer["retry"],"code":answer["code"],"durationMS":start.elapsed().as_secs_f64()*1000.,"outcome":if answer["ok"]==true{"ok"}else{"error"}});
            record["engine"] = json!("rust");
            record["diagnostics"] = answer["diagnostics"].clone();
            if !answer["origin"].is_null() {
                record["diagnostics"]["origin"] = answer["origin"].clone();
            }
            writeln!(f, "{record}")
        };
        if let Err(e) = log() {
            eprintln!("host audit failed: {e}")
        }
        answer
    }
}
impl Drop for GlueSession {
    fn drop(&mut self) {
        self.detach()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn new() -> GlueSession {
        GlueSession::new(std::env::temp_dir().join(format!("gc-test-{}", uuid())))
    }
    fn handle(s: &GlueSession, v: V) -> V {
        serde_json::from_slice(&s.handle(v.to_string().as_bytes(), None)).unwrap()
    }
    #[test]
    fn no_target() {
        let mut s = new();
        s.enable(true);
        let r = s.perform(vec!["type".into(), "x".into()], None);
        assert_eq!(r["code"], "no_window");
        s.detach();
        assert!(!s.actions_enabled());
        assert!(s.inspect().is_none())
    }
    #[test]
    fn no_context() {
        assert!(new().context().is_none());
        assert_eq!(GlueContext::CHARACTER_LIMIT, 20000)
    }
    #[test]
    fn independent() {
        let mut a = new();
        let b = new();
        a.enable(true);
        assert_ne!(a.id, b.id);
        assert!(!b.actions_enabled());
        assert_eq!(
            a.perform(vec!["bad".into()], None)["code"],
            "invalid_request"
        );
        b.stop()
    }
    #[test]
    fn version() {
        assert_eq!(
            handle(&new(), json!({"protocol":99,"id":"hi","args":["state"]}))["code"],
            "unsupported_protocol"
        )
    }
    #[test]
    fn help() {
        for k in ["-h", "help", "--help"] {
            let v = handle(&new(), json!({"protocol":1,"id":"h","args":[k]}));
            let t = v["text"].as_str().unwrap();
            assert!(t.contains("glue click") && !t.contains("glue attach"))
        }
    }
    #[test]
    fn detached_actions() {
        for c in [
            "attach", "chat", "windows", "detach", "version", "log", "report", "skill", "save",
        ] {
            assert_eq!(
                handle(&new(), json!({"protocol":1,"id":"h","args":[c]}))["code"],
                "unsupported_command"
            )
        }
    }
    #[test]
    fn malformed() {
        let s = new();
        let v: V = serde_json::from_slice(&s.handle(b"?", None)).unwrap();
        assert_eq!(v["code"], "invalid_request");
        let v = handle(&s, json!({"id":"x","args":7}));
        assert_eq!(v["id"], "x");
        assert_eq!(v["code"], "invalid_request")
    }
    #[test]
    fn stop() {
        let s = new();
        for (args, code) in [
            (json!([]), "not_running"),
            (json!(["state"]), "invalid_request"),
        ] {
            assert_eq!(
                handle(&s, json!({"protocol":1,"id":"h","stop":true,"args":args}))["code"],
                code
            )
        }
    }
    #[test]
    fn bad_flags() {
        for a in [
            json!(["state", "--window", "n"]),
            json!(["--as", "A", "state"]),
        ] {
            assert!(
                handle(&new(), json!({"protocol":1,"id":"f","args":a}))["error"]
                    .as_str()
                    .unwrap()
                    .contains("no meaning")
            )
        }
    }
    #[test]
    fn log_privacy() {
        let s = new();
        s.handle_value(
            json!({"id":"example","protocol":1,"args":["type","test-not-to-be-logged"]}),
            Some("local"),
        );
        let text = std::fs::read_to_string(s.dir.join("host-audit/session.jsonl")).unwrap();
        assert!(!text.contains("test-not-to-be-logged"));
        let v: V = serde_json::from_str(&text).unwrap();
        assert_eq!(v["actor"], "local");
        assert_eq!(v["wireID"], "example")
    }
}
