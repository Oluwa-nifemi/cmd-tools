//! Port of cljfmt.core's reformat-string. Every pass below corresponds to the function of the same
//! name in cljfmt/src/cljfmt/core.cljc and visits nodes in the same order.
use crate::options::*;
use crate::parser::{normalize_reader, parse, Parser};
use crate::sexpr;
use crate::trace::FormatError;
use crate::tree::*;
use std::borrow::Cow;
use std::collections::HashMap;
use std::rc::Rc;

type Res<T> = Result<T, Box<FormatError>>;

/// Rules of :indents, flattened in evaluation order and indexed by key.
pub struct Rules {
    flat: Vec<(usize, Rule)>,
    by_name: HashMap<String, Vec<u32>>,
    by_qualified: HashMap<(String, String), Vec<u32>>,
    /// rules with regex or pair keys
    other: Vec<(usize, Vec<u32>)>,
    keys: Vec<Key>,
    /// depths > 0 at which some rule looks
    depths: Vec<i64>,
    /// the largest child index that any rule compares with
    max_idx: i64,
}

impl Rules {
    pub fn new(opts: &Options) -> Rules {
        let mut r = Rules { flat: vec![], by_name: HashMap::new(), by_qualified: HashMap::new(), other: vec![], keys: vec![], depths: vec![], max_idx: 1 };
        for (k, (key, rules)) in opts.indents.iter().enumerate() {
            let from = r.flat.len() as u32;
            for rule in rules {
                match *rule {
                    Rule::Inner { depth, idx } => {
                        if depth > 0 && !r.depths.contains(&depth) { r.depths.push(depth) }
                        r.max_idx = r.max_idx.max(idx.map_or(0, |i| i.saturating_add(1)));
                    }
                    Rule::Block { idx } => r.max_idx = r.max_idx.max(idx),
                    Rule::Default => {}
                }
                r.flat.push((k, rule.clone()));
            }
            let ids: Vec<u32> = (from..r.flat.len() as u32).collect();
            match key {
                Key::Sym { ns: None, name } => r.by_name.entry(name.clone()).or_default().extend(ids),
                Key::Sym { ns: Some(ns), name } => r.by_qualified.entry((ns.clone(), name.clone())).or_default().extend(ids),
                _ => r.other.push((k, ids)),
            }
            r.keys.push(key.clone());
        }
        r.depths.sort();
        r
    }
}

fn rule_depth(r: &Rule) -> i64 {
    match r { Rule::Inner { depth, .. } => (*depth).max(0), _ => 0 }
}

/// What z/sexpr of the ns name gives.
pub enum NsName {
    None,
    Name(String),
    /// a value on which clojure.core/name throws; holds its Java class
    Bad(String),
}

/// For one symbol: the rules to try, ascending. The flag marks rules whose key raises an exception
/// when it is compared with the symbol; err is that exception.
#[derive(Default)]
struct Found {
    rules: Vec<(u32, bool)>,
    err: Option<Box<FormatError>>,
}
type Matches = Rc<Found>;

struct Ctx<'a, 's> {
    t: Tree<'s>,
    opts: &'a Options,
    rules: &'a Rules,
    alias: HashMap<String, String>,
    refer: HashMap<String, String>,
    ns_name: NsName,
    cache: HashMap<&'s str, Matches, Fx>,
    start: Id,
}

#[derive(Default, Clone, Copy)]
pub struct Fx;
pub struct FxH(u64);
impl std::hash::BuildHasher for Fx {
    type Hasher = FxH;
    fn build_hasher(&self) -> FxH { FxH(0) }
}
impl std::hash::Hasher for FxH {
    fn write(&mut self, b: &[u8]) {
        for c in b.chunks(8) {
            let mut x = [0u8; 8];
            x[..c.len()].copy_from_slice(c);
            self.0 = (self.0.rotate_left(5) ^ u64::from_le_bytes(x)).wrapping_mul(0x517cc1b727220a95);
        }
    }
    fn finish(&self) -> u64 { self.0 ^ (self.0 >> 29) }
}

/// The result of formatting: None if the text did not change.
pub fn reformat_string(original: &str, opts: &Options, rules: &Rules) -> Res<Option<String>> {
    // wrap-normalize-newlines
    let bytes = original.as_bytes();
    let has_cr = bytes.contains(&b'\r');
    let crlf = has_cr && match original.find('\n') { Some(i) => i > 0 && bytes[i - 1] == b'\r', None => false };
    let text: Cow<str> = if has_cr { Cow::Owned(original.replace("\r\n", "\n")) } else { Cow::Borrowed(original) };
    let src = normalize_reader(&text);
    let mut out = String::with_capacity(src.len() + src.len() / 16 + 64);
    let ctx = reformat_form(parse(&src)?, opts, rules)?;
    ctx.write(ROOT, &mut out);
    if opts.normalize_newlines_at_file_end {
        let blank = out.chars().all(is_java_whitespace);
        out.truncate(out.trim_end_matches(is_java_whitespace).len());
        if !blank { out.push('\n') }
    }
    if crlf { out = out.replace('\n', "\r\n") }
    Ok(if out == original { None } else { Some(out) })
}

