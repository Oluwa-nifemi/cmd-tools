//! The parts of rewrite-clj's node/sexpr that influence cljfmt: symbols, namespaces, and the
//! exceptions raised for forms that cannot be converted.
use crate::format::NsName;
use crate::trace::FormatError;
use crate::tree::*;

type Res<T> = Result<T, Box<FormatError>>;

/// (namespace, name) of a symbol's text
#[inline]
pub fn split_symbol(s: &str) -> (Option<&str>, &str) {
    match s.as_bytes().iter().position(|&c| c == b'/') {
        Some(i) if s.len() > 1 => (Some(&s[..i]), &s[i + 1..]),
        _ => (None, s),
    }
}

/// The qualifier node that applies to a key of a map inside a namespaced map.
pub fn map_qualifier(t: &Tree, id: Id) -> Option<Id> {
    let m = t.parent(id);
    if !t.is(m, Tag::Map) || !t.is(t.parent(m), Tag::NamespacedMap) { return None }
    let mut n = 0;
    let mut l = t.left_raw(id);
    while l != NIL {
        if !t.tag(l).is_printable_only() { n += 1 }
        l = t.left_raw(l);
    }
    if n % 2 == 0 { Some(t.first(t.parent(m))) } else { None }
}
/// Namespace that a qualifier node stands for.
fn qualifier_ns(t: &Tree, q: Id) -> String {
    let s = t.text(q);
    match s.strip_prefix("::") {
        Some("") => "?_current-ns_?".to_string(),
        Some(a) => format!("??_{a}_??"),
        None => s[1..].to_string(),
    }
}
/// The text of a symbol after applying a namespaced map's qualifier, if that changes it.
pub fn map_qualified_symbol(t: &Tree, id: Id) -> Option<String> {
    let q = map_qualifier(t, id)?;
    let s = t.text(id);
    match split_symbol(s) {
        (Some("_"), name) => Some(name.to_string()),
        (Some(_), _) => None,
        (None, name) => Some(format!("{}/{}", qualifier_ns(t, q), name)),
    }
}

// ---- errors

fn error(message: impl Into<String>) -> Box<FormatError> {
    Box::new(FormatError { message: message.into(), fatal: false })
}
/// A java.lang.Error: `what` is its class and message.
fn fatal(what: impl Into<String>) -> Box<FormatError> {
    Box::new(FormatError { message: what.into(), fatal: true })
}
pub fn class_cast_named(class: &str) -> Box<FormatError> {
    error(format!("{class} cannot be cast to clojure.lang.Named"))
}
pub fn re_find_nil() -> Box<FormatError> { error("null") }
pub fn empty_whitespace() -> Box<FormatError> { fatal("java.lang.AssertionError: Assert failed: (string-of? s r/space?)") }

// ---- strings: StringNode's sexpr reads every line with edn/read-string

/// Reads `"line"` as tools.reader does: the string, which may end before the line does at a quote
/// that was escaped only for rewrite-clj (by a backslash at the end of the previous line).
fn read_string_line(line: &str, out: &mut Vec<u16>) -> Result<(), String> {
    let start = out.len();
    let mut chars = line.chars().chain(Some('"')).peekable();
    let ends_token = |c: Option<&char>| match c {
        None => true,
        Some(&c) => c == ',' || is_java_whitespace(c) || "\":;^()[]{}\\#".contains(c),
    };
    // Character/digit, as far as it matters for plain source text
    let digit = |c: char, radix: u32| c.to_digit(radix);
    let unterminated = |out: &[u16]| {
        format!("Unexpected EOF reading string starting \"\"{}.", String::from_utf16_lossy(&out[start..]))
    };
    loop {
        let Some(c) = chars.next() else { return Err(unterminated(out)) };
        if c == '"' { return Ok(()) }
        if c != '\\' {
            out.extend_from_slice(c.encode_utf16(&mut [0; 2]));
            continue;
        }
        let Some(e) = chars.next() else { return Err(unterminated(out)) };
        let unit = match e {
            't' => 9,
            'r' => 13,
            'n' => 10,
            'b' => 8,
            'f' => 12,
            '\\' => 92,
            '"' => 34,
            'u' => {
                let first = chars.next().unwrap_or('"');
                let Some(mut v) = digit(first, 16) else { return Err(format!("Invalid unicode escape: \\u{first}.")) };
                for i in 1..4 {
                    if ends_token(chars.peek()) {
                        return Err(format!("Invalid unicode literal. Unicode literals should be 4 characters long. Value supplied is {i} characters long."));
                    }
                    let d = chars.next().unwrap_or('"');
                    let Some(x) = digit(d, 16) else { return Err(format!("Invalid digit {d} in unicode character.")) };
                    v = v * 16 + x;
                }
                v as u16
            }
            d if crate::token::java_is_digit(d) => {
                let Some(mut v) = digit(d, 8) else { return Err(format!("Invalid digit {d} in unicode character.")) };
                for _ in 1..3 {
                    if ends_token(chars.peek()) { break }
                    let d = chars.next().unwrap_or('"');
                    let Some(x) = digit(d, 8) else { return Err(format!("Invalid digit {d} in unicode character.")) };
                    v = v * 8 + x;
                }
                if v > 0o377 { return Err("Octal escape sequence must be in range [0, 377].".into()) }
                v as u16
            }
            other => return Err(format!("Unsupported escape character: \\{other}.")),
        };
        out.push(unit);
    }
}

