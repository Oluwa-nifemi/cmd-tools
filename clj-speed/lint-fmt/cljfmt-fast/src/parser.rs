//! Port of rewrite-clj 1.2.50's parser, building a tree::Tree.
//!
//! Line endings must already be normalised (see normalize_reader). Positions for error messages
//! are only computed when an error occurs.
use crate::token;
use crate::trace::{FormatError, Kind};
use crate::tree::*;
use std::borrow::Cow;

type Res<T> = Result<T, Box<FormatError>>;

pub struct Parser<'s> {
    s: &'s str,
    b: &'s [u8],
    pos: usize,
    pub t: Tree<'s>,
    /// nodes whose text is exactly ":as" or ":refer"
    pub as_kws: Vec<Id>,
    pub refer_kws: Vec<Id>,
}

// character classes of ASCII bytes
const WS: u8 = 1; // Character/isWhitespace or comma
const BOUND: u8 = 2; // rewrite-clj boundary?
const KWEND: u8 = 4; // ends a tools.reader token
const NLCOMMA: u8 = 8;
static CLASS: [u8; 256] = {
    let mut t = [0u8; 256];
    let mut i = 0;
    while i < 256 {
        let c = i as u8;
        if (c >= 9 && c <= 13) || (c >= 0x1c && c <= 0x20) || c == b',' { t[i] |= WS }
        if matches!(c, b'"' | b':' | b';' | b'\'' | b'@' | b'^' | b'`' | b'~' | b'(' | b')' | b'[' | b']' | b'{' | b'}' | b'\\') { t[i] |= BOUND }
        if matches!(c, b'"' | b';' | b'^' | b'(' | b')' | b'[' | b']' | b'{' | b'}' | b'\\') { t[i] |= KWEND }
        if c == b'\n' || c == b',' { t[i] |= NLCOMMA }
        i += 1;
    }
    t
};

/// What rewrite-clj's NewlineNormalizingReader does to a string: CR LF, CR FF and a lone CR all
/// become LF.
pub fn normalize_reader(s: &str) -> Cow<'_, str> {
    if !s.as_bytes().contains(&b'\r') { return Cow::Borrowed(s) }
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find('\r') {
        out.push_str(&rest[..i]);
        out.push('\n');
        rest = &rest[i + 1..];
        if rest.starts_with(['\n', '\x0c']) { rest = &rest[1..] }
    }
    out.push_str(rest);
    Cow::Owned(out)
}

/// `a/b`: one slash after a non-empty namespace, a letter after it and no colon. Always valid.
#[inline]
fn plain_qualified(tok: &str) -> bool {
    let b = tok.as_bytes();
    let Some(i) = b.iter().position(|&c| c == b'/') else { return false };
    i > 0
        && b.get(i + 1).is_some_and(u8::is_ascii_alphabetic)
        && !b[i + 1..].iter().any(|&c| c == b'/' || c == b':')
        && !b[..i].contains(&b':')
}

/// Parses all forms; the tree's root is a Forms node.
pub fn parse(src: &str) -> Res<Parser<'_>> {
    let mut p = Parser { s: src, b: src.as_bytes(), pos: 0, t: Tree::new(src), as_kws: vec![], refer_kws: vec![] };
    loop {
        match p.parse_next(0)? {
            NIL => return Ok(p),
            id => p.t.append_child(ROOT, id),
        }
    }
}

impl<'s> Parser<'s> {
    /// 1-based line and column (in UTF-16 units) of the reader after consuming everything before pos
    fn at(&self) -> (usize, usize) {
        let before = &self.s[..self.pos];
        let line = before.bytes().filter(|&c| c == b'\n').count() + 1;
        let start = before.rfind('\n').map_or(0, |i| i + 1);
        (line, utf16_len(&before[start..]) + 1)
    }
    #[inline]
    fn peek(&self) -> Option<u8> { self.b.get(self.pos).copied() }
    fn char_at(&self, pos: usize) -> Option<char> { self.s[pos..].chars().next() }

