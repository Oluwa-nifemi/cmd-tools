//! Mutable node tree with the navigation primitives of rewrite-clj's zipper.
//!
//! Nodes live in an arena and are linked to parent, siblings and children, so a "zipper location"
//! is just a node id. The starred functions of rewrite-clj.zip (raw movement) are next_raw,
//! prev_raw and the link fields; the unstarred ones, which skip whitespace and comments, are
//! left, right, down and next.

pub type Id = u32;
pub const NIL: Id = u32::MAX;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Tag {
    // leaves
    Whitespace, Comma, Newline, Comment,
    Token, MultiLine, Regex, MapQualifier,
    // inner nodes
    Forms, List, Vector, Map, Set, Fn, Meta, RawMeta, Var, Eval, Uneval, Deref,
    Quote, SyntaxQuote, Unquote, UnquoteSplicing, ReaderMacro, NamespacedMap,
}

impl Tag {
    #[inline]
    pub fn is_inner(self) -> bool { self as u8 >= Tag::Forms as u8 }
    /// whitespace in rewrite-clj's sense: spaces, commas, newlines
    #[inline]
    pub fn is_ws(self) -> bool { self as u8 <= Tag::Newline as u8 }
    #[inline]
    pub fn is_ws_or_comment(self) -> bool { self as u8 <= Tag::Comment as u8 }
    /// node/printable-only?
    #[inline]
    pub fn is_printable_only(self) -> bool { self.is_ws_or_comment() || self == Tag::Uneval }
    #[inline]
    pub fn open(self) -> &'static str {
        match self {
            Tag::List => "(", Tag::Vector => "[", Tag::Map => "{", Tag::Set => "#{", Tag::Fn => "#(",
            Tag::Meta => "^", Tag::RawMeta => "#^", Tag::Var => "#'", Tag::Eval => "#=",
            Tag::Uneval => "#_", Tag::Deref => "@", Tag::Quote => "'", Tag::SyntaxQuote => "`",
            Tag::Unquote => "~", Tag::UnquoteSplicing => "~@", Tag::ReaderMacro => "#",
            Tag::NamespacedMap => "#", _ => "",
        }
    }
    #[inline]
    pub fn close(self) -> &'static str {
        match self {
            Tag::List | Tag::Fn => ")",
            Tag::Vector => "]",
            Tag::Map | Tag::Set => "}",
            _ => "",
        }
    }
}

/// What a leaf holds; mirrors rewrite-clj's node types where cljfmt looks at them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum Leaf { None, Symbol, Keyword, Str, Other }

#[derive(Clone, Copy, Debug)]
pub struct Node {
    pub tag: Tag,
    pub leaf: Leaf,
    /// text is not in the source but len blanks (Whitespace) or len newlines (Newline)
    pub gen: bool,
    pub start: u32,
    pub len: u32,
    pub parent: Id,
    pub prev: Id,
    pub next: Id,
    pub first: Id,
    pub last: Id,
}

pub struct Tree<'s> {
    pub src: &'s str,
    pub ascii: bool,
    pub n: Vec<Node>,
}

const BLANKS: &str = "                                                                                                                                ";
const NEWLINES: &str = "\n\n\n\n\n\n\n\n";

pub const ROOT: Id = 0;

impl<'s> Tree<'s> {
    pub fn new(src: &'s str) -> Self {
        let mut n = Vec::with_capacity(src.len() / 3 + 16);
        n.push(Node { tag: Tag::Forms, leaf: Leaf::None, gen: false, start: 0, len: 0, parent: NIL, prev: NIL, next: NIL, first: NIL, last: NIL });
        Tree { src, ascii: src.is_ascii(), n }
    }

