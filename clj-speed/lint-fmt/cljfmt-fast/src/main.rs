//! cljfmt-fast: the check and fix commands of cljfmt 0.16.4.
mod cli;
mod config;
mod diff;
mod edn;
mod files;
mod format;
mod jregex;
mod options;
mod parser;
mod sexpr;
mod token;
mod trace;
mod tree;

use files::Entry;
use format::Rules;
use options::Options;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;
use trace::FormatError;

/// Room for deeply nested forms; only touched pages are ever used.
const STACK: usize = 256 << 20;

/// What came out of one file.
enum Outcome {
    Same,
    /// new text (fix) or diff (check)
    Changed(String),
    /// fix on stdin prints the text even if nothing changed
    Stdin { text: String, changed: bool },
    Failed(Box<FormatError>),
    /// Stock dies here: an unreadable file or a Java Error, which it does not catch.
    Fatal(String),
}

fn main() {
    let args: Vec<String> = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let code = match cli::parse(&args) {
        cli::Outcome::Exit { stdout, stderr, code } => {
            let _ = std::io::stdout().write_all(stdout.as_bytes());
            let _ = std::io::stderr().write_all(stderr.as_bytes());
            code
        }
        cli::Outcome::Run { fix, opts, .. } => run(fix, &opts),
    };
    std::process::exit(code);
}

/// Calls f for 0..n on all cores and returns the results in order.
fn parallel<T: Send>(n: usize, f: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let threads = std::thread::available_parallelism().map_or(1, |x| x.get()).min(n);
    let next = AtomicUsize::new(0);
    let done: Mutex<Vec<(usize, T)>> = Mutex::new(Vec::with_capacity(n));
    let work = || {
        let mut mine = Vec::new();
        loop {
            let i = next.fetch_add(1, Ordering::Relaxed);
            if i >= n { break }
            mine.push((i, f(i)));
        }
        done.lock().unwrap().extend(mine);
    };
    std::thread::scope(|s| {
        for _ in 0..threads {
            std::thread::Builder::new().stack_size(STACK).spawn_scoped(s, work).expect("cannot start a thread");
        }
    });
    let mut v = done.into_inner().unwrap();
    v.sort_unstable_by_key(|x| x.0);
    v.into_iter().map(|x| x.1).collect()
}

/// parallel for formatting: files after the first fatal one are left out, since stock never gets
/// to them.
fn parallel_until_fatal(n: usize, f: impl Fn(usize) -> Outcome + Sync) -> Vec<Outcome> {
    let fatal = AtomicUsize::new(usize::MAX);
    parallel(n, |i| {
        if i > fatal.load(Ordering::Relaxed) { return Outcome::Same }
        let r = f(i);
        if matches!(r, Outcome::Fatal(_)) { fatal.fetch_min(i, Ordering::Relaxed); }
        r
    })
}

fn read(e: &Entry) -> std::io::Result<String> {
    let bytes = if e.stdin {
        let mut b = Vec::new();
        std::io::stdin().read_to_end(&mut b)?;
        b
    } else {
        std::fs::read(&e.path)?
    };
    Ok(match String::from_utf8(bytes) {
        Ok(s) => s,
        Err(e) => decode_lossy(e.as_bytes()),
    })
}

/// Java's UTF-8 decoding with replacement. It differs from from_utf8_lossy only for encoded
/// surrogates, which give one replacement character per sequence and not one per byte.
fn decode_lossy(mut b: &[u8]) -> String {
    let cont = |b: &[u8], i: usize| b.get(i).is_some_and(|c| c & 0xC0 == 0x80);
    let mut out = String::with_capacity(b.len() + 16);
    loop {
        match std::str::from_utf8(b) {
            Ok(s) => {
                out.push_str(s);
                return out;
            }
            Err(e) => {
                let (good, bad) = b.split_at(e.valid_up_to());
                out.push_str(std::str::from_utf8(good).unwrap());
                out.push('\u{fffd}');
                let n = if bad[0] == 0xED && cont(bad, 1) {
                    if cont(bad, 2) { 3 } else { 2 }
                } else {
                    e.error_len().unwrap_or(bad.len())
                };
                b = &bad[n..];
            }
        }
    }
}

fn process(e: &Entry, text: std::io::Result<String>, fix: bool, opts: &Options, rules: &Rules) -> Outcome {
    let original = match text {
        Ok(s) => s,
        Err(err) => return Outcome::Fatal(format!("java.io.FileNotFoundException: {} ({})", e.path.display(), io_reason(&err))),
    };
    match format::reformat_string(&original, opts, rules) {
        Err(err) if err.fatal => Outcome::Fatal(err.message),
        Err(err) => Outcome::Failed(err),
        Ok(None) if e.stdin && fix => Outcome::Stdin { text: original, changed: false },
        Ok(Some(new)) if e.stdin && fix => Outcome::Stdin { text: new, changed: true },
        Ok(None) => Outcome::Same,
        Ok(Some(new)) if fix => Outcome::Changed(new),
        Ok(Some(new)) => {
            let d = diff::unified_diff(&e.display, &original, &new);
            Outcome::Changed(if opts.ansi { diff::colorize(&d) } else { d })
        }
    }
}
fn io_reason(e: &std::io::Error) -> String {
    let s = e.to_string();
    s.split(" (os error").next().unwrap_or("").to_string()
}