/// The value of a string literal (quotes included in `text`).
fn string_value(text: &str) -> Res<String> {
    let body = &text[1..text.len() - 1];
    if !body.as_bytes().contains(&b'\\') { return Ok(body.to_string()) }
    let mut out = Vec::with_capacity(body.len());
    for (i, line) in body.split('\n').enumerate() {
        if i > 0 { out.push(10) }
        read_string_line(line, &mut out).map_err(error)?;
    }
    Ok(String::from_utf16_lossy(&out))
}

/// Raises what z/sexpr raises for a string leaf.
pub fn check_string(t: &Tree, id: Id) -> Res<()> {
    let text = t.text(id);
    if text.as_bytes().contains(&b'\\') { string_value(text)?; }
    Ok(())
}

// ---- sexpr

fn printable_children<'a>(t: &'a Tree, id: Id) -> impl Iterator<Item = Id> + 'a {
    let mut c = t.first(id);
    std::iter::from_fn(move || {
        while c != NIL && t.tag(c).is_printable_only() { c = t.right_raw(c) }
        let r = c;
        if c != NIL { c = t.right_raw(c) }
        (r != NIL).then_some(r)
    })
}

/// (first (node/child-sexprs node)): the first child that takes part, or NIL.
///
/// The children that parse-delim collects are a lazy seq, of which only the first is evaluated.
/// Those of read-n (and of a map inside a namespaced map) are a vector, which `map` evaluates in
/// chunks of 32.
pub fn first_printable_child(t: &Tree, id: Id) -> Res<Id> {
    let Some(first) = printable_children(t, id).next() else { return Ok(NIL) };
    let chunked = match t.tag(id) {
        Tag::List | Tag::Vector | Tag::Set | Tag::Fn => false,
        Tag::Map => t.is(t.parent(id), Tag::NamespacedMap),
        // `#?..` conses the first part onto the rest; the qualifier of a namespaced map likewise
        Tag::ReaderMacro => {
            let h = t.first(id);
            !(t.tag(h) == Tag::Token && t.text(h).starts_with('?'))
        }
        Tag::NamespacedMap => false,
        _ => true,
    };
    if !chunked {
        check(t, first)?;
        return Ok(first);
    }
    let mut c = t.first(id);
    let mut i = 0;
    let mut end = usize::MAX;
    while c != NIL && i < end {
        if !t.tag(c).is_printable_only() {
            if end == usize::MAX { end = (i / 32 + 1) * 32 }
            check(t, c)?;
        }
        c = t.right_raw(c);
        i += 1;
    }
    Ok(first)
}

/// Raises what z/sexpr would raise for this node.
pub fn check(t: &Tree, id: Id) -> Res<()> { check_node(t, id, false) }

