//! java.util.regex syntax and semantics (the subset cljfmt configs can plausibly use), as a
//! backtracking matcher. Ported from the parser of JDK 21's java.util.regex.Pattern. Whatever
//! is not implemented is rejected by Regex::new; nothing is silently approximated.
use std::cell::RefCell;
use std::sync::Arc;

#[path = "jregex/unicode.rs"]
mod unicode;

const CI: u32 = 1;
const MULTILINE: u32 = 2;
const DOTALL: u32 = 4;
const UNIX: u32 = 8;
const UCASE: u32 = 16;
const COMMENTS: u32 = 32;

const MAX_PROG: usize = 20000;
const MAX_DEPTH: usize = 200;
const UNBOUNDED: u32 = u32::MAX;

#[derive(Clone, Debug)]
pub struct Regex(Arc<Prog>);

#[derive(Debug)]
struct Prog {
    pattern: String,
    insts: Vec<Inst>,
    classes: Vec<Class>,
    slots: usize,
    marks: usize,
    anchored: bool,
    prefix: String,
    /// the whole pattern is ^literal
    prefix_only: bool,
}

#[derive(Clone, Copy, Debug)]
enum Inst {
    Char(char),
    /// ASCII case-insensitive letter (lower case stored)
    CharCi(char),
    /// Unicode case-insensitive (folded form stored)
    CharU(char),
    Class(u32),
    Any { dotall: bool, unix: bool },
    Split(u32, u32),
    Jmp(u32),
    Save(u32),
    Begin,
    End,
    Caret { unix: bool },
    Dollar { multi: bool, unix: bool },
    Bound { neg: bool },
    LineBreak,
    BackRef { group: u32, ci: bool, uni: bool },
    /// body follows and ends with Match; continue at 'next'
    Look { next: u32, neg: bool },
    Behind { next: u32, neg: bool, min: u32, max: u32 },
    Atomic { next: u32 },
    CheckBehindEnd,
    SetMark(u32),
    /// jump to 'to' unless nothing was consumed since SetMark(mark)
    LoopBack { mark: u32, to: u32 },
    Match,
}

// ---------------------------------------------------------------- character classes

#[derive(Clone, Copy, Debug, PartialEq)]
enum Pred {
    Digit,
    Space,
    Word,
    HorizWs,
    VertWs,
    Lower,
    Upper,
    Ascii,
    Alpha,
    Alnum,
    Punct,
    Graph,
    Print,
    Blank,
    Cntrl,
    XDigit,
    All,
    /// bit mask over the unicode tables
    Cat(u32),
}

const C_LU: u32 = 1;
const C_LL: u32 = 2;
const C_LT: u32 = 4;
const C_LM: u32 = 8;
const C_LO: u32 = 16;
const C_MN: u32 = 32;
const C_ND: u32 = 64;

fn in_table(t: &[(u32, u32)], c: char) -> bool {
    let c = c as u32;
    let i = t.partition_point(|r| r.1 < c);
    i < t.len() && t[i].0 <= c
}

fn in_cat(mask: u32, c: char) -> bool {
    let tables: [&[(u32, u32)]; 7] =
        [unicode::LU, unicode::LL, unicode::LT, unicode::LM, unicode::LO, unicode::MN, unicode::ND];
    tables.iter().enumerate().any(|(i, t)| mask & (1 << i) != 0 && in_table(t, c))
}

impl Pred {
    fn test(self, c: char) -> bool {
        match self {
            Pred::Digit => c.is_ascii_digit(),
            Pred::Space => matches!(c, ' ' | '\t' | '\n' | '\x0b' | '\x0c' | '\r'),
            Pred::Word => c.is_ascii_alphanumeric() || c == '_',
            Pred::HorizWs => matches!(
                c,
                ' ' | '\t' | '\u{a0}' | '\u{1680}' | '\u{180e}' | '\u{2000}'..='\u{200a}' | '\u{202f}' | '\u{205f}' | '\u{3000}'
            ),
            Pred::VertWs => matches!(c, '\n' | '\x0b' | '\x0c' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}'),
            Pred::Lower => c.is_ascii_lowercase(),
            Pred::Upper => c.is_ascii_uppercase(),
            Pred::Ascii => c.is_ascii(),
            Pred::Alpha => c.is_ascii_alphabetic(),
            Pred::Alnum => c.is_ascii_alphanumeric(),
            Pred::Punct => c.is_ascii_punctuation(),
            Pred::Graph => c.is_ascii_graphic(),
            Pred::Print => c.is_ascii_graphic() || c == ' ',
            Pred::Blank => c == ' ' || c == '\t',
            Pred::Cntrl => c.is_ascii_control(),
            Pred::XDigit => c.is_ascii_hexdigit(),
            Pred::All => true,
            Pred::Cat(m) => in_cat(m, c),
        }
    }
}

fn upper(c: char) -> char {
    let mut it = c.to_uppercase();
    match (it.next(), it.next()) {
        (Some(u), None) => u,
        _ => c,
    }
}

fn lower(c: char) -> char {
    if c == '\u{130}' {
        return 'i';
    }
    let mut it = c.to_lowercase();
    match (it.next(), it.next()) {
        (Some(u), None) => u,
        _ => c,
    }
}

fn fold(c: char) -> char {
    lower(upper(c))
}

#[derive(Clone, Debug)]
enum Set {
    /// the low characters collected by the enclosing class
    Bits,
    Single(char),
    SingleI(char),
    SingleU(char),
    Range(u32, u32),
    RangeI(u32, u32),
    RangeU(u32, u32),
    Pred(Pred),
    Nested(Box<Class>),
    Union(Box<Set>, Box<Set>),
    And(Box<Set>, Box<Set>),
    Not(Box<Set>),
}

#[derive(Clone, Debug)]
struct Class {
    set: Set,
    bits: Vec<char>,
    ascii: u128,
}

impl Class {
    fn new(set: Set, bits: Vec<char>) -> Class {
        let mut c = Class { set, bits, ascii: 0 };
        for b in 0..128u8 {
            if c.eval(&c.set, b as char) {
                c.ascii |= 1 << b;
            }
        }
        c
    }

    fn eval(&self, s: &Set, c: char) -> bool {
        let n = c as u32;
        let inr = |lo: u32, hi: u32, x: char| lo <= x as u32 && x as u32 <= hi;
        match s {
            Set::Bits => self.bits.contains(&c),
            Set::Single(d) => c == *d,
            Set::SingleI(d) => c.to_ascii_lowercase() == *d,
            Set::SingleU(d) => c == *d || fold(c) == *d,
            Set::Range(lo, hi) => *lo <= n && n <= *hi,
            Set::RangeI(lo, hi) => {
                inr(*lo, *hi, c)
                    || (c.is_ascii() && (inr(*lo, *hi, c.to_ascii_uppercase()) || inr(*lo, *hi, c.to_ascii_lowercase())))
            }
            Set::RangeU(lo, hi) => inr(*lo, *hi, c) || inr(*lo, *hi, upper(c)) || inr(*lo, *hi, fold(c)),
            Set::Pred(p) => p.test(c),
            Set::Nested(k) => k.matches(c),
            Set::Union(a, b) => self.eval(a, c) || self.eval(b, c),
            Set::And(a, b) => self.eval(a, c) && self.eval(b, c),
            Set::Not(a) => !self.eval(a, c),
        }
    }

