use super::*;
use std::{
    ffi::{c_char, CStr, CString},
    sync::mpsc::{self, Sender},
};
struct Call {
    body: V,
    reply: Sender<V>,
    enabled: bool,
}
pub type Callback = extern "C" fn(*const c_char);
#[derive(Clone, Default)]
pub struct Events(pub Arc<Mutex<Option<Callback>>>);
impl Events {
    pub fn send(&self, body: &V) {
        let func = *self.0.lock().unwrap();
        if let Some(f) = func {
            if let Ok(c) = CString::new(body.to_string()) {
                f(c.as_ptr())
            }
        }
    }
}
pub struct Core {
    events: Events,
    tx: Option<Sender<Call>>,
    thread: Option<std::thread::JoinHandle<()>>,
    active: Mutex<Option<String>>,
    stop: Arc<AtomicBool>,
    enabled: AtomicBool,
    foreground: AtomicBool,
    cancelled: AtomicBool,
}
pub(super) fn failure(id: &str, e: Error) -> V {
    let mut v = json!({"id":id,"protocol":1,"ok":false,"error":e.message,"code":e.code,"origin":e.origin,"reason":e.reason,"retry":"safe"});
    e.details(&mut v["diagnostics"]);
    v
}
fn serve(s: &mut Session, call: &Call) -> R<V> {
    let b = &call.body;
    let max = b["max"].as_u64().unwrap_or(1600) as usize;
    let t = &s.t;
    match b["op"].as_str() {
        Some("inspect") => {
            let r = t.frame()?;
            Ok(
                json!({"ok":true,"id":t.id,"pid":t.pid,"frame":[r.x,r.y,r.w,r.h],"title":t.title(),"app":t.name,"active":t.front(),"hidden":unsafe{msg!(app(t.pid),"isHidden",bool)}}),
            )
        }
        Some("context") => {
            s.t.valid()?;
            let path = s.shot(max);
            let text = if b["text"] == true {
                s.read(true, true, true)?;
                s.view.page(None, 0)
            } else {
                String::new()
            };
            Ok(
                json!({"ok":true,"app":s.t.name,"title":s.t.title(),"path":path.as_ref().ok(),"note":path.as_ref().err().map(|e|&e.message),"text":text}),
            )
        }
        Some("snapshot") => {
            let mut v = b.clone();
            v["args"] = json!(["state", "--full"]);
            v["panel"] = json!(true);
            Ok(s.handle(&v, false))
        }
        _ => Ok(s.handle(b, call.enabled)),
    }
}
impl Core {
    pub fn attach(pid: i32, id: u32, path: PathBuf) -> R<Self> {
        Self::open(pid, id, path, false)
    }
    fn open(pid: i32, id: u32, path: PathBuf, embedded: bool) -> R<Self> {
        let (tx, rx) = mpsc::channel::<Call>();
        let (ready, ack) = mpsc::channel();
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let events = Events::default();
        let ev = events.clone();
        let thread = std::thread::Builder::new()
            .name("glue-core".into())
            .spawn(move || {
                let _pool = Pool::new();
                let mut s = match Session::new(pid, id, path, flag) {
                    Ok(s) => s,
                    Err(e) => {
                        let _ = ready.send(Err(e));
                        return;
                    }
                };
                s.embedded = embedded;
                s.events = ev;
                let mut tick = Instant::now();
                let _ = ready.send(Ok(()));
                loop {
                    let _pool = Pool::new();
                    pump(Duration::ZERO);
                    match rx.recv_timeout(ms(25)) {
                        Ok(call) => {
                            let v = serve(&mut s, &call).unwrap_or_else(|e| {
                                failure(call.body["id"].as_str().unwrap_or(""), e)
                            });
                            let _ = call.reply.send(v);
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            s.idle();
                            if tick.elapsed() >= ms(1000) {
                                tick = Instant::now();
                                if s.t.valid().is_err() {
                                    s.events.send(&json!({"event":"closed"}));
                                    break;
                                }
                            }
                        }
                        _ => break,
                    }
                }
            })?;
        ack.recv().map_err(|_| stale())??;
        Ok(Self {
            events,
            tx: Some(tx),
            thread: Some(thread),
            active: Mutex::new(None),
            stop,
            enabled: AtomicBool::new(false),
            foreground: AtomicBool::new(false),
            cancelled: AtomicBool::new(false),
        })
    }
    pub fn listen(&self, f: Option<Callback>) {
        *self.events.0.lock().unwrap() = f
    }
    pub fn enable(&self, v: bool) {
        self.enabled.store(v, Ordering::Release);
        if !v {
            self.stop.store(true, Ordering::Release)
        }
    }
    pub fn allow_foreground(&self, v: bool) {
        self.foreground.store(v, Ordering::Release)
    }
    pub fn stop(&self) {
        self.stop.store(true, Ordering::Release)
    }
    pub fn handle(&self, mut b: V) -> V {
        let id = b["id"].as_str().unwrap_or("").to_owned();
        if b["protocol"] != 1 {
            return failure(&id, err("unsupported_protocol", "expected protocol 1"));
        }
        if b["id"].as_str().is_none() || (!b["stop"].is_null() && !b["stop"].is_boolean()) {
            return failure(&id, invalid("malformed request"));
        }
        if b["stop"] == true {
            if !b["args"].is_null() && b["args"] != json!([]) {
                return failure(&id, invalid("stop takes no arguments"));
            }
            let lock = self.active.lock().unwrap();
            if lock.as_deref() != Some(id.as_str()) {
                return failure(&id, err("not_running", "no running request has this id"));
            }
            self.stop();
            drop(lock);
            while self.active.lock().unwrap().as_deref() == Some(id.as_str()) {
                std::thread::sleep(ms(2))
            }
            return json!({"protocol":1,"id":id,"ok":true,"text":"stopped"});
        }
        {
            let mut lock = self.active.lock().unwrap();
            if lock.is_some() {
                return failure(&id, err("busy", "a request is already running"));
            }
            // Cancellation can arrive while the Swift task is waiting to run.
            if self.cancelled.load(Ordering::Acquire) {
                return failure(&id, err("stopped", "stopped"));
            }
            *lock = Some(id.clone());
            self.stop.store(false, Ordering::Release)
        }
        let (reply, rx) = mpsc::channel();
        b["foreground"] = json!(self.foreground.load(Ordering::Acquire));
        let res = self
            .tx
            .as_ref()
            .and_then(|tx| {
                tx.send(Call {
                    body: b,
                    reply,
                    enabled: self.enabled.load(Ordering::Acquire),
                })
                .ok()
            })
            .and_then(|_| rx.recv().ok());
        *self.active.lock().unwrap() = None;
        res.unwrap_or_else(||json!({"protocol":1,"ok":false,"id":id,"error":"worker stopped","code":"failed","origin":origin(),"retry":"unsafe"}))
    }
    pub fn perform(&self, args: Vec<String>, actor: &str) -> V {
        self.handle(json!({"protocol":1,"id":uuid(),"args":args,"reader":actor}))
    }
}
impl Drop for Core {
    fn drop(&mut self) {
        self.stop();
        drop(self.tx.take());
        if let Some(h) = self.thread.take() {
            let _ = h.join();
        }
    }
}
/// Reserve a fresh cancellation interval before dispatching to the worker.
/// The shared lock prevents a concurrent cancel being lost at handle() entry.
#[no_mangle]
pub unsafe extern "C" fn gc_prepare(h: *const Core, actions: bool, foreground: bool) -> bool {
    let Some(c) = h.as_ref() else { return false };
    let Ok(active) = c.active.lock() else {
        return false;
    };
    if active.is_some() || c.closed() {
        return false;
    }
    c.cancelled.store(false, Ordering::Release);
    c.enable(actions);
    c.allow_foreground(actions && foreground);
    true
}
#[no_mangle]
pub unsafe extern "C" fn gc_cancel(h: *const Core) {
    if let Some(c) = h.as_ref() {
        let _active = c.active.lock().unwrap_or_else(|e| e.into_inner());
        c.cancelled.store(true, Ordering::Release);
        c.enable(false);
        c.allow_foreground(false);
    }
}

