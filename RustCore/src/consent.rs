//! Read Automation consent without showing a prompt. The OS query can itself
//! be waiting on another dialog, so do not block the window worker on it.
use super::*;
use std::{ptr::null, sync::mpsc};
#[repr(C, packed(2))]
struct Desc {
    kind: u32,
    handle: P,
}
#[link(name = "CoreServices", kind = "framework")]
extern "C" {
    fn AECreateDesc(kind: u32, data: P, n: isize, out: *mut Desc) -> i32;
    fn AEDisposeDesc(desc: *mut Desc) -> i32;
    fn AEDeterminePermissionToAutomateTarget(
        desc: *const Desc,
        class: u32,
        id: u32,
        ask: u8,
    ) -> i32;
}
static QUERY: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
fn state(bundle: &str) -> i32 {
    let _pool = Pool::new();
    let mut target = Desc {
        kind: 0,
        handle: null(),
    };
    unsafe {
        let status = AECreateDesc(
            u32::from_be_bytes(*b"bund"),
            bundle.as_ptr() as P,
            bundle.len() as isize,
            &mut target,
        );
        if status != 0 {
            return status;
        }
        let all = u32::from_be_bytes(*b"****");
        let result = AEDeterminePermissionToAutomateTarget(&target, all, all, 0);
        AEDisposeDesc(&mut target);
        result
    }
}
fn query(bundle: &str) -> Option<i32> {
    let queries = QUERY.get_or_init(Default::default);
    if !queries.lock().ok()?.insert(bundle.to_owned()) {
        return None;
    }
    let (send, recv) = mpsc::channel();
    let id = bundle.to_owned();
    std::thread::spawn(move || {
        let status = state(&id);
        if let Ok(mut q) = queries.lock() {
            q.remove(&id);
        }
        let _ = send.send(status);
    });
    recv.recv_timeout(ms(450)).ok()
}
#[track_caller]
pub fn preflight(bundle: &str) -> R<()> {
    let status = query(bundle);
    match status {
        Some(0) => Ok(()),
        Some(-1743) => Err(err(
            "automation_denied",
            "automation permission denied, no script was sent",
        )),
        Some(-1744) => Err(err(
            "automation_required",
            "automation permission has not been granted, no script was sent",
        )),
        None => Err(err(
            "automation_pending",
            "automation approval is pending, no script was sent",
        )),
        _ => Err(err(
            "automation_unavailable",
            "could not confirm automation access, no script was sent",
        )),
    }
    .map_err(|e| e.script(status))
}