    #[inline]
    fn matches(&self, c: char) -> bool {
        if c.is_ascii() {
            self.ascii >> (c as u32) & 1 != 0
        } else {
            self.eval(&self.set, c)
        }
    }
}

// ---------------------------------------------------------------- parser

#[derive(Debug)]
enum Node {
    Empty,
    Inst(Inst),
    Class(Class),
    Seq(Vec<Node>),
    Alt(Vec<Node>),
    Group(Option<u32>, Box<Node>),
    Look { behind: bool, neg: bool, body: Box<Node>, min: u32, max: u32 },
    Atomic(Box<Node>),
    Repeat { body: Box<Node>, min: u32, max: u32, greed: Greed },
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Greed {
    Greedy,
    Lazy,
    Possessive,
}

struct Parser {
    t: Vec<char>,
    cur: usize,
    flags: u32,
    groups: u32,
    names: Vec<(String, u32)>,
    original: String,
    depth: usize,
}

type PResult<T> = Result<T, String>;

/// Java's RemoveQEQuoting
fn remove_quoting(t: Vec<char>) -> Vec<char> {
    let len = t.len();
    let mut i = 0;
    while i + 1 < len {
        if t[i] != '\\' {
            i += 1;
        } else if t[i + 1] != 'Q' {
            i += 2;
        } else {
            break;
        }
    }
    if i + 1 >= len {
        return t;
    }
    let mut out: Vec<char> = t[..i].to_vec();
    i += 2;
    let (mut in_quote, mut begin) = (true, true);
    let at = |i: usize| t.get(i).copied().unwrap_or('\0');
    while i < len {
        let c = t[i];
        i += 1;
        if !c.is_ascii() || c.is_ascii_alphabetic() {
            out.push(c);
        } else if c.is_ascii_digit() {
            if begin {
                out.extend(['\\', 'x', '3']);
            }
            out.push(c);
        } else if c != '\\' {
            if in_quote {
                out.push('\\');
            }
            out.push(c);
        } else if in_quote {
            if at(i) == 'E' {
                i += 1;
                in_quote = false;
            } else {
                out.extend(['\\', '\\']);
            }
        } else if at(i) == 'Q' {
            i += 1;
            in_quote = true;
            begin = true;
            continue;
        } else {
            out.push(c);
            if i != len {
                out.push(t[i]);
                i += 1;
            }
        }
        begin = false;
    }
    out
}

fn is_space(c: char) -> bool {
    Pred::Space.test(c)
}

impl Parser {
    fn raw(&self, i: usize) -> char {
        self.t.get(i).copied().unwrap_or('\0')
    }

    fn at_end(&self) -> bool {
        self.cur >= self.t.len()
    }

