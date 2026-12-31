//! cljfmt.diff on top of java-diff-utils 1.3.0 (MyersDiff and DiffUtils.generateUnifiedDiff).
use std::collections::hash_map::{Entry, HashMap};
use std::fmt::Write;
use std::hash::{BuildHasher, Hasher};
use std::io::IsTerminal;

const CONTEXT: usize = 3;

/// Clojure's (str/split s #"\n"): trailing empty strings are dropped, but "" gives [""].
fn lines(s: &str) -> Vec<&str> {
    const LOW: u64 = 0x7f7f_7f7f_7f7f_7f7f;
    let b = s.as_bytes();
    let mut v = Vec::with_capacity(b.len() / 24 + 1);
    let mut start = 0;
    let mut cut = |at: usize| {
        v.push(&s[start..at]);
        start = at + 1;
    };
    // eight bytes at a time: the top bit of 'hit' is set exactly in the newline bytes
    let mut words = b.chunks_exact(8);
    let mut base = 0;
    for w in &mut words {
        let x = u64::from_le_bytes(w.try_into().unwrap()) ^ 0x0a0a_0a0a_0a0a_0a0a;
        let mut hit = !(((x & LOW) + LOW) | x | LOW);
        while hit != 0 {
            cut(base + hit.trailing_zeros() as usize / 8);
            hit &= hit - 1;
        }
        base += 8;
    }
    for (i, &c) in words.remainder().iter().enumerate() {
        if c == b'\n' {
            cut(base + i);
        }
    }
    if start == 0 {
        return vec![s];
    }
    v.push(&s[start..]);
    while v.last().is_some_and(|l| l.is_empty()) {
        v.pop();
    }
    v
}

/// FxHash: the keys are lines of the user's own files, so no protection against flooding.
#[derive(Default, Clone, Copy)]
struct Fx;
struct FxHasher(u64);

impl BuildHasher for Fx {
    type Hasher = FxHasher;
    fn build_hasher(&self) -> FxHasher {
        FxHasher(0)
    }
}