    #[inline]
    pub fn add(&mut self, tag: Tag, leaf: Leaf, start: usize, end: usize) -> Id {
        let id = self.n.len() as Id;
        self.n.push(Node { tag, leaf, gen: false, start: start as u32, len: (end - start) as u32, parent: NIL, prev: NIL, next: NIL, first: NIL, last: NIL });
        id
    }
    fn add_gen(&mut self, tag: Tag, count: usize) -> Id {
        let id = self.add(tag, Leaf::None, 0, count);
        self.n[id as usize].gen = true;
        id
    }
    pub fn spaces(&mut self, count: usize) -> Id { self.add_gen(Tag::Whitespace, count) }
    pub fn newlines(&mut self, count: usize) -> Id { self.add_gen(Tag::Newline, count) }

    #[inline]
    pub fn append_child(&mut self, parent: Id, id: Id) {
        let last = self.n[parent as usize].last;
        {
            let x = &mut self.n[id as usize];
            x.parent = parent;
            x.prev = last;
            x.next = NIL;
        }
        if last == NIL { self.n[parent as usize].first = id } else { self.n[last as usize].next = id }
        self.n[parent as usize].last = id;
    }
    /// Replaces the whole child list.
    pub fn set_children(&mut self, parent: Id, kids: &[Id]) {
        self.n[parent as usize].first = NIL;
        self.n[parent as usize].last = NIL;
        for &k in kids { self.append_child(parent, k) }
    }

    #[inline] pub fn tag(&self, id: Id) -> Tag { self.n[id as usize].tag }
    #[inline] pub fn parent(&self, id: Id) -> Id { self.n[id as usize].parent }
    #[inline] pub fn left_raw(&self, id: Id) -> Id { self.n[id as usize].prev }
    #[inline] pub fn right_raw(&self, id: Id) -> Id { self.n[id as usize].next }
    #[inline] pub fn first(&self, id: Id) -> Id { self.n[id as usize].first }
    /// tag of a location that may be nil
    #[inline] pub fn is(&self, id: Id, tag: Tag) -> bool { id != NIL && self.tag(id) == tag }
    #[inline] pub fn is_ws(&self, id: Id) -> bool { id != NIL && self.tag(id).is_ws() }
    /// cljfmt's element?
    #[inline] pub fn is_element(&self, id: Id) -> bool { id != NIL && !self.tag(id).is_ws_or_comment() }
    /// cljfmt's line-break?
    #[inline] pub fn is_line_break(&self, id: Id) -> bool { id != NIL && matches!(self.tag(id), Tag::Newline | Tag::Comment) }

    pub fn leftmost_raw(&self, id: Id) -> Id {
        let p = self.parent(id);
        if p == NIL { id } else { self.first(p) }
    }
    #[inline]
    pub fn right(&self, id: Id) -> Id {
        if id == NIL { return NIL }
        self.skip_right(self.right_raw(id))
    }
    #[inline]
    pub fn skip_right(&self, mut id: Id) -> Id {
        while id != NIL && self.tag(id).is_ws_or_comment() { id = self.right_raw(id) }
        id
    }
    #[inline]
    pub fn left(&self, id: Id) -> Id {
        if id == NIL { return NIL }
        let mut id = self.left_raw(id);
        while id != NIL && self.tag(id).is_ws_or_comment() { id = self.left_raw(id) }
        id
    }
    pub fn leftmost(&self, id: Id) -> Id {
        if id == NIL { NIL } else { self.skip_right(self.leftmost_raw(id)) }
    }
    #[inline]
    pub fn down(&self, id: Id) -> Id {
        if id == NIL { NIL } else { self.skip_right(self.first(id)) }
    }
    #[inline] pub fn up(&self, id: Id) -> Id { if id == NIL { NIL } else { self.parent(id) } }