// C callers own one session handle and each result string. Never close during a pending call.
#[no_mangle]
pub unsafe extern "C" fn gc_attach(pid: i32, id: u32, path: *const c_char) -> *mut Core {
    if path.is_null() {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        Core::open(
            pid,
            id,
            PathBuf::from(CStr::from_ptr(path).to_string_lossy().into_owned()),
            true,
        )
        .ok()
        .map(|c| Box::into_raw(Box::new(c)))
        .unwrap_or_default()
    })
    .unwrap_or_default()
}
#[no_mangle]
pub unsafe extern "C" fn gc_enable(h: *const Core, enable: bool) {
    if let Some(c) = h.as_ref() {
        c.enable(enable)
    }
}
#[no_mangle]
pub unsafe extern "C" fn gc_call(h: *const Core, body: *const c_char) -> *mut c_char {
    if h.is_null() || body.is_null() {
        return std::ptr::null_mut();
    }
    let answer =
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(
            || match serde_json::from_slice(CStr::from_ptr(body).to_bytes()) {
                Ok(b) => (*h).handle(b),
                Err(_) => failure("", invalid("malformed JSON")),
            },
        ))
        .unwrap_or_else(|_| json!({"ok":false,"retry":"unsafe","error":"engine stopped","origin":origin(),"code":"failed"}));
    CString::new(answer.to_string()).unwrap().into_raw()
}
#[no_mangle]
pub unsafe extern "C" fn gc_drop(p: *mut c_char) {
    if !p.is_null() {
        drop(CString::from_raw(p))
    }
}
#[no_mangle]
pub unsafe extern "C" fn gc_close(h: *mut Core) {
    if !h.is_null() {
        drop(Box::from_raw(h))
    }
}

