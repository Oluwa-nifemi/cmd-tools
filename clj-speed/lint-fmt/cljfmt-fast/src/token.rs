//! Validation of the tokens rewrite-clj's parser reads, and the messages of the errors its reader
//! raises.
//!
//! Follows rewrite-clj 1.2.50 (`parser/token`, `parser/keyword`, `reader`) and the parts of
//! `clojure.tools.reader.edn` they reach.
//!
//! Lines and columns are those of the reader: 1-based, columns in UTF-16 units.
use crate::trace::{FormatError, Kind};

pub type Error = Box<FormatError>;

fn error(message: String) -> Error {
    Box::new(FormatError { message, fatal: false })
}

// ---------------------------------------------------------------------------
// rewrite-clj's own reader errors

fn reader_error(msg: &str, line: usize, col: usize) -> Error {
    error(format!("{msg} [at line {line}, column {col}]"))
}

/// A closing delimiter that does not close the innermost open one. Position: that of the delimiter.
pub fn unmatched_delimiter(c: char, line: usize, col: usize) -> Error {
    reader_error(&format!("Unmatched delimiter: {c}"), line, col)
}

/// End of file while some delimiter is open, also when nested inside `'`, `^` etc. in it.
pub fn eof_in_coll(line: usize, col: usize) -> Error {
    reader_error("Unexpected EOF.", line, col)
}

/// `#` as the last char.
pub fn eof_after_sharp(line: usize, col: usize) -> Error {
    reader_error("Unexpected EOF.", line, col)
}

/// Unterminated string.
pub fn eof_in_string(line: usize, col: usize) -> Error {
    reader_error("Unexpected EOF while reading string.", line, col)
}

/// Unterminated regex.
pub fn eof_in_regex(line: usize, col: usize) -> Error {
    eof_in_string(line, col)
}

/// A single `:` as the last char.
pub fn eof_in_keyword(line: usize, col: usize) -> Error {
    reader_error("unexpected EOF while reading keyword.", line, col)
}

/// "%s node expects %d value%s." Position: after the parse-next that returned nothing.
pub fn node_expects(kind: Kind, line: usize, col: usize) -> Error {
    let (tag, n) = match kind {
        Kind::Meta | Kind::RawMeta => ("meta", 2),
        Kind::Var => ("var", 1),
        Kind::Eval => ("eval", 1),
        Kind::Uneval => ("uneval", 1),
        Kind::Deref => ("deref", 1),
        Kind::Quote => ("quote", 1),
        Kind::SyntaxQuote => ("syntax-quote", 1),
        Kind::Unquote | Kind::UnquoteSplicing => ("unquote", 1),
        Kind::ReaderMacro => ("reader-macro", 2),
        Kind::CondTag | Kind::CondBody => ("reader-macro", 1),
    };
    let s = if n == 1 { "" } else { "s" };
    reader_error(&format!(":{tag} node expects {n} value{s}."), line, col)
}

/// `#:` without a prefix (and not `#::`). Position: after the qualifier.
pub fn nsmap_no_namespace(line: usize, col: usize) -> Error {
    reader_error("namespaced map expects a namespace", line, col)
}

/// The first non-whitespace node after the qualifier is not a map.
pub fn nsmap_no_map(line: usize, col: usize) -> Error {
    reader_error("namespaced map expects a map", line, col)
}

// ---------------------------------------------------------------------------
// keywords: errors from tools.reader on the parser's indexing reader

fn indexed(message: &str, line: usize, col: usize) -> Error {
    error(format!("[line {line}, col {col}] {message}"))
}

/// Whitespace (or a comma) right after the colon(s). Position: after reading that char.
pub fn single_colon(line: usize, col: usize) -> Error {
    indexed("A single colon is not a valid keyword.", line, col)
}

/// `::` as the last two chars.
pub fn keyword_eof_at_start(line: usize, col: usize) -> Error {
    indexed("Unexpected EOF while reading start of keyword.", line, col)
}

/// `@`, a backquote or `~` while reading a keyword's token. Position: after reading it.
pub fn keyword_bad_char(c: char, line: usize, col: usize) -> Error {
    indexed(&format!("Invalid character: {c} found while reading keyword."), line, col)
}