    /// Depth-first successor; NIL at the end of the walk.
    #[inline]
    pub fn next_raw(&self, id: Id) -> Id { self.next_in(NIL, id) }
    /// Like next_raw, but root bounds the walk (a subzip).
    #[inline]
    pub fn next_in(&self, root: Id, mut id: Id) -> Id {
        let x = &self.n[id as usize];
        if x.first != NIL { return x.first }
        loop {
            if id == root { return NIL }
            let x = &self.n[id as usize];
            if x.next != NIL { return x.next }
            if x.parent == NIL { return NIL }
            id = x.parent;
        }
    }
    /// z/next without its end marker: NIL when only whitespace and comments follow.
    pub fn next_in_skip(&self, root: Id, id: Id) -> Id {
        let mut id = self.next_in(root, id);
        while id != NIL && self.tag(id).is_ws_or_comment() { id = self.next_in(root, id) }
        id
    }
    fn deepest_last(&self, mut id: Id) -> Id {
        while self.n[id as usize].last != NIL { id = self.n[id as usize].last }
        id
    }
    pub fn prev_raw(&self, id: Id) -> Id {
        let l = self.left_raw(id);
        if l != NIL { self.deepest_last(l) } else { self.parent(id) }
    }

    pub fn insert_left(&mut self, at: Id, id: Id) {
        let (parent, prev) = (self.parent(at), self.left_raw(at));
        let x = &mut self.n[id as usize];
        x.parent = parent;
        x.prev = prev;
        x.next = at;
        self.n[at as usize].prev = id;
        if prev == NIL { self.n[parent as usize].first = id } else { self.n[prev as usize].next = id }
    }
    pub fn insert_right(&mut self, at: Id, id: Id) {
        let (parent, next) = (self.parent(at), self.right_raw(at));
        let x = &mut self.n[id as usize];
        x.parent = parent;
        x.prev = at;
        x.next = next;
        self.n[at as usize].next = id;
        if next == NIL { self.n[parent as usize].last = id } else { self.n[next as usize].prev = id }
    }
    /// z/remove*: unlinks the node and returns the location before it in depth-first order.
    pub fn remove(&mut self, id: Id) -> Id {
        let Node { parent, prev, next, .. } = self.n[id as usize];
        if prev == NIL { self.n[parent as usize].first = next } else { self.n[prev as usize].next = next }
        if next == NIL { self.n[parent as usize].last = prev } else { self.n[next as usize].prev = prev }
        if prev == NIL { parent } else { self.deepest_last(prev) }
    }
    /// Turns a leaf into count blanks or newlines, in place.
    pub fn set_gen(&mut self, id: Id, tag: Tag, count: usize) {
        let x = &mut self.n[id as usize];
        x.tag = tag;
        x.gen = true;
        x.start = 0;
        x.len = count as u32;
    }