    /// Advances over everything that is not whitespace, not a boundary (but colon and quote are
    /// allowed if suffix is set).
    #[inline]
    fn read_to_boundary(&mut self, suffix: bool) {
        while let Some(&c) = self.b.get(self.pos) {
            if c < 0x80 {
                if CLASS[c as usize] & (WS | BOUND) != 0 && !(suffix && (c == b':' || c == b'\'')) { return }
                self.pos += 1;
            } else {
                let ch = self.char_at(self.pos).unwrap();
                if is_java_whitespace(ch) { return }
                self.pos += ch.len_utf8();
            }
        }
    }

    /// parse-next: returns NIL at the end of input at top level, or after consuming the closing
    /// delimiter delim (0 = none).
    fn parse_next(&mut self, delim: u8) -> Res<Id> {
        let start = self.pos;
        let c = match self.peek() {
            None => {
                if delim != 0 {
                    let (l, c) = self.at();
                    return Err(token::eof_in_coll(l, c));
                }
                return Ok(NIL);
            }
            Some(c) => c,
        };
        let class = CLASS[c as usize];
        if class & WS != 0 {
            if class & NLCOMMA != 0 {
                while self.peek() == Some(c) { self.pos += 1 }
                let tag = if c == b'\n' { Tag::Newline } else { Tag::Comma };
                return Ok(self.t.add(tag, Leaf::None, start, self.pos));
            }
            return Ok(self.read_spaces(start));
        }
        if c == delim && delim != 0 {
            self.pos += 1;
            return Ok(NIL);
        }
        match c {
            b'(' => self.parse_delim(Tag::List, 1, b')'),
            b'[' => self.parse_delim(Tag::Vector, 1, b']'),
            b'{' => self.parse_delim(Tag::Map, 1, b'}'),
            b')' | b']' | b'}' => {
                let (l, col) = self.at();
                Err(token::unmatched_delimiter(c as char, l, col))
            }
            b'"' => {
                let multi = self.read_string(false)?;
                Ok(self.t.add(if multi { Tag::MultiLine } else { Tag::Token }, Leaf::Str, start, self.pos))
            }
            b':' => self.parse_keyword(start),
            b';' => Ok(self.read_comment(start)),
            b'^' => self.parse_printables(Tag::Meta, 1, 2, delim, Kind::Meta),
            b'\'' => self.parse_printables(Tag::Quote, 1, 1, delim, Kind::Quote),
            b'`' => self.parse_printables(Tag::SyntaxQuote, 1, 1, delim, Kind::SyntaxQuote),
            b'@' => self.parse_printables(Tag::Deref, 1, 1, delim, Kind::Deref),
            b'~' => {
                if self.b.get(self.pos + 1) == Some(&b'@') {
                    self.parse_printables(Tag::UnquoteSplicing, 2, 1, delim, Kind::UnquoteSplicing)
                } else {
                    self.parse_printables(Tag::Unquote, 1, 1, delim, Kind::Unquote)
                }
            }
            b'#' => self.parse_sharp(start, delim),
            _ if c < 0x80 => self.parse_token(start),
            _ => {
                if is_java_whitespace(self.char_at(start).unwrap()) { return Ok(self.read_spaces(start)) }
                self.parse_token(start)
            }
        }
    }

    fn read_spaces(&mut self, start: usize) -> Id {
        while let Some(c) = self.peek() {
            if c < 0x80 {
                if CLASS[c as usize] & (WS | NLCOMMA) != WS { break }
                self.pos += 1;
            } else {
                let ch = self.char_at(self.pos).unwrap();
                if !is_java_whitespace(ch) { break }
                self.pos += ch.len_utf8();
            }
        }
        self.t.add(Tag::Whitespace, Leaf::None, start, self.pos)
    }
    fn read_comment(&mut self, start: usize) -> Id {
        self.pos = match self.s[self.pos..].find('\n') {
            Some(i) => self.pos + i + 1,
            None => self.b.len(),
        };
        self.t.add(Tag::Comment, Leaf::None, start, self.pos)
    }

    /// At the opening quote; returns whether the string spans several lines.
    fn read_string(&mut self, regex: bool) -> Res<bool> {
        let mut multi = false;
        let mut i = self.pos + 1;
        loop {
            match self.b.get(i) {
                None => {
                    self.pos = self.b.len();
                    let (l, c) = self.at();
                    return Err(if regex { token::eof_in_regex(l, c) } else { token::eof_in_string(l, c) });
                }
                Some(b'"') => {
                    self.pos = i + 1;
                    return Ok(multi);
                }
                // an escaped newline still separates lines
                Some(b'\\') => {
                    i += 1;
                    while self.b.get(i) == Some(&b'\n') {
                        multi = true;
                        i += 1;
                    }
                    if i < self.b.len() { i += 1 }
                }
                Some(b'\n') => {
                    multi = true;
                    i += 1;
                }
                _ => i += 1,
            }
        }
    }

