//! App-local key-window activation. Scoped to an existing standard window.
//! Only one worker may borrow a process at a time. Never reselect after human handover.
use super::*;
type Post = unsafe extern "C" fn(*const u32, *const u8) -> i32;
type Resolve = unsafe extern "C" fn(i32, *mut u32) -> i32;
static HELD: OnceLock<Mutex<HashSet<i32>>> = OnceLock::new();
pub struct Lease(i32);
impl Drop for Lease {
    fn drop(&mut self) {
        if let Some(set) = HELD.get() {
            set.lock().unwrap().remove(&self.0);
        }
    }
}
pub fn acquire(pid: i32) -> R<Lease> {
    if !HELD
        .get_or_init(Default::default)
        .lock()
        .unwrap()
        .insert(pid)
    {
        return Err(err(
            "busy",
            "another window is using this application's keyboard",
        ));
    }
    Ok(Lease(pid))
}
pub fn front() -> i32 {
    unsafe {
        let get = libc::dlsym(libc::RTLD_DEFAULT, c"GetFrontProcess".as_ptr());
        let pid = libc::dlsym(libc::RTLD_DEFAULT, c"GetProcessPID".as_ptr());
        if !get.is_null() && !pid.is_null() {
            let get: unsafe extern "C" fn(*mut u32) -> i16 = std::mem::transmute(get);
            let resolve: unsafe extern "C" fn(*const u32, *mut i32) -> i32 =
                std::mem::transmute(pid);
            let mut psn = [0; 2];
            let mut owner = 0;
            if get(psn.as_mut_ptr()) == 0 && resolve(psn.as_ptr(), &mut owner) == 0 && owner > 0 {
                return owner;
            }
            return 0;
        }
        msg!(
            msg!(
                msg!(class("NSWorkspace"), "sharedWorkspace", P),
                "frontmostApplication",
                P
            ),
            "processIdentifier",
            i32
        )
    }
}
fn record(id: u32, direction: u8, key: bool) -> [u8; 248] {
    let mut b = [0u8; 248];
    b[4] = 248;
    b[8] = if key { direction } else { 13 };
    if key {
        b[0x3a] = 16;
        b[0x20..0x30].fill(255)
    } else {
        b[0x8a] = direction
    }
    b[0x3c..0x40].copy_from_slice(&id.to_le_bytes());
    b
}
pub struct Relay<'a> {
    s: &'a Session,
    psn: [u32; 2],
    post: Post,
    was: Option<Obj>,
    front: i32,
    held: bool,
    _lock: Lease,
}
#[track_caller]
fn lost() -> Error {
    err("focus_lost", "background keyboard ownership changed")
}
impl<'a> Relay<'a> {
    pub fn begin(s: &'a Session) -> R<Self> {
        diagnostics::route("backgroundRelay");
        let t = &s.t;
        let owner = front();
        if owner <= 0
            || owner == t.pid
            || t.win.yes("AXMinimized")
            || t.root.yes("AXHidden")
            || !t.win.children("AXSheets").is_empty()
        {
            return Err(lost());
        }
        let lease = acquire(t.pid)?;
        let was = t.root.get("AXFocusedWindow").and_then(Obj::elem);
        if was.as_ref().is_some_and(|w| {
            w.wid() == 0
                || w.pid() != t.pid
                || w.text("AXSubrole").as_deref() != Some("AXStandardWindow")
        }) {
            return Err(lost());
        }
        let (post, resolve) = unsafe {
            let lib = libc::dlopen(
                c"/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight".as_ptr(),
                libc::RTLD_LAZY | libc::RTLD_NOLOAD,
            );
            if lib.is_null() {
                return Err(lost());
            }
            let post = libc::dlsym(lib, c"SLPSPostEventRecordTo".as_ptr());
            let resolve = libc::dlsym(libc::RTLD_DEFAULT, c"GetProcessForPID".as_ptr());
            libc::dlclose(lib);
            if post.is_null() || resolve.is_null() {
                return Err(lost());
            }
            (
                std::mem::transmute::<*mut libc::c_void, Post>(post),
                std::mem::transmute::<*mut libc::c_void, Resolve>(resolve),
            )
        };
        let mut psn = [0u32; 2];
        let mut ok = false;
        for _ in 0..3 {
            if unsafe { resolve(t.pid, psn.as_mut_ptr()) } == 0 {
                ok = true;
                break;
            }
            s.pause(ms(20))?
        }
        if !ok {
            return Err(lost());
        }
        let mut relay = Self {
            s,
            post,
            psn,
            was,
            front: owner,
            held: false,
            _lock: lease,
        };
        s.guard()?;
        if front() != owner {
            return Err(lost());
        }
        relay.send(t.id, 1, false)?;
        relay.held = true;
        s.pause(ms(40))?;
        s.guard()?;
        if front() != owner || input::recent_input() < 0.1 {
            return Err(lost());
        }
        relay.send(t.id, 1, true)?;
        relay.send(t.id, 2, true)?;
        s.pause(ms(40))?;
        relay.check()?;
        Ok(relay)
    }
    #[track_caller]
    fn send(&self, id: u32, dir: u8, key: bool) -> R<()> {
        let bytes = record(id, dir, key);
        if unsafe { (self.post)(self.psn.as_ptr(), bytes.as_ptr()) } != 0 {
            return Err(lost());
        }
        Ok(())
    }
    #[track_caller]
    pub fn check(&self) -> R<()> {
        self.s.guard()?;
        let t = &self.s.t;
        if front() != self.front
            || t.root.get("AXFocusedWindow").as_ref() != Some(&t.win)
            || input::recent_input() < 0.1
        {
            return Err(lost());
        }
        Ok(())
    }
    fn verify_restore(&self, prev: &Obj) -> R<()> {
        let t = &self.s.t;
        let focused = t.root.get("AXFocusedWindow").and_then(Obj::elem);
        if (focused.as_ref() != Some(&t.win) && focused.as_ref() != Some(prev))
            || prev.pid() != t.pid
            || prev.wid() == 0
            || prev.yes("AXMinimized")
            || !t.root.children("AXWindows").contains(prev)
            || front() != self.front
            || input::recent_input() < 0.15
        {
            return Err(lost());
        }
        Ok(())
    }
    fn transition(&self, prev: &Obj, active: bool) -> R<()> {
        for _ in 0..10 {
            let observed = self.s.t.root.yes("AXFrontmost");
            self.verify_restore(prev)?;
            if observed == active {
                return Ok(());
            }
            pump(ms(10))
        }
        Err(lost())
    }
    fn restore(&self, prev: &Obj) -> R<()> {
        let t = &self.s.t;
        if prev == &t.win || t.root.get("AXFocusedWindow").as_ref() == Some(prev) {
            return Ok(());
        }
        self.verify_restore(prev)?;
        self.send(t.id, 2, false)?;
        self.transition(prev, false)?;
        let id = prev.wid();
        if id == 0 || front() != self.front {
            return Err(lost());
        }
        self.send(id, 1, false)?;
        self.transition(prev, true)?;
        self.send(id, 1, true)?;
        self.send(id, 2, true)?;
        for _ in 0..10 {
            pump(ms(10));
            self.verify_restore(prev)?;
            if t.root.get("AXFocusedWindow").as_ref() == Some(prev) {
                return Ok(());
            }
        }
        Err(lost())
    }
    pub fn finish(&mut self) -> R<()> {
        if !self.held {
            return Ok(());
        }
        self.held = false;
        // Allow posted key up/down pairs to land even after cancellation.
        pump(ms(100));
        let t = &self.s.t;
        let owner = front();
        if owner <= 0 || owner == t.pid {
            return Err(lost());
        }
        let result = if owner != self.front {
            Err(lost())
        } else if let Some(prev) = &self.was {
            self.restore(prev)
        } else {
            Ok(())
        };
        let now = front();
        if now <= 0 || now == t.pid {
            return Err(lost());
        }
        self.send(t.id, 2, false)?;
        if now != self.front {
            return Err(lost());
        }
        result.map_err(|_| {
            err(
                "input_not_restored",
                "could not verify the previous keyboard window, inspect the result before retrying",
            )
        })
    }
}
impl Drop for Relay<'_> {
    fn drop(&mut self) {
        let _ = self.finish();
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn records() {
        let b = record(0x89012345, 2, true);
        assert_eq!(b[8], 2);
        assert_eq!(b[0x20..0x30], [255; 16]);
        assert_eq!(b[60..64], [0x45, 0x23, 1, 0x89]);
        assert_eq!(record(7, 1, false)[138], 1)
    }
    #[test]
    fn lease() {
        let a = acquire(8094).unwrap();
        assert!(acquire(8094).is_err());
        let b = acquire(8095).unwrap();
        drop(a);
        let _c = acquire(8094).unwrap();
        drop(b)
    }
}