/// `forced`: the value is also realized (hashed, printed or walked), not only constructed. That
/// matters for var, eval and deref, whose sexpr is a lazy `cons` over their children.
fn check_node(t: &Tree, id: Id, forced: bool) -> Res<()> {
    match t.tag(id) {
        Tag::Whitespace | Tag::Comma | Tag::Newline | Tag::Comment | Tag::Uneval => Err(error("unsupported operation")),
        Tag::Token | Tag::MultiLine => {
            if t.n[id as usize].leaf == Leaf::Str { check_string(t, id)? }
            Ok(())
        }
        // (list 'read-string (node/string node)) does not look at the children
        Tag::Regex | Tag::MapQualifier | Tag::ReaderMacro => Ok(()),
        Tag::List | Tag::Vector | Tag::Quote | Tag::SyntaxQuote | Tag::Unquote | Tag::UnquoteSplicing => {
            printable_children(t, id).try_for_each(|c| check_node(t, c, forced))
        }
        Tag::Set => printable_children(t, id).try_for_each(|c| check_node(t, c, true)),
        Tag::Var | Tag::Eval | Tag::Deref => {
            if !forced { return Ok(()) }
            printable_children(t, id).try_for_each(|c| check_node(t, c, true))
        }
        Tag::Map => {
            let mut n = 0;
            let mut last = NIL;
            for c in printable_children(t, id) {
                // keys are hashed; a last key without value is not
                check_node(t, c, forced || n % 2 == 0)?;
                n += 1;
                last = c;
            }
            if n % 2 == 1 {
                return Err(error(format!("No value supplied for key: {}", java_string(t, last)?)));
            }
            Ok(())
        }
        // (list* 'do es) realizes only the first two forms
        Tag::Forms => printable_children(t, id).take(2).try_for_each(|c| check_node(t, c, forced)),
        Tag::NamespacedMap => {
            let mut m = t.n[id as usize].last;
            while t.tag(m).is_printable_only() { m = t.left_raw(m) }
            check_node(t, m, forced)
        }
        Tag::Fn => printable_children(t, id).try_for_each(|c| {
            check_node(t, c, true)?;
            check_fn_args(t, c)
        }),
        Tag::Meta | Tag::RawMeta => {
            let mut kids = printable_children(t, id);
            let (Some(meta), Some(data)) = (kids.next(), kids.next()) else { return Ok(()) };
            check_node(t, meta, forced)?;
            check_node(t, data, forced)?;
            let d = unwrap_meta(t, data);
            let meta_available = match t.tag(d) {
                Tag::Token => t.n[d as usize].leaf == Leaf::Symbol,
                Tag::MultiLine => false,
                _ => true,
            };
            if !meta_available {
                return Err(fatal(format!("java.lang.AssertionError: Assert failed: cannot attach metadata to: {}", t.string(d))));
            }
            let m = unwrap_meta(t, meta);
            let valid = match t.tag(m) {
                Tag::Map | Tag::NamespacedMap | Tag::Vector | Tag::MultiLine => true,
                Tag::Token => matches!(t.n[m as usize].leaf, Leaf::Symbol | Leaf::Keyword | Leaf::Str),
                _ => false,
            };
            if !valid { return Err(error("Metadata must be a map, keyword, symbol or string")) }
            Ok(())
        }
    }
}

/// The part of fn-walk that can fail: every symbol of the body whose name starts with `%`.
/// `id` has passed [`check`].
fn check_fn_args(t: &Tree, id: Id) -> Res<()> {
    match t.tag(id) {
        Tag::Token if t.n[id as usize].leaf == Leaf::Symbol => {
            let Some(rest) = split_symbol(t.text(id)).1.strip_prefix('%') else { return Ok(()) };
            if rest.is_empty() || rest == "&" { return Ok(()) }
            if !rest.bytes().all(|c| c.is_ascii_digit()) {
                return Err(error("arg literal must be %, %& or %integer."));
            }
            match rest.parse::<i64>() {
                Err(_) => Err(error(format!("For input string: \"{rest}\""))),
                Ok(n) if n > i64::from(i32::MAX) => Err(error("integer overflow")),
                // stock builds a parameter vector of that length
                Ok(n) if n > 100_000_000 => Err(fatal("java.lang.OutOfMemoryError: Java heap space")),
                Ok(_) => Ok(()),
            }
        }
        // an inner #() has already replaced its symbols; a reader macro is just a string
        Tag::Fn | Tag::ReaderMacro => Ok(()),
        Tag::Meta | Tag::RawMeta => check_fn_args(t, unwrap_meta(t, id)),
        tag if tag.is_inner() => printable_children(t, id).try_for_each(|c| check_fn_args(t, c)),
        _ => Ok(()),
    }
}

/// the data part of a metadata node
fn unwrap_meta(t: &Tree, mut id: Id) -> Id {
    while matches!(t.tag(id), Tag::Meta | Tag::RawMeta) {
        let mut c = t.n[id as usize].last;
        while t.tag(c).is_printable_only() { c = t.left_raw(c) }
        id = c;
    }
    id
}