    fn skip_ws(&mut self) {
        if self.flags & COMMENTS == 0 {
            return;
        }
        loop {
            let c = self.raw(self.cur);
            if is_space(c) {
                self.cur += 1;
            } else if c == '#' {
                while !self.at_end() {
                    let d = self.raw(self.cur);
                    let eol = if self.flags & UNIX != 0 {
                        d == '\n'
                    } else {
                        matches!(d, '\n' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
                    };
                    if eol {
                        break;
                    }
                    self.cur += 1;
                }
                if !self.at_end() {
                    self.cur += 1;
                }
            } else {
                break;
            }
        }
    }

    fn peek(&mut self) -> char {
        self.skip_ws();
        self.raw(self.cur)
    }

    fn read(&mut self) -> char {
        self.skip_ws();
        let c = self.raw(self.cur);
        self.cur += 1;
        c
    }

    /// advance one, then peek
    fn next(&mut self) -> char {
        self.cur += 1;
        self.peek()
    }

    /// PatternSyntaxException.getMessage()
    fn err_at(&self, desc: &str, index: isize) -> String {
        let mut s = desc.to_string();
        if index >= 0 {
            s += &format!(" near index {}", index);
        }
        s.push('\n');
        s += &self.original;
        if index >= 0 && (index as usize) < self.original.encode_utf16().count() {
            s.push('\n');
            s += &" ".repeat(index as usize);
            s.push('^');
        }
        s
    }

    fn error<T>(&self, desc: &str) -> PResult<T> {
        // index in UTF-16 units
        let n = self.cur.min(self.t.len());
        let idx: usize = self.t[..n].iter().map(|c| c.len_utf16()).sum::<usize>() + (self.cur - n);
        Err(self.err_at(desc, idx as isize - 1))
    }

    fn unsupported<T>(&self, what: &str) -> PResult<T> {
        Err(format!("unsupported regex feature {} in {}", what, self.original))
    }

    fn expr(&mut self) -> PResult<Node> {
        let mut alts = vec![self.sequence()?];
        while self.peek() == '|' && !self.at_end() {
            self.cur += 1;
            alts.push(self.sequence()?);
        }
        Ok(if alts.len() == 1 { alts.pop().unwrap() } else { Node::Alt(alts) })
    }

    fn sequence(&mut self) -> PResult<Node> {
        let mut seq = Vec::new();
        loop {
            let ch = self.peek();
            if self.at_end() {
                break;
            }
            let node = match ch {
                '(' => {
                    if let Some(n) = self.group()? {
                        seq.push(n);
                    }
                    continue;
                }
                '|' | ')' => break,
                '[' => {
                    let c = self.class(true)?;
                    Node::Class(c)
                }
                '^' => {
                    self.cur += 1;
                    Node::Inst(if self.flags & MULTILINE != 0 {
                        Inst::Caret { unix: self.flags & UNIX != 0 }
                    } else {
                        Inst::Begin
                    })
                }
                '$' => {
                    self.cur += 1;
                    Node::Inst(Inst::Dollar { multi: self.flags & MULTILINE != 0, unix: self.flags & UNIX != 0 })
                }
                '.' => {
                    self.cur += 1;
                    Node::Inst(Inst::Any { dotall: self.flags & DOTALL != 0, unix: self.flags & UNIX != 0 })
                }
                '?' | '*' | '+' => {
                    self.cur += 1;
                    return self.error(&format!("Dangling meta character '{}'", ch));
                }
                // an empty slice, to which the quantifier then applies
                '{' => Node::Empty,
                '\\' => {
                    self.cur += 1;
                    let e = self.raw(self.cur);
                    if e == 'p' || e == 'P' {
                        let s = self.family(e == 'P')?;
                        Node::Class(Class::new(s, Vec::new()))
                    } else {
                        self.cur -= 1;
                        match self.escape(false, false)? {
                            Esc::Ch(c) => self.single_node(c),
                            Esc::Node(n) => n,
                            Esc::Set(s) => Node::Class(Class::new(s, Vec::new())),
                        }
                    }
                }
                _ => {
                    self.cur += 1;
                    self.single_node(ch as u32)
                }
            };
            let node = self.closure(node, false)?;
            seq.push(node);
        }
        Ok(match seq.len() {
            0 => Node::Empty,
            1 => seq.pop().unwrap(),
            _ => Node::Seq(seq),
        })
    }

    fn single_node(&self, c: u32) -> Node {
        // a lone surrogate can never occur in a Rust string
        let Some(c) = char::from_u32(c) else {
            return Node::Class(Class::new(Set::Not(Box::new(Set::Pred(Pred::All))), Vec::new()));
        };
        match self.single(c) {
            Set::Single(c) => Node::Inst(Inst::Char(c)),
            Set::SingleI(c) => Node::Inst(Inst::CharCi(c)),
            Set::SingleU(c) => Node::Inst(Inst::CharU(c)),
            _ => unreachable!(),
        }
    }

    fn single(&self, c: char) -> Set {
        if self.flags & CI != 0 {
            if self.flags & UCASE != 0 {
                let u = upper(c);
                let l = lower(u);
                if u != l {
                    return Set::SingleU(l);
                }
            } else if c.is_ascii_alphabetic() {
                return Set::SingleI(c.to_ascii_lowercase());
            }
        }
        Set::Single(c)
    }

    fn qtype(&mut self) -> Greed {
        let c = self.next();
        if c == '?' && !self.at_end() {
            self.cur += 1;
            self.skip_ws();
            Greed::Lazy
        } else if c == '+' && !self.at_end() {
            self.cur += 1;
            self.skip_ws();
            Greed::Possessive
        } else {
            Greed::Greedy
        }
    }

    fn closure(&mut self, node: Node, _group: bool) -> PResult<Node> {
        let ch = self.peek();
        if self.at_end() {
            return Ok(node);
        }
        let (min, max, greed) = match ch {
            '?' => (0, 1, self.qtype()),
            '*' => (0, UNBOUNDED, self.qtype()),
            '+' => (1, UNBOUNDED, self.qtype()),
            '{' => {
                let mut c = self.raw(self.cur + 1);
                self.cur += 2;
                if !c.is_ascii_digit() {
                    return self.error("Illegal repetition");
                }
                let mut min: u64 = 0;
                loop {
                    min = min * 10 + c.to_digit(10).unwrap() as u64;
                    if min > i32::MAX as u64 {
                        return self.error("Illegal repetition range");
                    }
                    c = self.read();
                    if !c.is_ascii_digit() {
                        break;
                    }
                }
                let mut max = min;
                if c == ',' {
                    c = self.read();
                    if c == '}' {
                        max = UNBOUNDED as u64;
                    } else {
                        max = 0;
                        while c.is_ascii_digit() {
                            max = max * 10 + c.to_digit(10).unwrap() as u64;
                            if max > i32::MAX as u64 {
                                return self.error("Illegal repetition range");
                            }
                            c = self.read();
                        }
                    }
                }
                if c != '}' {
                    return self.error("Unclosed counted closure");
                }
                if max < min {
                    return self.error("Illegal repetition range");
                }
                self.cur -= 1;
                (min as u32, max as u32, self.qtype())
            }
            _ => return Ok(node),
        };
        // Java runs each iteration of a quantified non-group atom atomically; only \R can tell
        let node = match node {
            Node::Inst(Inst::LineBreak) => Node::Atomic(Box::new(node)),
            n => n,
        };
        Ok(Node::Repeat { body: Box::new(node), min, max, greed })
    }

    fn accept_close(&mut self) -> PResult<()> {
        if self.peek() != ')' || self.at_end() {
            self.cur += 1;
            return self.error("Unclosed group");
        }
        self.cur += 1;
        Ok(())
    }

    fn body(&mut self) -> PResult<Node> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return self.unsupported("(deeply nested groups)");
        }
        let n = self.expr()?;
        self.depth -= 1;
        Ok(n)
    }

    fn group_name(&mut self, mut c: char) -> PResult<String> {
        let mut s = String::new();
        if !c.is_ascii_alphabetic() {
            return self.error("capturing group name does not start with a Latin letter");
        }
        loop {
            s.push(c);
            c = self.read();
            if !c.is_ascii_alphanumeric() {
                break;
            }
        }
        if c != '>' {
            return self.error("named capturing group is missing trailing '>'");
        }
        Ok(s)
    }

    /// Returns None for an inline flag group.
    fn group(&mut self) -> PResult<Option<Node>> {
        let save = self.flags;
        let ch = self.next();
        let node;
        if ch == '?' && !self.at_end() {
            let c = self.raw(self.cur + 1);
            self.cur += 2;
            match c {
                ':' => node = Node::Group(None, Box::new(self.body()?)),
                '=' | '!' => {
                    let b = self.body()?;
                    node = Node::Look { behind: false, neg: c == '!', body: Box::new(b), min: 0, max: 0 };
                }
                '>' => node = Node::Atomic(Box::new(self.body()?)),
                '<' => {
                    let d = self.read();
                    if d != '=' && d != '!' {
                        let name = self.group_name(d)?;
                        if self.names.iter().any(|n| n.0 == name) {
                            return self.error(&format!("Named capturing group <{}> is already defined", name));
                        }
                        self.groups += 1;
                        let g = self.groups;
                        self.names.push((name, g));
                        node = Node::Group(Some(g), Box::new(self.body()?));
                    } else {
                        let b = self.body()?;
                        let Some((min, max)) = lengths(&b) else {
                            return self.error("Look-behind group does not have an obvious maximum length");
                        };
                        if max > 1000 {
                            return self.unsupported("(unbounded or very long look-behind, or one Java rejects)");
                        }
                        node = Node::Look { behind: true, neg: d == '!', body: Box::new(b), min: min as u32, max: max as u32 };
                    }
                }
                '$' | '@' => return self.error("Unknown group type"),
                _ => {
                    self.cur -= 1;
                    self.add_flags()?;
                    let e = self.read();
                    if e == ')' {
                        return Ok(None);
                    }
                    if e != ':' {
                        return self.error("Unknown inline modifier");
                    }
                    node = Node::Group(None, Box::new(self.body()?));
                }
            }
        } else {
            self.groups += 1;
            let g = self.groups;
            node = Node::Group(Some(g), Box::new(self.body()?));
        }
        self.accept_close()?;
        self.flags = save;
        Ok(Some(self.closure(node, true)?))
    }