    fn parse_delim(&mut self, tag: Tag, open: usize, close: u8) -> Res<Id> {
        let id = self.t.add(tag, Leaf::None, self.pos, self.pos);
        self.pos += open;
        loop {
            let kid = self.parse_next(close)?;
            if kid == NIL { return Ok(id) }
            self.t.append_child(id, kid);
        }
    }

    /// reader/read-n: reads until n values that are not whitespace, comment or #_ were read.
    fn read_n(&mut self, id: Id, n: usize, delim: u8, kind: Kind) -> Res<()> {
        let mut count = 0;
        while count < n {
            let kid = self.parse_next(delim)?;
            if kid == NIL {
                let (l, c) = self.at();
                return Err(token::node_expects(kind, l, c));
            }
            if !self.t.tag(kid).is_printable_only() { count += 1 }
            self.t.append_child(id, kid);
        }
        Ok(())
    }
    fn parse_printables(&mut self, tag: Tag, skip: usize, n: usize, delim: u8, kind: Kind) -> Res<Id> {
        let id = self.t.add(tag, Leaf::None, self.pos, self.pos);
        self.pos += skip;
        self.read_n(id, n, delim, kind)?;
        Ok(id)
    }

    fn parse_sharp(&mut self, start: usize, delim: u8) -> Res<Id> {
        match self.b.get(start + 1) {
            None => {
                self.pos += 1;
                let (l, c) = self.at();
                Err(token::eof_after_sharp(l, c))
            }
            Some(b'#') => self.parse_token(start),
            Some(b'!') => Ok(self.read_comment(start)),
            Some(b'{') => self.parse_delim(Tag::Set, 2, b'}'),
            Some(b'(') => self.parse_delim(Tag::Fn, 2, b')'),
            Some(b'"') => {
                self.pos += 1;
                self.read_string(true)?;
                Ok(self.t.add(Tag::Regex, Leaf::None, start, self.pos))
            }
            Some(b'^') => self.parse_printables(Tag::RawMeta, 2, 2, delim, Kind::RawMeta),
            Some(b'\'') => self.parse_printables(Tag::Var, 2, 1, delim, Kind::Var),
            Some(b'=') => self.parse_printables(Tag::Eval, 2, 1, delim, Kind::Eval),
            Some(b'_') => self.parse_printables(Tag::Uneval, 2, 1, delim, Kind::Uneval),
            Some(b':') => self.parse_namespaced_map(start, delim),
            Some(b'?') => {
                let id = self.t.add(Tag::ReaderMacro, Leaf::None, start, start);
                match self.b.get(start + 2) {
                    Some(b'(') => {
                        self.pos += 2;
                        let q = self.t.add(Tag::Token, Leaf::Symbol, start + 1, self.pos);
                        self.t.append_child(id, q);
                    }
                    Some(b'@') => {
                        self.pos += 3;
                        let q = self.t.add(Tag::Token, Leaf::Symbol, start + 1, self.pos);
                        self.t.append_child(id, q);
                    }
                    _ => {
                        self.pos += 1;
                        self.read_n(id, 1, delim, Kind::CondTag)?;
                    }
                }
                self.read_n(id, 1, delim, Kind::CondBody)?;
                Ok(id)
            }
            _ => self.parse_printables(Tag::ReaderMacro, 1, 2, delim, Kind::ReaderMacro),
        }
    }