/// What Java's toString makes of the node's value (nil as "null"). Forms other than symbols,
/// keywords and strings are given as source text.
fn java_string(t: &Tree, id: Id) -> Res<String> {
    let id = unwrap_meta(t, id);
    if t.tag(id).is_inner() || t.n[id as usize].gen { return Ok(t.string(id)) }
    let s = t.text(id);
    Ok(match t.n[id as usize].leaf {
        Leaf::Symbol => map_qualified_symbol(t, id).unwrap_or_else(|| s.to_string()),
        Leaf::Keyword => match s.strip_prefix("::") {
            Some(k) => match split_symbol(k) {
                (Some(ns), n) => format!(":??_{ns}_??/{n}"),
                (None, n) => format!(":?_current-ns_?/{n}"),
            },
            None => s.to_string(),
        },
        Leaf::Str => string_value(s)?,
        _ if s == "nil" => "null".to_string(),
        _ => s.to_string(),
    })
}

/// (when (symbol? (z/sexpr z)) (str (z/sexpr z)))
pub fn eval_symbol(t: &Tree, id: Id) -> Res<Option<String>> {
    check(t, id)?;
    let id = unwrap_meta(t, id);
    if t.n[id as usize].leaf != Leaf::Symbol { return Ok(None) }
    Ok(Some(map_qualified_symbol(t, id).unwrap_or_else(|| t.text(id).to_string())))
}
/// (str (z/sexpr z)), or None for nil and false.
pub fn truthy_str(t: &Tree, id: Id) -> Res<Option<String>> {
    check_node(t, id, true)?;
    let d = unwrap_meta(t, id);
    if t.n[d as usize].leaf == Leaf::Other && !t.n[d as usize].gen && matches!(t.text(d), "nil" | "false") {
        return Ok(None);
    }
    java_string(t, d).map(Some)
}
/// (when (vector? (z/sexpr z)) (map str (z/sexpr z)))
pub fn eval_vector_strs(t: &Tree, id: Id) -> Res<Option<Vec<String>>> {
    check(t, id)?;
    let id = unwrap_meta(t, id);
    if t.tag(id) != Tag::Vector { return Ok(None) }
    let mut v = Vec::new();
    for c in printable_children(t, id) {
        v.push(truthy_str(t, c)?.unwrap_or_default());
    }
    Ok(Some(v))
}

/// The class of the value of a node on which clojure.core/name fails.
fn class_of(t: &Tree, id: Id) -> &'static str {
    match t.tag(id) {
        Tag::Vector => "clojure.lang.PersistentVector",
        // (hash-map) without arguments is the literal {}
        Tag::Map if printable_children(t, id).next().is_none() => "clojure.lang.PersistentArrayMap",
        Tag::Map | Tag::NamespacedMap => "clojure.lang.PersistentHashMap",
        Tag::Set => "clojure.lang.PersistentHashSet",
        Tag::List if printable_children(t, id).next().is_none() => "clojure.lang.PersistentList$EmptyList",
        Tag::Var | Tag::Deref => "clojure.lang.Cons",
        Tag::Token => {
            let s = t.text(id);
            if s == "true" {
                "java.lang.Boolean"
            } else if s.starts_with('\\') {
                "java.lang.Character"
            } else if s.starts_with("##") {
                "java.lang.Double"
            } else if s.ends_with('M') {
                "java.math.BigDecimal"
            } else if s.ends_with('N') {
                "clojure.lang.BigInt"
            } else if s.contains('/') {
                "clojure.lang.Ratio"
            } else if s.contains(['.', 'e', 'E']) && !s.contains(['x', 'X', 'r', 'R']) {
                "java.lang.Double"
            } else {
                "java.lang.Long"
            }
        }
        _ => "clojure.lang.PersistentList",
    }
}

/// z/sexpr of the node taken for the ns name, reduced to what clojure.core/name makes of it
pub fn ns_name(t: &Tree, id: Id) -> Res<NsName> {
    check(t, id)?;
    let id = unwrap_meta(t, id);
    Ok(match t.n[id as usize].leaf {
        Leaf::Symbol => {
            let s = map_qualified_symbol(t, id).unwrap_or_else(|| t.text(id).to_string());
            NsName::Name(split_symbol(&s).1.to_string())
        }
        Leaf::Keyword => NsName::Name(split_symbol(t.text(id).trim_start_matches(':')).1.to_string()),
        Leaf::Str => NsName::Name(string_value(t.text(id))?),
        _ if !t.tag(id).is_inner() && matches!(t.text(id), "nil" | "false") => NsName::None,
        _ => NsName::Bad(class_of(t, id).to_string()),
    })
}