    /// Source text of a leaf that comes from the source.
    #[inline]
    pub fn text(&self, id: Id) -> &'s str {
        let x = &self.n[id as usize];
        debug_assert!(!x.gen);
        &self.src[x.start as usize..(x.start + x.len) as usize]
    }
    fn push_leaf(&self, id: Id, out: &mut String) {
        let x = &self.n[id as usize];
        if !x.gen {
            out.push_str(&self.src[x.start as usize..(x.start + x.len) as usize]);
            return;
        }
        let pad = if x.tag == Tag::Newline { NEWLINES } else { BLANKS };
        let mut k = x.len as usize;
        while k > pad.len() { out.push_str(pad); k -= pad.len() }
        out.push_str(&pad[..k]);
    }
    /// n/string of a subtree, appended to out.
    pub fn write(&self, id: Id, out: &mut String) {
        if !self.tag(id).is_inner() { return self.push_leaf(id, out) }
        out.push_str(self.tag(id).open());
        let mut cur = self.first(id);
        if cur == NIL {
            out.push_str(self.tag(id).close());
            return;
        }
        // runs of leaves that are contiguous in the source are copied at once
        loop {
            let x = &self.n[cur as usize];
            if x.tag.is_inner() {
                out.push_str(x.tag.open());
                if x.first != NIL { cur = x.first; continue }
                out.push_str(x.tag.close());
            } else {
                self.push_leaf(cur, out);
            }
            loop {
                let x = &self.n[cur as usize];
                if x.next != NIL { cur = x.next; break }
                cur = x.parent;
                out.push_str(self.tag(cur).close());
                if cur == id { return }
            }
        }
    }
    pub fn string(&self, id: Id) -> String {
        let mut s = String::new();
        self.write(id, &mut s);
        s
    }

    /// Length in UTF-16 units, as Java counts.
    #[inline]
    pub fn width(&self, s: &str) -> usize { if self.ascii { s.len() } else { utf16_len(s) } }

    /// Width of the text after the last newline of a leaf, and whether there was a newline.
    fn leaf_tail(&self, id: Id) -> (usize, bool) {
        let x = &self.n[id as usize];
        match x.tag {
            Tag::Newline => (0, true),
            Tag::Whitespace if x.gen => (x.len as usize, false),
            Tag::Comment | Tag::MultiLine | Tag::Regex => {
                let t = self.text(id);
                match t.rfind('\n') {
                    Some(i) => (self.width(&t[i + 1..]), true),
                    None => (self.width(t), false),
                }
            }
            _ => (self.width(self.text(id)), false),
        }
    }
    fn subtree_tail(&self, id: Id) -> (usize, bool) {
        if !self.tag(id).is_inner() { return self.leaf_tail(id) }
        let mut total = 0;
        let mut cur = id;
        // reverse walk: closing part on the way in, opening part on the way out
        loop {
            let x = &self.n[cur as usize];
            if x.tag.is_inner() {
                total += x.tag.close().len();
                if x.last != NIL { cur = x.last; continue }
                total += x.tag.open().len();
            } else {
                let (w, nl) = self.leaf_tail(cur);
                total += w;
                if nl { return (total, true) }
            }
            loop {
                if cur == id { return (total, false) }
                let x = &self.n[cur as usize];
                if x.prev != NIL { cur = x.prev; break }
                cur = x.parent;
                total += self.tag(cur).open().len();
            }
        }
    }
    /// cljfmt's margin: the column at which the node starts.
    pub fn margin(&self, id: Id) -> usize {
        let mut total = 0;
        let mut cur = id;
        loop {
            let x = &self.n[cur as usize];
            if x.prev != NIL {
                cur = x.prev;
                let (w, nl) = self.subtree_tail(cur);
                total += w;
                if nl { return total }
            } else if x.parent != NIL {
                cur = x.parent;
                total += self.tag(cur).open().len();
            } else {
                return total;
            }
        }
    }
    /// cljfmt's prior-line-string: unlike margin it keeps the whole text of the last left
    /// neighbour that has a newline in it.
    pub fn prior_line_string(&self, id: Id) -> String {
        let mut parts: Vec<String> = Vec::new();
        let mut cur = id;
        loop {
            let x = &self.n[cur as usize];
            if x.prev != NIL {
                cur = x.prev;
                let s = self.string(cur);
                let nl = s.contains('\n');
                parts.push(s);
                if nl { break }
            } else if x.parent != NIL {
                cur = x.parent;
                parts.push(self.tag(cur).open().to_string());
            } else {
                break;
            }
        }
        parts.reverse();
        parts.concat()
    }
}

pub fn utf16_len(s: &str) -> usize {
    s.bytes().map(|b| ((b & 0xC0) != 0x80) as usize + (b >= 0xF0) as usize).sum()
}

/// java.lang.Character/isWhitespace
pub fn is_java_whitespace(c: char) -> bool {
    match c {
        '\t'..='\r' | '\u{1c}'..='\u{1f}' | ' ' => true,
        c if c < '\u{1680}' => false,
        '\u{1680}' | '\u{2000}'..='\u{2006}' | '\u{2008}'..='\u{200a}' | '\u{2028}' | '\u{2029}' | '\u{205f}' | '\u{3000}' => true,
        _ => false,
    }
}
