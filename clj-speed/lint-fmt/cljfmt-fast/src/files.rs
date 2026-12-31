//! File selection of cljfmt.tool and cljfmt.io: which files, in which order, under what name.
use crate::jregex::Regex;
use crate::options::Options;
use std::path::PathBuf;

#[derive(Clone, Debug)]
pub struct Entry {
    /// the path to open, normalised as java.io.File does; "-" for standard input
    pub path: PathBuf,
    /// cljfmt's project-path
    pub display: String,
    pub stdin: bool,
}

pub fn select(opts: &Options, fix: bool) -> Vec<Entry> {
    collect(&opts.paths, opts.project_root.as_deref(), &opts.file_pattern, fix)
}

/// java.io.File's normalisation: no doubled or trailing slashes.
pub fn java_path(s: &str) -> String {
    if !s.contains("//") && !(s.len() > 1 && s.ends_with('/')) {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c != '/' || !out.ends_with('/') {
            out.push(c);
        }
    }
    if out.len() > 1 && out.ends_with('/') {
        out.pop();
    }
    out
}

/// Names of the absolute path, with "." and ".." resolved textually.
fn names<'a>(cwd: &'a str, path: &'a str) -> Vec<&'a str> {
    let base = if path.starts_with('/') { "" } else { cwd };
    let mut v = Vec::new();
    for c in base.split('/').chain(path.split('/')) {
        match c {
            "" | "." => {}
            ".." => {
                v.pop();
            }
            c => v.push(c),
        }
    }
    v
}

/// Path.relativize of two absolute, normalised paths
fn relativize(base: &[&str], child: &[&str]) -> String {
    let common = base.iter().zip(child).take_while(|(a, b)| a == b).count();
    let mut out = String::new();
    for part in std::iter::repeat_n("..", base.len() - common).chain(child[common..].iter().copied()) {
        if !out.is_empty() {
            out.push('/');
        }
        out.push_str(part);
    }
    out
}

/// Clojure's hasheq of a string: Murmur3.hashInt of String.hashCode
fn hasheq(s: &str) -> u32 {
    let h = s.encode_utf16().fold(0u32, |h, u| h.wrapping_mul(31).wrapping_add(u as u32));
    if h == 0 {
        return 0;
    }
    let k = h.wrapping_mul(0xcc9e2d51).rotate_left(15).wrapping_mul(0x1b873593);
    let mut h1 = k.rotate_left(13).wrapping_mul(5).wrapping_add(0xe6546b64);
    h1 ^= 4;
    h1 ^= h1 >> 16;
    h1 = h1.wrapping_mul(0x85ebca6b);
    h1 ^= h1 >> 13;
    h1 = h1.wrapping_mul(0xc2b2ae35);
    h1 ^ (h1 >> 16)
}

/// (seq (set strings)): the trie of PersistentHashSet orders by 5-bit groups of the hash, lowest
/// group first; equal hashes stay in insertion order.
pub fn hash_set_order(items: &[String]) -> Vec<&str> {
    let mut seen = std::collections::HashSet::new();
    let mut v: Vec<(u64, &str)> = items
        .iter()
        .filter(|s| seen.insert(s.as_str()))
        .map(|s| {
            let h = hasheq(s) as u64;
            let key = (0..7).fold(0u64, |k, i| (k << 5) | ((h >> (5 * i)) & 31));
            (key, s.as_str())
        })
        .collect();
    v.sort_by_key(|x| x.0);
    v.into_iter().map(|x| x.1).collect()
}

struct Walker<'a> {
    pattern: &'a Regex,
    /// the directory argument, normalised
    dir: String,
    /// its absolute names, and those of the project root
    dir_names: Vec<&'a str>,
    root: &'a [&'a str],
    out: Vec<Entry>,
}

impl Walker<'_> {
    fn add(&mut self, rel: &str) {
        let mut full = self.dir_names.clone();
        full.extend(rel.split('/').filter(|c| !c.is_empty()));
        let display = relativize(self.root, &full);
        let path = if rel.is_empty() {
            self.dir.clone()
        } else if self.dir == "/" {
            format!("/{}", rel)
        } else {
            format!("{}/{}", self.dir, rel)
        };
        self.out.push(Entry { path: PathBuf::from(path), display, stdin: false });
    }

    /// file-seq, pre-order: 'at' is the directory to list, 'rel' its name relative to the
    /// argument. Non-UTF-8 names are opened by their real bytes.
    fn walk(&mut self, at: &mut PathBuf, rel: &mut String) {
        let Ok(entries) = std::fs::read_dir(&*at) else { return };
        for e in entries {
            let Ok(e) = e else { break };
            let name = e.file_name();
            let is_dir = match e.file_type() {
                Ok(t) if t.is_symlink() => std::fs::metadata(e.path()).is_ok_and(|m| m.is_dir()),
                Ok(t) => t.is_dir(),
                Err(_) => false,
            };
            let len = rel.len();
            if len > 0 {
                rel.push('/');
            }
            let lossy = name.to_string_lossy();
            rel.push_str(&lossy);
            // a matching directory passes the filter too (and then cannot be read)
            if self.pattern.find(rel) {
                self.add(rel);
                if matches!(lossy, std::borrow::Cow::Owned(_)) {
                    at.push(&name);
                    self.out.last_mut().unwrap().path = at.clone();
                    at.pop();
                }
            }
            if is_dir {
                at.push(&name);
                self.walk(at, rel);
                at.pop();
            }
            rel.truncate(len);
        }
    }
}

/// The files to process, in order. Paths that do not exist are skipped. 'fix' visits the paths in
/// the order of (set paths).
pub fn collect(paths: &[String], project_root: Option<&str>, file_pattern: &Regex, fix: bool) -> Vec<Entry> {
    let cwd = std::env::current_dir().map(|p| p.to_string_lossy().into_owned()).unwrap_or_else(|_| "/".into());
    let root_path = java_path(project_root.unwrap_or("."));
    let root = names(&cwd, &root_path);
    let ordered: Vec<&str> = if fix { hash_set_order(paths) } else { paths.iter().map(String::as_str).collect() };
    let mut out = Vec::new();
    for p in ordered {
        if p == "-" {
            out.push(Entry { path: "-".into(), display: "STDIN".into(), stdin: true });
            continue;
        }
        let path = java_path(p);
        let Ok(meta) = std::fs::metadata(&path) else { continue };
        if !meta.is_dir() {
            let display = relativize(&root, &names(&cwd, &path));
            out.push(Entry { path: PathBuf::from(path), display, stdin: false });
            continue;
        }
        let mut w = Walker {
            pattern: file_pattern,
            dir_names: names(&cwd, &path),
            dir: path.clone(),
            root: &root,
            out,
        };
        if file_pattern.find("") {
            w.add("");
        }
        w.walk(&mut PathBuf::from(&path), &mut String::new());
        out = w.out;
    }
    out
}
