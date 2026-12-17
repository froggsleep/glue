//! CLI coordinates start at the content origin and are measured in points.
//! The image also includes the title bar and can have a different pixel scale.
use super::*;

impl Target {
    pub fn content(&self, win: Rect) -> Rect {
        if let Some(v) = self.win.get("AXContents") {
            let bounds = v
                .array()
                .into_iter()
                .chain(std::iter::once(v))
                .filter_map(Obj::elem)
                .filter_map(|e| e.frame())
                .filter(|r| r.w > 0. && r.h > 0. && r.intersect(win).close(*r))
                .reduce(Rect::union);
            if let Some(rect) = bounds {
                return rect;
            }
        }
        if self.win.text("AXSubrole").as_deref() != Some("AXStandardWindow") {
            return win;
        }
        let content = unsafe {
            msg!(class("NSWindow"),"contentRectForFrameRect:styleMask:",Rect,Rect=>win,usize=>1)
        };
        let fallback = (win.h - content.h).clamp(0., win.h);
        let frame = |key| {
            self.win
                .get(key)
                .and_then(Obj::elem)
                .and_then(|e| e.frame())
        };
        let mut inset = fallback;
        if self.win.get("AXToolbar").is_none() {
            if let (Some(close), Some(title)) = (frame("AXCloseButton"), frame("AXTitleUIElement"))
            {
                let measured = 2. * (close.center().y - win.y);
                if close.h > 0.
                    && close.w > 0.
                    && title.h > 0.
                    && title.w > 0.
                    && win.intersect(close) == close
                    && win.intersect(title) == title
                    && (close.center().y - title.center().y).abs() <= 1.
                    && measured > 0.
                    && measured < win.h
                    && measured <= 2. * fallback
                {
                    inset = measured
                }
            }
        }
        Rect {
            y: win.y + inset,
            h: win.h - inset,
            ..win
        }
    }
}
fn point_in(visible: Rect) -> R<Point> {
    if visible.h < 2. || visible.w < 2. {
        return Err(err("stale_element", "target is outside the visible area"));
    }
    Ok(visible.center())
}
pub fn page_distance(height: f64, pages: f64) -> f64 {
    (height * 0.85 * pages).min(i32::MAX as f64)
}
pub fn mapping(scale: f64, offset: Point) -> String {
    let axis = |name: &str, delta: f64| {
        let mut s = format!("{name} = picture {}", name.to_lowercase());
        if (scale - 1.).abs() >= 0.005 {
            s += &format!(" ÷ {scale:.2}")
        }
        if delta.round() != 0. {
            s += &format!(" {} {:.0}", if delta > 0. { "−" } else { "+" }, delta.abs())
        }
        s
    };
    format!(
        "To click a spot in this picture: {}, {}.",
        axis("X", offset.x),
        axis("Y", offset.y)
    )
}
impl Session {
    /// Intersect every clipping ancestor, including nested scroll views.
    /// A long document's geometric centre can be outside its window.
    pub fn location(&self, word: &str) -> R<(Point, f64)> {
        let win = self.t.frame()?;
        if let Some(p) = point(word) {
            if self.picture.is_some() && !self.picture_window.is_some_and(|r| r.close(win)) {
                return Err(stale());
            }
            let content = self.t.content(win);
            let pos = Point {
                x: content.x + p.x,
                y: content.y + p.y,
            };
            if !win.contains(pos) {
                return Err(err("point_outside", "point is outside the attached window"));
            }
            if let Some(sheet) = self.t.win.children("AXSheets").first() {
                if !sheet.frame().is_some_and(|r| r.contains(pos)) {
                    return Err(err("outside_dialog", "point is outside the active dialog"));
                }
            }
            return Ok((pos, content.h));
        }
        let row = self.target(word)?;
        if row.e.yes("AXHidden") {
            return Err(stale());
        }
        let mut visible = row.frame.intersect(win);
        let mut container = None;
        let mut current = Some(row.e.clone());
        for _ in 0..40 {
            let Some(e) = current else { break };
            if e == self.t.win {
                break;
            }
            let role = e.text("AXRole");
            if matches!(role.as_deref(), Some("AXScrollArea" | "AXWebArea")) {
                let r = e.frame().ok_or_else(|| stale())?.intersect(win);
                container.get_or_insert(r);
                visible = visible.intersect(r);
                if role.as_deref() == Some("AXWebArea") {
                    break;
                }
            }
            current = e.get("AXParent").and_then(Obj::elem);
        }
        let p = point_in(visible)?;
        let h = match container {
            Some(c) if c.h > 20. => c.h,
            Some(_) => visible.h,
            None => visible.h.max(self.t.content(win).h),
        };
        Ok((p, h))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn nested_document() {
        let page = Rect {
            x: 0.,
            y: 0.,
            w: 420.,
            h: 1380.,
        };
        let clip = Rect {
            x: 10.,
            y: 250.,
            w: 320.,
            h: 118.,
        };
        assert_eq!(
            point_in(page.intersect(clip)).unwrap(),
            Point { x: 170., y: 309. }
        );
        assert_eq!(page_distance(clip.h, 0.5).round(), 50.);
        assert!(point_in(clip.intersect(Rect { y: 368., ..clip })).is_err());
    }
    #[test]
    fn image_in_points() {
        assert_eq!(
            mapping(2., Point { x: 1., y: 28. }),
            "To click a spot in this picture: X = picture x ÷ 2.00 − 1, Y = picture y ÷ 2.00 − 28."
        );
    }
}
