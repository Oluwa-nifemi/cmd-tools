//! Reader for config files: clojure.edn/read-string (with the #re reader) for .edn and the data
//! part of Clojure's read-string for .clj. Ported from EdnReader.java / LispReader.java of
//! Clojure 1.11.4. Only the first form is read.
use crate::jregex::Regex;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dialect {
    Edn,
    Clj,
}

#[derive(Clone, Debug)]
pub enum Value {
    Nil,
    Bool(bool),
    Int(i64),
    /// BigInt or BigDecimal, as printed
    Big(String),
    Float(f64),
    Ratio(String),
    Char(char),
    Str(String),
    Keyword { ns: Option<String>, name: String },
    Symbol { ns: Option<String>, name: String },
    List(Vec<Value>),
    Vector(Vec<Value>),
    /// in the order written
    Map(Vec<(Value, Value)>),
    Set(Vec<Value>),
    Regex(Regex),
    /// an #inst or #uuid, as printed; no option takes one
    Tagged(String),
}

/// Whether #uuid accepts the text (java.util.UUID.fromString)
fn is_uuid(s: &str) -> bool {
    s.len() <= 36 && s.split('-').count() == 5 && s.split('-').all(|p| !p.is_empty() && p.len() <= 16 && p.bytes().all(|c| c.is_ascii_hexdigit()))
}

/// Whether #inst accepts the text (clojure.instant/parse-timestamp and validated)
fn is_instant(s: &str) -> bool {
    let mut b = s.as_bytes();
    let mut digits = |b: &mut &[u8], n: usize| -> Option<u32> {
        if b.len() < n || !b[..n].iter().all(u8::is_ascii_digit) { return None }
        let v = b[..n].iter().fold(0, |v, d| v * 10 + u32::from(d - b'0'));
        *b = &b[n..];
        Some(v)
    };
    let Some(year) = digits(&mut b, 4) else { return false };
    let mut f = [1, 1, 0, 0, 0]; // month, day, hour, minute, second
    for (i, sep) in [b'-', b'-', b'T', b':', b':'].into_iter().enumerate() {
        if b.first() != Some(&sep) { break }
        let mut rest = &b[1..];
        // "-hh:mm" after the year or the month is a time zone
        let Some(v) = digits(&mut rest, 2) else { return false };
        if sep == b'-' && rest.first() == Some(&b':') { break }
        f[i] = v;
        b = rest;
        if i == 4 && b.first() == Some(&b'.') {
            let n = b[1..].iter().take_while(|c| c.is_ascii_digit()).count();
            if n == 0 { return false }
            b = &b[1 + n..];
        }
    }
    let zone_ok = match b.first() {
        None => true,
        Some(b'Z') => b.len() == 1,
        Some(b'+' | b'-') => {
            b = &b[1..];
            let h = digits(&mut b, 2);
            let colon = b.first() == Some(&b':');
            if colon { b = &b[1..] }
            let m = digits(&mut b, 2);
            colon && b.is_empty() && h.is_some_and(|h| h <= 23) && m.is_some_and(|m| m <= 59)
        }
        _ => false,
    };
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days = match f[0] { 2 => 28 + u32::from(leap), 4 | 6 | 9 | 11 => 30, 1..=12 => 31, _ => return false };
    zone_ok && (1..=days).contains(&f[1]) && f[2] <= 23 && f[3] <= 59 && f[4] <= if f[3] == 59 { 60 } else { 59 }
}