fn run(fix: bool, opts: &Options) -> i32 {
    let entries = files::select(opts, fix);
    let rules = Rules::new(opts);
    let mut results = if fix { fix_files(&entries, opts, &rules) } else {
        let stdin = entries.iter().position(|e| e.stdin);
        parallel_until_fatal(entries.len(), |i| {
            // a second "-" finds the stream closed
            if entries[i].stdin && stdin != Some(i) { return Outcome::Fatal("java.io.IOException: Stream closed".into()) }
            process(&entries[i], read(&entries[i]), false, opts, &rules)
        })
    };
    let mut stdout = std::io::BufWriter::with_capacity(1 << 16, std::io::stdout().lock());
    let mut err = String::new();
    let (mut errors, mut incorrect) = (0, 0);
    for (e, r) in entries.iter().zip(results.drain(..)) {
        let name = &e.display;
        if opts.verbose && !opts.quiet { err.push_str(&format!("Processing file: {name}\n")) }
        match r {
            Outcome::Same => {}
            Outcome::Changed(_) if fix => {
                if !opts.quiet { err.push_str(&format!("Reformatted {name}\n")) }
            }
            Outcome::Stdin { text, changed } => {
                let _ = stdout.write_all(text.as_bytes());
                if changed && !opts.quiet { err.push_str(&format!("Reformatted {name}\n")) }
            }
            Outcome::Changed(diff) => {
                incorrect += 1;
                if !opts.quiet { err.push_str(&format!("{name} has incorrect formatting\n")) }
                let _ = stdout.write_all(diff.as_bytes());
                let _ = stdout.write_all(b"\n");
            }
            Outcome::Failed(ex) => {
                errors += 1;
                if !opts.quiet {
                    err.push_str(&format!("Failed to format file: {name}\n"));
                    err.push_str(&ex.message);
                    err.push('\n');
                }
            }
            Outcome::Fatal(msg) => {
                let _ = stdout.flush();
                err.push_str(&format!("Exception in thread \"main\" {msg}\n"));
                let _ = std::io::stderr().write_all(err.as_bytes());
                return 1;
            }
        }
    }
    let _ = stdout.flush();
    let code = if errors > 0 { 2 } else if incorrect > 0 { 1 } else { 0 };
    if !fix && !opts.quiet {
        if errors > 0 { err.push_str(&format!("{errors} file(s) could not be parsed for formatting\n")) }
        if incorrect > 0 { err.push_str(&format!("{incorrect} file(s) formatted incorrectly\n")) }
        if code == 0 { err.push_str("All source files formatted correctly\n") }
    }
    let _ = std::io::stderr().write_all(err.as_bytes());
    code
}

/// Equal for two paths that lead to the same file.
#[cfg(unix)]
fn file_identity(e: &Entry) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    if e.stdin { return None }
    std::fs::metadata(&e.path).ok().map(|m| (m.dev(), m.ino()))
}
#[cfg(not(unix))]
fn file_identity(e: &Entry) -> Option<std::path::PathBuf> {
    if e.stdin { None } else { std::fs::canonicalize(&e.path).ok() }
}

fn fix_files(entries: &[Entry], opts: &Options, rules: &Rules) -> Vec<Outcome> {
    // A file reached by two paths is formatted twice, one after the other.
    let mut earlier: Vec<Option<usize>> = vec![None; entries.len()];
    let mut seen = HashMap::with_capacity(entries.len());
    for (i, id) in parallel(entries.len(), |i| file_identity(&entries[i])).into_iter().enumerate() {
        if let Some(id) = id { earlier[i] = seen.insert(id, i) }
    }
    let mut results = parallel_until_fatal(entries.len(), |i| {
        if earlier[i].is_some() { return Outcome::Same }
        process(&entries[i], read(&entries[i]), true, opts, rules)
    });
    let write = |i: usize, text: &str| std::fs::write(&entries[i].path, text).err()
        .map(|e| Outcome::Fatal(format!("java.io.FileNotFoundException: {} ({})", entries[i].path.display(), io_reason(&e))));
    // Stock stops at the first fatal file, so nothing after it may be written.
    let end = results.iter().position(|r| matches!(r, Outcome::Fatal(_))).unwrap_or(results.len());
    let failed = parallel(end, |i| match &results[i] {
        Outcome::Changed(text) => write(i, text),
        _ => None,
    });
    for (i, f) in failed.into_iter().enumerate() {
        if let Some(f) = f { results[i] = f }
    }
    for i in 0..end {
        if earlier[i].is_none() { continue }
        let r = std::thread::scope(|s| {
            std::thread::Builder::new().stack_size(STACK)
                .spawn_scoped(s, || process(&entries[i], read(&entries[i]), true, opts, rules)).expect("cannot start a thread").join().unwrap()
        });
        results[i] = match &r {
            Outcome::Changed(text) => write(i, text).unwrap_or(r),
            _ => r,
        };
    }
    results
}