    fn add_flags(&mut self) -> PResult<()> {
        let mut c = self.peek();
        let mut on = true;
        loop {
            let f = match c {
                'i' => CI,
                'm' => MULTILINE,
                's' => DOTALL,
                'd' => UNIX,
                'u' => UCASE,
                'x' => COMMENTS,
                'c' => return self.unsupported("(?c)"),
                'U' => return self.unsupported("(?U)"),
                '-' if on => {
                    on = false;
                    c = self.next();
                    continue;
                }
                _ => return Ok(()),
            };
            if on {
                self.flags |= f;
            } else {
                self.flags &= !f;
            }
            c = self.next();
        }
    }

    fn hex(&mut self, n: usize) -> PResult<u32> {
        let mut v = 0;
        for _ in 0..n {
            let c = self.read();
            let Some(d) = c.to_digit(16) else {
                return self.error("Illegal Unicode escape sequence");
            };
            v = v * 16 + d;
        }
        Ok(v)
    }

    /// Java's escape(); 'cur' is at the backslash.
    fn escape(&mut self, inclass: bool, isrange: bool) -> PResult<Esc> {
        let ch = self.raw(self.cur + 1);
        if self.cur + 1 >= self.t.len() {
            self.cur += 2;
            return self.error("Unescaped trailing backslash");
        }
        self.cur += 2;
        let pred = |p: Pred, neg: bool| {
            let s = Set::Pred(p);
            Ok(Esc::Set(if neg { Set::Not(Box::new(s)) } else { s }))
        };
        let inst = |i: Inst| Ok(Esc::Node(Node::Inst(i)));
        let c: u32 = match ch {
            '0' => {
                let oct = |c: char| c.to_digit(8);
                let a = self.read();
                let Some(n) = oct(a) else {
                    return self.error("Illegal octal escape sequence");
                };
                let b = self.read();
                match oct(b) {
                    None => {
                        self.cur -= 1;
                        n
                    }
                    Some(m) => {
                        let c = self.read();
                        match oct(c) {
                            Some(o) if n <= 3 => n * 64 + m * 8 + o,
                            _ => {
                                self.cur -= 1;
                                n * 8 + m
                            }
                        }
                    }
                }
            }
            '1'..='9' if !inclass => {
                let mut r = ch as u32 - '0' as u32;
                loop {
                    let d = self.peek();
                    let Some(v) = d.to_digit(10) else { break };
                    let nr = r.saturating_mul(10).saturating_add(v);
                    if self.groups < nr {
                        break;
                    }
                    r = nr;
                    self.read();
                }
                return inst(Inst::BackRef { group: r, ci: self.flags & CI != 0, uni: self.flags & UCASE != 0 });
            }
            'A' if !inclass => return inst(Inst::Begin),
            'B' if !inclass => return inst(Inst::Bound { neg: true }),
            'b' if !inclass => {
                if self.peek() == '{' {
                    if self.raw(self.cur + 1) == 'g' {
                        return self.unsupported("\\b{g}");
                    }
                }
                return inst(Inst::Bound { neg: false });
            }
            // the first find of a fresh matcher: \G is the start of input
            'G' if !inclass => return inst(Inst::Begin),
            'R' if !inclass => return inst(Inst::LineBreak),
            'X' if !inclass => return self.unsupported("\\X"),
            'N' => return self.unsupported("\\N{..}"),
            'Z' if !inclass => return inst(Inst::Dollar { multi: false, unix: self.flags & UNIX != 0 }),
            'z' if !inclass => return inst(Inst::End),
            'd' => return pred(Pred::Digit, false),
            'D' => return pred(Pred::Digit, true),
            's' => return pred(Pred::Space, false),
            'S' => return pred(Pred::Space, true),
            'w' => return pred(Pred::Word, false),
            'W' => return pred(Pred::Word, true),
            'h' => return pred(Pred::HorizWs, false),
            'H' => return pred(Pred::HorizWs, true),
            'v' if isrange => 0x0b,
            'v' => return pred(Pred::VertWs, false),
            'V' => return pred(Pred::VertWs, true),
            'a' => 7,
            'e' => 27,
            'f' => 12,
            'n' => 10,
            'r' => 13,
            't' => 9,
            'c' => {
                if self.cur >= self.t.len() {
                    return self.error("Illegal control escape sequence");
                }
                self.read() as u32 ^ 64
            }
            'k' if !inclass => {
                if self.read() != '<' {
                    return self.error("\\k is not followed by '<' for named capturing group");
                }
                let c = self.read();
                let name = self.group_name(c)?;
                let Some(g) = self.names.iter().find(|n| n.0 == name).map(|n| n.1) else {
                    return self.error(&format!("named capturing group <{}> does not exist", name));
                };
                return inst(Inst::BackRef { group: g, ci: self.flags & CI != 0, uni: self.flags & UCASE != 0 });
            }
            'u' => {
                let mut n = self.hex(4)?;
                if (0xd800..0xdc00).contains(&n) {
                    let cur = self.cur;
                    let mut paired = false;
                    if self.read() == '\\' && self.read() == 'u' {
                        let n2 = self.hex(4)?;
                        if (0xdc00..0xe000).contains(&n2) {
                            n = 0x10000 + ((n - 0xd800) << 10) + (n2 - 0xdc00);
                            paired = true;
                        }
                    }
                    if !paired {
                        self.cur = cur;
                    }
                }
                n
            }
            'x' => {
                let n = self.read();
                let mut v = None;
                if let Some(a) = n.to_digit(16) {
                    let m = self.read();
                    if let Some(b) = m.to_digit(16) {
                        v = Some(a * 16 + b);
                    }
                } else if n == '{' && self.peek().is_ascii_hexdigit() {
                    let mut x: u32 = 0;
                    let mut d = self.read();
                    while let Some(h) = d.to_digit(16) {
                        x = (x << 4) + h;
                        if x > 0x10ffff {
                            return self.error("Hexadecimal codepoint is too big");
                        }
                        d = self.read();
                    }
                    if d != '}' {
                        return self.error("Unclosed hexadecimal escape sequence");
                    }
                    v = Some(x);
                }
                match v {
                    Some(v) => v,
                    None => return self.error("Illegal hexadecimal escape sequence"),
                }
            }
            c if c.is_ascii_alphanumeric() => return self.error("Illegal/unsupported escape sequence"),
            c => c as u32,
        };
        Ok(Esc::Ch(c))
    }