#[no_mangle]
pub unsafe extern "C" fn gc_listen(h: *const Core, f: Option<Callback>) {
    if let Some(c) = h.as_ref() {
        c.listen(f)
    }
}
impl Core {
    pub fn closed(&self) -> bool {
        self.thread.as_ref().is_none_or(|h| h.is_finished())
    }
    pub fn stop_and_wait(&self) {
        self.stop();
        while self.active.lock().unwrap().is_some() {
            std::thread::sleep(ms(2))
        }
    }
}

#[cfg(test)]
mod panel_tests {
    use super::*;

    // Report the dispatch policy without requiring an AX grant.
    fn panel() -> Core {
        let (tx, rx) = mpsc::channel::<Call>();
        let thread = std::thread::spawn(move || {
            for call in rx {
                let result = json!({"enabled":call.enabled, "foreground":call.body["foreground"]});
                call.reply.send(result).unwrap();
            }
        });
        Core {
            events: Events::default(),
            tx: Some(tx),
            thread: Some(thread),
            active: Mutex::new(None),
            stop: Arc::new(AtomicBool::new(false)),
            enabled: AtomicBool::new(false),
            foreground: AtomicBool::new(false),
            cancelled: AtomicBool::new(false),
        }
    }

    fn call(core: &Core) -> V {
        let request =
            CString::new(r#"{"id":"a","protocol":1,"foreground":true,"args":["focus"]}"#).unwrap();
        unsafe {
            let raw = gc_call(core, request.as_ptr());
            assert!(!raw.is_null());
            let result = serde_json::from_slice(CStr::from_ptr(raw).to_bytes()).unwrap();
            gc_drop(raw);
            result
        }
    }

    #[test]
    fn foreground_is_controlled_by_the_panel_not_the_request() {
        let core = panel();
        for (actions, allow) in [(true, false), (true, true), (true, false), (false, true)] {
            assert!(unsafe { gc_prepare(&core, actions, allow) });
            let data = call(&core);
            assert_eq!(data["enabled"], actions);
            assert_eq!(data["foreground"], actions && allow);
        }
    }

    #[test]
    fn queued_calls_cannot_clear_a_cancellation() {
        let core = panel();
        assert!(unsafe { gc_prepare(&core, true, true) });
        unsafe { gc_cancel(&core) };
        assert_eq!(call(&core)["code"], "stopped");
        assert!(core.stop.load(Ordering::Acquire));
        assert!(unsafe { gc_prepare(&core, true, false) });
        assert_eq!(call(&core)["foreground"], false);
    }

    #[test]
    fn settings_cannot_rearm_an_active_request() {
        let core = panel();
        *core.active.lock().unwrap() = Some("running".into());
        unsafe { gc_cancel(&core) };
        assert!(!unsafe { gc_prepare(&core, true, true) });
        assert!(core.stop.load(Ordering::Acquire));
        assert!(!core.enabled.load(Ordering::Acquire));
    }
}
