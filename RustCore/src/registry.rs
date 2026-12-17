// For old rows parent is an assigned id. For new rows it is an index in the new array.
use std::collections::{HashMap, HashSet};
#[derive(Copy, Clone)]
#[repr(C)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGRectIntersectsRect(a: Rect, b: Rect) -> bool;
}
#[repr(C)]
pub struct Node {
    pub id: i64,
    pub parent: i64,
    pub text: i64,
    pub role: i64,
    pub framed: i64,
    pub frame: Rect,
}
#[repr(C)]
#[derive(Default, Clone)]
pub struct Pair {
    pub id: i64,
    pub parent: i64,
    pub inherit: i64,
}
type Label = (i64, i64);
type Strong = (Label, i64);
type Around = (Strong, i64, i64);
fn label(x: &Node) -> Label {
    (x.text, x.role)
}
fn around(a: &[Node], i: usize, p: i64) -> Around {
    (
        (label(&a[i]), p),
        if i == 0 { 0 } else { a[i - 1].text },
        a.get(i + 1).map_or(0, |e| e.text),
    )
}
fn close(a: &Node, b: &Node) -> bool {
    a.framed == 0
        || b.framed == 0
        || unsafe { CGRectIntersectsRect(a.frame, b.frame) }
        || ((a.frame.w.abs() - b.frame.w.abs()).abs() <= 1.
            && (a.frame.h.abs() - b.frame.h.abs()).abs() <= 1.)
}
#[derive(Default)]
struct Candidates {
    pub rows: Vec<usize>,
    pub skip: usize,
}
impl Candidates {
    fn find(&mut self, old: &[Node], cur: &Node, used: &[bool]) -> Option<usize> {
        while self.skip < self.rows.len() && used[self.rows[self.skip]] {
            self.skip += 1;
        }
        self.rows[self.skip..]
            .iter()
            .copied()
            .find(|&i| !used[i] && close(&old[i], cur))
    }
}
fn parent(x: &Node, limit: usize, out: &[Pair]) -> i64 {
    if x.parent < 0 || x.parent as usize >= limit {
        return -1;
    }
    let id = out[x.parent as usize].id;
    if id < 0 {
        -(x.parent + 2)
    } else {
        id
    }
}
fn inherit(idx: usize, pair: &mut Pair, used: &mut [bool], old: &[Node]) {
    pair.id = old[idx].id;
    pair.inherit = idx as i64;
    used[idx] = true;
}
pub fn assign(old: &[Node], cur: &[Node], out: &mut [Pair], mut next: i64) {
    for (row, x) in out.iter_mut().zip(cur) {
        *row = Pair {
            id: x.id,
            parent: -1,
            inherit: -1,
        };
    }
    if !old.is_empty() && cur.iter().any(|x| x.id < 0) {
        let present: HashSet<i64> = cur
            .iter()
            .filter_map(|x| (x.id >= 0).then_some(x.id))
            .collect();
        let mut taken = vec![false; old.len()];
        let mut weak: HashMap<Label, Candidates> = HashMap::new();
        let mut strong: HashMap<Strong, Candidates> = HashMap::new();
        let mut neighbors: HashMap<Around, Candidates> = HashMap::new();
        for (i, x) in old.iter().enumerate() {
            if present.contains(&x.id) {
                taken[i] = true;
                continue;
            }
            weak.entry(label(x)).or_default().rows.push(i);
            strong.entry((label(x), x.parent)).or_default().rows.push(i);
            neighbors
                .entry(around(old, i, x.parent))
                .or_default()
                .rows
                .push(i);
        }
        // Reserve neighbor matches before matching other rebuilt elements by order.
        for (i, x) in cur.iter().enumerate() {
            if x.id >= 0 {
                continue;
            }
            let key = around(cur, i, parent(x, i, out));
            if let Some(j) = neighbors.get_mut(&key).and_then(|v| v.find(old, x, &taken)) {
                inherit(j, &mut out[i], &mut taken, old);
            }
        }
        let mut delta = HashMap::<Label, isize>::new();
        for (i, x) in cur.iter().enumerate() {
            if out[i].id < 0 {
                *delta.entry(label(x)).or_default() += 1;
            }
        }
        for (i, x) in old.iter().enumerate() {
            if !taken[i] {
                *delta.entry(label(x)).or_default() -= 1;
            }
        }
        for same_parent in [true, false] {
            for (i, x) in cur.iter().enumerate() {
                if out[i].id >= 0 || delta.get(&label(x)) != Some(&0) {
                    continue;
                }
                let pool = if same_parent {
                    strong.get_mut(&(label(x), parent(x, cur.len(), out)))
                } else {
                    weak.get_mut(&label(x))
                };
                if let Some(j) = pool.and_then(|v| v.find(old, x, &taken)) {
                    inherit(j, &mut out[i], &mut taken, old);
                }
            }
        }
    }
    for (i, x) in cur.iter().enumerate() {
        if out[i].id < 0 {
            out[i].id = next;
            next += 1;
        }
        out[i].parent = parent(x, i, out);
    }
}