    /// Java's family(); 'cur' is at the 'p'.
    fn family(&mut self, neg: bool) -> PResult<Set> {
        let brace = self.next();
        let name: String = if brace != '{' {
            let c = self.raw(self.cur);
            if !self.at_end() {
                self.read();
            }
            c.to_string()
        } else {
            self.cur += 1;
            let mut s = String::new();
            loop {
                if self.at_end() {
                    self.cur += 1;
                    return self.error("Unclosed character family");
                }
                let c = self.read();
                if c == '}' {
                    break;
                }
                s.push(c);
            }
            if s.is_empty() {
                return self.error("Empty character family");
            }
            s
        };
        let ci = self.flags & CI != 0;
        const LETTERS: u32 = C_LU | C_LL | C_LT | C_LM | C_LO;
        let cased = |m: u32| Pred::Cat(if ci { C_LU | C_LL | C_LT } else { m });
        let short = name.strip_prefix("Is").unwrap_or(&name);
        let category = match short {
            "L" => Some(Pred::Cat(LETTERS)),
            "Lu" => Some(cased(C_LU)),
            "Ll" => Some(cased(C_LL)),
            "Lt" => Some(cased(C_LT)),
            "Lm" => Some(Pred::Cat(C_LM)),
            "Lo" => Some(Pred::Cat(C_LO)),
            "LC" => Some(Pred::Cat(C_LU | C_LL | C_LT)),
            "Mn" => Some(Pred::Cat(C_MN)),
            "Nd" => Some(Pred::Cat(C_ND)),
            _ => None,
        };
        let posix = match name.as_str() {
            "Lower" => Some(if ci { Pred::Alpha } else { Pred::Lower }),
            "Upper" => Some(if ci { Pred::Alpha } else { Pred::Upper }),
            "ASCII" => Some(Pred::Ascii),
            "Alpha" => Some(Pred::Alpha),
            "Digit" => Some(Pred::Digit),
            "Alnum" => Some(Pred::Alnum),
            "Punct" => Some(Pred::Punct),
            "Graph" => Some(Pred::Graph),
            "Print" => Some(Pred::Print),
            "Blank" => Some(Pred::Blank),
            "Cntrl" => Some(Pred::Cntrl),
            "XDigit" => Some(Pred::XDigit),
            "Space" => Some(Pred::Space),
            "all" => Some(Pred::All),
            _ => None,
        };
        match category.or(posix) {
            Some(p) => {
                let s = Set::Pred(p);
                Ok(if neg { Set::Not(Box::new(s)) } else { s })
            }
            None => self.unsupported(&format!("\\p{{{}}} (or unknown property)", name)),
        }
    }

    /// Java's clazz(); 'cur' is at '['.
    fn class(&mut self, consume: bool) -> PResult<Class> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return self.unsupported("(deeply nested classes)");
        }
        let mut bits: Vec<char> = Vec::new();
        let mut prev: Option<Set> = None;
        let mut curr: Option<Set> = None;
        let mut neg = false;
        let mut has_bits = false;
        let mut ch = self.next();
        if ch == '^' && self.cur >= 1 && self.raw(self.cur - 1) == '[' {
            ch = self.next();
            neg = true;
        }
        let union = |a: Option<Set>, b: Set| match a {
            None => b,
            Some(a) => Set::Union(Box::new(a), Box::new(b)),
        };
        let result = loop {
            if self.at_end() {
                self.cur = self.t.len();
                return self.error("Unclosed character class");
            }
            match ch {
                '[' => {
                    let k = Set::Nested(Box::new(self.class(true)?));
                    curr = Some(k.clone());
                    prev = Some(union(prev.take(), k));
                    ch = self.peek();
                    continue;
                }
                '&' => {
                    ch = self.next();
                    if ch == '&' {
                        ch = self.next();
                        let mut right: Option<Set> = None;
                        while ch != ']' && ch != '&' {
                            if self.at_end() {
                                return self.error("Unclosed character class");
                            }
                            let k = if ch == '[' {
                                self.class(true)?
                            } else {
                                self.cur -= 1;
                                self.class(false)?
                            };
                            right = Some(union(right.take(), Set::Nested(Box::new(k))));
                            ch = self.peek();
                        }
                        if has_bits {
                            if prev.is_none() {
                                prev = Some(Set::Bits);
                                curr = Some(Set::Bits);
                            } else {
                                prev = Some(union(prev.take(), Set::Bits));
                            }
                            has_bits = false;
                        }
                        if let Some(r) = &right {
                            curr = Some(r.clone());
                        }
                        match prev.take() {
                            None => match right {
                                None => return self.error("Bad class syntax"),
                                Some(r) => prev = Some(r),
                            },
                            Some(p) => match &curr {
                                None => return self.error("Bad intersection syntax"),
                                Some(c) => prev = Some(Set::And(Box::new(p), Box::new(c.clone()))),
                            },
                        }
                        continue;
                    }
                    // a literal &
                    self.cur -= 1;
                }
                ']' => {
                    if prev.is_some() || has_bits {
                        if consume {
                            self.next();
                        }
                        let mut p = match prev.take() {
                            None => Set::Bits,
                            Some(p) if has_bits => Set::Union(Box::new(p), Box::new(Set::Bits)),
                            Some(p) => p,
                        };
                        if neg {
                            p = Set::Not(Box::new(p));
                        }
                        break p;
                    }
                }
                _ => {}
            }
            match self.range(&mut bits)? {
                None => {
                    has_bits = true;
                    curr = None;
                }
                Some(s) => {
                    curr = Some(s.clone());
                    prev = Some(union(prev.take(), s));
                }
            }
            ch = self.peek();
        };
        self.depth -= 1;
        Ok(Class::new(result, bits))
    }

    fn bits_or_single(&mut self, bits: &mut Vec<char>, c: u32) -> Option<Set> {
        let Some(ch) = char::from_u32(c) else {
            return Some(Set::Range(c, c));
        };
        let uni = self.flags & CI != 0 && self.flags & UCASE != 0;
        if c < 256 && !(uni && matches!(c, 0xff | 0xb5 | 0x49 | 0x69 | 0x53 | 0x73 | 0x4b | 0x6b | 0xc5 | 0xe5)) {
            let add = |b: &mut Vec<char>, x: char| {
                if !b.contains(&x) {
                    b.push(x)
                }
            };
            if self.flags & CI != 0 {
                if ch.is_ascii() {
                    add(bits, ch.to_ascii_lowercase());
                    add(bits, ch.to_ascii_uppercase());
                } else if self.flags & UCASE != 0 {
                    add(bits, lower(ch));
                    add(bits, upper(ch));
                }
            }
            add(bits, ch);
            None
        } else {
            Some(self.single(ch))
        }
    }

    /// Java's range(): None means the character went into the class bits.
    fn range(&mut self, bits: &mut Vec<char>) -> PResult<Option<Set>> {
        let ch = self.peek();
        let c: u32;
        if ch == '\\' {
            self.cur += 1;
            let e = self.raw(self.cur);
            if e == 'p' || e == 'P' {
                return Ok(Some(self.family(e == 'P')?));
            }
            let isrange = self.raw(self.cur + 1) == '-';
            self.cur -= 1;
            match self.escape(true, isrange)? {
                Esc::Ch(v) => c = v,
                Esc::Set(s) => return Ok(Some(s)),
                Esc::Node(_) => return self.error("Illegal/unsupported escape sequence"),
            }
        } else {
            c = ch as u32;
            self.next();
        }
        if self.peek() == '-' {
            let end = self.raw(self.cur + 1);
            if end == '[' {
                return Ok(self.bits_or_single(bits, c));
            }
            if end != ']' {
                self.next();
                let m = self.peek();
                let m: i64 = if m == '\\' {
                    match self.escape(false, true)? {
                        Esc::Ch(v) => v as i64,
                        _ => -1,
                    }
                } else {
                    if self.at_end() {
                        return self.error("Illegal character range");
                    }
                    self.cur += 1;
                    m as i64
                };
                if m < c as i64 {
                    return self.error("Illegal character range");
                }
                let m = m as u32;
                return Ok(Some(if self.flags & CI != 0 {
                    if self.flags & UCASE != 0 {
                        Set::RangeU(c, m)
                    } else {
                        Set::RangeI(c, m)
                    }
                } else {
                    Set::Range(c, m)
                }));
            }
        }
        Ok(self.bits_or_single(bits, c))
    }
}

