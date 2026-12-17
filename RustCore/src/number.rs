//! A successful AX write can echo the requested number for just one run loop.
use super::*;
#[track_caller]
fn mismatch() -> Error {
    err(
        "value_mismatch",
        "Could not confirm the requested value. Check the current position.",
    )
}
fn read(e: &Obj, key: &str) -> Option<f64> {
    e.text(key)?.parse::<f64>().ok().filter(|x| x.is_finite())
}
fn accepts(wanted: f64, actual: f64, seconds: bool) -> bool {
    text::same_number(wanted, actual)
        || seconds && wanted.fract() == 0. && (actual - wanted).abs() < 0.5
}
fn position(f: Rect, width: f64, min: f64, max: f64, x: f64) -> Option<Point> {
    if !(min < max
        && min <= x
        && x <= max
        && f.h >= 4.
        && width >= 2.
        && f.w >= 4. * width
        && f.w >= 4. * f.h)
    {
        return None;
    }
    let p = Point {
        x: f.x + width / 2. + (f.w - width) * ((x - min) / (max - min)),
        y: f.center().y,
    };
    f.contains(p).then_some(p)
}
// A hit on the thumb belongs to this track only if both AX relationships agree.
fn on_slider(e: &Obj, p: Point) -> bool {
    Obj::under(p).is_some_and(|hit| {
        hit == *e
            || hit.text("AXRole").as_deref() == Some("AXValueIndicator")
                && hit.get("AXParent").as_ref() == Some(e)
                && e.children("AXChildren").contains(&hit)
    })
}
fn timeline(e: &Obj) -> bool {
    e.text("AXRole").as_deref() == Some("AXSlider")
        && e.text("AXOrientation").as_deref() == Some("AXHorizontalOrientation")
        && e.text("AXDescription")
            .is_some_and(|s| s.eq_ignore_ascii_case("timeline"))
        && e.text("AXValueDescription")
            .is_some_and(|s| s.to_lowercase().contains("second"))
}
pub struct Receipt {
    element: Obj,
    wanted: f64,
    seconds: bool,
    actual: f64,
}
impl Receipt {
    pub fn verify(&self, v: &View) -> R<()> {
        let shown = v
            .rows
            .iter()
            .find(|x| x.e == self.element)
            .and_then(|x| x.value.as_ref())
            .and_then(|x| x.parse::<f64>().ok())
            .ok_or_else(|| mismatch())?;
        let live = read(&self.element, "AXValue").ok_or_else(|| mismatch())?;
        if !text::same_number(live, shown)
            || !text::same_number(self.actual, live)
            || !accepts(self.wanted, live, self.seconds)
        {
            return Err(mismatch());
        }
        Ok(())
    }
}
impl Session {
    pub fn set_number(&self, r: &Entry, wanted: f64) -> R<Action> {
        let e = &r.e;
        let old = read(e, "AXValue").ok_or_else(|| stale())?;
        let min = read(e, "AXMinValue");
        let max = read(e, "AXMaxValue");
        if min.is_some_and(|lo| wanted < lo) || max.is_some_and(|hi| wanted > hi) {
            return Err(invalid("value outside the range of the control"));
        }
        if r.value != e.text("AXValue") {
            return Err(stale());
        }
        let start = Instant::now();
        self.guard()?;
        e.write("AXValue", Some(&number(wanted)))?;
        self.pause(ms(140))?;
        self.guard()?;
        if !e.in_window(&self.t.win) {
            return Err(stale());
        }
        let value = read(e, "AXValue").ok_or_else(|| mismatch())?;
        let mut seconds = false;
        if !text::same_number(value, wanted) {
            // Only a time control that returned to its old value can use a
            // window-local gesture. Never interpolate an arbitrary slider.
            if !text::same_number(value, old)
                || self.view.web
                || !self.started_front()
                || self.t.browser.is_some()
                || !timeline(e)
                || !e.yes("AXEnabled")
            {
                return Err(mismatch());
            }
            let lo = min.ok_or_else(|| mismatch())?;
            let hi = max.ok_or_else(|| mismatch())?;
            let indicators = e.children("AXChildren");
            let [thumb] = indicators.as_slice() else {
                return Err(mismatch());
            };
            if thumb.text("AXRole").as_deref() != Some("AXValueIndicator")
                || thumb.get("AXParent").as_ref() != Some(e)
            {
                return Err(mismatch());
            }
            let knob = thumb.frame().ok_or_else(|| mismatch())?;
            let from = knob.center();
            if !r.frame.contains(from)
                || !position(r.frame, knob.w, lo, hi, old)
                    .is_some_and(|p| (from.x - p.x).abs() < 2.)
            {
                return Err(mismatch());
            }
            let p = position(r.frame, knob.w, lo, hi, wanted).ok_or_else(|| mismatch())?;
            self.pause(ms(80))?;
            let check_start = || {
                self.uninterrupted(start)?;
                if read(e, "AXValue") != Some(old)
                    || read(e, "AXMinValue") != min
                    || read(e, "AXMaxValue") != max
                    || e.frame() != Some(r.frame)
                    || !e.in_window(&self.t.win)
                    || !timeline(e)
                    || thumb.frame() != Some(knob)
                    || !on_slider(e, p)
                {
                    return Err(stale());
                }
                Ok(())
            };
            if self.pointer {
                let on_track = |point| {
                    self.uninterrupted(start)?;
                    if e.frame() != Some(r.frame) || !on_slider(e, point) {
                        return Err(stale());
                    }
                    Ok(())
                };
                on_track(from)?;
                self.drag_points(
                    from,
                    p,
                    || {
                        check_start()?;
                        on_track(from)
                    },
                    on_track,
                )?;
            } else {
                check_start()?;
                self.mouse(1, p, 1, None)?;
                self.mouse(2, p, 1, None)?;
            }
            self.pause(ms(170))?;
            seconds = true;
        }
        self.guard()?;
        let actual = read(e, "AXValue").ok_or_else(|| mismatch())?;
        if !e.in_window(&self.t.win)
            || !accepts(wanted, actual, seconds)
            || seconds && text::same_number(actual, old)
        {
            return Err(mismatch());
        }
        let mut action = Action::new(
            if seconds {
                format!("timeline at {actual:.3} seconds")
            } else {
                format!("value set to {actual}")
            },
            false,
        );
        action.effect = Some(effect::Effect::Number(Receipt {
            element: e.clone(),
            wanted,
            seconds,
            actual,
        }));
        Ok(action)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn time_tolerance_only_for_whole_seconds_on_a_timeline() {
        assert!(accepts(12., 11.8, true));
        assert!(!accepts(12., 11.8, false));
        assert!(!accepts(12., 11.5, true));
        assert!(!accepts(12.1, 12., true));
        assert!(!accepts(12., 0., true));
        assert!(!accepts(12., f64::NAN, true));
    }
    #[test]
    fn slider_uses_screen_points_inside_the_track() {
        let f = Rect {
            x: 100.,
            y: 40.,
            w: 210.,
            h: 10.,
        };
        assert_eq!(
            position(f, 10., 5., 25., 10.),
            Some(Point { x: 155., y: 45. })
        );
        assert_eq!(position(f, 10., 5., 25., 5.).unwrap().x, 105.);
        assert_eq!(position(f, 10., 5., 25., 25.).unwrap().x, 305.);
        for x in [-1., 40., f64::NAN] {
            assert!(position(f, 10., 5., 25., x).is_none())
        }
        assert!(position(f, 10., 0., 0., 10.).is_none());
        assert_eq!(position(f, 20., 5., 25., 5.).unwrap().x, 110.);
        assert!(position(f, 0., 5., 25., 10.).is_none());
    }
}