/// Java's Character/isDigit for a BMP char: Unicode category Nd.
fn java_digit_value(c: char) -> Option<u32> {
    const ZEROS: [u32; 37] = [
        0x0030, 0x0660, 0x06F0, 0x07C0, 0x0966, 0x09E6, 0x0A66, 0x0AE6, 0x0B66, 0x0BE6, 0x0C66,
        0x0CE6, 0x0D66, 0x0DE6, 0x0E50, 0x0ED0, 0x0F20, 0x1040, 0x1090, 0x17E0, 0x1810, 0x1946,
        0x19D0, 0x1A80, 0x1A90, 0x1B50, 0x1BB0, 0x1C40, 0x1C50, 0xA620, 0xA8D0, 0xA900, 0xA9D0,
        0xA9F0, 0xAA50, 0xABF0, 0xFF10,
    ];
    let c = c as u32;
    let i = ZEROS.partition_point(|&z| z <= c);
    (i > 0 && c - ZEROS[i - 1] < 10).then(|| c - ZEROS[i - 1])
}

pub(crate) fn java_is_digit(c: char) -> bool {
    c.is_ascii_digit() || (!c.is_ascii() && java_digit_value(c).is_some())
}

/// Java's Character/digit for a UTF-16 unit, including fullwidth letters.
fn java_digit(unit: u16, radix: u32) -> Option<u32> {
    let c = char::from_u32(unit as u32)?;
    let v = java_digit_value(c).or_else(|| match c as u32 {
        0x41..=0x5A => Some(c as u32 - 0x41 + 10),
        0x61..=0x7A => Some(c as u32 - 0x61 + 10),
        0xFF21..=0xFF3A => Some(c as u32 - 0xFF21 + 10),
        0xFF41..=0xFF5A => Some(c as u32 - 0xFF41 + 10),
        _ => None,
    })?;
    (v < radix).then_some(v)
}

/// tools.reader.impl.commons/parse-symbol succeeds (and, for `rewrite`, rewrite-clj's copy of it,
/// which also accepts an empty namespace before the slash).
fn parse_symbol(token: &str, rewrite: bool) -> bool {
    if token.is_empty() || token.ends_with(':') || token.starts_with("::") {
        return false;
    }
    match token.find('/') {
        Some(i) if i > 0 || rewrite => {
            let (ns, sym) = (&token[..i], &token[i + 1..]);
            let Some(first) = sym.chars().next() else {
                return false;
            };
            matches!(sym.as_bytes(), [b'1'..=b'9'])
                || (!java_is_digit(first) && !ns.ends_with(':') && (sym == "/" || !sym.contains('/')))
        }
        Some(_) => token == "/",
        None => true,
    }
}

/// `tok` is the text after the colon(s), as read by edn's read-token (which may be empty).
/// `line`/`col`: the position after the token, its terminator not consumed.
pub fn check_keyword(tok: &str, auto_resolved: bool, line: usize, col: usize) -> Result<(), Error> {
    let _ = auto_resolved; // `::a` and `:a` are checked alike
    if !tok.starts_with(':') && parse_symbol(tok, false) {
        return Ok(());
    }
    Err(indexed(&format!("Invalid keyword: {tok}."), line, col))
}

// --- symbols

fn symbol_ok(tok: &str) -> bool {
    if tok == "/" {
        return true;
    }
    // the common case: no slash, no trailing colon
    if !tok.is_empty() && !tok.ends_with(':') && !tok.bytes().any(|b| b == b'/') {
        return !tok.starts_with("::");
    }
    parse_symbol(tok, true)
}

/// reader.cljc's read-symbol as called by parse-token.
pub fn check_symbol(tok: &str) -> Result<(), Error> {
    if symbol_ok(tok) {
        return Ok(());
    }
    Err(error(format!("Invalid symbol: {tok}.")))
}

/// The second read-symbol call, in symbol-node, on the token extended by `'` / `:` chars.
pub fn check_symbol_suffix(tok: &str) -> Result<(), Error> {
    check_symbol(tok)
}

// --- string->edn: numbers, characters and ## values