enum Esc {
    Ch(u32),
    Set(Set),
    Node(Node),
}

/// Java's TreeInfo.deterministic
fn deterministic(n: &Node) -> bool {
    match n {
        Node::Empty | Node::Inst(_) | Node::Class(_) | Node::Look { .. } => true,
        Node::Seq(v) => v.iter().all(deterministic),
        Node::Alt(_) => false,
        Node::Group(_, b) | Node::Atomic(b) => deterministic(b),
        Node::Repeat { body, min, max, .. } => min == max && deterministic(body),
    }
}

/// (min, max) match length in chars, or None where Java finds no obvious maximum.
fn lengths(n: &Node) -> Option<(u64, u64)> {
    const BIG: u64 = 1 << 40;
    Some(match n {
        Node::Empty => (0, 0),
        Node::Class(_) => (1, 1),
        Node::Inst(i) => match i {
            Inst::Char(_) | Inst::CharCi(_) | Inst::CharU(_) | Inst::Any { .. } => (1, 1),
            Inst::LineBreak => (1, 2),
            Inst::BackRef { .. } => return None,
            _ => (0, 0),
        },
        Node::Seq(v) => {
            let mut t = (0, 0);
            for n in v {
                let l = lengths(n)?;
                t = ((t.0 + l.0).min(BIG), (t.1 + l.1).min(BIG));
            }
            t
        }
        Node::Alt(v) => {
            let mut t = (BIG, 0);
            for n in v {
                let l = lengths(n)?;
                t = (t.0.min(l.0), t.1.max(l.1));
            }
            t
        }
        Node::Group(_, b) | Node::Atomic(b) => lengths(b)?,
        Node::Look { .. } => (0, 0),
        Node::Repeat { body, min, max, .. } => {
            let l = lengths(body)?;
            if (*min, *max) == (0, 1) {
                (0, l.1)
            } else {
                if matches!(**body, Node::Group(..) | Node::Atomic(..)) && !deterministic(body) {
                    return None;
                }
                let hi = if *max == UNBOUNDED { BIG } else { l.1.saturating_mul(*max as u64).min(BIG) };
                (l.0.saturating_mul(*min as u64).min(BIG), hi)
            }
        }
    })
}

// ---------------------------------------------------------------- compiler

struct Compiler {
    insts: Vec<Inst>,
    classes: Vec<Class>,
    marks: u32,
    has_backref: bool,
}

impl Compiler {
    fn here(&self) -> u32 {
        self.insts.len() as u32
    }

    fn push(&mut self, i: Inst) -> usize {
        self.insts.push(i);
        self.insts.len() - 1
    }

    fn split(&mut self, at: usize, first: u32, second: u32, lazy: bool) {
        self.insts[at] = if lazy { Inst::Split(second, first) } else { Inst::Split(first, second) };
    }

    fn emit(&mut self, n: &Node) -> Result<(), ()> {
        if self.insts.len() > MAX_PROG {
            return Err(());
        }
        match n {
            Node::Empty => {}
            Node::Inst(i) => {
                if matches!(i, Inst::BackRef { .. }) {
                    self.has_backref = true;
                }
                self.push(*i);
            }
            Node::Class(c) => {
                let k = self.classes.len() as u32;
                self.classes.push(c.clone());
                self.push(Inst::Class(k));
            }
            Node::Seq(v) => {
                for n in v {
                    self.emit(n)?;
                }
            }
            Node::Alt(v) => {
                let mut jumps = Vec::new();
                for (i, n) in v.iter().enumerate() {
                    if i + 1 < v.len() {
                        let s = self.push(Inst::Jmp(0));
                        self.emit(n)?;
                        jumps.push(self.push(Inst::Jmp(0)));
                        let next = self.here();
                        self.insts[s] = Inst::Split(s as u32 + 1, next);
                    } else {
                        self.emit(n)?;
                    }
                }
                let end = self.here();
                for j in jumps {
                    self.insts[j] = Inst::Jmp(end);
                }
            }
            Node::Group(g, b) => {
                if let Some(g) = g {
                    self.push(Inst::Save(g * 2));
                    self.emit(b)?;
                    self.push(Inst::Save(g * 2 + 1));
                } else {
                    self.emit(b)?;
                }
            }
            Node::Look { behind, neg, body, min, max } => {
                let at = self.push(Inst::Match);
                self.emit(body)?;
                if *behind {
                    self.push(Inst::CheckBehindEnd);
                }
                self.push(Inst::Match);
                let next = self.here();
                self.insts[at] = if *behind {
                    Inst::Behind { next, neg: *neg, min: *min, max: *max }
                } else {
                    Inst::Look { next, neg: *neg }
                };
            }
            Node::Atomic(b) => {
                let at = self.push(Inst::Match);
                self.emit(b)?;
                self.push(Inst::Match);
                let next = self.here();
                self.insts[at] = Inst::Atomic { next };
            }
            Node::Repeat { body, min, max, greed } => {
                if *greed == Greed::Possessive {
                    let at = self.push(Inst::Match);
                    self.repeat(body, *min, *max, false)?;
                    self.push(Inst::Match);
                    let next = self.here();
                    self.insts[at] = Inst::Atomic { next };
                } else {
                    self.repeat(body, *min, *max, *greed == Greed::Lazy)?;
                }
            }
        }
        Ok(())
    }