impl FxHasher {
    #[inline]
    fn add(&mut self, x: u64) {
        self.0 = (self.0.rotate_left(5) ^ x).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
}

impl Hasher for FxHasher {
    #[inline]
    fn write(&mut self, b: &[u8]) {
        let mut words = b.chunks_exact(8);
        for w in &mut words {
            self.add(u64::from_le_bytes(w.try_into().unwrap()));
        }
        let tail = words.remainder();
        if !tail.is_empty() {
            self.add(tail.iter().fold(0, |x, &c| x << 8 | u64::from(c)));
        }
    }
    #[inline]
    fn write_u8(&mut self, c: u8) {
        self.add(u64::from(c));
    }
    #[inline]
    fn finish(&self) -> u64 {
        self.0 ^ (self.0 >> 29)
    }
}

/// Numbers the lines so that equal lines, and only those, get equal numbers.
fn intern(a: &[&str], b: &[&str]) -> (Vec<u32>, Vec<u32>) {
    // line -> (number, position of its first occurrence in a)
    let mut ids: HashMap<&str, (u32, u32), Fx> = HashMap::with_capacity_and_hasher(a.len() + 16, Fx);
    let mut ai = Vec::with_capacity(a.len());
    for (at, l) in a.iter().enumerate() {
        let next = ids.len() as u32;
        ai.push(ids.entry(l).or_insert((next, at as u32)).0);
    }
    // most lines of b follow their predecessor's partner in a, which saves the lookup
    let mut guess = 0;
    let bi = b
        .iter()
        .map(|l| {
            if a.get(guess) == Some(l) {
                guess += 1;
                return ai[guess - 1];
            }
            let next = ids.len() as u32;
            match ids.entry(l) {
                Entry::Occupied(e) => {
                    let (id, at) = *e.get();
                    guess = at as usize + 1;
                    id
                }
                Entry::Vacant(e) => {
                    e.insert((next, u32::MAX));
                    next
                }
            }
        })
        .collect();
    (ai, bi)
}

#[derive(Debug)]
struct Delta {
    orig: usize,
    orig_len: usize,
    rev: usize,
    rev_len: usize,
}

/// A snake and the diff node it starts at: from x = 'start' to x = 'end' on diagonal k. Record 0
/// is the root node (0, 0).
struct Snake {
    start: i32,
    end: i32,
    k: i32,
    /// the record that the diff node links back to
    prev: u32,
}

/// Marks a diagonal that was not reached: it loses every comparison.
const UNREACHED: i32 = -2;

/// The furthest points of one parity of diagonals: x, and the record a later diff node links to.
struct Front {
    x: Vec<i32>,
    link: Vec<u32>,
}

/// MyersDiff.buildPath and buildRevision; deltas in ascending order. 'a' and 'b' are line numbers
/// below u32::MAX - 1.
///
/// Three things differ from the Java code without changing the result.
///
/// The common prefix is skipped: the Java code passes it in one snake, and every later node
/// extends from the node that this produces.
///
/// Diagonals without any point inside the n x m grid are skipped. A node's x is the larger of its
/// two candidates, so the candidates of a node inside the grid are inside it too, and theirs in
/// turn. The end node (n, m) therefore depends only on nodes inside the grid, all on diagonals
/// -m..=n, whatever the values outside are.
///
/// Once the search has gone on for a while, the edit distance D is computed directly (n + m - 2 *
/// lcs). The end node, on diagonal K = n - m in round D, depends only on the diagonals within
/// D - d of K in round d, so the others are no longer computed: about half of all the work.
///
/// Each round first chooses the predecessor for all its diagonals and then follows the snakes; a
/// round only reads the previous one (the other parity). Only diagonal n - m can reach the end
/// first: a path that passes the end elsewhere could be shortened.
fn myers(a: &[u32], b: &[u32]) -> Vec<Delta> {
    myers_from(a, b, None)
}

/// The length of the longest common subsequence of 'a' and 'b', 64 positions of 'a' at a time
/// (the bit-vector algorithm of Allison and Dix). The line numbers in 'a' are dense.
fn lcs(a: &[u32], b: &[u32]) -> usize {
    const NONE: u32 = u32::MAX;
    let words = a.len().div_ceil(64);
    // the positions of each line of a, chained
    let ids = a.iter().max().map_or(0, |&x| x as usize + 1);
    let mut head = vec![NONE; ids];
    let mut next = vec![NONE; a.len()];
    let mut count = vec![0u32; ids];
    for (i, &x) in a.iter().enumerate().rev() {
        next[i] = head[x as usize];
        head[x as usize] = i as u32;
        count[x as usize] += 1;
    }
    let set = |mask: &mut [u64], mut at: u32| {
        while at != NONE {
            mask[at as usize / 64] |= 1 << (at % 64);
            at = next[at as usize];
        }
    };
    // masks of frequent lines are kept, the others are made for one use
    let mut kept = vec![NONE; ids];
    let mut masks: Vec<u64> = Vec::new();
    let mut scratch = vec![0u64; words];
    // a zero bit counts one line of the common subsequence
    let mut v = vec![!0u64; words];
    for &y in b {
        let Some(&first) = head.get(y as usize).filter(|&&h| h != NONE) else { continue };
        let frequent = count[y as usize] as usize > words / 4;
        let mask: &[u64] = if frequent {
            if kept[y as usize] == NONE {
                kept[y as usize] = (masks.len() / words) as u32;
                masks.resize(masks.len() + words, 0);
                let at = masks.len() - words;
                set(&mut masks[at..], first);
            }
            let at = kept[y as usize] as usize * words;
            &masks[at..at + words]
        } else {
            set(&mut scratch, first);
            &scratch
        };
        let mut carry = false;
        for (v, &m) in v.iter_mut().zip(mask) {
            let (sum, c1) = v.overflowing_add(*v & m);
            let (sum, c2) = sum.overflowing_add(u64::from(carry));
            carry = c1 | c2;
            *v = sum | (*v & !m);
        }
        if !frequent {
            let mut at = first;
            while at != NONE {
                scratch[at as usize / 64] = 0;
                at = next[at as usize];
            }
        }
    }
    // the unused bits of the last word stay set or are not counted
    let used = |i: usize| if i + 1 == words && a.len() % 64 != 0 { (1u64 << (a.len() % 64)) - 1 } else { !0 };
    v.iter().enumerate().map(|(i, &v)| (!v & used(i)).count_ones() as usize).sum()
}

/// myers with the round at which the edit distance is computed ahead; None picks it by size.
fn myers_from(a: &[u32], b: &[u32], ahead: Option<i32>) -> Vec<Delta> {
    let skip = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    let (a, b) = (&a[skip..], &b[skip..]);
    if a.is_empty() && b.is_empty() {
        return Vec::new();
    }
    assert!(a.len() + b.len() < (i32::MAX / 4) as usize);
    let (n, m) = (a.len() as i32, b.len() as i32);
    // x counts the steps to the right (at most d <= n + m) and along snakes (at most min(n, m)),
    // and likewise y; padding that far with two different values makes bounds tests unnecessary
    let reach = (n + m + n.min(m) + 2) as usize;
    let pad = |v: &[u32], with: u32| {
        let mut p = Vec::with_capacity(reach);
        p.extend_from_slice(v);
        p.resize(reach, with);
        p
    };
    let (pa, pb) = (pad(a, u32::MAX), pad(b, u32::MAX - 1));

    // diagonal k is at (k + off) / 2 in the front of its parity
    let off = (m + 3) & !1;
    let size = ((off + n + 3) / 2 + 1) as usize;
    let mut fronts = [0, 1].map(|_| Front { x: vec![0; size], link: vec![0; size] });
    let at = |k: i32| ((k + off) >> 1) as usize;
    // the diagonals of round d: -d..=d, within -m..=n, of d's parity
    let range = |d: i32| ((-d).max(-m + ((m - d) & 1)), d.min(n - ((n - d) & 1)));
    // computing D costs about n * m / 64 steps, the rounds so far about d * d / 2
    let ahead = ahead.unwrap_or_else(|| ((f64::from(n) * f64::from(m)).sqrt() as i32 / 8).max(32));
    let mut distance = None;

    let mut snakes = vec![Snake { start: 0, end: 0, k: 0, prev: 0 }];
    let end_k = n - m;
    let mut before = (0, 0);
    let mut d = 0;
    let (end_x, end_link, chosen_x) = loop {
        d += 1;
        if d == ahead {
            distance = Some(n + m - 2 * lcs(a, b) as i32);
        }
        let (mut lo, mut hi) = range(d);
        if let Some(total) = distance {
            // K - (total - d) has the parity of d, since total and K have that of n + m
            debug_assert!(d <= total && (total - end_k) & 1 == 0);
            lo = lo.max(end_k - (total - d));
            hi = hi.min(end_k + (total - d));
        }
        let parity = (d & 1) as usize;
        let [even, odd] = &mut fronts;
        let (new, old) = if parity == 0 { (even, odd) } else { (odd, even) };
        if lo - 1 < before.0 {
            old.x[at(lo - 1)] = UNREACHED;
        }
        if hi + 1 > before.1 {
            old.x[at(hi + 1)] = UNREACHED;
        }
        before = (lo, hi);
        let count = ((hi - lo) / 2 + 1) as usize;
        let (from, to) = (at(lo - 1), at(lo));
        let xs = &mut new.x[to..to + count];
        let links = &mut new.link[to..to + count];
        // step down from k+1 if x[k-1] < x[k+1], else right from k-1
        {
            let ox = &old.x[from..from + count + 1];
            let ol = &old.link[from..from + count + 1];
            let pairs = ox[..count].iter().zip(&ox[1..]).zip(ol[..count].iter().zip(&ol[1..]));
            // written with masks so that it compiles to four lanes at a time
            for ((x, link), ((&left, &right), (&l_left, &l_right))) in xs.iter_mut().zip(links.iter_mut()).zip(pairs) {
                let down = -i32::from(left < right);
                *x = (right & down) | ((left + 1) & !down);
                *link = (l_right & down as u32) | (l_left & !down as u32);
            }
        }
        // the end node's x before its snake
        let is_end = (end_k - lo) & 1 == 0 && lo <= end_k && end_k <= hi;
        let chosen = if is_end { xs[((end_k - lo) / 2) as usize] } else { 0 };
        // Most diagonals have no snake: test four at once, so that there is one branch for them.
        // SAFETY (all get_unchecked below): 0 <= x < reach and 0 <= x - k < reach, see 'reach'; a
        // snake stops at the padding at the latest
        let matches = |x: i32, k: i32| unsafe {
            debug_assert!(x >= 0 && x - k >= 0 && (x as usize) < reach && ((x - k) as usize) < reach);
            *pa.get_unchecked(x as usize) == *pb.get_unchecked((x - k) as usize)
        };
        let mut follow = |x: &mut i32, link: &mut u32, k: i32| {
            let start = *x;
            let mut i = start + 1;
            while matches(i, k) {
                i += 1;
            }
            snakes.push(Snake { start, end: i, k, prev: *link });
            *link = (snakes.len() - 1) as u32;
            *x = i;
        };
        let mut k = lo;
        let mut x4 = xs.chunks_exact_mut(4);
        let mut l4 = links.chunks_exact_mut(4);
        for (x, link) in (&mut x4).zip(&mut l4) {
            let mut hits = u32::from(matches(x[0], k))
                | u32::from(matches(x[1], k + 2)) << 1
                | u32::from(matches(x[2], k + 4)) << 2
                | u32::from(matches(x[3], k + 6)) << 3;
            while hits != 0 {
                let t = hits.trailing_zeros() as usize & 3;
                follow(&mut x[t], &mut link[t], k + 2 * t as i32);
                hits &= hits - 1;
            }
            k += 8;
        }
        for (x, link) in x4.into_remainder().iter_mut().zip(l4.into_remainder()) {
            if matches(*x, k) {
                follow(x, link, k);
            }
            k += 2;
        }
        if is_end {
            let t = ((end_k - lo) / 2) as usize;
            if xs[t] >= n {
                break (xs[t], links[t], chosen);
            }
        }
    };

    let mut deltas = Vec::new();
    // the last diff node, and the record it links back to
    let (mut x, mut y, mut prev) = if end_x > chosen_x {
        let s = &snakes[end_link as usize];
        (s.start, s.start - s.k, s.prev)
    } else {
        (end_x, end_x - end_k, end_link)
    };
    loop {
        let q = &snakes[prev as usize];
        let (qx, qy) = (q.end, q.end - q.k);
        deltas.push(Delta {
            orig: skip + qx as usize,
            orig_len: (x - qx) as usize,
            rev: skip + qy as usize,
            rev_len: (y - qy) as usize,
        });
        if prev == 0 {
            break;
        }
        (x, y, prev) = (q.start, q.start - q.k, q.prev);
    }
    deltas.reverse();
    deltas
}

fn push_line(out: &mut String, mark: char, line: &str) {
    out.push('\n');
    out.push(mark);
    out.push_str(line);
}

/// DiffUtils.processDeltas: one hunk
fn hunk(out: &mut String, orig: &[&str], rev: &[&str], deltas: &[Delta]) {
    let (first, last) = (&deltas[0], &deltas[deltas.len() - 1]);
    let orig_start = (first.orig + 1).saturating_sub(CONTEXT).max(1);
    let rev_start = (first.rev + 1).saturating_sub(CONTEXT).max(1);
    let mut line = first.orig.saturating_sub(CONTEXT);
    let end = last.orig + last.orig_len;
    let after = orig.len().saturating_sub(end).min(CONTEXT);
    let orig_total = end + after - line;
    let removed: usize = deltas.iter().map(|d| d.orig_len).sum();
    let added: usize = deltas.iter().map(|d| d.rev_len).sum();
    let rev_total = orig_total - removed + added;
    // writing to a String cannot fail
    let _ = write!(out, "\n@@ -{},{} +{},{} @@", orig_start, orig_total, rev_start, rev_total);
    for d in deltas {
        for l in &orig[line..d.orig] {
            push_line(out, ' ', l);
        }
        for l in &orig[d.orig..d.orig + d.orig_len] {
            push_line(out, '-', l);
        }
        for l in &rev[d.rev..d.rev + d.rev_len] {
            push_line(out, '+', l);
        }
        line = d.orig + d.orig_len;
    }
    for l in orig.iter().skip(line).take(CONTEXT) {
        push_line(out, ' ', l);
    }
}

pub fn unified_diff(filename: &str, original: &str, revised: &str) -> String {
    let (a, b) = (lines(original), lines(revised));
    // the common prefix needs no numbers
    let same = a.iter().zip(&b).take_while(|(x, y)| x == y).count();
    let (ai, bi) = intern(&a[same..], &b[same..]);
    let mut deltas = myers(&ai, &bi);
    if deltas.is_empty() {
        return String::new();
    }
    for d in &mut deltas {
        d.orig += same;
        d.rev += same;
    }
    let mut out = String::with_capacity(original.len() / 2 + 256);
    let _ = write!(out, "--- a/{}\n+++ b/{}", filename, filename);
    let mut from = 0;
    for i in 1..=deltas.len() {
        // join while position + size + context >= next position - context
        if i == deltas.len() || deltas[i - 1].orig + deltas[i - 1].orig_len + 2 * CONTEXT < deltas[i].orig {
            hunk(&mut out, &a, &b, &deltas[from..i]);
            from = i;
        }
    }
    out
}

/// (and (System/console) (System/getenv "TERM") (not (System/getenv "NO_COLOR")))
pub fn ansi_colors() -> bool {
    std::io::stdin().is_terminal()
        && std::io::stdout().is_terminal()
        && std::env::var_os("TERM").is_some()
        && std::env::var_os("NO_COLOR").is_none()
}

fn is_terminator(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// The three (?m) replacements of colorize-diff, with colours on.
fn paint(diff: &str) -> String {
    let mut out = String::with_capacity(diff.len() + diff.len() / 8);
    let mut rest = diff;
    loop {
        let end = rest.find(is_terminator).unwrap_or(rest.len());
        let line = &rest[..end];
        let color = if line.len() >= 4 && line.starts_with("@@") && line.ends_with("@@") {
            Some("[036m")
        } else if line.starts_with('+') && !line.starts_with("+++") {
            Some("[032m")
        } else if line.starts_with('-') && !line.starts_with("---") {
            Some("[031m")
        } else {
            None
        };
        match color {
            Some(c) => {
                for part in ["\x1b", c, line, "\x1b", "[0m"] {
                    out.push_str(part);
                }
            }
            None => out.push_str(line),
        }
        match rest[end..].chars().next() {
            Some(t) => {
                out.push(t);
                rest = &rest[end + t.len_utf8()..];
            }
            None => return out,
        }
    }
}

/// cljfmt.diff/colorize-diff
pub fn colorize(diff: &str) -> String {
    if ansi_colors() {
        paint(diff)
    } else {
        diff.to_string()
    }
}