/// `tok` is a token that parse-token hands to string->edn: it starts with a backslash, with `#`
/// (the whole `##..` token) or like a number (digit, or sign and digit).
pub fn check_edn(tok: &str) -> Result<(), Error> {
    let b = tok.as_bytes();
    match b.first() {
        Some(b'\\') => {
            // backslash and one ASCII char
            if b.len() == 2 {
                return Ok(());
            }
        }
        Some(b'#') => {}
        _ => {
            // plain decimal integer: 0 or [+-]?[1-9][0-9]*
            let d = match b {
                [b'+' | b'-', rest @ ..] => rest,
                _ => b,
            };
            if matches!(d.first(), Some(b'1'..=b'9')) && d.iter().all(u8::is_ascii_digit)
                || d == b"0"
            {
                return Ok(());
            }
        }
    }
    edn_read(tok, 0).map(|_| ()).map_err(error)
}

/// The value read, as far as `##` cares: what `(str value)` gives, and whether it is a symbol.
struct Value {
    text: String,
    symbol: bool,
}

const MAX_EDN_DEPTH: usize = 200;

/// `edn/read` on what is left of the token. The token has no whitespace and, after its first char,
/// no boundary chars, so the only macro char left in it is `#`. The error is the message.
fn edn_read(mut s: &str, depth: usize) -> Result<Value, String> {
    loop {
        let mut chars = s.chars();
        let Some(c) = chars.next() else {
            return Err("EOF while reading.".into());
        };
        let after = chars.as_str();
        if java_is_digit(c) || (matches!(c, '+' | '-') && after.starts_with(java_is_digit)) {
            let end = after.find('#').map_or(s.len(), |i| i + c.len_utf8());
            return read_number(&s[..end], depth);
        }
        match c {
            '\\' => return read_char(after),
            '#' => {
                let mut rest = after.chars();
                let Some(d) = rest.next() else {
                    return Err("Unexpected EOF while reading dispatch character.".into());
                };
                let rest = rest.as_str();
                // the nested reads recurse; cap the depth (stock would go on until its stack ends)
                let deeper = |s: &str| {
                    if depth >= MAX_EDN_DEPTH {
                        Ok(Value { text: String::new(), symbol: false })
                    } else {
                        edn_read(s, depth + 1)
                    }
                };
                match d {
                    '#' => {
                        let v = deeper(rest)?;
                        let text = match (v.symbol, v.text.as_str()) {
                            (true, "Inf") => "Infinity",
                            (true, "-Inf") => "-Infinity",
                            (true, "NaN") => "NaN",
                            _ => return Err(format!("Invalid token: ##{}", v.text)),
                        };
                        return Ok(Value { text: text.into(), symbol: false });
                    }
                    '!' => s = "",
                    '_' => {
                        deeper(rest)?;
                        // what is left after the discarded form: only a number stops early
                        s = skip_form(rest, 0);
                    }
                    '<' => return Err("Unreadable form".into()),
                    _ => {
                        // a tagged literal: read the tag, then the object
                        deeper(after)?;
                        deeper(skip_form(after, 0))?;
                        // a symbol as tag takes the whole token, so the tag here is not one
                        return Err(
                            "Invalid reader tag: \"Reader tag must be a...\". Reader tags must be symbols."
                                .into(),
                        );
                    }
                }
            }
            _ => return read_symbol(s),
        }
    }
}

/// What is left of `s` after one successfully read form: symbols and characters take everything,
/// numbers stop before `#`.
fn skip_form(s: &str, depth: usize) -> &str {
    let mut chars = s.chars();
    let Some(c) = chars.next() else { return "" };
    let after = chars.as_str();
    if java_is_digit(c) || (matches!(c, '+' | '-') && after.starts_with(java_is_digit)) {
        return after.find('#').map_or("", |i| &after[i..]);
    }
    if c == '#' && depth < MAX_EDN_DEPTH {
        if let Some(rest) = after.strip_prefix('#') {
            return skip_form(rest, depth + 1);
        }
        if let Some(rest) = after.strip_prefix('_') {
            return skip_form(skip_form(rest, depth + 1), depth + 1);
        }
        if after.starts_with('!') {
            return "";
        }
        return skip_form(skip_form(after, depth + 1), depth + 1);
    }
    ""
}

fn read_symbol(s: &str) -> Result<Value, String> {
    match s {
        "nil" => return Ok(Value { text: String::new(), symbol: false }),
        "true" | "false" => return Ok(Value { text: s.into(), symbol: false }),
        _ => {}
    }
    if parse_symbol(s, false) {
        return Ok(Value { text: s.into(), symbol: true });
    }
    Err(format!("Invalid symbol: {s}."))
}