impl Value {
    /// Clojure's =, as far as data read from a file goes
    pub fn equals(&self, other: &Value) -> bool {
        use Value::*;
        match (self, other) {
            (Nil, Nil) => true,
            (Bool(a), Bool(b)) => a == b,
            (Int(a), Int(b)) => a == b,
            (Big(a), Big(b)) => a == b,
            (Int(a), Big(b)) | (Big(b), Int(a)) => *b == format!("{}N", a),
            (Float(a), Float(b)) => a == b,
            (Ratio(a), Ratio(b)) => a == b,
            (Char(a), Char(b)) => a == b,
            (Str(a), Str(b)) => a == b,
            (Keyword { ns, name }, Keyword { ns: n2, name: m2 }) => ns == n2 && name == m2,
            (Symbol { ns, name }, Symbol { ns: n2, name: m2 }) => ns == n2 && name == m2,
            (List(a) | Vector(a), List(b) | Vector(b)) => a.len() == b.len() && a.iter().zip(b).all(|(x, y)| x.equals(y)),
            (Map(a), Map(b)) => {
                a.len() == b.len() && a.iter().all(|(k, v)| b.iter().any(|(k2, v2)| k.equals(k2) && v.equals(v2)))
            }
            (Set(a), Set(b)) => a.len() == b.len() && a.iter().all(|x| b.iter().any(|y| x.equals(y))),
            // every regex literal is its own object
            _ => false,
        }
    }

    pub fn truthy(&self) -> bool {
        !matches!(self, Value::Nil | Value::Bool(false))
    }

    /// Clojure's (str x)
    pub fn to_str(&self) -> String {
        match self {
            Value::Nil => String::new(),
            Value::Str(s) => s.clone(),
            Value::Char(c) => c.to_string(),
            Value::Regex(r) => r.pattern().to_string(),
            Value::Big(s) => s.trim_end_matches(['N', 'M']).to_string(),
            v => v.pr_str(),
        }
    }

    /// Clojure's (pr-str x)
    pub fn pr_str(&self) -> String {
        let join = |v: &[Value]| v.iter().map(Value::pr_str).collect::<Vec<_>>().join(" ");
        let named = |ns: &Option<String>, name: &str| match ns {
            Some(ns) => format!("{}/{}", ns, name),
            None => name.to_string(),
        };
        match self {
            Value::Tagged(s) => s.clone(),
            Value::Nil => "nil".into(),
            Value::Bool(b) => b.to_string(),
            Value::Int(i) => i.to_string(),
            Value::Big(s) | Value::Ratio(s) => s.clone(),
            Value::Float(f) => {
                if f.is_nan() {
                    "##NaN".into()
                } else if f.is_infinite() {
                    if *f > 0.0 { "##Inf".into() } else { "##-Inf".into() }
                } else {
                    format!("{:?}", f)
                }
            }
            Value::Char(c) => match c {
                '\n' => "\\newline".into(),
                ' ' => "\\space".into(),
                '\t' => "\\tab".into(),
                '\r' => "\\return".into(),
                '\x08' => "\\backspace".into(),
                '\x0c' => "\\formfeed".into(),
                c => format!("\\{}", c),
            },
            Value::Str(s) => pr_string(s),
            Value::Keyword { ns, name } => format!(":{}", named(ns, name)),
            Value::Symbol { ns, name } => named(ns, name),
            Value::List(v) => format!("({})", join(v)),
            Value::Vector(v) => format!("[{}]", join(v)),
            Value::Set(v) => format!("#{{{}}}", join(v)),
            Value::Map(m) => {
                let parts: Vec<String> = m.iter().map(|(k, v)| format!("{} {}", k.pr_str(), v.pr_str())).collect();
                format!("{{{}}}", parts.join(", "))
            }
            Value::Regex(r) => pr_regex(r.pattern()),
        }
    }
}

