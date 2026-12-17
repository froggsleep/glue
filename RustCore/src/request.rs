use super::*;
pub(crate) const HOST_COMMANDS: &[&str] = &[
    "windows", "attach", "detach", "chat", "save", "log", "report", "skill", "version",
];

pub fn capabilities() -> &'static V {
    static CAP: OnceLock<V> = OnceLock::new();
    CAP.get_or_init(|| serde_json::from_str(include_str!("../assets/capabilities.json")).unwrap())
}
#[derive(Debug, Clone, Default)]
pub struct Request {
    pub name: String,
    pub args: Vec<String>,
    pub flags: HashSet<String>,
    pub reader: Option<String>,
    pub token: Option<String>,
    pub from: Option<usize>,
    pub acts: bool,
    // The original selector survives resolution of args[0] to a stable element ID.
    pub button_label: Option<String>,
}
pub fn point(v: &str) -> Option<Point> {
    let (x, y) = v.split_once(',')?;
    let p = Point {
        x: x.parse().ok()?,
        y: y.parse().ok()?,
    };
    (p.x.is_finite() && p.y.is_finite()).then_some(p)
}
fn direction(s: &str) -> bool {
    matches!(s, "left" | "right" | "up" | "down")
}
impl Request {
    pub fn flag(&self, f: &str) -> bool {
        self.flags.contains(f)
    }
    pub fn parse(words: Vec<String>) -> R<Self> {
        let mut r = Request::default();
        let mut literal = false;
        let mut it = words.into_iter().peekable();
        let mut after_command = false;
        while let Some(x) = it.next() {
            let directly_after_command = std::mem::take(&mut after_command);
            if !literal && matches!(x.as_str(), "--help" | "-h") {
                if r.name.is_empty() || directly_after_command && it.peek().is_none() {
                    return Err(invalid("help cannot run as an action"));
                }
                r.args.push(x);
            } else if !literal
                && x.starts_with("--")
                && !(r.name == "do" && x.contains(char::is_whitespace))
            {
                let (name, inline) = match x[2..].split_once('=') {
                    Some((name @ ("reader" | "state-token" | "from"), value)) => {
                        (name, Some(value.to_owned()))
                    }
                    _ => (&x[2..], None),
                };
                match name {
                    "" => literal = true,
                    "as" | "window" | "app" | "since" => {
                        return Err(invalid("a session is bound to one window and actor"))
                    }
                    "reader" | "state-token" | "from" => {
                        let val = inline
                            .or_else(|| it.next().filter(|v| !v.starts_with("--")))
                            .filter(|x| !x.trim().is_empty())
                            .ok_or(invalid("flag needs value"))?;
                        match name {
                            "reader" => r.reader = Some(val),
                            "from" => {
                                r.from =
                                    Some(val.parse().map_err(|_| invalid("invalid text offset"))?)
                            }
                            _ => r.token = Some(val),
                        }
                    }
                    f => {
                        r.flags.insert(if f == "all" && r.name == "state" {
                            "full".into()
                        } else {
                            f.into()
                        });
                    }
                }
            } else if r.name.is_empty() {
                after_command = true;
                r.name = x
            } else {
                r.args.push(x)
            }
        }
        if r.args.is_empty() {
            match r.name.as_str() {
                "see" | "look" | "list" => r.name = "state".into(),
                "read" => r.name = "text".into(),
                _ => {}
            }
        }
        let c = r.name.as_str();
        if HOST_COMMANDS.contains(&c) {
            return Err(err("unsupported_command", "command belongs to the host"));
        }
        let desc = capabilities()["commands"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| v["name"] == c)
            .ok_or(invalid("unknown command"))?;
        let allowed = desc["flags"].as_array().unwrap();
        if r.flags.iter().any(|f| !allowed.iter().any(|a| a == f)) {
            return Err(invalid("unsupported flag"));
        }
        r.acts = desc["acts"] == true;
        if r.token.is_some() && (!r.acts || matches!(c, "do" | "js" | "paste" | "doc")) {
            return Err(invalid("state token requires one action"));
        }
        let (min, max) = match c {
            "state" | "close-tab" | "focus" | "screenshot" => (0, 0),
            "do" => (1, usize::MAX),
            "doc" => (1, 3),
            "select" => (2, usize::MAX),
            "set" | "drag" | "press" => (2, 2),
            "type" => (1, 2),
            "scroll" => (2, 3),
            "wait" | "text" => (0, 1),
            _ => (1, 1),
        };
        let a = &mut r.args;
        if !(min..=max).contains(&a.len()) || r.from.is_some() && (c != "text" || !a.is_empty()) {
            return Err(invalid(format!("wrong arguments for glue {c}")));
        }
        if c == "scroll" {
            if direction(&a[0]) && !direction(&a[1]) {
                a.swap(0, 1)
            }
            if !direction(&a[1])
                || a.get(2)
                    .is_some_and(|x| !x.parse::<f64>().is_ok_and(|f| f.is_finite() && f > 0.))
            {
                return Err(invalid("invalid scroll direction or amount"));
            }
        }
        if c == "click" && a[0].parse::<u32>().is_err() && point(&a[0]).is_none() {
            let label = a[0]
                .strip_prefix('@')
                .filter(|name| !name.trim().is_empty() && !name.contains(char::is_control))
                .ok_or(invalid("expected number, X,Y or @button label"))?;
            if r.flags.iter().any(|flag| flag != "json") {
                return Err(invalid("use a plain click with @button labels"));
            }
            r.button_label = Some(label.into());
        }
        if c == "type" && a.len() == 2 {
            if r.flags.contains("enter") {
                return Err(invalid(
                    "numbered typing cannot use --enter. Nothing was typed",
                ));
            }
            if !a[0].parse::<u32>().is_ok_and(|n| n > 0) {
                return Err(invalid("expected positive field number"));
            }
        }
        if matches!(c, "actions" | "press" | "set" | "select") && a[0].parse::<u32>().is_err() {
            return Err(invalid("expected a nonnegative element number"));
        }
        if matches!(c, "scroll" | "drag" | "hover") {
            for word in a.iter().take(if c == "drag" { 2 } else { 1 }) {
                if word.parse::<u32>().is_err() && point(word).is_none() {
                    return Err(invalid(
                        "expected an element number or two finite coordinates X,Y",
                    ));
                }
            }
        }
        if matches!(c, "select" | "press") && a[1..].iter().any(String::is_empty) {
            return Err(invalid("supply a nonempty selection or action"));
        }
        if c == "key" {
            input::keycode(&a[0])?;
        }
        if c == "open" {
            browser::address(&a[0])?;
        }
        if c == "doc" {
            script::validate_document(a)?;
        }
        if c == "wait"
            && a.first()
                .is_some_and(|n| !n.parse::<u64>().is_ok_and(|n| n <= 60_000))
        {
            return Err(invalid("wait needs 0 to 60000 milliseconds"));
        }
        if c == "menu" {
            let mut parts = a[0].split(['>', '›']);
            if parts.clone().count() < 2 || parts.any(|s| s.trim().is_empty()) {
                return Err(invalid("use Menu > Item"));
            }
        }
        Ok(r)
    }
    /// Validate static restrictions for the entire batch before any dispatch.
    pub fn check_control(&self, foreground: bool) -> R<()> {
        if !foreground
            && (self.name == "focus"
                || self.flag("pointer")
                || self.name == "press" && self.args.get(1).is_some_and(|k| k == "AXRaise"))
        {
            return Err(err("foreground_required", "foreground control is off"));
        }
        Ok(())
    }
    pub fn steps(&self) -> R<Vec<Request>> {
        if self.name != "do" {
            return Ok(vec![self.clone()]);
        }
        let mut out = vec![];
        self.parse_steps(&mut out)
            .map_err(|e| step_error(e, out.len() + 1))?;
        Ok(out)
    }
    fn parse_steps(&self, out: &mut Vec<Request>) -> R<()> {
        for src in &self.args {
            let mut it = src.chars();
            let (mut words, mut word, mut started, mut q) =
                (Vec::new(), String::new(), false, None);
            loop {
                let c = it.next();
                if c == Some('\\') {
                    started = true;
                    let x = it.next().ok_or(invalid("dangling escape"))?;
                    if q.is_some() {
                        match x {
                            'u' => {
                                let a: String = it.by_ref().take(4).collect();
                                let mut quoted = format!("\"\\u{a}");
                                if u16::from_str_radix(&a, 16)
                                    .is_ok_and(|v| (0xd800..=0xdbff).contains(&v))
                                {
                                    quoted.extend(it.by_ref().take(6))
                                }
                                quoted.push('"');
                                word += &serde_json::from_str::<String>(&quoted)
                                    .map_err(|_| invalid("invalid unicode escape"))?;
                            }
                            'n' => word.push('\n'),
                            't' => word.push('\t'),
                            '\n' => {}
                            _ => {
                                if !"\"\\$\u{60}".contains(x) {
                                    word.push('\\')
                                }
                                word.push(x)
                            }
                        }
                    } else if x != '\n' {
                        word.push(x)
                    }
                } else if q.is_some() {
                    if c.is_none() {
                        return Err(invalid("unterminated quote"));
                    }
                    if c == q {
                        q = None
                    } else {
                        word.push(c.unwrap())
                    }
                } else if matches!(c, Some('"' | '\'')) {
                    started = true;
                    q = c
                } else if c.is_none() || c == Some(';') || c.is_some_and(char::is_whitespace) {
                    if started {
                        words.push(std::mem::take(&mut word));
                        started = false
                    }
                    if (c == Some(';') || c.is_none()) && !words.is_empty() {
                        let dialog = |name: &str| matches!(name, "rename-tab" | "go-line");
                        if !out.is_empty() && (dialog(&words[0]) || dialog(&out[0].name)) {
                            return Err(invalid(
                                "a dialog command must be the only operation in glue do",
                            ));
                        }
                        if dialog(&words[0]) {
                            out.push(if words[0] == "go-line" {
                                line::step(&words)?
                            } else {
                                rename::step(&words)?
                            });
                            words.clear();
                            if c.is_none() {
                                break;
                            }
                            continue;
                        }
                        let step = Self::parse(std::mem::take(&mut words))?;
                        if !matches!(
                            step.name.as_str(),
                            "click"
                                | "type"
                                | "set"
                                | "key"
                                | "scroll"
                                | "press"
                                | "focus"
                                | "wait"
                                | "hover"
                                | "drag"
                                | "select"
                                | "open"
                                | "menu"
                        ) || step.reader.is_some()
                        {
                            return Err(invalid("do only takes actions in this session"));
                        }
                        out.push(step)
                    }
                    if c.is_none() {
                        break;
                    }
                } else {
                    word.push(c.unwrap());
                    started = true
                }
            }
        }
        if out.is_empty() {
            return Err(invalid("do needs an action"));
        }
        Ok(())
    }
}
pub fn step_error(mut error: Error, step: usize) -> Error {
    error.message = format!(
        "step {step} failed before execution. Nothing ran. {}",
        error.message
    );
    error
}
// Compose only modern Hangul leading/vowel/trailing Jamo, leaving selectors and other scripts intact.
pub fn compose(text: &str) -> String {
    let mut it = text.chars().peekable();
    let mut z = String::new();
    while let Some(ch) = it.next() {
        let l = ch as u32;
        if (0x1100..=0x1112).contains(&l) {
            if let Some(v @ 0x1161..=0x1175) = it.peek().map(|c| *c as u32) {
                it.next();
                let mut cp = 0xac00 + (l - 0x1100) * 588 + (v - 0x1161) * 28;
                if let Some(t @ 0x11a8..=0x11c2) = it.peek().map(|c| *c as u32) {
                    it.next();
                    cp += t - 0x11a7
                }
                z.push(char::from_u32(cp).unwrap());
                continue;
            }
        }
        z.push(ch)
    }
    z
}