/// read-char*: `s` is what follows the backslash.
fn read_char(s: &str) -> Result<Value, String> {
    let ok = Ok(Value { text: String::new(), symbol: false });
    let Some(first) = s.chars().next() else {
        return Err("Unexpected EOF while reading character.".into());
    };
    // a boundary char or whitespace right after the backslash is the character itself
    if matches!(
        first,
        '"' | ';' | '^' | '(' | ')' | '[' | ']' | '{' | '}' | '\\' | '@' | '`' | '~' | ',' | ' '
            | '\t' | '\n' | '\x0b' | '\x0c' | '\r' | '\x1c'..='\x1f'
    ) || (!first.is_ascii() && java_whitespace(first))
    {
        return ok;
    }
    if matches!(s, "newline" | "space" | "tab" | "backspace" | "formfeed" | "return")
        || s.len() == first.len_utf8() && first.len_utf16() == 1
    {
        return ok;
    }
    if !matches!(first, 'u' | 'o') {
        return Err(format!("Unsupported character: {s}."));
    }
    let units: Vec<u16> = s.encode_utf16().collect();
    let n = units.len();
    let digits = |from_len: usize, base: u32| -> Result<u32, String> {
        let mut v = 0;
        for &u in &units[1..1 + from_len] {
            match java_digit(u, base) {
                Some(d) => v = v * base + d,
                None => {
                    // a lone surrogate is printed as '?'
                    let ch = char::from_u32(u as u32).unwrap_or('?');
                    return Err(format!("Invalid digit {ch} in unicode character \\{s}."));
                }
            }
        }
        Ok(v)
    };
    match first {
        'u' => {
            if n != 5 {
                return Err(format!("Invalid unicode literal: \\{s}."));
            }
            let v = digits(4, 16)?;
            if v > 0xD7FF && v < 0xE000 {
                return Err(format!("Invalid character literal \\u{v:x}."));
            }
            ok
        }
        'o' => {
            if n - 1 > 3 {
                return Err(format!(
                    "Invalid octal escape sequence in a character literal: {s}. Octal escape sequences must be 3 or fewer digits."
                ));
            }
            if digits(n - 1, 8)? > 0o377 {
                return Err("Octal escape sequence must be in range [0, 377].".into());
            }
            ok
        }
        _ => unreachable!("only u and o get here"),
    }
}

/// Character/isWhitespace beyond ASCII (no-break spaces are not whitespace for Java).
fn java_whitespace(c: char) -> bool {
    matches!(c, '\u{1680}' | '\u{2000}'..='\u{2006}' | '\u{2008}'..='\u{200a}'
        | '\u{2028}' | '\u{2029}' | '\u{205f}' | '\u{3000}')
}

// --- numbers

fn read_number(s: &str, depth: usize) -> Result<Value, String> {
    let number = |text: String| Ok(Value { text, symbol: false });
    let b = s.as_bytes();
    let negative = b.first() == Some(&b'-');
    let unsigned = &b[usize::from(matches!(b.first(), Some(b'+' | b'-')))..];
    let sign = |digits: String| {
        if negative && digits != "0" {
            format!("-{digits}")
        } else {
            digits
        }
    };
    let invalid = || Err(format!("Invalid number: {s}."));
    // The value's text is only needed below `##`.
    let want_text = depth > 0;

    // int-pattern
    match match_int(unsigned) {
        Some(Int::Zero) => return number("0".into()),
        Some(Int::Digits(digits, radix)) => {
            if !(2..=36).contains(&radix) {
                return Err("Radix out of range".into());
            }
            if let Some(msg) = big_integer_error(digits, radix) {
                return Err(msg);
            }
            return number(if want_text {
                sign(to_decimal(digits, radix))
            } else {
                String::new()
            });
        }
        Some(Int::BadOctal) => return invalid(),
        None => {}
    }
    if let Some(f) = match_float(unsigned) {
        if f.big {
            let scale = big_decimal_scale(&f).map_err(String::from)?;
            return number(if want_text {
                big_decimal_string(negative, &f, scale)
            } else {
                String::new()
            });
        }
        return number(if want_text {
            java_double(s.parse().unwrap_or(0.0))
        } else {
            String::new()
        });
    }
    if let Some(i) = unsigned.iter().position(|&c| c == b'/') {
        let (num, den) = (&unsigned[..i], &unsigned[i + 1..]);
        let digits = |d: &[u8]| !d.is_empty() && d.iter().all(u8::is_ascii_digit);
        if digits(num) && digits(den) {
            if den.iter().all(|&c| c == b'0') {
                return Err("Divide by zero".into());
            }
            let text = |d: &[u8]| String::from_utf8_lossy(d).into_owned();
            return number(if !want_text {
                String::new()
            } else {
                match (text(num).parse::<u128>(), text(den).parse::<u128>()) {
                    (Ok(mut n), Ok(mut d)) => {
                        let (mut x, mut y) = (n, d);
                        while y != 0 {
                            (x, y) = (y, x % y);
                        }
                        n /= x;
                        d /= x;
                        if d == 1 {
                            sign(n.to_string())
                        } else {
                            sign(format!("{n}/{d}"))
                        }
                    }
                    // beyond 128 bits the ratio is printed unreduced
                    _ => sign(format!("{}/{}", text(num), text(den))),
                }
            });
        }
    }
    invalid()
}