pub fn pr_string(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '\n' => o.push_str("\\n"),
            '\t' => o.push_str("\\t"),
            '\r' => o.push_str("\\r"),
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\x0c' => o.push_str("\\f"),
            '\x08' => o.push_str("\\b"),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

/// print-method of java.util.regex.Pattern
pub fn pr_regex(p: &str) -> String {
    let mut o = String::from("#\"");
    let mut quoted = false;
    let mut it = p.chars();
    while let Some(c) = it.next() {
        if c == '\\' {
            o.push('\\');
            if let Some(d) = it.next() {
                o.push(d);
                quoted = if quoted { d != 'E' } else { d == 'Q' };
            }
        } else if c == '"' {
            o.push_str(if quoted { "\\E\\\"\\Q" } else { "\\\"" });
        } else {
            o.push(c);
        }
    }
    o.push('"');
    o
}

const MAX_DEPTH: usize = 200;

struct Reader {
    s: Vec<char>,
    i: usize,
    d: Dialect,
    depth: usize,
}

type R<T> = Result<T, String>;

/// Character.isWhitespace or a comma
fn is_ws(c: char) -> bool {
    matches!(c, ',' | '\t'..='\r' | '\x1c'..='\x1f')
        || (c.is_whitespace() && !matches!(c, '\u{85}' | '\u{a0}' | '\u{2007}' | '\u{202f}'))
}

/// What one reading step produced
enum Step {
    Val(Value),
    Nothing,
}

impl Reader {
    fn read1(&mut self) -> Option<char> {
        let c = self.s.get(self.i).copied();
        self.i += 1;
        c
    }

    fn unread(&mut self) {
        self.i -= 1;
    }

    fn peek(&self) -> Option<char> {
        self.s.get(self.i).copied()
    }

    fn is_macro(&self, c: char) -> bool {
        match c {
            '"' | ';' | '^' | '(' | ')' | '[' | ']' | '{' | '}' | '\\' | '#' => true,
            '\'' | '@' | '`' | '~' | '%' => self.d == Dialect::Clj,
            _ => false,
        }
    }

    fn is_terminating(&self, c: char) -> bool {
        self.is_macro(c) && c != '#' && c != '\'' && !(c == '%' && self.d == Dialect::Clj)
    }

    fn token(&mut self, first: char, leading: bool) -> R<String> {
        let edn = self.d == Dialect::Edn;
        let non_constituent = |c: char| matches!(c, '@' | '`' | '~');
        if edn && leading && non_constituent(first) {
            return Err(format!("Invalid leading character: {}", first));
        }
        let mut t = String::from(first);
        while let Some(c) = self.peek() {
            if is_ws(c) || self.is_terminating(c) {
                break;
            }
            if edn && non_constituent(c) {
                return Err(format!("Invalid constituent character: {}", c));
            }
            t.push(c);
            self.i += 1;
        }
        Ok(t)
    }

    /// Read the next form; EOF is an error.
    fn read(&mut self) -> R<Value> {
        loop {
            while self.peek().is_some_and(is_ws) {
                self.i += 1;
            }
            let Some(c) = self.read1() else {
                return Err("EOF while reading".into());
            };
            if let Step::Val(v) = self.form(c)? {
                return Ok(v);
            }
        }
    }

    fn form(&mut self, c: char) -> R<Step> {
        if c.is_ascii_digit() {
            return Ok(Step::Val(self.number(c)?));
        }
        if self.is_macro(c) {
            self.depth += 1;
            if self.depth > MAX_DEPTH {
                return Err("forms nested too deeply".into());
            }
            let r = self.macro_form(c);
            self.depth -= 1;
            return r;
        }
        if (c == '+' || c == '-') && self.peek().is_some_and(|d| d.is_ascii_digit()) {
            return Ok(Step::Val(self.number(c)?));
        }
        let t = self.token(c, true)?;
        Ok(Step::Val(self.interpret(&t)?))
    }

    fn delimited(&mut self, close: char) -> R<Vec<Value>> {
        let mut v = Vec::new();
        loop {
            while self.peek().is_some_and(is_ws) {
                self.i += 1;
            }
            let Some(c) = self.read1() else {
                return Err(format!("EOF while reading (missing {})", close));
            };
            if c == close {
                return Ok(v);
            }
            if let Step::Val(x) = self.form(c)? {
                v.push(x);
            }
        }
    }

    fn pairs(&self, v: Vec<Value>) -> R<Vec<(Value, Value)>> {
        if v.len() % 2 == 1 {
            return Err("Map literal must contain an even number of forms".into());
        }
        let mut out: Vec<(Value, Value)> = Vec::with_capacity(v.len() / 2);
        let mut it = v.into_iter();
        while let (Some(k), Some(val)) = (it.next(), it.next()) {
            if out.iter().any(|(k2, _)| k.equals(k2)) {
                return Err(format!("Duplicate key: {}", k.to_str()));
            }
            out.push((k, val));
        }
        Ok(out)
    }

    fn set(&self, v: Vec<Value>) -> R<Value> {
        for (i, x) in v.iter().enumerate() {
            if v[..i].iter().any(|y| x.equals(y)) {
                return Err(format!("Duplicate key: {}", x.to_str()));
            }
        }
        Ok(Value::Set(v))
    }

    fn wrap(&mut self, sym: &str, ns: Option<&str>) -> R<Step> {
        let x = self.read()?;
        let s = Value::Symbol { ns: ns.map(str::to_string), name: sym.to_string() };
        Ok(Step::Val(Value::List(vec![s, x])))
    }

    fn macro_form(&mut self, c: char) -> R<Step> {
        Ok(Step::Val(match c {
            '"' => Value::Str(self.string()?),
            ';' => {
                self.comment();
                return Ok(Step::Nothing);
            }
            '^' => self.meta()?,
            '(' => Value::List(self.delimited(')')?),
            '[' => Value::Vector(self.delimited(']')?),
            '{' => {
                let v = self.delimited('}')?;
                Value::Map(self.pairs(v)?)
            }
            ')' | ']' | '}' => return Err(format!("Unmatched delimiter: {}", c)),
            '\\' => Value::Char(self.character()?),
            '#' => return self.dispatch(),
            '\'' => return self.wrap("quote", None),
            '@' => return Err("unsupported in a config file: @ (deref)".into()),
            '`' => return Err("unsupported in a config file: syntax quote".into()),
            '~' => return Err("unsupported in a config file: ~ (unquote)".into()),
            '%' => {
                let t = self.token('%', false)?;
                self.interpret(&t)?
            }
            _ => unreachable!(),
        }))
    }

    fn comment(&mut self) {
        while let Some(c) = self.read1() {
            if c == '\n' || c == '\r' {
                break;
            }
        }
    }

    fn meta(&mut self) -> R<Value> {
        let m = self.read()?;
        if !matches!(m, Value::Symbol { .. } | Value::Str(_) | Value::Keyword { .. } | Value::Map(_)) {
            return Err("Metadata must be Symbol,Keyword,String or Map".into());
        }
        let v = self.read()?;
        match v {
            Value::Symbol { .. } | Value::List(_) | Value::Vector(_) | Value::Map(_) | Value::Set(_) => Ok(v),
            _ => Err("Metadata can only be applied to IMetas".into()),
        }
    }

    fn dispatch(&mut self) -> R<Step> {
        let Some(c) = self.read1() else {
            return Err("EOF while reading character".into());
        };
        let clj = self.d == Dialect::Clj;
        Ok(Step::Val(match c {
            '^' => self.meta()?,
            '#' => match self.read()? {
                Value::Symbol { ns: None, name } if name == "Inf" => Value::Float(f64::INFINITY),
                Value::Symbol { ns: None, name } if name == "-Inf" => Value::Float(f64::NEG_INFINITY),
                Value::Symbol { ns: None, name } if name == "NaN" => Value::Float(f64::NAN),
                v => return Err(format!("Unknown symbolic value: ##{}", v.to_str())),
            },
            '{' => {
                let v = self.delimited('}')?;
                self.set(v)?
            }
            '<' => return Err("Unreadable form".into()),
            '_' => {
                self.read()?;
                return Ok(Step::Nothing);
            }
            ':' => self.namespaced_map()?,
            '"' if clj => self.regex()?,
            '!' if clj => {
                self.comment();
                return Ok(Step::Nothing);
            }
            '\'' if clj => return self.wrap("var", None),
            '(' if clj => return Err("unsupported in a config file: #() function literal".into()),
            '=' if clj => return Err("unsupported in a config file: #= (read-time evaluation)".into()),
            '?' if clj => return Err("Conditional read not allowed".into()),
            c if c.is_alphabetic() => {
                self.unread();
                return self.tagged();
            }
            c => return Err(format!("No dispatch macro for: {}", c)),
        }))
    }

    fn tagged(&mut self) -> R<Step> {
        let Value::Symbol { ns, name } = self.read()? else {
            return Err("Reader tag must be a symbol".into());
        };
        let form = self.read()?;
        let tag = match &ns {
            Some(ns) => format!("{}/{}", ns, name),
            None => name,
        };
        match (self.d, tag.as_str(), form) {
            (Dialect::Edn, "re", Value::Str(p)) => Ok(Step::Val(Value::Regex(Regex::new(&p)?))),
            (Dialect::Edn, "re", f) => Err(format!("#re needs a string, got {}", f.pr_str())),
            (_, "inst", Value::Str(s)) if is_instant(&s) => Ok(Step::Val(Value::Tagged(format!("#inst {}", Value::Str(s).pr_str())))),
            (_, "uuid", Value::Str(s)) if is_uuid(&s) => Ok(Step::Val(Value::Tagged(format!("#uuid {}", Value::Str(s).pr_str())))),
            (_, "inst" | "uuid", f) => Err(format!("invalid #{} {}", tag, f.pr_str())),
            _ => Err(format!("No reader function for tag {}", tag)),
        }
    }

    fn namespaced_map(&mut self) -> R<Value> {
        if self.peek() == Some(':') && self.d == Dialect::Clj {
            return Err("unsupported in a config file: auto-resolved namespaced map #::".into());
        }
        if self.d == Dialect::Clj && self.peek().is_some_and(is_ws) {
            return Err("Namespaced map must specify a namespace".into());
        }
        let ns = match self.read()? {
            Value::Symbol { ns: None, name } => name,
            v => return Err(format!("Namespaced map must specify a valid namespace: {}", v.to_str())),
        };
        while self.peek().is_some_and(is_ws) {
            self.i += 1;
        }
        if self.read1() != Some('{') {
            return Err("Namespaced map must specify a map".into());
        }
        let mut v = self.delimited('}')?;
        for k in v.iter_mut().step_by(2) {
            if let Value::Keyword { ns: n, .. } | Value::Symbol { ns: n, .. } = k {
                match n.as_deref() {
                    None => *n = Some(ns.clone()),
                    Some("_") => *n = None,
                    _ => {}
                }
            }
        }
        Ok(Value::Map(self.pairs(v)?))
    }

    fn regex(&mut self) -> R<Value> {
        let mut p = String::new();
        loop {
            let Some(c) = self.read1() else { return Err("EOF while reading regex".into()) };
            if c == '"' {
                break;
            }
            p.push(c);
            if c == '\\' {
                let Some(d) = self.read1() else { return Err("EOF while reading regex".into()) };
                p.push(d);
            }
        }
        Ok(Value::Regex(Regex::new(&p)?))
    }

    /// further digits of an escape, after the first
    fn digits(&mut self, first: char, base: u32, len: usize, exact: bool) -> R<u32> {
        let mut v = first.to_digit(base).ok_or_else(|| format!("Invalid digit: {}", first))?;
        let mut i = 1;
        while i < len {
            match self.peek() {
                Some(c) if !is_ws(c) && !self.is_macro(c) => {
                    v = v * base + c.to_digit(base).ok_or_else(|| format!("Invalid digit: {}", c))?;
                    self.i += 1;
                    i += 1;
                }
                _ => break,
            }
        }
        if exact && i != len {
            return Err(format!("Invalid character length: {}, should be: {}", i, len));
        }
        Ok(v)
    }

    fn string(&mut self) -> R<String> {
        let mut o = String::new();
        let eof = || "EOF while reading string".to_string();
        loop {
            let mut c = self.read1().ok_or_else(eof)?;
            if c == '"' {
                return Ok(o);
            }
            if c == '\\' {
                c = self.read1().ok_or_else(eof)?;
                c = match c {
                    't' => '\t',
                    'r' => '\r',
                    'n' => '\n',
                    '\\' | '"' => c,
                    'b' => '\x08',
                    'f' => '\x0c',
                    'u' => {
                        let d = self.read1().ok_or_else(eof)?;
                        if d.to_digit(16).is_none() {
                            return Err(format!("Invalid unicode escape: \\u{}", d));
                        }
                        let v = self.digits(d, 16, 4, true)?;
                        char::from_u32(v).ok_or("unsupported: surrogate escape in a string")?
                    }
                    d if d.is_ascii_digit() => {
                        let v = self.digits(d, 8, 3, false)?;
                        if v > 0o377 {
                            return Err("Octal escape sequence must be in range [0, 377].".into());
                        }
                        char::from_u32(v).unwrap()
                    }
                    d => return Err(format!("Unsupported escape character: \\{}", d)),
                };
            }
            o.push(c);
        }
    }

    fn character(&mut self) -> R<char> {
        let Some(c) = self.read1() else { return Err("EOF while reading character".into()) };
        let t = self.token(c, false)?;
        let n = t.chars().count();
        if n == 1 {
            return Ok(c);
        }
        let code = |digits: &str, base: u32| -> Option<u32> {
            if !digits.chars().all(|d| d.to_digit(base).is_some()) {
                return None;
            }
            u32::from_str_radix(digits, base).ok()
        };
        let r = match t.as_str() {
            "newline" => Some('\n'),
            "space" => Some(' '),
            "tab" => Some('\t'),
            "backspace" => Some('\x08'),
            "formfeed" => Some('\x0c'),
            "return" => Some('\r'),
            _ if c == 'u' && n == 5 => code(&t[1..], 16).and_then(char::from_u32),
            _ if c == 'o' && n <= 4 => code(&t[1..], 8).filter(|v| *v <= 0o377).and_then(char::from_u32),
            _ => None,
        };
        r.ok_or_else(|| format!("Unsupported character: \\{}", t))
    }

    fn number(&mut self, first: char) -> R<Value> {
        let mut t = String::from(first);
        while let Some(c) = self.peek() {
            if is_ws(c) || self.is_macro(c) {
                break;
            }
            t.push(c);
            self.i += 1;
        }
        match_number(&t).ok_or_else(|| format!("Invalid number: {}", t))
    }

    fn interpret(&self, t: &str) -> R<Value> {
        match t {
            "nil" => return Ok(Value::Nil),
            "true" => return Ok(Value::Bool(true)),
            "false" => return Ok(Value::Bool(false)),
            _ => {}
        }
        if t.starts_with("::") {
            return Err(if self.d == Dialect::Clj {
                format!("unsupported in a config file: auto-resolved keyword {}", t)
            } else {
                format!("Invalid token: {}", t)
            });
        }
        let (kw, body) = match t.strip_prefix(':') {
            Some(b) if split_symbol(b).is_some() => (true, b),
            _ => (t.starts_with(':'), t),
        };
        let bad = || format!("Invalid token: {}", t);
        let (ns, name) = split_symbol(body).ok_or_else(bad)?;
        if ns.is_some_and(|n| n.ends_with(":/")) || name.ends_with(':') || t.chars().skip(1).collect::<String>().contains("::") {
            return Err(bad());
        }
        // Symbol.intern splits at the first slash
        let full = if kw { &t[1..] } else { t };
        let (ns, name) = match full.find('/') {
            Some(i) if full != "/" => (Some(full[..i].to_string()), full[i + 1..].to_string()),
            _ => (None, full.to_string()),
        };
        Ok(if kw { Value::Keyword { ns, name } } else { Value::Symbol { ns, name } })
    }
}

/// symbolPat: [:]?([\D&&[^/]].*/)?(/|[\D&&[^/]][^/]*) without the leading colon;
/// returns (group 1, group 2)
fn split_symbol(s: &str) -> Option<(Option<&str>, &str)> {
    let start_ok = |x: &str| x.chars().next().is_some_and(|c| !c.is_ascii_digit() && c != '/');
    if s == "/" {
        return Some((None, "/"));
    }
    if s.ends_with("//") {
        let ns = &s[..s.len() - 1];
        return start_ok(ns).then_some((Some(ns), "/"));
    }
    match s.rfind('/') {
        None => start_ok(s).then_some((None, s)),
        Some(i) => {
            let (ns, name) = (&s[..i + 1], &s[i + 1..]);
            (start_ok(ns) && start_ok(name)).then_some((Some(ns), name))
        }
    }
}

fn match_number(s: &str) -> Option<Value> {
    let (sign, u) = match s.as_bytes().first() {
        Some(b'-') => ("-", &s[1..]),
        Some(b'+') => ("", &s[1..]),
        _ => ("", s),
    };
    let digits = |x: &str, radix: u32| !x.is_empty() && x.chars().all(|c| c.is_ascii() && c.to_digit(radix).is_some());
    // integers
    let (body, big) = match u.strip_suffix('N') {
        Some(b) => (b, true),
        None => (u, false),
    };
    let int: Option<(&str, u32)> = if body == "0" {
        Some(("0", 10))
    } else if body.starts_with(|c: char| ('1'..='9').contains(&c)) && digits(body, 10) {
        Some((body, 10))
    } else if let Some(h) = body.strip_prefix("0x").or_else(|| body.strip_prefix("0X")).filter(|h| digits(h, 16)) {
        Some((h, 16))
    } else if body.len() > 1 && body.starts_with('0') && digits(&body[1..], 8) {
        Some((&body[1..], 8))
    } else if body.len() > 1 && body.starts_with('0') && digits(body, 10) {
        // 08: matched by the integer pattern with no group, hence no number at all
        return None;
    } else {
        let at = body.find(['r', 'R']);
        match at {
            Some(i) if (1..=2).contains(&i) && digits(&body[..i], 10) && !body.starts_with('0') => {
                let radix: u32 = body[..i].parse().ok()?;
                let d = &body[i + 1..];
                if d.is_empty() || !d.chars().all(|c| c.is_ascii_alphanumeric()) {
                    None
                } else if !(2..=36).contains(&radix) || !digits(d, radix) {
                    return None;
                } else {
                    Some((d, radix))
                }
            }
            _ => None,
        }
    };
    if let Some((d, radix)) = int {
        let text = format!("{}{}", sign, d);
        return Some(match i64::from_str_radix(&text, radix) {
            Ok(v) if !big => Value::Int(v),
            Ok(v) => Value::Big(format!("{}N", v)),
            Err(_) => Value::Big(format!("{}N", text)),
        });
    }
    // floats: [-+]?[0-9]+(\.[0-9]*)?([eE][-+]?[0-9]+)?(M)?
    let (f, dec) = match s.strip_suffix('M') {
        Some(b) => (b, true),
        None => (s, false),
    };
    let uf = f.strip_prefix(['-', '+']).unwrap_or(f);
    let (mant, exp) = match uf.find(['e', 'E']) {
        Some(i) => (&uf[..i], Some(&uf[i + 1..])),
        None => (uf, None),
    };
    let (ip, fp) = match mant.find('.') {
        Some(i) => (&mant[..i], &mant[i + 1..]),
        None => (mant, ""),
    };
    let exp_ok = exp.is_none_or(|e| digits(e.strip_prefix(['-', '+']).unwrap_or(e), 10));
    if digits(ip, 10) && (fp.is_empty() || digits(fp, 10)) && exp_ok {
        return if dec { Some(Value::Big(format!("{}M", f))) } else { f.parse().ok().map(Value::Float) };
    }
    if let Some((n, d)) = s.split_once('/') {
        let un = n.strip_prefix(['-', '+']).unwrap_or(n);
        if digits(un, 10) && digits(d, 10) && d.chars().any(|c| c != '0') {
            return Some(Value::Ratio(s.strip_prefix('+').unwrap_or(s).to_string()));
        }
    }
    None
}

/// Read the first form of a file.
pub fn read_first(text: &str, dialect: Dialect) -> Result<Value, String> {
    Reader { s: text.chars().collect(), i: 0, d: dialect, depth: 0 }.read()
}