    fn parse_namespaced_map(&mut self, start: usize, delim: u8) -> Res<Id> {
        let id = self.t.add(Tag::NamespacedMap, Leaf::None, start, start);
        self.pos += 2;
        let colons = self.pos;
        while self.peek() == Some(b':') { self.pos += 1 }
        let auto = self.pos - colons == 1;
        let prefix = self.pos;
        self.read_to_boundary(false);
        if !auto && prefix == self.pos {
            let (l, c) = self.at();
            return Err(token::nsmap_no_namespace(l, c));
        }
        // rewrite-clj drops all but one of three or more colons
        let from = if auto { colons - 1 } else { prefix - 1 };
        let q = self.t.add(Tag::MapQualifier, Leaf::None, from, self.pos);
        self.t.append_child(id, q);
        loop {
            let kid = self.parse_next(delim)?;
            if kid != NIL {
                self.t.append_child(id, kid);
                if self.t.is_ws(kid) { continue }
                if self.t.tag(kid) == Tag::Map { return Ok(id) }
            }
            let (l, c) = self.at();
            return Err(token::nsmap_no_map(l, c));
        }
    }

    fn parse_keyword(&mut self, start: usize) -> Res<Id> {
        self.pos += 1;
        let auto = match self.peek() {
            None => {
                let (l, c) = self.at();
                return Err(token::eof_in_keyword(l, c));
            }
            Some(b':') => true,
            _ => false,
        };
        if auto { self.pos += 1 }
        let from = self.pos;
        while let Some(c) = self.peek() {
            if c < 0x80 {
                if CLASS[c as usize] & (WS | KWEND) != 0 || matches!(c, b'@' | b'`' | b'~') { break }
                self.pos += 1;
            } else {
                let ch = self.char_at(self.pos).unwrap();
                if is_java_whitespace(ch) { break }
                self.pos += ch.len_utf8();
            }
        }
        let tok = &self.s[from..self.pos];
        let stop = self.char_at(self.pos);
        let bad = matches!(stop, Some('@' | '`' | '~'));
        // an ordinary name followed by an ordinary end needs no further checks
        if tok.is_empty() || bad || tok.bytes().any(|c| c == b':' || c == b'/') {
            if let Some(c) = stop {
                if bad || (tok.is_empty() && (c == ',' || is_java_whitespace(c))) {
                    self.pos += c.len_utf8();
                    let (l, col) = self.at();
                    return Err(if bad { token::keyword_bad_char(c, l, col) } else { token::single_colon(l, col) });
                }
            }
            if tok.is_empty() && stop.is_none() {
                let (l, col) = self.at();
                return Err(token::keyword_eof_at_start(l, col));
            }
            // the position is expensive: computed only for a keyword that is rejected
            if !plain_qualified(tok) && token::check_keyword(tok, auto, 0, 0).is_err() {
                let (l, col) = self.at();
                token::check_keyword(tok, auto, l, col)?;
            }
        }
        let id = self.t.add(Tag::Token, Leaf::Keyword, start, self.pos);
        if !auto {
            if tok == "as" { self.as_kws.push(id) } else if tok == "refer" { self.refer_kws.push(id) }
        }
        Ok(id)
    }

    fn parse_token(&mut self, start: usize) -> Res<Id> {
        let c = self.char_at(start).unwrap();
        self.pos += c.len_utf8();
        if c == '\\' {
            // read-to-char-boundary
            if let Some(c2) = self.char_at(self.pos) {
                self.pos += c2.len_utf8();
                if c2 != '\\' {
                    // the second UTF-16 unit of an astral character is not a boundary either
                    self.read_to_boundary(false);
                }
            }
            token::check_edn(&self.s[start..self.pos])?;
            return Ok(self.t.add(Tag::Token, Leaf::Other, start, self.pos));
        }
        self.read_to_boundary(false);
        let tok = &self.s[start..self.pos];
        let digit = |c: Option<char>| c.is_some_and(token::java_is_digit);
        if c == '#' || digit(Some(c)) || ((c == '+' || c == '-') && digit(tok[1..].chars().next())) {
            token::check_edn(tok)?;
            return Ok(self.t.add(Tag::Token, Leaf::Other, start, self.pos));
        }
        if matches!(tok, "nil" | "true" | "false") {
            return Ok(self.t.add(Tag::Token, Leaf::Other, start, self.pos));
        }
        token::check_symbol(tok)?;
        if matches!(self.peek(), Some(b':' | b'\'')) {
            self.read_to_boundary(true);
            token::check_symbol_suffix(&self.s[start..self.pos])?;
        }
        Ok(self.t.add(Tag::Token, Leaf::Symbol, start, self.pos))
    }
}