enum Int<'a> {
    Zero,
    Digits(&'a [u8], u32),
    BadOctal,
}

/// int-pattern, without the sign.
fn match_int(b: &[u8]) -> Option<Int<'_>> {
    let all = |d: &[u8], f: fn(&u8) -> bool| !d.is_empty() && d.iter().all(f);
    let strip_n = |d: &'_ [u8]| -> usize { d.len() - usize::from(d.last() == Some(&b'N')) };
    let body = &b[..strip_n(b)];
    if body == b"0" {
        return Some(Int::Zero);
    }
    match body {
        [b'1'..=b'9', ..] if all(body, u8::is_ascii_digit) => return Some(Int::Digits(body, 10)),
        [b'0', b'x' | b'X', hex @ ..] if all(hex, u8::is_ascii_hexdigit) => {
            return Some(Int::Digits(hex, 16))
        }
        [b'0', oct @ ..] if all(oct, |c| (b'0'..=b'7').contains(c)) => {
            return Some(Int::Digits(oct, 8))
        }
        _ => {}
    }
    // radix: ([1-9][0-9]?)[rR]([0-9A-Za-z]+)(N)?, where the digits take a final N themselves
    let r = b.iter().position(|&c| c == b'r' || c == b'R');
    if let Some(r @ 1..=2) = r {
        let (radix, digits) = (&b[..r], &b[r + 1..]);
        if radix[0] != b'0' && all(radix, u8::is_ascii_digit) && all(digits, u8::is_ascii_alphanumeric)
        {
            let radix = radix.iter().fold(0, |v, &c| v * 10 + u32::from(c - b'0'));
            return Some(Int::Digits(digits, radix));
        }
    }
    all(body, u8::is_ascii_digit).then_some(Int::BadOctal).filter(|_| body[0] == b'0')
}

/// The NumberFormatException of `new BigInteger(digits, radix)`, which parses in int-sized groups.
fn big_integer_error(digits: &[u8], radix: u32) -> Option<String> {
    const PER_INT: [usize; 37] = [
        0, 0, 30, 19, 15, 13, 11, 11, 10, 9, 9, 8, 8, 8, 8, 7, 7, 7, 7, 7, 7, 7, 6, 6, 6, 6, 6, 6,
        6, 6, 6, 6, 6, 6, 6, 6, 5,
    ];
    let valid = |c: &u8| (*c as char).to_digit(radix).is_some();
    if digits.iter().all(valid) {
        return None;
    }
    let zeros = digits.iter().take_while(|&&c| c == b'0').count();
    let digits = &digits[zeros..];
    let per = PER_INT[radix as usize];
    let mut len = digits.len() % per;
    if len == 0 {
        len = per;
    }
    let mut start = 0;
    while start < digits.len() {
        let group = &digits[start..start + len];
        if !group.iter().all(valid) {
            let group = String::from_utf8_lossy(group);
            let suffix = if radix == 10 {
                String::new()
            } else {
                format!(" under radix {radix}")
            };
            return Some(format!("For input string: \"{group}\"{suffix}"));
        }
        start += len;
        len = per;
    }
    None
}