fn reformat_form<'s>(p: Parser<'s>, opts: &Options, rules: &Rules) -> Res<Tree<'s>> {
    // z/of-node starts at the first child that is not whitespace or a comment
    let first = p.t.down(ROOT);
    let mut c = Ctx { start: if first == NIL { ROOT } else { first }, t: p.t, opts, rules, alias: HashMap::new(), refer: HashMap::new(), ns_name: NsName::None, cache: HashMap::with_hasher(Fx) };
    if let Some(req) = c.ns_require_form()? {
        // (find-all req-zloc as-keyword?) takes the sexpr of every token to the end of the file
        if c.t.src.as_bytes().contains(&b'\\') { c.check_strings_after(req)? }
        for id in p.as_kws { if id > req { c.as_mapping(id)? } }
        for id in p.refer_kws { if id > req { c.refer_mapping(id)? } }
    }
    c.alias.extend(opts.alias_map.iter().cloned());
    c.refer.extend(opts.refer_map.iter().cloned());
    c.ns_name = c.find_namespace()?;

    if opts.sort_ns_references { c.sort_ns_references()? }
    if opts.split_keypairs_over_multiple_lines { c.split_keypairs() }
    if opts.remove_consecutive_blank_lines { c.remove_consecutive_blank_lines() }
    if opts.remove_surrounding_whitespace { c.remove_surrounding_whitespace() }
    if opts.insert_missing_whitespace { c.insert_missing_whitespace() }
    if opts.remove_multiple_non_indenting_spaces { c.remove_multiple_non_indenting_spaces() }
    if opts.indentation {
        c.unindent();
        c.indent()?;
    }
    if opts.align_map_columns { c.align_map_columns()? }
    if opts.align_form_columns { c.align_form_columns()? }
    if opts.remove_trailing_whitespace { c.remove_trailing_whitespace() }
    if opts.remove_blank_lines_in_forms { c.remove_blank_lines_in_forms()? }
    Ok(c.t)
}

/// transform + edit-all with z/next*: visits every node from the start location; the body gets the
/// location and evaluates to the location to go on from.
macro_rules! edit_all {
    ($c:ident, $z:ident, $test:expr, $body:expr) => {{
        let mut $z = $c.start();
        while $z != NIL {
            if $test { $z = $body; }
            $z = $c.t.next_raw($z);
        }
    }};
}

impl<'a, 's> Ctx<'a, 's> {
    /// each transform builds a new zipper, so the start is looked up again
    fn start(&self) -> Id {
        let d = self.t.down(ROOT);
        if d == NIL { ROOT } else { d }
    }

    // ---- symbols and form matching