    fn repeat(&mut self, body: &Node, min: u32, max: u32, lazy: bool) -> Result<(), ()> {
        if min as usize > MAX_PROG || (max != UNBOUNDED && max as usize > MAX_PROG) {
            return Err(());
        }
        if matches!(body, Node::Empty) {
            return Ok(());
        }
        for _ in 0..min {
            self.emit(body)?;
            if self.insts.len() > MAX_PROG {
                return Err(());
            }
        }
        if max == UNBOUNDED {
            let l1 = self.push(Inst::Match);
            let mark = self.marks;
            self.marks += 1;
            self.push(Inst::SetMark(mark));
            self.emit(body)?;
            self.push(Inst::LoopBack { mark, to: l1 as u32 });
            let exit = self.here();
            self.split(l1, l1 as u32 + 1, exit, lazy);
        } else {
            let mut splits = Vec::new();
            for _ in min..max {
                splits.push(self.push(Inst::Match));
                self.emit(body)?;
                if self.insts.len() > MAX_PROG {
                    return Err(());
                }
            }
            let exit = self.here();
            for s in splits {
                self.split(s, s as u32 + 1, exit, lazy);
            }
        }
        Ok(())
    }
}

// ---------------------------------------------------------------- matcher

enum Frame {
    Resume(u32, usize),
    Slot(u32, usize),
    Mark(u32, usize),
    BehindEnd(usize),
}

#[derive(Default)]
struct Scratch {
    stack: Vec<Frame>,
    slots: Vec<usize>,
    marks: Vec<usize>,
    behind_end: usize,
}

thread_local!(static SCRATCH: RefCell<Scratch> = RefCell::new(Scratch::default()));

const NONE: usize = usize::MAX;