fn to_decimal(digits: &[u8], radix: u32) -> String {
    // little-endian limbs of 9 decimal digits
    const BASE: u64 = 1_000_000_000;
    let mut limbs: Vec<u64> = vec![0];
    // quadratic; text is only wanted for the error of an absurd token, so give up on huge ones
    if digits.len() > 10_000 {
        return String::from_utf8_lossy(digits).into_owned();
    }
    for &c in digits {
        let mut carry = u64::from((c as char).to_digit(radix).unwrap_or(0));
        for l in &mut limbs {
            let v = *l * u64::from(radix) + carry;
            *l = v % BASE;
            carry = v / BASE;
        }
        if carry > 0 {
            limbs.push(carry);
        }
    }
    let mut out = limbs.pop().unwrap_or(0).to_string();
    for l in limbs.iter().rev() {
        out.push_str(&format!("{l:09}"));
    }
    out
}

struct Float<'a> {
    int: &'a [u8],
    frac: &'a [u8],
    exp_negative: bool,
    exp: &'a [u8],
    big: bool,
}

/// float-pattern, without the sign.
fn match_float(b: &[u8]) -> Option<Float<'_>> {
    fn digits(b: &[u8]) -> (&[u8], &[u8]) {
        b.split_at(b.iter().take_while(|c| c.is_ascii_digit()).count())
    }
    let (int, mut rest) = digits(b);
    if int.is_empty() {
        return None;
    }
    let mut f = Float { int, frac: &[], exp_negative: false, exp: &[], big: false };
    if let [b'.', r @ ..] = rest {
        (f.frac, rest) = digits(r);
    }
    if let [b'e' | b'E', r @ ..] = rest {
        let r = match r {
            [s @ (b'+' | b'-'), r @ ..] => {
                f.exp_negative = *s == b'-';
                r
            }
            _ => r,
        };
        (f.exp, rest) = digits(r);
        if f.exp.is_empty() {
            return None;
        }
    }
    if rest == b"M" {
        f.big = true;
        rest = &[];
    }
    rest.is_empty().then_some(f)
}

/// The scale `new BigDecimal(..)` arrives at, or its NumberFormatException.
fn big_decimal_scale(f: &Float) -> Result<i64, &'static str> {
    let zeros = f.exp.iter().take_while(|&&c| c == b'0').count();
    let exp = &f.exp[zeros..];
    if exp.len() > 10 {
        return Err("Too many nonzero exponent digits.");
    }
    let mut e = exp.iter().fold(0i64, |v, &c| v * 10 + i64::from(c - b'0'));
    if f.exp_negative {
        e = -e;
    }
    if i32::try_from(e).is_err() {
        return Err("Exponent overflow.");
    }
    let scale = f.frac.len() as i64 - e;
    if i32::try_from(scale).is_err() {
        return Err("Scale out of range.");
    }
    Ok(scale)
}

/// BigDecimal.toString
fn big_decimal_string(negative: bool, f: &Float, scale: i64) -> String {
    let all: String = f.int.iter().chain(f.frac).map(|&c| c as char).collect();
    let trimmed = all.trim_start_matches('0');
    let digits = if trimmed.is_empty() { "0" } else { trimmed };
    let sign = if negative && !trimmed.is_empty() { "-" } else { "" };
    let n = digits.len() as i64;
    let adjusted = n - 1 - scale;
    if scale >= 0 && adjusted >= -6 {
        if scale == 0 {
            format!("{sign}{digits}")
        } else if n > scale {
            let (a, b) = digits.split_at((n - scale) as usize);
            format!("{sign}{a}.{b}")
        } else {
            format!("{sign}0.{}{digits}", "0".repeat((scale - n) as usize))
        }
    } else {
        let (a, b) = digits.split_at(1);
        let dot = if b.is_empty() { "" } else { "." };
        format!("{sign}{a}{dot}{b}E{adjusted:+}")
    }
}

/// Double.toString (shortest digits; JDK 17 differs from that for a few extreme values).
fn java_double(d: f64) -> String {
    if d.is_infinite() {
        return if d > 0.0 { "Infinity" } else { "-Infinity" }.into();
    }
    let a = d.abs();
    if a == 0.0 || (1e-3..1e7).contains(&a) {
        let s = format!("{d}");
        if s.contains('.') {
            s
        } else {
            s + ".0"
        }
    } else {
        let s = format!("{d:e}");
        let (m, e) = s.split_once('e').unwrap_or((&s, "0"));
        let dot = if m.contains('.') { "" } else { ".0" };
        format!("{m}{dot}E{e}")
    }
}