    /// The symbol at a location (nil allowed), as token text; Err(text) if a namespaced map
    /// changes its namespace.
    fn symbol_text(&self, id: Id) -> Option<Result<&'s str, String>> {
        if id == NIL { return None }
        let x = &self.t.n[id as usize];
        if x.leaf != Leaf::Symbol { return None }
        let text = self.t.text(id);
        match sexpr::map_qualified_symbol(&self.t, id) {
            None => Some(Ok(text)),
            Some(s) => Some(Err(s)),
        }
    }
    fn skip_meta(&self, id: Id) -> Id {
        if id != NIL && matches!(self.t.tag(id), Tag::Meta | Tag::RawMeta) { self.t.right(self.t.down(id)) } else { id }
    }
    /// reader-conditional?
    fn is_reader_conditional(&self, id: Id) -> Res<bool> {
        if !self.t.is(id, Tag::ReaderMacro) { return Ok(false) }
        let d = self.skip_meta(self.t.down(id));
        // token-value takes the sexpr, so a string tag with a bad escape fails here
        if self.t.is(d, Tag::Token) && self.t.n[d as usize].leaf == Leaf::Str { sexpr::check_string(&self.t, d)? }
        Ok(self.t.is(d, Tag::Token) && matches!(self.t.text(d), "?" | "?@" | "\"?\"" | "\"?@\"" | "\\?"))
    }
    fn first_symbol_in_reader_conditional(&self, id: Id) -> Res<Id> {
        if !self.is_reader_conditional(id)? { return Ok(NIL) }
        let t = &self.t;
        let mut k = t.down(t.right(t.down(id)));
        while k != NIL && t.n[k as usize].leaf != Leaf::Keyword { k = t.right(k) }
        if k == NIL { return Ok(NIL) }
        // z/next; at the end it stays where it is
        let v = t.next_in_skip(NIL, k);
        let v = self.skip_meta(if v == NIL { k } else { v });
        Ok(if t.is(v, Tag::Token) { v } else { NIL })
    }
    /// form-symbol: the node that holds the symbol, or NIL.
    fn form_symbol(&self, id: Id) -> Res<Id> {
        let l = self.t.leftmost(id);
        if l == NIL { return Ok(NIL) }
        let mut v = self.skip_meta(l);
        if !self.t.is(v, Tag::Token) {
            v = self.first_symbol_in_reader_conditional(l)?;
            if v == NIL { return Ok(NIL) }
        }
        // or: of the tokens only nil and false fall through to the reader conditional, which l is not
        match self.t.n[v as usize].leaf {
            Leaf::Symbol => return Ok(v),
            // token-value takes the sexpr, which fails for bad escapes
            Leaf::Str => sexpr::check_string(&self.t, v)?,
            _ => {}
        }
        Ok(NIL)
    }

    /// fully-qualified-symbol as (namespace, name) and the symbol's own namespace
    fn qualify<'x>(&'x self, sym: &'x str) -> Res<(Option<&'x str>, &'x str, Option<&'x str>)> {
        let (ns, name) = sexpr::split_symbol(sym);
        if let Some(ns) = ns {
            return Ok((Some(self.alias.get(ns).map_or(ns, |s| s.as_str())), name, Some(ns)));
        }
        if let Some(ns) = self.refer.get(sym) { return Ok((Some(ns), name, None)) }
        match &self.ns_name {
            NsName::None => Ok((None, name, None)),
            NsName::Name(n) => Ok((Some(n), name, None)),
            NsName::Bad(class) => Err(sexpr::class_cast_named(class)),
        }
    }
    fn part_matches(part: &Part, s: Option<&str>) -> Res<bool> {
        match (part, s) {
            (Part::Name(n), Some(s)) => Ok(n == s),
            (Part::Name(_), None) => Ok(false),
            (Part::Re(r), Some(s)) => Ok(r.find(s)),
            (Part::Re(_), None) => Err(sexpr::re_find_nil()),
        }
    }
    /// form-matches-key? for a known symbol
    fn sym_matches(&self, sym: &str, key: &Key) -> Res<bool> {
        let (full_ns, name, own_ns) = self.qualify(sym)?;
        Ok(match key {
            Key::Pair(a, b) => Self::part_matches(a, full_ns.or(own_ns))? && Self::part_matches(b, Some(name))?,
            Key::Re(r) => r.find(name),
            Key::Sym { ns: Some(ns), name: n } => full_ns == Some(ns.as_str()) && n == name,
            Key::Sym { ns: None, name: n } => n == name,
        })
    }
    fn form_matches_key(&self, id: Id, key: &Key) -> Res<bool> {
        let s = self.form_symbol(id)?;
        match self.symbol_text(s) {
            None => Ok(false),
            Some(Ok(t)) => self.sym_matches(t, key),
            Some(Err(t)) => self.sym_matches(&t, key),
        }
    }

    fn all_failing(&self, e: Box<FormatError>) -> Found {
        Found { rules: (0..self.rules.flat.len() as u32).map(|r| (r, true)).collect(), err: Some(e) }
    }
    fn find_rules(&self, sym: &str) -> Found {
        let (full_ns, name, _) = match self.qualify(sym) {
            Ok(q) => q,
            Err(e) => return self.all_failing(e),
        };
        let mut found = Found::default();
        if let Some(ids) = self.rules.by_name.get(name) { found.rules.extend(ids.iter().map(|&r| (r, false))) }
        if let Some(ns) = full_ns {
            if !self.rules.by_qualified.is_empty() {
                if let Some(ids) = self.rules.by_qualified.get(&(ns.to_string(), name.to_string())) { found.rules.extend(ids.iter().map(|&r| (r, false))) }
            }
        }
        for (k, ids) in &self.rules.other {
            match self.sym_matches(sym, &self.rules.keys[*k]) {
                Ok(true) => found.rules.extend(ids.iter().map(|&r| (r, false))),
                Ok(false) => {}
                Err(e) => {
                    found.rules.extend(ids.iter().map(|&r| (r, true)));
                    found.err = Some(e);
                }
            }
        }
        found.rules.sort_unstable();
        found
    }
    fn rules_at(&mut self, id: Id) -> Option<Matches> {
        let s = match self.form_symbol(id) {
            Ok(s) => s,
            Err(e) => return Some(Rc::new(self.all_failing(e))),
        };
        match self.symbol_text(s)? {
            Ok(t) => {
                if let Some(m) = self.cache.get(t) { return Some(m.clone()) }
                let m = Rc::new(self.find_rules(t));
                self.cache.insert(t, m.clone());
                Some(m)
            }
            Err(t) => Some(Rc::new(self.find_rules(&t))),
        }
    }

    // ---- namespace, aliases and refers

    /// ns-form? for a child of the root
    fn is_ns_form(&self, id: Id) -> bool {
        if !self.t.is(id, Tag::List) || self.t.parent(id) != ROOT { return false }
        let d = self.t.down(id);
        d != NIL && self.t.n[d as usize].leaf == Leaf::Symbol && self.t.text(d) == "ns"
    }
    fn find_namespace(&self) -> Res<NsName> {
        let mut z = self.t.down(ROOT);
        while z != NIL && !self.is_ns_form(z) { z = self.t.right(z) }
        if z == NIL { return Ok(NsName::None) }
        let sym = self.t.down(z);
        let n = self.t.next_in_skip(NIL, sym);
        sexpr::ns_name(&self.t, if n == NIL { sym } else { n })
    }
    fn first_child_sexpr_is(&self, id: Id, kw: &str) -> Res<bool> {
        match sexpr::first_printable_child(&self.t, id)? {
            NIL => Ok(false),
            c => Ok(self.t.n[c as usize].leaf == Leaf::Keyword && self.t.text(c) == kw && sexpr::map_qualifier(&self.t, c).is_none()),
        }
    }
    /// The first node of an ns form that satisfies ns-require-form?
    fn ns_require_form(&self) -> Res<Option<Id>> {
        let mut top = self.start;
        while top != NIL && top != ROOT {
            // ns-form? takes the sexpr of the first token of every top-level list
            if self.t.tag(top) == Tag::List {
                let d = self.t.down(top);
                if d != NIL && self.t.tag(d) == Tag::Token && self.t.n[d as usize].leaf == Leaf::Str {
                    sexpr::check_string(&self.t, d)?;
                }
            }
            if self.is_ns_form(top) {
                let mut z = top;
                while z != NIL {
                    if self.t.tag(z).is_inner() && self.first_child_sexpr_is(z, ":require")? { return Ok(Some(z)) }
                    z = self.t.next_in_skip(top, z);
                }
            }
            top = self.t.right(top);
        }
        Ok(None)
    }
    /// Takes the sexpr of all string tokens after a node, in document order (ids are assigned in
    /// that order while parsing).
    fn check_strings_after(&self, id: Id) -> Res<()> {
        for (i, x) in self.t.n.iter().enumerate().skip(id as usize + 1) {
            if x.leaf == Leaf::Str && x.tag == Tag::Token { sexpr::check_string(&self.t, i as Id)? }
        }
        Ok(())
    }
    fn in_ns_form(&self, mut id: Id) -> bool {
        loop {
            let p = self.t.parent(id);
            if p == NIL { return false }
            if p == ROOT { return self.is_ns_form(id) }
            id = p;
        }
    }
    /// leftmost-symbol
    fn leftmost_symbol(&self, id: Id) -> Id {
        let mut z = self.t.leftmost(id);
        while z != NIL {
            let v = self.skip_meta(z);
            if v != NIL && self.t.n[v as usize].leaf == Leaf::Symbol { return z }
            z = self.t.right(z);
        }
        NIL
    }
    /// ns-require-form-parent + join-ns-str
    fn joined_ns(&self, kw: Id, current: &str) -> Res<String> {
        let gp = self.t.up(self.t.up(kw));
        if gp != NIL {
            // ns-require-form? evaluates child-sexprs only inside an ns form
            let is_req = self.t.tag(gp).is_inner() && self.in_ns_form(gp) && self.first_child_sexpr_is(gp, ":require")?;
            if !is_req && matches!(self.t.tag(gp), Tag::Vector | Tag::List) {
                let c = sexpr::first_printable_child(&self.t, gp)?;
                if c != NIL {
                    if let Some(s) = sexpr::truthy_str(&self.t, c)? { return Ok(format!("{s}.{current}")) }
                }
            }
        }
        Ok(current.to_string())
    }
    fn as_mapping(&mut self, kw: Id) -> Res<()> {
        if sexpr::map_qualifier(&self.t, kw).is_some() { return Ok(()) }
        let r = self.t.right(kw);
        let alias = if r == NIL { None } else { sexpr::eval_symbol(&self.t, r)? };
        let l = self.leftmost_symbol(kw);
        let current = if l == NIL { None } else { sexpr::eval_symbol(&self.t, l)? };
        let ns = self.joined_ns(kw, current.as_deref().unwrap_or(""))?;
        if let (Some(a), Some(_)) = (alias, current) { self.alias.insert(a, ns); }
        Ok(())
    }
    fn refer_mapping(&mut self, kw: Id) -> Res<()> {
        if sexpr::map_qualifier(&self.t, kw).is_some() { return Ok(()) }
        let r = self.t.right(kw);
        let names = if r == NIL { None } else { sexpr::eval_vector_strs(&self.t, r)? };
        let l = self.leftmost_symbol(kw);
        let current = if l == NIL { None } else { sexpr::eval_symbol(&self.t, l)? };
        let ns = self.joined_ns(kw, current.as_deref().unwrap_or(""))?;
        if let (Some(names), Some(_)) = (names, current) {
            for n in names { self.refer.insert(n, ns.clone()); }
        }
        Ok(())
    }

    // ---- sort-ns-references

    fn sort_ns_references(&mut self) -> Res<()> {
        let mut z = self.start();
        while z != NIL && z != ROOT {
            if self.is_ns_form(z) {
                let mut k = self.t.first(z);
                while k != NIL {
                    if self.t.tag(k) == Tag::List {
                        sexpr::check(&self.t, k)?;
                        let f = sexpr::first_printable_child(&self.t, k)?;
                        if f != NIL && self.t.n[f as usize].leaf == Leaf::Keyword
                            && matches!(self.t.text(f), ":import" | ":require" | ":require-macros" | ":use") {
                            self.sort_arguments(k);
                        }
                    }
                    k = self.t.right_raw(k);
                }
            }
            z = self.t.right_raw(z);
        }
        Ok(())
    }
    fn node_sort_string(&self, nodes: &[Id]) -> Vec<u16> {
        let mut s = String::new();
        for &n in nodes {
            match self.t.tag(n) {
                tag if tag.is_ws_or_comment() => {}
                Tag::Meta => {
                    let first = self.t.first(n);
                    let mut c = self.t.right_raw(first);
                    while c != NIL { self.t.write(c, &mut s); c = self.t.right_raw(c) }
                }
                _ => self.t.write(n, &mut s),
            }
        }
        s.retain(|c| !matches!(c, '[' | ']' | '(' | ')' | '{' | '}'));
        s.trim_matches(is_java_whitespace).to_lowercase().encode_utf16().collect()
    }
    fn sort_arguments(&mut self, list: Id) {
        // add-newlines-after-comments
        let mut nodes: Vec<Id> = Vec::new();
        let mut k = self.t.first(list);
        while k != NIL {
            nodes.push(k);
            let next = self.t.right_raw(k);
            if self.t.tag(k) == Tag::Comment { let nl = self.t.newlines(1); nodes.push(nl) }
            k = next;
        }
        // find-elements-with-comments: (CNS*)*E(S*C)?
        let class: Vec<u8> = nodes.iter().map(|&n| match self.t.tag(n) {
            Tag::Whitespace | Tag::Comma => b'S',
            Tag::Comment => b'C',
            Tag::Newline => b'N',
            _ => b'E',
        }).collect();
        let at = |i: usize| class.get(i).copied().unwrap_or(0);
        let mut found: Vec<(usize, usize)> = Vec::new();
        let mut i = 0;
        while i < class.len() {
            let mut j = i;
            while at(j) == b'C' && at(j + 1) == b'N' {
                j += 2;
                while at(j) == b'S' { j += 1 }
            }
            if at(j) != b'E' { i += 1; continue }
            j += 1;
            let mut e = j;
            while at(e) == b'S' { e += 1 }
            if at(e) == b'C' { j = e + 1 }
            found.push((i, j));
            i = j;
        }
        let args = if found.is_empty() { &found[..] } else { &found[1..] };
        let mut sorted: Vec<(Vec<u16>, (usize, usize))> = args.iter().map(|&(a, b)| (self.node_sort_string(&nodes[a..b]), (a, b))).collect();
        sorted.sort_by(|x, y| x.0.cmp(&y.0));
        // splice-into
        let mut out: Vec<Id> = Vec::with_capacity(nodes.len());
        let mut i = 0;
        for (&(a, b), (_, (sa, sb))) in args.iter().zip(&sorted) {
            out.extend_from_slice(&nodes[i..a]);
            out.extend_from_slice(&nodes[*sa..*sb]);
            i = b;
        }
        // splice-into ends after the last splice: what follows the last argument is dropped, and a
        // list without arguments is emptied altogether
        // remove-newlines-after-comments
        let mut kids: Vec<Id> = Vec::with_capacity(out.len());
        for (i, &n) in out.iter().enumerate() {
            if i > 0 && self.t.tag(out[i - 1]) == Tag::Comment && self.t.tag(n) == Tag::Newline { continue }
            kids.push(n);
        }
        self.t.set_children(list, &kids);
    }

    // ---- split-keypairs-over-multiple-lines

    fn split_keypairs(&mut self) {
        // The passes only insert line breaks before keys, so maps can be handled one by one.
        let mut m = self.start();
        while m != NIL {
            if self.t.tag(m) == Tag::Map {
                let mut k = self.t.first(m);
                let mut idx = 0;
                let mut has_left = false;
                let mut broken = false; // a line break since the last element
                while k != NIL {
                    let tag = self.t.tag(k);
                    if tag.is_ws_or_comment() {
                        broken |= self.t.is_line_break(k);
                    } else {
                        if tag != Tag::Uneval {
                            if idx % 2 == 0 && has_left && !broken {
                                let nl = self.t.newlines(1);
                                self.t.insert_left(k, nl);
                            }
                            idx += 1;
                        }
                        has_left = true;
                        broken = false;
                    }
                    k = self.t.right_raw(k);
                }
            }
            m = self.t.next_raw(m);
        }
    }

    // ---- blank lines

    fn skip_blanks_and_commas_next(&self, mut z: Id) -> Id {
        while z != NIL && matches!(self.t.tag(z), Tag::Whitespace | Tag::Comma) { z = self.t.next_raw(z) }
        z
    }
    fn skip_ws_next(&self, mut z: Id) -> Id {
        while self.t.is_ws(z) { z = self.t.next_raw(z) }
        z
    }
    fn count_newlines(&self, z: Id) -> usize {
        let mut cur = z;
        let mut n = 0;
        while self.t.is(cur, Tag::Newline) {
            n += self.t.n[cur as usize].len as usize;
            let r = self.t.right_raw(cur);
            cur = self.skip_blanks_and_commas_next(r);
        }
        let mut l = z;
        while self.t.is_ws(l) { l = self.t.left_raw(l) }
        if self.t.is(l, Tag::Comment) { n + 1 } else { n }
    }
    fn remove_consecutive_blank_lines(&mut self) {
        edit_all!(self, z, self.t.tag(z) == Tag::Newline && self.count_newlines(z) > 2 && {
            let n = self.t.next_raw(z);
            n != NIL && self.skip_ws_next(n) != NIL
        }, {
            let end = self.skip_ws_next(z);
            let mut before = self.t.prev_raw(end);
            while self.t.is_ws(before) { before = self.t.remove(before) }
            let n = self.t.next_raw(before);
            let nl = self.t.newlines(if self.t.tag(before) == Tag::Comment { 1 } else { 2 });
            self.t.insert_left(n, nl);
            n
        });
    }
    fn remove_blank_lines_in_forms(&mut self) -> Res<()> {
        let opts = self.opts;
        edit_all!(self, z, self.t.tag(z) == Tag::Newline && self.count_newlines(z) > 1 && {
            let p = self.t.parent(z);
            self.t.tag(p) != Tag::Map && p != ROOT && !self.matching_form(p, &opts.blank_line_forms)?
        }, {
            self.t.set_gen(z, Tag::Newline, 1);
            z
        });
        Ok(())
    }

    // ---- whitespace

    fn is_surrounding_ws(&self, z: Id) -> bool {
        let p = self.t.parent(z);
        if p == ROOT || p == NIL || !self.t.tag(z).is_ws() { return false }
        let r = self.t.right_raw(z);
        if self.t.left_raw(z) == NIL {
            let unquote_deref = self.t.is(r, Tag::Deref) && self.t.tag(p) == Tag::Unquote;
            if !unquote_deref && !self.t.is(r, Tag::Comment) { return true }
        }
        let mut r = z;
        while self.t.is_ws(r) { r = self.t.right_raw(r) }
        r == NIL
    }
    fn remove_surrounding_whitespace(&mut self) {
        edit_all!(self, z, self.is_surrounding_ws(z), self.t.remove(z));
    }
    fn insert_missing_whitespace(&mut self) {
        edit_all!(self, z, {
            let r = self.t.right_raw(z);
            self.t.is_element(r) && self.t.is_element(z)
                && !matches!(self.t.tag(self.t.parent(z)), Tag::ReaderMacro | Tag::NamespacedMap)
        }, {
            let sp = self.t.spaces(1);
            self.t.insert_right(z, sp);
            z
        });
    }
    fn is_indentation(&self, z: Id) -> bool {
        self.t.is(z, Tag::Whitespace) && self.t.is_line_break(self.t.left_raw(z))
    }
    fn is_non_indenting_ws(&self, z: Id) -> bool {
        self.t.is(z, Tag::Whitespace) && !self.t.is_line_break(self.t.left_raw(z)) && !self.t.is(self.t.right_raw(z), Tag::Comment)
    }
    fn remove_multiple_non_indenting_spaces(&mut self) {
        edit_all!(self, z, self.is_non_indenting_ws(z), {
            self.t.set_gen(z, Tag::Whitespace, 1);
            z
        });
    }
    fn remove_trailing_whitespace(&mut self) {
        edit_all!(self, z, self.t.tag(z) == Tag::Whitespace && {
            let r = self.t.right_raw(z);
            if r == NIL { self.t.parent(z) == ROOT } else { self.t.tag(r) == Tag::Newline }
        }, self.t.remove(z));
    }

    // ---- indentation

    /// Whether the next node after blanks is a comment that keeps its indentation.
    fn fixed_comment_next(&self, z: Id) -> bool {
        let mut n = self.t.next_raw(z);
        while self.t.is(n, Tag::Whitespace) { n = self.t.next_raw(n) }
        if !self.t.is(n, Tag::Comment) { return false }
        if !self.opts.indent_line_comments { return true }
        // line-comment?: (?s);;([^;].*)?
        let text = self.t.text(n).as_bytes();
        !(text.starts_with(b";;") && text.get(2) != Some(&b';'))
    }
    fn unindent(&mut self) {
        edit_all!(self, z, self.is_indentation(z) && !self.fixed_comment_next(z), self.t.remove(z));
    }
    fn indent(&mut self) -> Res<()> {
        edit_all!(self, z, self.t.is_line_break(z) && !self.fixed_comment_next(z), {
            let width = self.indent_amount(z)?;
            if width > 0 {
                let sp = self.t.spaces(width);
                self.t.insert_right(z, sp);
                sp
            } else {
                z
            }
        });
        Ok(())
    }
    fn coll_indent(&self, z: Id) -> usize { self.t.margin(self.t.leftmost_raw(z)) }

    /// index-of, but counting no further than cap (which must exceed whatever it is compared with)
    fn index_of(&self, z: Id, cap: i64) -> i64 {
        let mut n = -1;
        let mut z = z;
        while z != NIL && n < cap {
            if self.t.tag(z) != Tag::Uneval { n += 1 }
            z = self.t.left(z);
        }
        n
    }
    fn list_indent(&self, z: Id) -> usize {
        let first = self.t.leftmost_raw(z);
        if self.index_of(z, 2) > 1 { return self.t.margin(self.t.right(first)) }
        let extra = match self.opts.function_arguments_indentation {
            ArgIndent::Community => false,
            ArgIndent::Cursive => {
                let f = self.skip_meta(first);
                f == NIL || !matches!(self.t.tag(f), Tag::Vector | Tag::Map | Tag::List | Tag::Set)
            }
            ArgIndent::Zprint => matches!(self.t.tag(first), Tag::Token | Tag::List),
        };
        self.coll_indent(z) + extra as usize
    }
    fn indent_amount(&mut self, z: Id) -> Res<usize> {
        let up = self.t.parent(z);
        if up == NIL { return Ok(self.coll_indent(z)) }
        let gp = self.t.parent(up);
        if self.is_reader_conditional(gp)? { return Ok(self.coll_indent(z)) }
        match self.t.tag(up) {
            Tag::List | Tag::Fn => self.custom_indent(z),
            Tag::Meta => self.indent_amount(up),
            _ => Ok(self.coll_indent(z)),
        }
    }
    fn inner_width(&self, z: Id) -> usize {
        let up = self.t.parent(z);
        self.t.margin(up) + if self.t.tag(up) == Tag::Fn { 3 } else { 2 }
    }
    fn first_form_in_line(&self, z: Id) -> bool {
        let mut l = self.t.left_raw(z);
        while self.t.is(l, Tag::Whitespace) { l = self.t.left_raw(l) }
        l == NIL || self.t.is_line_break(l)
    }
    fn custom_indent(&mut self, z: Id) -> Res<usize> {
        let rules = self.rules;
        // candidates: matching rules of each depth, tried in the overall order
        let mut lists: [(i64, Id, Option<Matches>, usize); 8] = Default::default();
        let mut extra = Vec::new();
        let mut n = 0;
        let mut push = |x: (i64, Id, Option<Matches>, usize)| if n < 8 { lists[n] = x; n += 1 } else { extra.push(x) };
        if let Some(m) = self.rules_at(z) { push((0, z, Some(m), 0)) }
        let mut top = z;
        let mut depth = 0;
        for &d in &rules.depths {
            while depth < d && top != NIL { top = self.t.up(top); depth += 1 }
            if top == NIL { break }
            if let Some(m) = self.rules_at(top) { push((d, top, Some(m), 0)) }
        }
        let has_left = self.t.left(z) != NIL;
        let idx = self.index_of(z, rules.max_idx + 1);
        let lists = lists[..n].iter_mut().chain(extra.iter_mut());
        let mut lists: Vec<_> = lists.collect();
        loop {
            // the next rule in order over all depths
            let mut best: Option<(u32, usize)> = None;
            for (i, (d, _, m, pos)) in lists.iter_mut().enumerate() {
                let v = &m.as_ref().unwrap().rules;
                // rules for other depths; and inner rules check z/left before they compare keys
                while *pos < v.len() && {
                    let rule = &rules.flat[v[*pos].0 as usize].1;
                    rule_depth(rule) != *d || (v[*pos].1 && !has_left && matches!(rule, Rule::Inner { .. }))
                } { *pos += 1 }
                if *pos < v.len() && best.is_none_or(|(b, _)| v[*pos].0 < b) { best = Some((v[*pos].0, i)) }
            }
            let Some((rule, i)) = best else { return Ok(self.list_indent(z)) };
            let found = lists[i].2.as_ref().unwrap();
            if found.rules[lists[i].3].1 { return Err(found.err.clone().unwrap()) }
            lists[i].3 += 1;
            let top = lists[i].1;
            match rules.flat[rule as usize].1 {
                Rule::Inner { depth, idx: want } => {
                    if has_left && want.is_none_or(|w| depth > 0 && self.index_of(top, w.saturating_add(2)) == w + 1) {
                        return Ok(self.inner_width(z));
                    }
                }
                Rule::Block { idx: k } => {
                    // nth-form
                    let mut after = self.t.leftmost(z);
                    for _ in 0..k + 1 {
                        if after == NIL { break }
                        after = self.t.right(after);
                    }
                    if (after == NIL || self.first_form_in_line(after)) && idx > k {
                        if has_left { return Ok(self.inner_width(z)) }
                    } else {
                        return Ok(self.list_indent(z));
                    }
                }
                Rule::Default => return Ok(self.list_indent(z)),
            }
        }
    }

    // ---- alignment

    fn skip_bc_right(&self, mut z: Id) -> Id {
        while z != NIL && matches!(self.t.tag(z), Tag::Whitespace | Tag::Comma) { z = self.t.right_raw(z) }
        z
    }
    fn skip_bc_left(&self, mut z: Id) -> Id {
        while z != NIL && matches!(self.t.tag(z), Tag::Whitespace | Tag::Comma) { z = self.t.left_raw(z) }
        z
    }
    fn count_columns(&self, z: Id) -> usize {
        let (mut z, mut col, mut max) = (z, 0, 0);
        loop {
            z = self.skip_bc_right(z);
            if z == NIL { return max + 1 }
            if self.t.is_line_break(z) { col = 0 } else {
                max = max.max(col);
                col += 1;
            }
            z = self.t.right_raw(z);
        }
    }
    fn node_end_position(&self, z: Id) -> usize {
        let mut s = self.t.prior_line_string(z);
        self.t.write(z, &mut s);
        let r = self.t.right_raw(z);
        if self.t.is(r, Tag::Comma) { self.t.write(r, &mut s) }
        s.split('\n').map(|l| l.strip_suffix('\r').unwrap_or(l)).filter(|l| !l.starts_with(';')).map(utf16_len).max().unwrap_or(0)
    }
    fn is_single_column_line(&self, z: Id) -> bool {
        let r = self.skip_bc_right(self.t.right_raw(z));
        if r != NIL && !self.t.is_line_break(r) { return false }
        self.t.is_line_break(self.skip_bc_left(self.t.left_raw(z)))
    }
    fn is_end_of_column_group(&self, z: Id) -> bool { self.count_newlines(z) > 1 }
    fn column_start_position(&self, z: Id, col: usize) -> usize {
        let groups = self.opts.blank_lines_separate_alignment;
        let mut z = z;
        if groups {
            loop {
                let l = self.t.left_raw(z);
                if l == NIL || self.is_end_of_column_group(l) { break }
                z = l;
            }
        }
        let (mut c, mut max) = (0, 0);
        loop {
            z = self.skip_bc_right(z);
            if z == NIL || (groups && self.is_end_of_column_group(z)) { return max + 1 }
            if self.t.is_line_break(z) { c = 0 } else {
                if c + 1 == col && (self.opts.align_single_column_lines || !self.is_single_column_line(z)) {
                    max = max.max(self.node_end_position(z));
                }
                c += 1;
            }
            z = self.t.right_raw(z);
        }
    }
    fn update_space_left(&mut self, z: Id, delta: i64) -> Res<()> {
        let l = self.t.left_raw(z);
        if self.t.is(l, Tag::Whitespace) {
            let n = (delta + self.blank_width(l)).max(0);
            // n/spaces refuses to make an empty node
            if n == 0 { return Err(sexpr::empty_whitespace()) }
            self.t.set_gen(l, Tag::Whitespace, n as usize);
        } else if delta > 0 {
            let sp = self.t.spaces(delta as usize);
            self.t.insert_left(z, sp);
        }
        Ok(())
    }
    fn blank_width(&self, z: Id) -> i64 {
        let x = &self.t.n[z as usize];
        if x.gen { x.len as i64 } else { utf16_len(self.t.text(z)) as i64 }
    }
    fn pad_node(&mut self, root: Id, delta: i64) -> Res<()> {
        self.update_space_left(root, delta)?;
        // pad-inside-node on the subzip
        let mut z = self.t.down(root);
        while z != NIL {
            while z != NIL && !self.t.is_line_break(z) { z = self.t.next_in(root, z) }
            if z == NIL { break }
            z = self.t.next_in_skip(root, z);
            if z == NIL { break }
            self.update_space_left(z, delta)?;
        }
        Ok(())
    }
    fn pad_to_position(&mut self, z: Id, start: usize) -> Res<()> {
        let delta = start as i64 - self.t.margin(z) as i64;
        let pad = match self.opts.max_column_alignment_gap {
            Some(max) => {
                if max <= 0 { return Err(Box::new(FormatError { message: "java.lang.AssertionError: Assert failed: (or (nil? max-gap) (pos-int? max-gap))".into(), fatal: true })) }
                let l = self.t.left_raw(z);
                let old = if self.t.is(l, Tag::Whitespace) { self.blank_width(l) } else { 0 };
                if old + delta > max { 1 - old } else { delta }
            }
            None => delta,
        };
        self.pad_node(z, pad)
    }
    fn align_columns(&mut self, form: Id) -> Res<()> {
        let down = self.t.down(form);
        if down == NIL { return Ok(()) }
        for column in 1..self.count_columns(down) {
            let fixed = if self.opts.blank_lines_separate_alignment { None } else { Some(self.column_start_position(down, column)) };
            let mut z = down;
            let mut col = 0;
            loop {
                z = self.skip_bc_right(z);
                if z == NIL { break }
                if self.t.is_line_break(z) { col = 0 } else {
                    if col == column {
                        let start = match fixed { Some(s) => s, None => self.column_start_position(z, column) };
                        self.pad_to_position(z, start)?;
                    }
                    col += 1;
                }
                z = self.t.right_raw(z);
            }
        }
        Ok(())
    }
    fn align_map_columns(&mut self) -> Res<()> {
        edit_all!(self, z, self.t.tag(z) == Tag::Map, { self.align_columns(z)?; z });
        Ok(())
    }
    fn matching_form(&self, z: Id, forms: &[(Key, Indexes)]) -> Res<bool> {
        let is_list = self.t.tag(z) == Tag::List;
        let in_list = self.t.is(self.t.up(z), Tag::List);
        if !is_list && !in_list { return Ok(false) }
        for (key, idx) in forms {
            match idx {
                Indexes::All => if is_list && self.form_matches_key(self.t.down(z), key)? { return Ok(true) },
                Indexes::Set(set) => if in_list && self.form_matches_key(z, key)? {
                    let cap = set.iter().copied().max().unwrap_or(0).saturating_add(3);
                    let i = self.index_of(z, cap) - 1;
                    if set.contains(&i) { return Ok(true) }
                },
            }
        }
        Ok(false)
    }
    fn align_form_columns(&mut self) -> Res<()> {
        let opts = self.opts;
        // A leaf has no columns, but matching it can raise; all leaves of a list raise alike, so
        // the first one stands for them.
        edit_all!(self, z, (self.t.tag(z).is_inner() || self.t.down(self.t.up(z)) == z)
            && self.matching_form(z, &opts.aligned_forms)?, { self.align_columns(z)?; z });
        Ok(())
    }
}