fn is_terminator(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// The \b word test of JDK 17 (the stock binary's): '_', Character.isLetterOrDigit, or a
/// non-spacing mark with a base character. (JDK 19 made it ASCII only.)
fn bound_word(s: &str, start: usize, c: char) -> bool {
    const LD: u32 = C_LU | C_LL | C_LT | C_LM | C_LO | C_ND;
    if Pred::Word.test(c) {
        return true;
    }
    if c.is_ascii() {
        return false;
    }
    if in_cat(LD, c) {
        return true;
    }
    if !in_table(unicode::MN, c) {
        return false;
    }
    // hasBaseCharacter
    for d in s[..start + c.len_utf8()].chars().rev() {
        if in_cat(LD, d) {
            return true;
        }
        if !in_table(unicode::MN, d) {
            return false;
        }
    }
    false
}

impl Prog {
    fn unwind(sc: &mut Scratch, base: usize) {
        while sc.stack.len() > base {
            match sc.stack.pop().unwrap() {
                Frame::Resume(..) => {}
                Frame::Slot(i, v) => sc.slots[i as usize] = v,
                Frame::Mark(i, v) => sc.marks[i as usize] = v,
                Frame::BehindEnd(v) => sc.behind_end = v,
            }
        }
    }

    /// drop the choice points above 'base' but keep the undo records
    fn cut(sc: &mut Scratch, base: usize) {
        let mut w = base;
        for r in base..sc.stack.len() {
            if !matches!(sc.stack[r], Frame::Resume(..)) {
                sc.stack.swap(w, r);
                w += 1;
            }
        }
        sc.stack.truncate(w);
    }

    fn run(&self, s: &str, sc: &mut Scratch, mut pc: usize, mut pos: usize, steps: &mut u64) -> Option<usize> {
        let base = sc.stack.len();
        let b = s.as_bytes();
        loop {
            *steps += 1;
            // runaway backtracking (stock would hang or overflow its stack): "no match" would
            // silently format differently, so stop the run
            if *steps > 20_000_000 || sc.stack.len() > 4_000_000 {
                eprintln!(
                    "cljfmt: regex {:?} needs too much backtracking on {:?}; giving up",
                    self.pattern,
                    s.chars().take(80).collect::<String>()
                );
                std::process::exit(3);
            }
            let next_char = || if pos < b.len() { s[pos..].chars().next() } else { None };
            let ok = match self.insts[pc] {
                Inst::Char(c) => match next_char() {
                    Some(d) if d == c => {
                        pos += d.len_utf8();
                        true
                    }
                    _ => false,
                },
                Inst::CharCi(c) => match next_char() {
                    Some(d) if d.to_ascii_lowercase() == c => {
                        pos += d.len_utf8();
                        true
                    }
                    _ => false,
                },
                Inst::CharU(c) => match next_char() {
                    Some(d) if d == c || fold(d) == c => {
                        pos += d.len_utf8();
                        true
                    }
                    _ => false,
                },
                Inst::Class(k) => match next_char() {
                    Some(d) if self.classes[k as usize].matches(d) => {
                        pos += d.len_utf8();
                        true
                    }
                    _ => false,
                },
                Inst::Any { dotall, unix } => match next_char() {
                    Some(d) if dotall || if unix { d != '\n' } else { !is_terminator(d) } => {
                        pos += d.len_utf8();
                        true
                    }
                    _ => false,
                },
                Inst::Split(x, y) => {
                    sc.stack.push(Frame::Resume(y, pos));
                    pc = x as usize;
                    continue;
                }
                Inst::Jmp(x) => {
                    pc = x as usize;
                    continue;
                }
                Inst::Save(i) => {
                    let i = i as usize;
                    if i < sc.slots.len() {
                        sc.stack.push(Frame::Slot(i as u32, sc.slots[i]));
                        sc.slots[i] = pos;
                    }
                    true
                }
                Inst::Begin => pos == 0,
                Inst::End => pos == b.len(),
                Inst::Caret { unix } => {
                    if pos == b.len() {
                        false
                    } else if pos == 0 {
                        true
                    } else {
                        let p = s[..pos].chars().next_back().unwrap();
                        if unix {
                            p == '\n'
                        } else {
                            is_terminator(p) && !(p == '\r' && b[pos] == b'\n')
                        }
                    }
                }
                Inst::Dollar { multi, unix } => {
                    let rest = &s[pos..];
                    let mut it = rest.chars();
                    match (it.next(), it.next(), it.next()) {
                        (None, ..) => true,
                        (Some(c), d, e) => {
                            if unix {
                                c == '\n' && (multi || d.is_none())
                            } else if !multi && c == '\r' && d == Some('\n') && e.is_none() {
                                true
                            } else if c == '\n' && pos > 0 && b[pos - 1] == b'\r' {
                                false
                            } else {
                                is_terminator(c) && (multi || d.is_none())
                            }
                        }
                    }
                }
                Inst::Bound { neg } => {
                    let left = match s[..pos].chars().next_back() {
                        Some(c) => bound_word(s, pos - c.len_utf8(), c),
                        None => false,
                    };
                    let right = match next_char() {
                        Some(c) => bound_word(s, pos, c),
                        None => false,
                    };
                    (left != right) != neg
                }
                Inst::LineBreak => match next_char() {
                    Some('\r') => {
                        pos += 1;
                        if pos < b.len() && b[pos] == b'\n' {
                            sc.stack.push(Frame::Resume(pc as u32 + 1, pos));
                            pos += 1;
                        }
                        true
                    }
                    Some(c) if Pred::VertWs.test(c) => {
                        pos += c.len_utf8();
                        true
                    }
                    _ => false,
                },
                Inst::BackRef { group, ci, uni } => {
                    let g = group as usize * 2;
                    if g + 1 >= sc.slots.len() || sc.slots[g] == NONE || sc.slots[g + 1] == NONE || sc.slots[g + 1] < sc.slots[g] {
                        false
                    } else {
                        let want = &s[sc.slots[g]..sc.slots[g + 1]];
                        let mut have = s[pos..].chars();
                        let mut p = pos;
                        let mut ok = true;
                        for w in want.chars() {
                            match have.next() {
                                Some(h)
                                    if h == w
                                        || (ci && h.to_ascii_lowercase() == w.to_ascii_lowercase())
                                        || (ci && uni && fold(h) == fold(w)) =>
                                {
                                    p += h.len_utf8()
                                }
                                _ => {
                                    ok = false;
                                    break;
                                }
                            }
                        }
                        if ok {
                            pos = p;
                        }
                        ok
                    }
                }
                Inst::Look { next, neg } => {
                    let h = sc.stack.len();
                    let found = self.run(s, sc, pc + 1, pos, steps).is_some();
                    if neg {
                        Self::unwind(sc, h);
                    } else if found {
                        Self::cut(sc, h);
                    }
                    if found != neg {
                        pc = next as usize;
                        continue;
                    }
                    false
                }
                Inst::Behind { next, neg, min, max } => {
                    let h = sc.stack.len();
                    sc.stack.push(Frame::BehindEnd(sc.behind_end));
                    let mut found = false;
                    let mut j = pos;
                    let mut n = 0;
                    loop {
                        if n >= min {
                            sc.behind_end = pos;
                            if self.run(s, sc, pc + 1, j, steps).is_some() {
                                found = true;
                                break;
                            }
                        }
                        if n >= max || j == 0 {
                            break;
                        }
                        j -= s[..j].chars().next_back().unwrap().len_utf8();
                        n += 1;
                    }
                    if neg || !found {
                        Self::unwind(sc, h);
                    } else {
                        Self::cut(sc, h);
                    }
                    if found != neg {
                        // restore the enclosing look-behind's end
                        if let Some(Frame::BehindEnd(v)) = sc.stack.get(h) {
                            sc.behind_end = *v;
                        }
                        pc = next as usize;
                        continue;
                    }
                    false
                }
                Inst::CheckBehindEnd => pos == sc.behind_end,
                Inst::Atomic { next } => {
                    let h = sc.stack.len();
                    match self.run(s, sc, pc + 1, pos, steps) {
                        Some(e) => {
                            Self::cut(sc, h);
                            pos = e;
                            pc = next as usize;
                            continue;
                        }
                        None => false,
                    }
                }
                Inst::SetMark(m) => {
                    let m = m as usize;
                    sc.stack.push(Frame::Mark(m as u32, sc.marks[m]));
                    sc.marks[m] = pos;
                    true
                }
                Inst::LoopBack { mark, to } => {
                    if pos != sc.marks[mark as usize] {
                        pc = to as usize;
                        continue;
                    }
                    true
                }
                Inst::Match => return Some(pos),
            };
            if ok {
                pc += 1;
                continue;
            }
            // backtrack
            loop {
                if sc.stack.len() == base {
                    return None;
                }
                match sc.stack.pop().unwrap() {
                    Frame::Resume(p, at) => {
                        pc = p as usize;
                        pos = at;
                        break;
                    }
                    Frame::Slot(i, v) => sc.slots[i as usize] = v,
                    Frame::Mark(i, v) => sc.marks[i as usize] = v,
                    Frame::BehindEnd(v) => sc.behind_end = v,
                }
            }
        }
    }

    fn try_at(&self, s: &str, sc: &mut Scratch, at: usize, steps: &mut u64) -> bool {
        sc.stack.clear();
        sc.slots.clear();
        sc.slots.resize(self.slots, NONE);
        sc.marks.clear();
        sc.marks.resize(self.marks, NONE);
        self.run(s, sc, 0, at, steps).is_some()
    }
}

impl Regex {
    pub fn new(pattern: &str) -> Result<Regex, String> {
        let mut p = Parser {
            t: remove_quoting(pattern.chars().collect()),
            cur: 0,
            flags: 0,
            groups: 0,
            names: Vec::new(),
            original: pattern.to_string(),
            depth: 0,
        };
        let node = p.expr()?;
        if !p.at_end() {
            // only a stray ')' stops the parser early
            return p.error("Unmatched closing ')'");
        }
        let mut c = Compiler { insts: Vec::new(), classes: Vec::new(), marks: 0, has_backref: false };
        if c.emit(&node).is_err() || c.insts.len() > MAX_PROG {
            return p.unsupported("(repetition too large)");
        }
        c.push(Inst::Match);
        let anchored = matches!(c.insts.first(), Some(Inst::Begin));
        let mut prefix = String::new();
        let mut k = usize::from(anchored);
        while let Some(Inst::Char(ch)) = c.insts.get(k) {
            prefix.push(*ch);
            k += 1;
        }
        let prefix_only = matches!(c.insts.get(k), Some(Inst::Match));
        Ok(Regex(Arc::new(Prog {
            pattern: pattern.to_string(),
            slots: if c.has_backref { (p.groups as usize + 1) * 2 } else { 0 },
            marks: c.marks as usize,
            insts: c.insts,
            classes: c.classes,
            anchored,
            prefix,
            prefix_only,
        })))
    }

    pub fn pattern(&self) -> &str {
        &self.0.pattern
    }

    /// Clojure's re-find used as a boolean: does the pattern match anywhere in 's'?
    pub fn find(&self, s: &str) -> bool {
        let p = &*self.0;
        if p.anchored {
            if !s.starts_with(p.prefix.as_str()) {
                return false;
            }
            if p.prefix_only {
                return true;
            }
        }
        SCRATCH.with(|sc| {
            let sc = &mut *sc.borrow_mut();
            let mut steps = 0;
            if p.anchored {
                return p.try_at(s, sc, 0, &mut steps);
            }
            if !p.prefix.is_empty() {
                let mut from = 0;
                while let Some(i) = s[from..].find(p.prefix.as_str()) {
                    let at = from + i;
                    if p.try_at(s, sc, at, &mut steps) {
                        return true;
                    }
                    from = at + s[at..].chars().next().map_or(1, char::len_utf8);
                }
                return false;
            }
            let mut at = 0;
            loop {
                if p.try_at(s, sc, at, &mut steps) {
                    return true;
                }
                match s[at..].chars().next() {
                    Some(c) => at += c.len_utf8(),
                    None => return false,
                }
            }
        })
    }
}
