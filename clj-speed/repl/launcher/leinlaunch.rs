// leinlaunch: cache what "lein repl :headless" launches and exec java directly.
// std only; Unix (macOS, Linux). See README.md for the plan format and guarantees.
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::Write;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{exit, Command};
use std::time::{SystemTime, UNIX_EPOCH};

const PLAN_FORMAT: &str = "1"; // of the file; see PLAN-FORMAT.md. Other programs read it, so it changes only when they must
const VERSION: &str = "3";     // part of the key: raise it to retire the plans of earlier launchers
type Env = BTreeMap<OsString, OsString>;
type R<T> = Result<T, String>;

fn say(s: &str) { eprintln!("leinlaunch: {}", s); }

fn fnv(data: &[u8]) -> String {
    let mut h: u128 = 0x6c62272e07bb014262b821756295c58d;
    for b in data { h ^= *b as u128; h = h.wrapping_mul(0x0000000001000000000000000000013B); }
    format!("{:032x}", h)
}

fn esc(b: &[u8]) -> Vec<u8> {
    let mut o = Vec::with_capacity(b.len());
    for &c in b {
        match c { b'\\' => o.extend(b"\\\\"), b'\n' => o.extend(b"\\n"), b'\t' => o.extend(b"\\t"), b'\r' => o.extend(b"\\r"), _ => o.push(c) }
    }
    o
}
fn unesc(b: &[u8]) -> Vec<u8> {
    let mut o = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && i + 1 < b.len() {
            i += 1;
            o.push(match b[i] { b'n' => b'\n', b't' => b'\t', b'r' => b'\r', c => c });
        } else { o.push(b[i]) }
        i += 1;
    }
    o
}
fn rec(out: &mut Vec<u8>, fields: &[&[u8]]) {
    for (i, f) in fields.iter().enumerate() { if i > 0 { out.push(b'\t') } out.extend(esc(f)); }
    out.push(b'\n');
}
fn parse_recs(data: &[u8]) -> Vec<Vec<Vec<u8>>> {
    data.split(|&c| c == b'\n').filter(|l| !l.is_empty())
        .map(|l| l.split(|&c| c == b'\t').map(unesc).collect()).collect()
}
fn os(b: &[u8]) -> OsString { OsString::from_vec(b.to_vec()) }

// ---------- file identity ----------
fn stamp(p: &Path) -> String {
    match fs::metadata(p) {
        Err(_) => "missing".into(),
        Ok(m) if m.is_dir() => "dir".into(),
        Ok(m) => format!("{}:{}.{}:{}.{}:{}", m.size(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec(), m.ino()),
    }
}
fn walk_tree(p: &Path, depth: u32, out: &mut Vec<u8>) {
    if depth > 40 { out.extend(b"too-deep\n"); return }
    // pom.properties is rewritten on every launch (by lein and by us), so only its presence counts
    let s = if p.file_name() == Some(OsStr::new("pom.properties")) && p.is_file() { "present".to_string() } else { stamp(p) };
    out.extend(p.as_os_str().as_bytes()); out.push(b' '); out.extend(s.as_bytes()); out.push(b'\n');
    if s == "dir" {
        if let Ok(rd) = fs::read_dir(p) {
            let mut v: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
            v.sort();
            for c in v { walk_tree(&c, depth + 1, out) }
        }
    }
}
fn tree(p: &Path) -> String { let mut v = Vec::new(); walk_tree(p, 0, &mut v); fnv(&v) }
// file: a directory is just "dir". entry: also a directory's own times, which change when something is added to it.
fn stamp_kind(kind: &str, p: &Path) -> String {
    match kind {
        "tree" => tree(p),
        "entry" => fs::metadata(p).map(|m| format!("{}:{}.{}:{}.{}:{}", m.size(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec(), m.ino())).unwrap_or("missing".into()),
        _ => stamp(p),
    }
}

// names and bytes of everything under a directory
fn content_tree(p: &Path) -> String {
    let mut v = Vec::new();
    for (rel, f) in files_under(p) { rec(&mut v, &[rel.as_os_str().as_bytes(), fnv(&fs::read(f).unwrap_or_default()).as_bytes()]) }
    fnv(&v)
}
// (relative, full) of every file, sorted; directory symlinks are followed to a fixed depth
fn files_under(root: &Path) -> Vec<(PathBuf, PathBuf)> {
    let mut out = vec![];
    let mut todo = vec![(root.to_path_buf(), 0)];
    while let Some((d, depth)) = todo.pop() {
        for e in fs::read_dir(d).into_iter().flatten().flatten() {
            let p = e.path();
            if p.is_dir() { if depth < 40 { todo.push((p, depth + 1)) } } else { out.push((p.strip_prefix(root).unwrap_or(&p).to_path_buf(), p)) }
        }
    }
    out.sort();
    out
}
fn outputs(compile: &Path) -> Vec<(PathBuf, PathBuf)> { files_under(compile).into_iter().filter(|(r, _)| !r.starts_with("META-INF/maven")).collect() }

// javac searches the whole classpath, so a .java or .class in any other project directory could reach its output
// Files under a :java-source-paths folder are exempt even when that folder lies inside another classpath folder
// (src/java in src): javac could then also reach them there under another name (java.pkg.X), but whatever it
// reads is still one of the files whose names and contents are in the key, at the same place in every worktree.
fn javac_sees_only_sources(cp: &[PathBuf], root: &Path, compile: &Path, java_dirs: &[PathBuf]) -> R<()> {
    for d in cp {
        if !d.starts_with(root) || d == compile { continue }
        if let Some((_, f)) = files_under(d).into_iter().find(|(r, f)| matches!(r.extension().and_then(|x| x.to_str()), Some("java") | Some("class")) && !java_dirs.iter().any(|j| f.starts_with(j))) {
            return Err(format!("{} lies on javac's classpath outside :java-source-paths; move it into one of those folders or delete it", f.display()))
        }
    }
    Ok(())
}
// JDK 23 and later run no annotation processor unless asked to
fn jdk_without_implicit_processing(release: &str) -> bool {
    release.lines().find_map(|l| l.strip_prefix("JAVA_VERSION=\"")).and_then(|v| v.split(['.', '"', '-']).next()).and_then(|v| v.parse::<u32>().ok()).map(|v| v >= 23).unwrap_or(false)
}

// ---------- a lexical reader for Clojure config files ----------
// Coll: ( [ { as written; ' quote; ~ unquote; ^ [meta, form]; @ deref; # set, fn, var or namespaced map
#[derive(Clone)]
enum Node { Atom(String), Str(String), Coll(u8, Vec<Node>) }

struct Rd<'a> { s: &'a [u8], i: usize }
impl<'a> Rd<'a> {
    fn ws(&mut self) {
        while self.i < self.s.len() {
            let c = self.s[self.i];
            if c == b';' || (c == b'#' && self.s.get(self.i + 1) == Some(&b'!')) {
                while self.i < self.s.len() && self.s[self.i] != b'\n' { self.i += 1 }
            } else if c.is_ascii_whitespace() || c == b',' { self.i += 1 } else { break }
        }
    }
    fn string(&mut self) -> R<String> {
        let start = self.i + 1;
        self.i += 1;
        while self.i < self.s.len() {
            match self.s[self.i] {
                b'\\' => self.i += 2,
                b'"' => { let r = String::from_utf8_lossy(&self.s[start..self.i]).into_owned(); self.i += 1; return Ok(r) }
                _ => self.i += 1,
            }
        }
        Err("unterminated string".into())
    }
    fn wrap(&mut self, kind: u8, depth: u32) -> R<Option<Node>> {
        Ok(Some(Node::Coll(kind, vec![self.form(depth + 1)?.ok_or("unfinished form")?])))
    }
    fn form(&mut self, depth: u32) -> R<Option<Node>> {
        if depth > 200 { return Err("nesting too deep".into()) }
        self.ws();
        if self.i >= self.s.len() { return Ok(None) }
        let c = self.s[self.i];
        match c {
            b'(' | b'[' | b'{' => {
                self.i += 1;
                let close = match c { b'(' => b')', b'[' => b']', _ => b'}' };
                let mut v = Vec::new();
                loop {
                    self.ws();
                    if self.i >= self.s.len() { return Err("unbalanced delimiters".into()) }
                    if self.s[self.i] == close { self.i += 1; return Ok(Some(Node::Coll(c, v))) }
                    if let Some(n) = self.form(depth + 1)? { v.push(n) }
                }
            }
            b')' | b']' | b'}' => Err("unbalanced delimiters".into()),
            b'"' => Ok(Some(Node::Str(self.string()?))),
            b'~' => {
                self.i += 1;
                if self.s.get(self.i) == Some(&b'@') { return Err("uses unquote-splicing (~@)".into()) }
                self.wrap(b'~', depth)
            }
            b'\x60' => Err("uses syntax-quote".into()),
            b'\'' => { self.i += 1; self.wrap(b'\'', depth) }
            b'@' => { self.i += 1; self.wrap(b'@', depth) }
            b'^' => {
                self.i += 1;
                let m = self.form(depth + 1)?.ok_or("unfinished metadata")?;
                let t = self.form(depth + 1)?.ok_or("unfinished metadata")?;
                Ok(Some(Node::Coll(b'^', vec![m, t])))
            }
            b'#' => match self.s.get(self.i + 1).copied() {
                Some(b'{') | Some(b'(') => { self.i += 1; self.wrap(b'#', depth) }
                Some(b'"') => { self.i += 1; self.string()?; Ok(Some(Node::Atom("#regex".into()))) }
                Some(b'_') => { self.i += 2; self.form(depth + 1)?; self.form(depth + 1) }
                Some(b':') => { self.i += 1; self.form(depth + 1)?; self.wrap(b'#', depth) }
                Some(b'\'') => { self.i += 2; self.wrap(b'#', depth) }
                _ => Err("uses #= or a tagged literal / reader conditional".into()),
            },
            _ => {
                let start = self.i;
                if c == b'\\' { self.i += 2 }
                while self.i < self.s.len() {
                    let c = self.s[self.i];
                    if c.is_ascii_whitespace() || b",;()[]{}\"~\x60^@".contains(&c) { break }
                    self.i += 1;
                }
                let end = self.i.min(self.s.len());
                Ok(Some(Node::Atom(String::from_utf8_lossy(&self.s[start..end]).into_owned())))
            }
        }
    }
}
fn read_forms(data: &[u8]) -> R<Vec<Node>> {
    let mut r = Rd { s: data, i: 0 };
    let mut v = Vec::new();
    loop {
        r.ws();
        if r.i >= r.s.len() { return Ok(v) }
        if let Some(n) = r.form(0)? { v.push(n) }
    }
}
const UNQUOTE: &str = "uses unquote (~), so it computes values that a cache cannot see; write them literally or slurp them from a file";
// metadata is not part of the value
fn bare(n: &Node) -> &Node { match n { Node::Coll(b'^', v) => bare(&v[1]), _ => n } }
fn has_unquote(n: &Node) -> bool { match n { Node::Coll(k, v) => *k == b'~' || v.iter().any(has_unquote), _ => false } }
fn walk_nodes<'a>(n: &'a Node, f: &mut dyn FnMut(&'a Node)) { f(n); if let Node::Coll(_, v) = n { for c in v { walk_nodes(c, f) } } }
fn pairs(n: &Node) -> R<Vec<(&Node, &Node)>> {
    match bare(n) {
        Node::Coll(b'{', v) if v.len() % 2 == 0 => Ok(v.chunks(2).map(|c| (&c[0], &c[1])).collect()),
        _ => Err("profiles are not a literal map; write them as one".into()),
    }
}

// ---------- which profiles can be active ----------
// Anything that might be active counts as active.
fn active_profiles<'a>(defs: &[(String, &'a Node)], args: &[OsString]) -> R<BTreeSet<String>> {
    let mut a: BTreeSet<String> = [":base", ":system", ":user", ":provided", ":dev", ":repl", ":default", ":leiningen/default"].iter().map(|s| s.to_string()).collect();
    if args.first().map(|x| x == "with-profile").unwrap_or(false) {
        let p = args.get(1).map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
        if p.contains(':') { return Err("with-profile with ':' groups; list the profiles with commas".into()) }
        for n in p.split(',') { a.insert(format!(":{}", n.trim_start_matches(['+', '-']).trim_start_matches(':'))); }
    }
    // the repl task adds every profile whose metadata says :repl
    for (name, v) in defs {
        if let Node::Coll(b'^', m) = v { let mut repl = false; walk_nodes(&m[0], &mut |x| if matches!(x, Node::Atom(s) if s == ":repl") { repl = true }); if repl { a.insert(name.clone()); } }
    }
    loop {
        let before = a.len();
        for (name, v) in defs {
            if a.contains(name) && matches!(bare(v), Node::Coll(b'[', _)) {
                walk_nodes(v, &mut |x| if let Node::Atom(s) = x { if s.starts_with(':') { a.insert(s.clone()); } });
            }
        }
        if a.len() == before { return Ok(a) }
    }
}

// ---------- the few computations a project.clj may unquote ----------
// Pure functions of clojure.core over literals, and the content of files named literally, which goes into the key.
const PURE: [&str; 9] = ["into", "concat", "vec", "vector", "list", "get", "get-in", "merge", "conj"];
fn refuse_expr<T>(what: &str) -> R<T> { Err(format!("{} ({} is not on the allow-list)", UNQUOTE, what)) }
fn literal_path(n: &Node, slurps: &mut Vec<String>) -> R<()> {
    match n {
        Node::Str(p) if !p.is_empty() && !p.starts_with('/') && !p.contains(':') && !p.contains('\\') => { slurps.push(p.clone()); Ok(()) }
        _ => refuse_expr("slurp of anything but a literal relative path"),
    }
}
fn is_atom(n: &Node, s: &str) -> bool { matches!(n, Node::Atom(a) if a == s) }
fn step_head(n: &Node) -> Option<&str> {
    match n { Node::Atom(a) => Some(a), Node::Coll(b'(', v) => match v.first() { Some(Node::Atom(a)) => Some(a), _ => None }, _ => None }
}
fn allowed(n: &Node, slurps: &mut Vec<String>) -> R<()> {
    match n {
        Node::Str(_) => Ok(()),
        Node::Atom(a) => {
            let c = a.chars().next().unwrap_or(' ');
            if c == ':' || c == '\\' || c.is_ascii_digit() || a == "nil" || a == "true" || a == "false" || a == "#regex" { Ok(()) } else { refuse_expr(a) }
        }
        Node::Coll(b'\'', v) => if v.iter().any(has_unquote) { refuse_expr("an unquote inside a quote") } else { Ok(()) },
        Node::Coll(b'[', v) | Node::Coll(b'{', v) => { for x in v { allowed(x, slurps)? } Ok(()) }
        Node::Coll(b'(', v) => {
            let Some(Node::Atom(f)) = v.first() else { return refuse_expr("a computed function") };
            let args = &v[1..];
            match f.as_str() {
                "slurp" if args.len() == 1 => literal_path(&args[0], slurps),
                // read-string evaluates #=, so it may only see a file that has been scanned
                "read-string" if args.len() == 1 => match &args[0] {
                    Node::Coll(b'(', s) if s.len() == 2 && is_atom(&s[0], "slurp") => literal_path(&s[1], slurps),
                    Node::Coll(b'(', s) if (s.len() == 3) && (is_atom(&s[0], "->") || is_atom(&s[0], "->>")) && step_head(&s[2]) == Some("slurp") => allowed(&args[0], slurps),
                    _ => refuse_expr("read-string of anything but a slurped file"),
                },
                "->" | "->>" if !args.is_empty() => {
                    let mut steps = &args[1..];
                    if steps.first().and_then(step_head) == Some("slurp") {
                        if matches!(&steps[0], Node::Coll(_, l) if l.len() != 1) { return refuse_expr("slurp with options") }
                        literal_path(&args[0], slurps)?;
                        steps = &steps[1..];
                        if steps.first().and_then(step_head) == Some("read-string") {
                            if matches!(&steps[0], Node::Coll(_, l) if l.len() != 1) { return refuse_expr("read-string with arguments") }
                            steps = &steps[1..];
                        }
                    } else { allowed(&args[0], slurps)? }
                    for st in steps {
                        let h = step_head(st).unwrap_or("?");
                        if !(PURE.contains(&h) || h.starts_with(':')) { return refuse_expr(h) }
                        if let Node::Coll(_, l) = st { for x in &l[1..] { allowed(x, slurps)? } }
                    }
                    Ok(())
                }
                h if PURE.contains(&h) || h.starts_with(':') => { for x in args { allowed(x, slurps)? } Ok(()) }
                h => refuse_expr(h),
            }
        }
        _ => refuse_expr("reader syntax"),
    }
}

// ---------- what a config may contain ----------
// Plugins read at these exact versions: each jar holds only the namespace of its own task (lein-ver also
// resources used by that task and the app), so lein finds no hooks, middleware or profiles in it. README.md.
const AUDITED: [(&str, &str, &str); 7] = [
    ("com.ebaxt.lein-ver/com.ebaxt.lein-ver", "1.2.0", "46165215c1811c7d638c2aad95632a49"),
    ("dev.weavejester/lein-cljfmt", "0.16.4", "c590154ddbe573a4fd1fae45ee246b3c"),
    ("com.github.clj-kondo/lein-clj-kondo", "2026.08.04", "fe0141b94eb24dd8aa3fc2a79a92ae50"),
    ("com.github.clj-kondo/lein-clj-kondo", "2026.10.20", "8386e9e604eb8274406d961bdbfabb12"),
    ("com.github.clj-kondo/lein-clj-kondo", "2026.10.26", "274507ac18e2665c728ec352fc3306e9"),
    ("com.github.clj-kondo/lein-clj-kondo", "2026.12.01", "b696d795a6322ea77a7bbf5624571723"),
    ("com.github.clj-kondo/lein-clj-kondo", "2026.12.07", "78d6d65725bb0b833d2cfde473faf602"),
];

struct Scan { trusted: Vec<String>, active: BTreeSet<String>, java_dirs: Vec<PathBuf>, plugins: Vec<(String, String)>, local_repo: bool, scm: bool, strings: Vec<(PathBuf, String)>, slurps: Vec<String> }

fn check_version(s: &str) -> R<()> {
    let t = s.trim();
    if t == "LATEST" || t == "RELEASE" || ((t.starts_with('[') || t.starts_with('(')) && (t.ends_with(']') || t.ends_with(')')) && t.len() < 80 && t.chars().any(|c| c.is_ascii_digit()) && t.chars().all(|c| !c.is_whitespace() || c == ' ') && (t.contains(',') || t.starts_with('['))) {
        return Err(format!("floating or range version \"{}\"; name an exact version", t));
    }
    Ok(())
}
// unquote: whether this file is the one lein evaluates, where :dependencies may be computed
fn check(n: &Node, key: &str, unquote: bool, sc: &mut Scan, root: &Path) -> R<()> {
    match n {
        Node::Atom(_) => Ok(()),
        Node::Str(s) => {
            if s.len() < 1000 { sc.strings.push((root.to_path_buf(), s.clone())) }
            check_version(s)
        }
        Node::Coll(b'^', v) => check(&v[1], key, unquote, sc, root),
        Node::Coll(b'~', v) => {
            if !(unquote && (key == ":dependencies" || key == ":managed-dependencies")) { return Err(UNQUOTE.into()) }
            allowed(&v[0], &mut sc.slurps)?;
            let mut r = Ok(());
            walk_nodes(&v[0], &mut |x| if let Node::Str(s) = x { sc.strings.push((root.to_path_buf(), s.clone())); if r.is_ok() { r = check_version(s) } });
            r
        }
        Node::Coll(open, v) => {
            let mut i = 0;
            while i < v.len() {
                if let Node::Atom(k) = bare(&v[i]) {
                    if let (true, Some(val)) = (k.starts_with(':') && *open != b'#', v.get(i + 1)) {
                        match k.as_str() {
                            ":profiles" if *open == b'(' => {
                                for (name, def) in pairs(val)? { check_profile(name, def, unquote, sc, root)? }
                                i += 2; continue;
                            }
                            ":middleware" | ":hooks" | ":java-cmd" | ":eval-in" | ":aot" | ":prep-tasks" =>
                                return Err(format!("{} can run code or build steps that a cache cannot check; keep it in a profile that \"repl\" does not activate", k)),
                            ":local-repo" => sc.local_repo = true,
                            ":scm" => sc.scm = true,
                            ":update" => if matches!(bare(val), Node::Atom(a) if a == ":always") { return Err(":update :always repository; remove that setting".into()) },
                            ":aliases" => for (name, _) in pairs(val)? {
                                if let Node::Str(s) = bare(name) { if ["repl", "with-profile", "javac", "compile", "update-in"].contains(&s.as_str()) { return Err(format!("an alias replaces the {} task; rename the alias", s)) } }
                            },
                            ":java-source-paths" => match bare(val) {
                                Node::Coll(b'[', d) => for x in d {
                                    match x { Node::Str(s) if !s.contains('%') => sc.java_dirs.push(root.join(s)), _ => return Err(":java-source-paths is not a vector of plain strings; write it as one".into()) }
                                },
                                _ => return Err(":java-source-paths is not a literal vector; write it as one".into()),
                            },
                            ":plugins" => match bare(val) {
                                Node::Coll(b'[', d) => for x in d {
                                    let entry = match bare(x) { Node::Coll(b'[', p) => (p.first().map(bare), p.get(1).map(bare)), _ => (None, None) };
                                    let (Some(Node::Atom(name)), Some(Node::Str(ver))) = entry else { return Err("unrecognised plugin entry; write it as [name \"version\"]".into()) };
                                    let full = if name.contains('/') { name.clone() } else { format!("{}/{}", name, name) };
                                    sc.plugins.push((full, ver.clone()));
                                },
                                _ => return Err(":plugins is not a literal vector; write it as one".into()),
                            },
                            _ => {}
                        }
                        check(val, k, unquote, sc, root)?;
                        i += 2;
                        continue;
                    }
                }
                check(&v[i], key, unquote, sc, root)?;
                i += 1;
            }
            Ok(())
        }
    }
}
// An inactive profile is never merged, but defproject still evaluates every unquote in it.
fn check_profile(name: &Node, def: &Node, unquote: bool, sc: &mut Scan, root: &Path) -> R<()> {
    let Node::Atom(n) = bare(name) else { return Err("a profile name is not a keyword".into()) };
    if sc.active.contains(n) { return check(def, n, unquote, sc, root) }
    let mut r = Ok(());
    let mut quiet = |x: &Node| if let Node::Coll(b'{', v) = x {
        for c in v.chunks(2) {
            if let [k, val] = c {
                if let Node::Coll(b'~', u) = bare(val) {
                    let ok = unquote && matches!(bare(k), Node::Atom(k) if k == ":dependencies" || k == ":managed-dependencies");
                    if r.is_ok() { r = if ok { allowed(&u[0], &mut sc.slurps) } else { Err(UNQUOTE.into()) } }
                }
            }
        }
    };
    walk_nodes(def, &mut quiet);
    if r.is_ok() {
        // an unquote anywhere else in it is not understood
        let mut total = 0; walk_nodes(def, &mut |x| if matches!(x, Node::Coll(b'~', _)) { total += 1 });
        let mut keyed = 0; walk_nodes(def, &mut |x| if let Node::Coll(b'{', v) = x { keyed += v.chunks(2).filter(|c| c.len() == 2 && matches!(bare(&c[1]), Node::Coll(b'~', _))).count() });
        if total != keyed { r = Err(UNQUOTE.into()) }
    }
    r
}

// ---------- the real lein, the JDK ----------
// We may be installed as "lein" in front of the real one. The real one is a shell script; we are not.
fn is_script(p: &Path) -> bool {
    let mut b = [0u8; 2];
    fs::File::open(p).and_then(|mut f| std::io::Read::read_exact(&mut f, &mut b)).is_ok() && &b == b"#!"
}
fn real_lein(env: &Env, cwd: &Path) -> Option<PathBuf> {
    if let Some(l) = get(env, "LEINLAUNCH_LEIN") { return which(env, l, cwd) }
    if let Some(h) = get(env, "HOME") {
        if let Ok(s) = fs::read_to_string(Path::new(h).join(".config/leinlaunch/real-lein")) {
            let p = PathBuf::from(s.trim_end_matches('\n'));
            if is_script(&p) { return fs::canonicalize(p).ok() }
        }
    }
    for d in std::env::split_paths(get(env, "PATH")?) {
        let p = cwd.join(d).join("lein");
        if fs::metadata(&p).map(|m| m.is_file() && m.mode() & 0o111 != 0).unwrap_or(false) && is_script(&p) { return fs::canonicalize(p).ok() }
    }
    None
}
// Homebrew's lein is a wrapper: JAVA_HOME="${JAVA_HOME:-/opt/homebrew/...}" exec .../lein "$@"
fn wrapper_java_home(script: &[u8]) -> Option<PathBuf> {
    let t = String::from_utf8_lossy(script);
    let rest = &t[t.find("JAVA_HOME=\"${JAVA_HOME:-")? + "JAVA_HOME=\"${JAVA_HOME:-".len()..];
    let v = &rest[..rest.find("}\"")?];
    if v.contains('$') { None } else { Some(v.into()) }
}

// ---------- Homebrew's lein wrapper ----------
// Exactly this, with any paths:
//   #!/bin/bash
//   JAVA_HOME="${JAVA_HOME:-H}" JAVA_CMD="${JAVA_CMD:-${JAVA_HOME:-H2}/bin/java}" exec "LEIN" "$@"
// bash assigns left to right, so JAVA_CMD's default sees the new JAVA_HOME (never H2). ":-" also replaces an empty value.
struct Brew { home: String, lein: PathBuf }
fn brew_wrapper(script: &[u8]) -> Option<Brew> {
    let t = std::str::from_utf8(script).ok()?;
    let line = t.strip_prefix("#!/bin/bash\n")?;
    let line = line.strip_suffix('\n').unwrap_or(line);
    // a path with nothing the shell would interpret
    let plain = |s: &str| s.starts_with('/') && !s.chars().any(|c| "\"$\x60\\{}\n".contains(c));
    let (home, r) = line.strip_prefix("JAVA_HOME=\"${JAVA_HOME:-")?.split_once("}\" ")?;
    let (home2, r) = r.trim_start_matches(' ').strip_prefix("JAVA_CMD=\"${JAVA_CMD:-${JAVA_HOME:-")?.split_once("}/bin/java}\" ")?;
    let (lein, r) = r.trim_start_matches(' ').strip_prefix("exec \"")?.split_once("\" ")?;
    if r.trim_start_matches(' ') != "\"$@\"" || !plain(home) || !plain(home2) || !plain(lein) { return None }
    Some(Brew { home: home.into(), lein: lein.into() })
}
// the environment lein runs in, given ours
fn wrapped(env: &Env, w: &Brew) -> Env {
    let mut e = env.clone();
    let home = get(env, "JAVA_HOME").map(|h| h.to_owned()).unwrap_or_else(|| w.home.clone().into());
    if get(env, "JAVA_CMD").is_none() { let mut c = home.clone(); c.push("/bin/java"); e.insert("JAVA_CMD".into(), c); }
    e.insert("JAVA_HOME".into(), home);
    e
}

// ---------- may a plugin that nobody has read matter? ----------
// lein (2.12, 2.13: leiningen/core/project.clj) takes from a plugin's classpath without being asked: the namespace
// <artifact>.plugin (hooks, middleware), the resource <artifact>/profiles.clj and every leiningen/wagons.clj
// (evaluated). A task namespace leiningen.plugin<task> would replace a built-in task. Nothing else is loaded until
// a task is run. So a plugin is accepted when its jar holds nothing but task namespaces of its own, and no jar in
// its dependency tree holds one of the things above.
const BUILTIN: [&str; 36] = ["bootclasspath_deps", "bootclasspath-deps", "change", "check", "classpath", "clean", "compile", "core", "deploy", "deps", "do",
    "help", "hooks", "install", "jar", "javac", "new", "pom", "release", "repl", "retest", "run", "search", "show_profiles", "static_classpath", "test",
    "trampoline", "uberjar", "update_in", "upgrade", "vcs", "version", "wagons", "with_profile", "injected", "main"];

// the entry names of a jar, from its central directory
fn jar_entries(p: &Path) -> R<Vec<String>> {
    use std::io::{Read, Seek, SeekFrom};
    let bad = || format!("{} is not a jar this program can read", p.display());
    let mut f = fs::File::open(p).map_err(|_| bad())?;
    let len = f.metadata().map_err(|_| bad())?.len();
    let n = len.min(65557);
    let mut tail = vec![0; n as usize];
    f.seek(SeekFrom::Start(len - n)).and_then(|_| f.read_exact(&mut tail)).map_err(|_| bad())?;
    let at = (0..tail.len().saturating_sub(21)).rev().find(|&i| tail[i..].starts_with(b"PK\x05\x06")).ok_or_else(bad)?;
    let le = |b: &[u8]| b.iter().rev().fold(0u64, |a, &x| a * 256 + x as u64);
    let (count, size, offset) = (le(&tail[at + 10..at + 12]), le(&tail[at + 12..at + 16]), le(&tail[at + 16..at + 20]));
    let end = len - n + at as u64;
    if count == 0xffff || offset == 0xffff_ffff || size > end { return Err(bad()) }
    let mut cd = vec![0; size as usize];
    f.seek(SeekFrom::Start(end - size)).and_then(|_| f.read_exact(&mut cd)).map_err(|_| bad())?;
    let mut out = vec![];
    let mut i = 0;
    while i < cd.len() {
        if cd.len() - i < 46 || !cd[i..].starts_with(b"PK\x01\x02") { return Err(bad()) }
        let (nl, el, cl) = (le(&cd[i + 28..i + 30]) as usize, le(&cd[i + 30..i + 32]) as usize, le(&cd[i + 32..i + 34]) as usize);
        if cd.len() - i - 46 < nl { return Err(bad()) }
        out.push(String::from_utf8_lossy(&cd[i + 46..i + 46 + nl]).into_owned());
        i += 46 + nl + el + cl;
    }
    if out.len() as u64 != count { return Err(bad()) }
    Ok(out)
}
// what lein would load by itself from any jar on its classpath
fn implicit_entry(e: &str, plugins: &[&str]) -> bool {
    if e == "leiningen/wagons.clj" || (e.starts_with("leiningen/plugin") && !e.starts_with("leiningen/plugin/") && e != "leiningen/plugin.clj" && !e.starts_with("leiningen/plugin$") && !e.starts_with("leiningen/plugin__")) { return true }
    plugins.iter().any(|a| {
        let ns = format!("{}/plugin", a.replace('-', "_").replace('.', "/"));
        e == format!("{}/profiles.clj", a) || [".clj", ".cljc", "__init.class", ".class"].iter().any(|x| e == format!("{}{}", ns, x))
    })
}
// the plugin's own jar: only task namespaces of its own (and what a jar carries under META-INF, and project.clj)
fn own_entry_ok(e: &str) -> bool {
    if e.ends_with('/') || e == "project.clj" { return true }
    if let Some(m) = e.strip_prefix("META-INF/") {
        return !["services/", "plexus/", "sisu/", "versions/"].iter().any(|p| m.starts_with(p))
    }
    let Some(r) = e.strip_prefix("leiningen/") else { return false };
    if ![".clj", ".cljc", ".class"].iter().any(|x| r.ends_with(x)) { return false }
    let head = r.split(['/', '.', '$']).next().unwrap_or("");
    let head = head.strip_suffix("__init").unwrap_or(head);
    !BUILTIN.contains(&head) && !head.starts_with("plugin")
}
fn between<'a>(s: &'a str, open: &str, close: &str) -> Option<&'a str> { let r = &s[s.find(open)? + open.len()..]; Some(r[..r.find(close)?].trim()) }
fn without(mut s: String, tag: &str) -> R<String> {
    let (open, close) = (format!("<{}>", tag), format!("</{}>", tag));
    while let Some(a) = s.find(&open) {
        let b = s[a..].find(&close).ok_or("unreadable pom")?;
        s.replace_range(a..a + b + close.len(), "");
    }
    Ok(s)
}
// (group, artifact) of everything a pom may bring along, and its parent. A superset: versions are not resolved.
fn pom_deps(text: &str) -> R<(Vec<(String, String)>, Option<(String, String, String)>)> {
    let mut s = text.to_string();
    while let Some(a) = s.find("<!--") { let b = s[a..].find("-->").ok_or("unreadable pom")?; s.replace_range(a..a + b + 3, ""); }
    for t in ["dependencyManagement", "build", "reporting", "exclusions"] { s = without(s, t)?; }
    // an artifact that moved elsewhere (the build section's shading has relocations of its own, removed above)
    if s.contains("<![CDATA[") || s.contains("<relocation>") { return Err("unreadable pom".into()) }
    let parent = between(&s, "<parent>", "</parent>").map(|p| {
        match (between(p, "<groupId>", "</groupId>"), between(p, "<artifactId>", "</artifactId>"), between(p, "<version>", "</version>")) {
            (Some(g), Some(a), Some(v)) => Ok((g.to_string(), a.to_string(), v.to_string())), _ => Err("unreadable pom".to_string()) }
    }).transpose()?;
    let own_group = between(&without(without(s.clone(), "parent")?, "dependencies")?, "<groupId>", "</groupId>").map(String::from)
        .or_else(|| parent.as_ref().map(|p| p.0.clone())).unwrap_or_default();
    let mut deps = vec![];
    // parent poms name the JDK's tools.jar this way, inside a profile; anywhere else it is a file that is not looked at
    if without(s.clone(), "profiles")?.contains("<scope>system</scope>") { return Err("a dependency with system scope".into()) }
    for d in s.split("<dependency>").skip(1) {
        let d = d.split("</dependency>").next().unwrap_or("");
        let scope = between(d, "<scope>", "</scope>").unwrap_or("compile");
        if scope == "test" || scope == "provided" || scope == "system" || between(d, "<optional>", "</optional>") == Some("true") { continue }
        let (Some(g), Some(a)) = (between(d, "<groupId>", "</groupId>"), between(d, "<artifactId>", "</artifactId>")) else { return Err("unreadable pom".into()) };
        let g = if ["${project.groupId}", "${pom.groupId}", "${groupId}"].contains(&g) { own_group.clone() } else { g.to_string() };
        if g.contains('$') || a.contains('$') || g.contains("..") || a.contains('/') { return Err("a pom names a dependency through a property".into()) }
        deps.push((g, a.to_string()));
    }
    Ok((deps, parent))
}
fn only_adds_tasks(repo: &Path, group: &str, artifact: &str, ver: &str, plugins: &[&str], looked: &mut Vec<PathBuf>) -> R<()> {
    let art = |g: &str, a: &str| repo.join(g.replace('.', "/")).join(a);
    let dir = art(group, artifact).join(ver);
    let jar = dir.join(format!("{}-{}.jar", artifact, ver));
    looked.push(jar.clone());
    for e in jar_entries(&jar)? {
        if !own_entry_ok(&e) || implicit_entry(&e, plugins) { return Err(format!("its jar holds {}, which is more than a task", e)) }
    }
    let mut poms = vec![dir.join(format!("{}-{}.pom", artifact, ver))];
    if !poms[0].is_file() { return Err("its pom is not in ~/.m2".into()) }
    let mut seen: BTreeSet<(String, String)> = BTreeSet::new();
    let mut read: BTreeSet<PathBuf> = BTreeSet::new();
    while let Some(pom) = poms.pop() {
        if !read.insert(pom.clone()) { continue }
        if read.len() > 2000 { return Err("its dependency tree is too large to check".into()) }
        looked.push(pom.clone());
        // a parent that is not here: lein cannot have read the pom that names it, so that version is not the one in use
        if !pom.is_file() { continue }
        let text = fs::read(&pom).map_err(|_| format!("{} cannot be read", pom.display()))?;
        let (deps, parent) = pom_deps(&String::from_utf8_lossy(&text)).map_err(|e| format!("{} ({})", e, pom.display()))?;
        if let Some((g, a, v)) = parent { poms.push(art(&g, &a).join(&v).join(format!("{}-{}.pom", a, v))) }
        for (g, a) in deps {
            if !seen.insert((g.clone(), a.clone())) { continue }
            looked.push(art(&g, &a));
            // every version in ~/.m2, since which one lein picks is not worked out here
            for v in fs::read_dir(art(&g, &a)).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_dir()) {
                looked.push(v.clone());
                for f in fs::read_dir(&v).into_iter().flatten().flatten().map(|e| e.path()) {
                    let name = f.file_name().and_then(|n| n.to_str()).unwrap_or("").to_string();
                    if name.ends_with(".pom") { poms.push(f) }
                    else if name.ends_with(".jar") && !name.ends_with("-sources.jar") && !name.ends_with("-javadoc.jar") {
                        looked.push(f.clone());
                        if let Some(e) = jar_entries(&f)?.into_iter().find(|e| implicit_entry(e, plugins)) { return Err(format!("its dependency {} holds {}, which lein loads by itself", name, e)) }
                    }
                }
            }
        }
    }
    Ok(())
}
// That check reads some 700 files. Its yes is kept, with a stamp of every file and directory it looked at (the time of a
// directory changes when a version or a file is added), and holds while all of them are the same.
fn only_adds_tasks_cached(env: &Env, repo: &Path, group: &str, artifact: &str, ver: &str, plugins: &[&str]) -> R<()> {
    let mut id = Vec::new();
    rec(&mut id, &[VERSION.as_bytes(), repo.as_os_str().as_bytes(), group.as_bytes(), artifact.as_bytes(), ver.as_bytes()]);
    for p in plugins { rec(&mut id, &[p.as_bytes()]) }
    let file = cache_dir(env).join("plugins").join(fnv(&id));
    if let Ok(recs) = read_plan(&file) {
        let s: Vec<(String, PathBuf, Vec<u8>)> = recs.iter().filter(|r| r.len() == 3 && r[0] == b"at").map(|r| ("entry".into(), PathBuf::from(os(&r[1])), r[2].clone())).collect();
        if !s.is_empty() && s.len() == recs.len() && first_changed(&s).is_none() { return Ok(()) }
    }
    let begin = SystemTime::now();
    let mut looked = vec![];
    only_adds_tasks(repo, group, artifact, ver, plugins, &mut looked)?;
    looked.sort(); looked.dedup();
    let mut out = Vec::new();
    for p in &looked {
        // changed while we read, or too recently to tell: ask again next time
        if fs::metadata(p).and_then(|m| m.modified()).map(|t| t + std::time::Duration::from_secs(2) > begin).unwrap_or(false) { return Ok(()) }
        rec(&mut out, &[b"at", p.as_os_str().as_bytes(), stamp_kind("entry", p).as_bytes()]);
    }
    let _ = mkdirs(file.parent().unwrap()).and_then(|_| write_atomic(&file, &seal(out)));
    Ok(())
}
// Stamps are independent and a stat can be slow (network homes, security software), so several threads take them.
// They have all ended when this returns: the process may fork afterwards.
fn first_changed(s: &[(String, PathBuf, Vec<u8>)]) -> Option<PathBuf> {
    let n = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(8);
    let look = |part: &[(String, PathBuf, Vec<u8>)]| part.iter().find(|(k, p, v)| stamp_kind(k, p).as_bytes() != v.as_slice()).map(|x| x.1.clone());
    if n == 1 || s.len() < 200 { return look(s) }
    std::thread::scope(|sc| {
        let h: Vec<_> = s.chunks(s.len().div_ceil(n)).map(|c| sc.spawn(move || look(c))).collect();
        h.into_iter().map(|h| h.join().unwrap_or_else(|_| Some(PathBuf::from("a stamp could not be taken:")))).collect::<Vec<_>>().into_iter().flatten().next()
    })
}

// ---------- inputs ----------
fn get<'a>(env: &'a Env, k: &str) -> Option<&'a OsStr> { env.get(OsStr::new(k)).map(|v| v.as_os_str()).filter(|v| !v.is_empty()) }

fn which(env: &Env, name: &OsStr, cwd: &Path) -> Option<PathBuf> {
    if name.as_bytes().contains(&b'/') { return fs::canonicalize(cwd.join(name)).ok() }
    for d in std::env::split_paths(get(env, "PATH")?) {
        let p = cwd.join(d).join(name);
        if let Ok(m) = fs::metadata(&p) { if m.is_file() && m.mode() & 0o111 != 0 { return fs::canonicalize(p).ok() } }
    }
    None
}

fn relevant_env(k: &[u8]) -> bool {
    let exact = ["JVM_OPTS", "DEBUG", "HOME", "CLASSPATH", "_JAVA_OPTIONS", "TRAMPOLINE", "NREPL_CONFIG_DIR", "XDG_CACHE_HOME", "XDG_CONFIG_HOME",
                 "http_proxy", "https_proxy", "no_proxy", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "LANG", "LC_ALL", "LC_CTYPE"];
    if k.starts_with(b"LEINLAUNCH_") { return false }
    exact.iter().any(|e| e.as_bytes() == k) || [&b"LEIN_"[..], b"JAVA_", b"JDK_", b"DRIP_"].iter().any(|p| k.starts_with(p))
}

struct Inputs {
    wrapper_java: Option<OsString>, // JAVA_CMD as Homebrew's wrapper hands it to lein
    javac_impure: bool,
    key: String,      // includes where the project is
    relkey: String,   // the same inputs with the project root abstracted away
    pinned: Option<String>, // why a plan for these inputs may never be moved to another root
    strings: Vec<(PathBuf, String)>, // config strings with the directory they are relative to
    keyed: Vec<OsString>, // environment values that are part of the key
    files: Vec<PathBuf>,  // config files whose contents are part of the key
    java_dirs: Vec<PathBuf>, snapshot_plugin: bool, jdk: String }

fn rel_to(p: &Path, root: &Path) -> Vec<u8> {
    match p.strip_prefix(root) { Ok(r) => [b"@ROOT@/", r.as_os_str().as_bytes()].concat(), Err(_) => p.as_os_str().as_bytes().to_vec() }
}
// one record in both keys; "paths" are locations (abstracted in the relocatable key), "rest" is content
fn put(blob: &mut Vec<u8>, rblob: &mut Vec<u8>, root: &Path, tag: &str, paths: &[&Path], rest: &[&[u8]]) {
    let abs: Vec<&[u8]> = std::iter::once(tag.as_bytes()).chain(paths.iter().map(|p| p.as_os_str().as_bytes())).chain(rest.iter().copied()).collect();
    rec(blob, &abs);
    let r: Vec<Vec<u8>> = paths.iter().map(|p| rel_to(p, root)).collect();
    let rel: Vec<&[u8]> = std::iter::once(tag.as_bytes()).chain(r.iter().map(|x| x.as_slice())).chain(rest.iter().copied()).collect();
    rec(rblob, &rel);
}
fn contains(h: &[u8], n: &[u8]) -> bool { !n.is_empty() && h.windows(n.len()).any(|w| w == n) }

fn lein_args_ok(a: &[OsString]) -> bool {
    let mut a: Vec<&str> = a.iter().filter_map(|x| x.to_str()).collect();
    if a.first() == Some(&"with-profile") && a.len() > 2 { a.drain(0..2); }
    if a.len() < 2 || a[0] != "repl" || a[1] != ":headless" { return false }
    let r = &a[2..];
    r.len() % 2 == 0 && r.chunks(2).all(|c| [":host", ":port", ":socket"].contains(&c[0]))
}

fn find_root(cwd: &Path) -> Option<PathBuf> { cwd.ancestors().find(|d| d.join("project.clj").is_file()).map(|d| d.to_path_buf()) }

fn inputs(env: &Env, args: &[OsString], root: &Path, cwd: &Path) -> R<Inputs> {
    let (mut blob, mut rblob) = (Vec::new(), Vec::new());
    let mut pinned: Option<String> = None;
    let mut pin = |why: String| { if pinned.is_none() { pinned = Some(why) } };
    let mut keyed = Vec::new();
    let mut jdk = Vec::new();
    let mut javac_safe_jdk = true;
    put(&mut blob, &mut rblob, root, "leinlaunch", &[], &[VERSION.as_bytes()]);
    put(&mut blob, &mut rblob, root, "root", &[root, cwd], &[]);
    for a in args { put(&mut blob, &mut rblob, root, "arg", &[], &[a.as_bytes()]) }
    for (k, v) in env { if relevant_env(k.as_bytes()) { put(&mut blob, &mut rblob, root, "env", &[], &[k.as_bytes(), v.as_bytes()]); keyed.push(v.clone()) } }
    if root.join("project.clj").symlink_metadata().map(|m| m.file_type().is_symlink()).unwrap_or(true) { pin("project.clj is a symlink; make it a regular file".into()) }
    if root.join(".lein-env").exists() { pin(".lein-env is written into the project by a plugin; without it worktrees could share".into()) }
    if get(env, "LEIN_FAST_TRAMPOLINE").is_some() { return Err("LEIN_FAST_TRAMPOLINE is set; unset it".into()) }
    let home = PathBuf::from(get(env, "HOME").ok_or("HOME is not set; set it")?);
    let lh = match get(env, "LEIN_HOME") {
        Some(h) => cwd.join(h),
        None => {
            let old = home.join(".lein");
            match get(env, "XDG_CACHE_HOME").map(|x| Path::new(x).join("leiningen")) { Some(x) if !old.is_dir() && x.is_dir() => x, _ => old }
        }
    };
    // Shell or Clojure code that lein runs at startup: nothing can be promised.
    for p in [PathBuf::from("/etc/leinrc"), lh.join("leinrc"), cwd.join(".leinrc"), root.join(".leinrc"), lh.join("init.clj"), cwd.join(".lein-classpath"), root.join(".lein-classpath")] {
        if p.exists() { return Err(format!("{} exists and is executed or adds code to lein; remove it", p.display())) }
    }
    // the lein script looks for this file in the directory it runs in
    for p in [cwd.join(".lein-fast-trampoline"), root.join(".lein-fast-trampoline")] {
        if p.exists() { return Err(format!("{} turns on LEIN_FAST_TRAMPOLINE; remove it", p.display())) }
    }
    let mut trusted: Vec<String> = Vec::new();
    let mut add = |s: &str| trusted.extend(s.split(|c: char| c == ',' || c.is_whitespace()).filter(|x| !x.is_empty()).map(String::from));
    if let Some(s) = get(env, "LEINLAUNCH_TRUSTED_PLUGINS") { add(&s.to_string_lossy()) }
    if let Ok(s) = fs::read_to_string(home.join(".config/leinlaunch/trusted-plugins")) { add(&s) }
    put(&mut blob, &mut rblob, root, "trusted", &[], &[trusted.join(" ").as_bytes()]);

    // (file, is_project, root for relative paths)
    let mut files: Vec<(PathBuf, bool, PathBuf)> = vec![(root.join("project.clj"), true, root.into()), (root.join("profiles.clj"), false, root.into()),
        (root.join("repository-overrides.clj"), false, root.into())];
    let nrepl_home = get(env, "NREPL_CONFIG_DIR").map(|d| cwd.join(d)).unwrap_or(home.join(".nrepl"));
    for p in [nrepl_home.join("nrepl.edn"), cwd.join(".nrepl.edn"), root.join(".nrepl.edn")] { files.push((p, false, root.into())) }
    for d in [PathBuf::from("/etc/leiningen"), lh.clone()] {
        files.push((d.join("profiles.clj"), false, root.into()));
        if let Ok(rd) = fs::read_dir(d.join("profiles.d")) {
            let mut v: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.extension() == Some(OsStr::new("clj"))).collect();
            v.sort();
            for p in v { files.push((p, false, root.into())) }
        }
    }
    match fs::read_dir(root.join("checkouts")) {
        Ok(rd) => {
            let mut v: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|e| e.path())).collect();
            v.sort();
            for c in v {
                let t = fs::canonicalize(&c).map_err(|_| format!("broken checkout {}; fix or remove the link", c.display()))?;
                put(&mut blob, &mut rblob, root, "checkout", &[&c, &t], &[]);
                if t.starts_with(root) { pin("a checkout lies inside the project; move it outside".into()) }
                if fs::read_dir(t.join("checkouts")).map(|mut r| r.next().is_some()).unwrap_or(false) { return Err("nested checkouts; remove the inner checkouts folder".into()) }
                files.push((t.join("project.clj"), true, t.clone()));
                files.push((t.join("profiles.clj"), false, t.clone()));
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("cannot read checkouts: {}; make it a readable folder or remove it", e)),
    }

    let mut parsed = Vec::new();
    for (p, is_project, base) in &files {
        match fs::read(p) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => put(&mut blob, &mut rblob, root, "absent", &[p], &[]),
            Err(e) => return Err(format!("cannot read {}: {}; make it readable", p.display(), e)),
            Ok(d) => {
                put(&mut blob, &mut rblob, root, "file", &[p], &[&d]);
                let forms = read_forms(&d).map_err(|e| format!("{} {}; only literal data can be checked there, so write it that way", p.display(), e))?;
                if *is_project {
                    let ok = forms.len() == 1 && matches!(&forms[0], Node::Coll(b'(', v) if matches!(v.first(), Some(Node::Atom(a)) if a == "defproject"));
                    if !ok { return Err(format!("{} has code besides a single defproject form; move it into a namespace", p.display())) }
                }
                // lein evaluates unquotes only in project.clj, and only this project's is understood
                if (!*is_project || base != root) && forms.iter().any(has_unquote) { return Err(format!("{} {}", p.display(), UNQUOTE)) }
                parsed.push((p.clone(), base.clone(), *is_project, forms));
            }
        }
    }
    // every profile definition, wherever it is written
    let mut defs: Vec<(String, &Node)> = vec![];
    for (p, _, is_project, forms) in &parsed {
        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        let in_profiles_d = p.parent().and_then(|d| d.file_name()) == Some(OsStr::new("profiles.d"));
        let maps: Vec<&Node> = if *is_project {
            match &forms[0] { Node::Coll(_, v) => v.windows(2).filter(|w| is_atom(&w[0], ":profiles")).map(|w| &w[1]).collect(), _ => vec![] }
        } else if name == "profiles.clj" { forms.first().into_iter().collect() } else { vec![] };
        for m in maps {
            for (k, v) in pairs(m).map_err(|e| format!("{}: {}", p.display(), e))? { if let Node::Atom(k) = bare(k) { defs.push((k.clone(), v)) } }
        }
        if in_profiles_d { if let Some(f) = forms.first() { defs.push((format!(":{}", name.trim_end_matches(".clj")), f)) } }
    }
    let active = active_profiles(&defs, args)?;
    let mut sc = Scan { trusted, active, java_dirs: vec![], plugins: vec![], local_repo: false, scm: false, strings: vec![], slurps: vec![] };
    for (p, base, is_project, forms) in &parsed {
        let ctx = |e: String| format!("{}: {}", p.display(), e);
        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if p.parent().and_then(|d| d.file_name()) == Some(OsStr::new("profiles.d")) {
            if let Some(f) = forms.first() { check_profile(&Node::Atom(format!(":{}", name.trim_end_matches(".clj"))), f, false, &mut sc, base).map_err(ctx)? }
        } else if !*is_project && name == "profiles.clj" {
            if let Some(f) = forms.first() { for (k, v) in pairs(f).map_err(ctx)? { check_profile(k, v, false, &mut sc, base).map_err(ctx)? } }
        } else {
            for f in forms { check(f, "", *is_project && base == root, &mut sc, base).map_err(ctx)? }
        }
    }
    // files that unquoted forms read: their content is part of the key and obeys the same rules
    let mut slurped = vec![];
    if !sc.slurps.is_empty() && cwd != root { return Err("project.clj reads files relative to the directory lein runs in: run from the project root".into()) }
    for rel in sc.slurps.clone() {
        let p = cwd.join(&rel);
        let d = fs::read(&p).map_err(|e| format!("project.clj slurps {}: {}; create the file", rel, e))?;
        put(&mut blob, &mut rblob, root, "slurp", &[&p], &[&d]);
        let forms = read_forms(&d).map_err(|e| format!("{} {}", p.display(), e))?;
        if forms.iter().any(has_unquote) { return Err(format!("{} contains ~; write the values literally", p.display())) }
        let mut r = Ok(());
        for f in &forms { walk_nodes(f, &mut |x| if let Node::Str(s) = x { if s.len() < 1000 { sc.strings.push((root.to_path_buf(), s.clone())) } if r.is_ok() { r = check_version(s) } }) }
        r.map_err(|e| format!("{}: {}", p.display(), e))?;
        slurped.push(p);
    }
    for d in &sc.java_dirs {
        // here: stamps, as lein judges staleness by time. Across roots: contents, which is all javac reads.
        rec(&mut blob, &[b"java-src", d.as_os_str().as_bytes(), tree(d).as_bytes()]);
        rec(&mut rblob, &[b"java-src", &rel_to(d, root), content_tree(d).as_bytes()]);
    }
    // javac options that let something else than sources, classpath and JDK decide the output
    let javac_impure = sc.strings.iter().any(|(_, s)| ["-proc", "-processor", "-A", "-Xplugin", "-sourcepath", "--source-path", "--processor", "--module", "-J", "@"].iter().any(|p| s.starts_with(p)) || ["-d", "-s", "-h"].contains(&s.as_str()));
    if sc.scm { pin(":scm can move the git directory that pom.properties is read from; remove :scm".into()) }
    if sc.plugins.iter().any(|(n, _)| n.contains("environ")) { pin("an environ plugin writes .lein-env into each worktree; without it worktrees could share".into()) }
    let mut snapshot_plugin = false;
    for (name, ver) in &sc.plugins {
        if sc.local_repo { return Err("plugins together with :local-repo cannot be checked; remove one of the two".into()) }
        let (g, a) = name.split_once('/').unwrap_or((name, name));
        let dir = home.join(".m2/repository").join(g.replace('.', "/")).join(a).join(ver);
        if !dir.is_dir() { return Err(format!("plugin {} {} not found in ~/.m2; this run of lein should download it, start once more", name, ver)) }
        if ver.contains("SNAPSHOT") { snapshot_plugin = true }
        if let Some(x) = AUDITED.iter().find(|x| x.0 == name && x.1 == ver) {
            let jar = fs::read(dir.join(format!("{}-{}.jar", a, ver))).map_err(|_| format!("plugin {} {}: jar not found; run lein deps", name, ver))?;
            if fnv(&jar) != x.2 && !sc.trusted.iter().any(|t| t == name) { return Err(format!("plugin {} {}: the jar differs from the audited one; if you trust it, add {} to ~/.config/leinlaunch/trusted-plugins", name, ver, name)) }
        }
        else if !sc.trusted.iter().any(|t| t == name || name.split_once('/').map(|(g, a)| g == a && t == a).unwrap_or(false)) {
            let names: Vec<&str> = sc.plugins.iter().map(|(n, _)| n.split_once('/').map(|x| x.1).unwrap_or(n)).collect();
            only_adds_tasks_cached(env, &home.join(".m2/repository"), g, a, ver, &names).map_err(|e| format!("plugin {} {} cannot be shown to only add tasks: {}; if it does not change how the REPL starts, add {} to ~/.config/leinlaunch/trusted-plugins", name, ver, e, name))?;
        }
        put(&mut blob, &mut rblob, root, "plugin", &[&dir], &[tree(&dir).as_bytes()]);
    }

    // the lein and the JVM that would be used
    let lp = real_lein(env, cwd).ok_or("cannot find the real lein; set LEINLAUNCH_LEIN to the lein script")?;
    let script = fs::read(&lp).map_err(|e| e.to_string())?;
    let is_wrapper = !contains(&script, b"LEIN_VERSION=");
    let brew = if is_wrapper { brew_wrapper(&script) } else { None };
    if is_wrapper && brew.is_none() && contains(&script, b"JAVA_CMD") {
        return Err(format!("{} is a wrapper that sets JAVA_CMD in a way other than Homebrew's one line; set LEINLAUNCH_LEIN to the lein script it runs, with JAVA_HOME set as you need it", lp.display()))
    }
    let effective = match &brew {
        Some(w) => {
            let target = fs::read(&w.lein).map_err(|e| format!("cannot read {}, which {} runs ({}); reinstall leiningen", w.lein.display(), lp.display(), e))?;
            if !contains(&target, b"LEIN_VERSION=") { return Err(format!("{} runs {}, which is not the lein script; set LEINLAUNCH_LEIN to the lein script itself", lp.display(), w.lein.display())) }
            put(&mut blob, &mut rblob, root, "lein-target", &[&w.lein], &[&target]);
            wrapped(env, w)
        }
        None => env.clone(),
    };
    // the JAVA_HOME lein will see: ours, else the one its wrapper sets
    let java_home: Option<PathBuf> = get(&effective, "JAVA_HOME").map(PathBuf::from).or_else(|| wrapper_java_home(&script));
    let stub: Option<PathBuf> = get(env, "LEINLAUNCH_STUB_JAVA").map(PathBuf::from)
        .or_else(|| if cfg!(target_os = "macos") { Some("/usr/bin/java".into()) } else { None });
    for var in ["JAVA_CMD", "LEIN_JAVA_CMD"] {
        let name = get(&effective, var).or(if var == "LEIN_JAVA_CMD" { get(&effective, "JAVA_CMD") } else { None }).unwrap_or(OsStr::new("java"));
        let j = which(&effective, name, cwd).ok_or_else(|| format!("no JDK found: {} is not on PATH; set JAVA_HOME and JAVA_CMD to a JDK", name.to_string_lossy()))?;
        let head = fs::File::open(&j).and_then(|mut f| { let mut b = [0u8; 2]; std::io::Read::read_exact(&mut f, &mut b).map(|_| b) }).map_err(|e| e.to_string())?;
        if &head == b"#!" { return Err(format!("{} is a wrapper script (version manager?), so the JDK cannot be identified; set JAVA_CMD to the JDK's own bin/java", j.display())) }
        put(&mut blob, &mut rblob, root, "java", &[&j], &[stamp(&j).as_bytes()]);
        rec(&mut jdk, &[j.as_os_str().as_bytes(), stamp(&j).as_bytes()]);
        let mut jhome = j.parent().and_then(|p| p.parent()).map(|p| p.to_path_buf());
        // /usr/bin/java on macOS exists even without a JDK; it picks JAVA_HOME, else what java_home says
        if stub.as_deref() == Some(j.as_path()) {
            jhome = java_home.clone().or_else(|| {
                Command::new(get(env, "LEINLAUNCH_JAVA_HOME_TOOL").unwrap_or(OsStr::new("/usr/libexec/java_home"))).env_clear().envs(env).output().ok()
                    .filter(|o| o.status.success()).map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()))
            });
            if !jhome.as_ref().map(|h| h.join("bin/java").is_file()).unwrap_or(false) {
                return Err(format!("no JDK found: {} is only the macOS stub (JAVA_HOME and java_home give no JDK); set JAVA_HOME to a JDK", j.display()))
            }
        }
        if let Some(h) = jhome {
            let (rel, mods) = (fs::read(h.join("release")).unwrap_or_default(), stamp(&h.join("lib/modules")));
            put(&mut blob, &mut rblob, root, "jdk", &[&h], &[&rel, mods.as_bytes()]);
            javac_safe_jdk &= jdk_without_implicit_processing(&String::from_utf8_lossy(&rel));
            rec(&mut jdk, &[&rel, mods.as_bytes()]);
        }
    }
    put(&mut blob, &mut rblob, root, "lein", &[&lp], &[&script]);
    Ok(Inputs { wrapper_java: brew.as_ref().map(|_| effective.get(OsStr::new("JAVA_CMD")).cloned().unwrap_or_default()), javac_impure: javac_impure || !javac_safe_jdk, files: files.into_iter().map(|f| f.0).chain(slurped).collect(), key: fnv(&blob), relkey: fnv(&rblob), pinned, strings: sc.strings, keyed, java_dirs: sc.java_dirs, snapshot_plugin, jdk: fnv(&jdk) })
}

fn cache_dir(env: &Env) -> PathBuf {
    match get(env, "LEINLAUNCH_CACHE") {
        Some(c) => c.into(),
        None => get(env, "XDG_CACHE_HOME").map(PathBuf::from).unwrap_or_else(|| Path::new(get(env, "HOME").unwrap_or(OsStr::new("/tmp"))).join(".cache")).join("leinlaunch"),
    }
}
fn mkdirs(p: &Path) -> std::io::Result<()> { fs::DirBuilder::new().recursive(true).mode(0o700).create(p) }
fn today() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() / 86400).unwrap_or(0) }
fn unique() -> String { format!("{}-{}", std::process::id(), SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0)) }
fn write_new(p: &Path, data: &[u8]) -> std::io::Result<()> {
    fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(p)?.write_all(data)
}
fn write_atomic(p: &Path, data: &[u8]) -> std::io::Result<()> {
    let tmp = p.with_extension(format!("tmp-{}", unique()));
    let r = write_new(&tmp, data).and_then(|_| fs::rename(&tmp, p));
    if r.is_err() { let _ = fs::remove_file(&tmp); }
    r
}

// ---------- hit ----------
// lein rewrites pom.properties on every run; only the git revision can differ under an unchanged key.
// What "git rev-parse HEAD" prints, read from the repository's files. Anything unusual: ask git.
fn head(root: &Path) -> Option<String> {
    let hex = |s: &str| (s.len() == 40 || s.len() == 64) && s.bytes().all(|b| b.is_ascii_hexdigit());
    let quick = || -> Option<String> {
        if std::env::vars_os().any(|(k, _)| k.as_bytes().starts_with(b"GIT_")) { return None }
        let mut d = root.join(".git");
        if d.is_file() { d = root.join(fs::read_to_string(&d).ok()?.strip_prefix("gitdir: ")?.trim_end_matches('\n')) }
        let h = fs::read_to_string(d.join("HEAD")).ok()?;
        let h = h.trim_end_matches('\n');
        if hex(h) { return Some(h.into()) }
        let r = h.strip_prefix("ref: ").filter(|r| r.starts_with("refs/heads/") && !r.contains(".."))?;
        let common = fs::read_to_string(d.join("commondir")).map(|c| d.join(c.trim_end_matches('\n'))).unwrap_or(d.clone());
        if let Ok(v) = fs::read_to_string(common.join(r)) { return Some(v.trim_end_matches('\n').to_string()).filter(|v| hex(v)) }
        fs::read_to_string(common.join("packed-refs")).ok()?.lines().find_map(|l| l.split_once(' ').filter(|x| x.1 == r && hex(x.0)).map(|x| x.0.to_string()))
    };
    quick().or_else(|| Command::new("git").args(["rev-parse", "HEAD"]).current_dir(root).output().ok().filter(|o| o.status.success()).map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()))
}
fn update_revision(pom: &Path) {
    let (Ok(old), Some(root)) = (fs::read_to_string(pom), std::env::current_dir().ok().and_then(|c| find_root(&c))) else { return };
    if !root.join(".git").exists() { return }
    let Some(rev) = head(&root) else { return };
    let mut new: String = old.lines().filter(|l| !l.starts_with("revision=")).map(|l| format!("{}\n", l)).collect();
    new.push_str(&format!("revision={}\n", rev));
    let has = old.lines().any(|l| l == format!("revision={}", rev));
    if !has { let _ = write_atomic(pom, new.as_bytes()); }
}

#[derive(Clone)]
struct Plan { jdk: String, stamps: Vec<(PathBuf, String)>, cwd: PathBuf, argv: Vec<OsString>, cp: Vec<OsString>, init: Vec<u8>, init_path: Vec<u8>, setenv: Vec<(OsString, OsString)>, unset: Vec<OsString> }

fn seal(mut out: Vec<u8>) -> Vec<u8> { let end = format!("end\t{}\n", fnv(&out)); out.extend(end.as_bytes()); out }

fn read_plan(path: &Path) -> R<Vec<Vec<Vec<u8>>>> {
    let data = fs::read(path).map_err(|_| "no cached plan for these inputs".to_string())?;
    let body_len = data.len().checked_sub(37).ok_or("truncated plan")?; // "end\t" + 32 hex + "\n"
    if data[body_len..] != *format!("end\t{}\n", fnv(&data[..body_len])).as_bytes() { return Err("damaged plan".into()) }
    Ok(parse_recs(&data[..body_len]))
}

// ---------- moving a sibling's plan to this root ----------
fn pom_text(recorded: &[u8], root: &Path) -> Vec<u8> {
    let rev = if root.join(".git").exists() {
        head(root).map(|h| [b"revision=", h.as_bytes()].concat())
    } else { None };
    let mut lines: Vec<Vec<u8>> = recorded.split(|&c| c == b'\n').filter(|l| !l.is_empty()).map(|l| l.to_vec()).collect();
    let at = lines.iter().position(|l| l.starts_with(b"revision="));
    match (at, rev) { (Some(i), Some(r)) => lines[i] = r, (Some(i), None) => { lines.remove(i); } (None, Some(r)) => lines.push(r), _ => {} }
    let mut t = lines.join(&b'\n'); t.push(b'\n'); t
}
// Replace "from" only where it is a whole path (followed by /, :, " or the end); anything else is ambiguous.
fn move_root(h: &[u8], from: &[u8], to: &[u8]) -> R<Vec<u8>> {
    let mut o = Vec::with_capacity(h.len());
    let mut i = 0;
    while i < h.len() {
        if h[i..].starts_with(from) {
            let before = i == 0 || b":\"= ,".contains(&h[i - 1]);
            let after = h.get(i + from.len()).map(|c| b"/:\"".contains(c)).unwrap_or(true);
            if !(before && after) { return Err("the other worktree's path occurs inside a longer path; give the worktrees paths that do not contain one another's".into()) }
            o.extend(to); i += from.len();
        } else { o.push(h[i]); i += 1 }
    }
    Ok(o)
}
// follow symlinks as far as the path exists
fn resolve(base: &Path, s: &str) -> PathBuf {
    let mut acc = PathBuf::new();
    for c in base.join(s).components() {
        match c { std::path::Component::ParentDir => { acc.pop(); } std::path::Component::CurDir => {} c => acc.push(c.as_os_str()) }
        if let Ok(r) = fs::canonicalize(&acc) { acc = r }
    }
    acc
}
// May a plan made at "old" stand for one made at "new"? Everything a config string or keyed
// environment value refers to must be the same object, or the same place inside its own root.
fn same_referents(inp: &Inputs, old: &Path, new: &Path) -> R<()> {
    for (base, s) in &inp.strings {
        if s.starts_with('/') {
            let c = resolve(new, s);
            if c.starts_with(old) || c.starts_with(new) { return Err(format!("config path {} leads into one worktree; make it relative to the project", s)) }
            continue;
        }
        let old_base = match base.strip_prefix(new) { Ok(r) => old.join(r), Err(_) => base.clone() };
        let (a, b) = (resolve(&old_base, s), resolve(base, s));
        let inside = matches!((a.strip_prefix(old), b.strip_prefix(new)), (Ok(x), Ok(y)) if x == y);
        if !inside && a != b { return Err(format!("config string \"{}\" refers to different places from the two roots; keep what it names inside the project or at one place for both", s)) }
    }
    for v in &inp.keyed {
        for part in v.to_string_lossy().split(|c: char| c == ':' || c.is_whitespace()).filter(|p| p.starts_with('/')) {
            let c = resolve(new, part);
            if c.starts_with(old) || c.starts_with(new) { return Err(format!("environment path {} leads into one worktree; point that variable elsewhere", part)) }
        }
    }
    Ok(())
}
fn under(p: &[u8], root: &Path) -> Option<PathBuf> { Path::new(&os(p)).strip_prefix(root).ok().map(|r| r.to_path_buf()) }

fn relocate(recs: &[Vec<Vec<u8>>], inp: &Inputs, root: &Path, files: &[PathBuf], store: &Path) -> R<Vec<u8>> {
    let old: PathBuf = recs.iter().find(|r| r[0] == b"root").and_then(|r| r.get(1)).map(|v| os(v).into()).ok_or("sibling plan has no root")?;
    if old == root { return Err("same root".into()) }
    let (from, to) = (old.as_os_str().as_bytes(), root.as_os_str().as_bytes());
    for r in [from, to] { if r.len() < 2 || r.iter().any(|c| b":\"\\\n\t".contains(c)) { return Err("a root has characters that make rewriting ambiguous; avoid : \" and backslash in folder names".into()) } }
    for v in &inp.keyed { if contains(v.as_bytes(), from) || contains(v.as_bytes(), to) { return Err("an environment variable in the key names a worktree; unset it or point it elsewhere".into()) } }
    for p in files { if let Ok(d) = fs::read(p) { if contains(&d, from) || contains(&d, to) { return Err(format!("{} names a worktree path; make it relative", p.display())) } } }
    same_referents(inp, &old, root)?;
    // javac's output for exactly these sources, this configuration, JDK and classpath
    let cp: Vec<PathBuf> = recs.iter().filter(|r| r[0] == b"cp").map(|r| Ok(root.join(os(&move_root(&r[1], from, to)?)))).collect::<R<_>>()?;
    let mut classes: Vec<(PathBuf, PathBuf)> = vec![];
    let mut compile: Option<PathBuf> = None;
    if !inp.java_dirs.is_empty() {
        let c = recs.iter().filter(|r| r[0] == b"arg").find_map(|r| r[1].strip_prefix(b"-Dclojure.compile.path=".as_slice())).ok_or("no compile path in the plan")?;
        let c = root.join(os(&move_root(c, from, to)?));
        if !c.starts_with(root) { return Err("the compile path is outside the project; keep :target-path inside it".into()) }
        if inp.javac_impure { return Err("javac output cannot be shared: the JDK is older than 23 or a javac option (-processor, -sourcepath, -d, @file ...) lets other things decide it".into()) }
        if !store.is_dir() {
            let failed = store.with_file_name("javac-failed");
            return Err(match fs::read_to_string(&failed) {
                Ok(why) => format!("the background javac run failed ({}); fix that and delete {}", why.trim(), failed.display()),
                Err(_) => "no javac output has been recorded for these Java sources yet (a background run makes it; try again when it is done)".into(),
            })
        }
        javac_sees_only_sources(&cp, root, &c, &inp.java_dirs)?;
        classes = files_under(store);
        let present = outputs(&c);
        let same = present.len() == classes.len() && present.iter().zip(&classes).all(|(a, b)| a.0 == b.0 && fs::read(&a.1).ok() == fs::read(&b.1).ok());
        if !present.is_empty() && !same { return Err(format!("{} holds other class files; delete it (lein clean)", c.display())) }
        if same { classes.clear() }
        compile = Some(c);
    }
    // everything that can refuse is checked before the worktree is touched
    let mut make: Vec<PathBuf> = vec![];
    let mut stamps: Vec<(Vec<u8>, PathBuf)> = vec![];
    for r in recs {
        if r[0] == b"day" && r[1] != today().to_string().as_bytes() { return Err("SNAPSHOT dependencies: lein re-checks them daily; use release versions to avoid that".into()) }
        if r[0] == b"arg" && r[1].starts_with(b"-Djava.library.path=") && contains(&r[1], from) { return Err("native libraries are unpacked into each worktree, so lein has to run once in each".into()) }
        if r[0] != b"stamp" || r.len() != 4 { continue }
        let (kind, value) = (r[1].as_slice(), r[3].as_slice());
        match under(&r[2], &old) {
            None => {
                let q = PathBuf::from(os(&r[2]));
                if stamp_kind(&String::from_utf8_lossy(kind), &q).as_bytes() != value { return Err(format!("{} changed", q.display())) }
                stamps.push((r[1].clone(), q));
            }
            Some(rel) => {
                let q = root.join(&rel);
                if kind == b"tree" {
                    if !rel.ends_with("META-INF/maven") && compile.as_ref() != Some(&q) { return Err(format!("{} holds build output on the classpath, so lein has to run once here", rel.display())) }
                } else {
                    let now = stamp(&q);
                    match value {
                        b"dir" if now == "missing" => {
                            // lein creates every source, test and resource path except the built-in defaults
                            if ["src", "test", "resources"].iter().any(|d| rel == Path::new(d)) { return Err(format!("{}/ is absent here; create it", rel.display())) }
                            make.push(q.clone());
                        }
                        b"dir" if now == "dir" => {}
                        b"missing" if now == "missing" || (now == "dir" && rel.extension().is_none()) => {}
                        _ => return Err(format!("{} is a file inside the project on the classpath or agent path; move it outside, or let lein run once here", rel.display())),
                    }
                }
                stamps.push((r[1].clone(), q));
            }
        }
    }
    let mut out = Vec::new();
    let mut poms = vec![];
    for r in recs {
        match r[0].as_slice() {
            b"stamp" => {}
            b"key" => rec(&mut out, &[b"key", inp.key.as_bytes()]),
            b"root" => rec(&mut out, &[b"root", to]),
            b"pom" => {
                let p = PathBuf::from(os(&move_root(&r[1], from, to)?));
                let text = pom_text(&r[2], root);
                rec(&mut out, &[b"pom", p.as_os_str().as_bytes(), &text]);
                poms.push((p, text));
            }
            b"leinlaunch-plan" | b"relkey" | b"jdk" | b"day" => { let f: Vec<&[u8]> = r.iter().map(|x| x.as_slice()).collect(); rec(&mut out, &f) }
            _ => {
                let mut f = vec![r[0].clone()];
                for x in &r[1..] { f.push(move_root(x, from, to)?) }
                let f: Vec<&[u8]> = f.iter().map(|x| x.as_slice()).collect();
                rec(&mut out, &f)
            }
        }
    }
    // the work lein would have done in a fresh worktree
    for d in make { fs::create_dir_all(&d).map_err(|e| format!("cannot create {}: {}", d.display(), e))? }
    if let Some(c) = &compile {
        // written now, so newer than the checked-out sources: lein would judge them up to date, as after its own javac
        for (rel, src) in classes {
            let to = c.join(rel);
            if let Some(d) = to.parent() { fs::create_dir_all(d).map_err(|e| e.to_string())? }
            write_atomic(&to, &fs::read(src).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
        }
    }
    for (p, text) in poms {
        if !p.starts_with(root) { return Err("pom.properties outside the project".into()) }
        if let Some(d) = p.parent() { fs::create_dir_all(d).map_err(|e| e.to_string())? }
        write_atomic(&p, &text).map_err(|e| e.to_string())?;
    }
    for (kind, p) in stamps { rec(&mut out, &[b"stamp", &kind, p.as_os_str().as_bytes(), stamp_kind(&String::from_utf8_lossy(&kind), &p).as_bytes()]) }
    Ok(seal(out))
}

// Try the plans other roots recorded for equal inputs; newest first.
fn from_sibling(env: &Env, inp: &Inputs, root: &Path, path: &Path) -> R<PathBuf> {
    if let Some(why) = &inp.pinned { return Err(why.clone()) }
    let rel = cache_dir(env).join("rel").join(&inp.relkey);
    let mut c: Vec<(SystemTime, PathBuf)> = fs::read_dir(&rel).map_err(|_| "no sibling plan".to_string())?
        .flatten().filter(|e| e.path().extension() == Some(OsStr::new("plan")))
        .map(|e| (e.metadata().and_then(|m| m.modified()).unwrap_or(UNIX_EPOCH), e.path())).collect();
    c.sort(); c.reverse();
    let mut why = "no sibling plan".to_string();
    for (_, s) in c.into_iter().take(8) {
        let r = read_plan(&s).and_then(|recs| {
            let from = recs.iter().find(|r| r[0] == b"root").map(|r| PathBuf::from(os(&r[1])));
            // config contents are equal in both places, so reading this root's copies is enough
            let out = relocate(&recs, inp, root, &inp.files, &rel.join("javac"))?;
            mkdirs(path.parent().unwrap()).and_then(|_| write_atomic(path, &out)).map_err(|e| e.to_string())?;
            Ok(from)
        });
        match r { Ok(f) => return Ok(f.unwrap_or_default()), Err(e) => if e != "same root" { why = e } }
    }
    Err(why)
}

fn load_plan(path: &Path, key: &str) -> R<Plan> {
    let recs = read_plan(path)?;
    let mut p = Plan { jdk: String::new(), stamps: vec![], cwd: PathBuf::new(), argv: vec![], cp: vec![], init: vec![], init_path: vec![], setenv: vec![], unset: vec![] };
    let mut seen_key = false;
    let (mut poms, mut stamps) = (vec![], vec![]);
    for r in recs {
        let f = |i: usize| r.get(i).cloned().ok_or_else(|| "damaged plan".to_string());
        match r[0].as_slice() {
            b"key" => seen_key = f(1)? == key.as_bytes(),
            b"cwd" => p.cwd = os(&f(1)?).into(),
            b"jdk" => p.jdk = String::from_utf8_lossy(&f(1)?).into_owned(),
            b"arg" => p.argv.push(os(&f(1)?)),
            b"cp" => p.cp.push(os(&f(1)?)),
            b"pom" => poms.push(PathBuf::from(os(&f(1)?))),
            b"init" => { p.init_path = f(1)?; p.init = f(2)? }
            b"setenv" => p.setenv.push((os(&f(1)?), os(&f(2)?))),
            b"unsetenv" => p.unset.push(os(&f(1)?)),
            b"stamp" => {
                let kind = String::from_utf8_lossy(&f(1)?).into_owned();
                let q = PathBuf::from(os(&f(2)?));
                stamps.push((kind, q, f(3)?));
            }
            b"day" => if f(1)? != today().to_string().as_bytes() { return Err("SNAPSHOT dependencies: lein re-checks them daily".into()) },
            _ => {}
        }
    }
    for q in &poms { update_revision(q) } // before the stamps, one of which covers it
    if let Some(q) = first_changed(&stamps) { return Err(format!("{} changed", q.display())) }
    p.stamps = stamps.into_iter().map(|(_, q, v)| (q, String::from_utf8_lossy(&v).into_owned())).collect();
    if !seen_key || p.argv.is_empty() || p.cp.is_empty() { return Err("damaged plan".into()) }
    Ok(p)
}

// ---------- one program ----------
// Everything of ours runs in the process that the user started. Work that goes on behind the REPL is a fork of it, not
// another launch: where security software checks each launch of a new program, that wait would be paid again every time.
extern "C" { fn fork() -> i32; fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32; fn setpgid(pid: i32, group: i32) -> i32; fn _exit(code: i32) -> !; fn kill(pid: i32, signal: i32) -> i32; fn nice(by: i32) -> i32; }
fn lower_priority() { unsafe { nice(19); } }
/// Runs the work in a child of its own (own process group, no standard input, output to the log), and returns at once.
/// Forked twice, so that the JVM which takes over this process has no child to reap. This program has a single thread.
fn background(log: Option<fs::File>, work: impl FnOnce()) {
    use std::os::fd::AsRawFd;
    let _ = std::io::stdout().flush();
    unsafe {
        let pid = fork();
        if pid > 0 { let mut st = 0; waitpid(pid, &mut st, 0); }
        if pid != 0 { return }
        if fork() != 0 { _exit(0) }
        setpgid(0, 0);
        if let Ok(null) = fs::OpenOptions::new().read(true).write(true).open("/dev/null") {
            let out = log.as_ref().map(|l| l.as_raw_fd()).unwrap_or(null.as_raw_fd());
            dup2(null.as_raw_fd(), 0); dup2(out, 1); dup2(out, 2);
        } else { _exit(1) }
    }
    work();
    exit(0)
}
fn external_image(tool: &Path, path: &Path, dir: &Path, e: &Env, cwd: &Path) -> String {
    match Command::new(tool).arg("check").arg(path).arg(dir).env_clear().envs(e).current_dir(cwd).stdin(std::process::Stdio::null()).output() {
        Ok(o) if o.status.success() => {
            let err = Command::new(tool).arg("start").arg(path).arg(dir).env_clear().envs(e).current_dir(cwd).exec();
            format!("image start failed: {}", err)
        }
        Ok(o) => String::from_utf8_lossy(&o.stderr).lines().next().unwrap_or("no usable image").to_string(),
        Err(err) => format!("image tool failed: {}", err),
    }
}

fn exec_plan(env: &Env, p: Plan, path: &Path, root: &Path, cwd: &Path, args: &[OsString]) -> String {
    let mut e = env.clone();
    for (k, v) in &p.setenv { e.insert(k.clone(), v.clone()); }
    for k in &p.unset { e.remove(k); }
    if let Some(x) = get(env, "LEINLAUNCH_EXEC") {
        let err = Command::new(x).arg(path).env_clear().envs(&e).current_dir(&p.cwd).exec();
        return format!("LEINLAUNCH_EXEC failed: {}", err);
    }
    if let Some(tool) = image_tool(env) {
        let why = if always_starts(&tool) {
            // it falls back to source by itself, so it is asked once; what it did is looked at behind the start
            let home = image_home(env);
            let mut starts = Starts::read(&home, root);
            let mode = starts.begin(&home, &p, root);
            let blank = home.to_str().map(|h| h.contains(char::is_whitespace)).unwrap_or(true); // options travel in a list split at blanks
            if mode == 2 && !may_build(env) { starts.suspect = None } // nobody will look whether it comes up
            else if starts.last.is_none() && !blank { 
                let look = if may_build(env) { None } else { Some(look(&p, root)) }; // the keeper notes it, if there is one
                starts.last = Some(Last { pid: std::process::id() as i32, mode, look, gen: None, at: millis() });
            }
            starts.write();
            let report = start_keeper(env, &tool, p.clone(), root, cwd, args, mode);
            let mut c = Command::new(&tool);
            c.arg("start").arg(path).arg(image_home(env)).env_clear().envs(&e).current_dir(&p.cwd);
            if mode > 0 { c.env("CLJ_IMAGE_OFF", ["", "tool", "1"][mode]); }
            if !starts.avoid.is_empty() { c.env("CLJ_IMAGE_AVOID", format!(":{}:", starts.avoid.join(":"))); }
            if !blank {
                let mut o = get(&e, "CLJ_IMAGE_JVM_OPTS").map(|o| o.to_owned()).unwrap_or_default();
                if let Some(r) = &report { o.push(" -Dimg.report="); o.push(r); }
                o.push(" -Dimg.up="); o.push(up_note(&home, root, std::process::id() as i32)); c.env("CLJ_IMAGE_JVM_OPTS", o);
            }
            format!("image tool failed: {}", c.exec())
        } else {
            let why = external_image(&tool, path, &image_dir(env, &p, root), &e, &p.cwd);
            start_build(env, &tool, &p, path, root);
            why
        };
        say(&format!("starting from source: {}", why));
    }
    let tmpdir = get(&e, "TMPDIR").map(PathBuf::from).unwrap_or_else(|| "/tmp".into());
    let tmpdir = fs::canonicalize(&tmpdir).unwrap_or(tmpdir);
    let init = tmpdir.join(format!("form-init{}.clj", unique()));
    let text = replace(&p.init, &p.init_path, init.as_os_str().as_bytes());
    if let Err(err) = write_new(&init, &text) { return format!("cannot write {}: {}", init.display(), err) }
    let mut cp: Vec<OsString> = vec![];
    if let Some(x) = get(env, "LEINLAUNCH_CP_PREPEND") { cp.push(x.to_owned()) }
    cp.extend(p.cp.iter().cloned());
    let cp = os(&cp.iter().map(|x| x.as_bytes().to_vec()).collect::<Vec<_>>().join(&b':'));
    let mut argv: Vec<OsString> = vec![];
    for a in &p.argv[1..] {
        if a == "clojure.main" { if let Some(x) = get(env, "LEINLAUNCH_JVM_OPTS") { argv.extend(x.to_string_lossy().split_whitespace().map(OsString::from)) } }
        if a == "@CP@" { argv.push(cp.clone()) } else if a == "@INIT@" { argv.push(init.clone().into_os_string()) } else { argv.push(a.clone()) }
    }
    let java = which(&e, &p.argv[0], &p.cwd).unwrap_or_else(|| p.argv[0].clone().into());
    let err = Command::new(java).arg0(&p.argv[0]).args(argv).env_clear().envs(&e).current_dir(&p.cwd).exec();
    let _ = fs::remove_file(&init);
    format!("cannot exec java: {}; check JAVA_HOME", err)
}
fn replace(h: &[u8], from: &[u8], to: &[u8]) -> Vec<u8> {
    let mut o = Vec::with_capacity(h.len());
    let mut i = 0;
    while i < h.len() {
        if !from.is_empty() && h[i..].starts_with(from) { o.extend(to); i += from.len() } else { o.push(h[i]); i += 1 }
    }
    o
}

// ---------- capture: we are the "java" that lein spawns ----------
fn is_server(args: &[OsString]) -> bool {
    args.windows(3).any(|w| w[0] == "clojure.main" && w[1] == "-i"
        && fs::read(&w[2]).map(|d| d.windows(25).any(|w| w == b"nrepl.server/start-server")).unwrap_or(false))
}

fn capture(state: &[Vec<Vec<u8>>], child: &Env, orig: &Env, args: &[OsString]) -> R<()> {
    let init_idx = args.windows(3).position(|w| w[0] == "clojure.main" && w[1] == "-i").map(|i| i + 2);
    let ii = match init_idx { Some(i) if i + 1 == args.len() => i, _ => return Ok(()) };
    let init = fs::read(&args[ii]).map_err(|e| e.to_string())?;
    let field = |k: &str| -> Vec<&Vec<u8>> { state.iter().filter(|r| r[0] == k.as_bytes()).map(|r| &r[1]).collect() };
    let one = |k: &str| -> R<PathBuf> { field(k).first().map(|v| PathBuf::from(os(v))).ok_or_else(|| "bad state".into()) };
    let (root, cwd, dir, key) = (one("root")?, one("cwd")?, one("dir")?, one("key")?);
    let largs: Vec<OsString> = field("arg").iter().map(|v| os(v)).collect();
    let inp = inputs(orig, &largs, &root, &cwd)?;
    if key.as_os_str() != OsStr::new(&inp.key) { return Err("inputs changed while lein was running; start once more".into()) }
    let child_cwd = std::env::current_dir().map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    rec(&mut out, &[b"leinlaunch-plan", PLAN_FORMAT.as_bytes()]);
    rec(&mut out, &[b"key", inp.key.as_bytes()]);
    rec(&mut out, &[b"root", root.as_os_str().as_bytes()]);
    rec(&mut out, &[b"relkey", inp.relkey.as_bytes()]);
    rec(&mut out, &[b"jdk", inp.jdk.as_bytes()]);
    rec(&mut out, &[b"cwd", child_cwd.as_os_str().as_bytes()]);
    rec(&mut out, &[b"arg", inp.wrapper_java.as_deref().or_else(|| get(orig, "JAVA_CMD")).unwrap_or(OsStr::new("java")).as_bytes()]); // argv[0]
    let mut stamps: Vec<(String, PathBuf)> = vec![];
    let mut snapshot = inp.snapshot_plugin;
    let mut cp_seen = false;
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_bytes();
        if (a == b"-classpath" || a == b"-cp") && i + 1 < args.len() && !cp_seen {
            cp_seen = true;
            rec(&mut out, &[b"arg", a]);
            rec(&mut out, &[b"arg", b"@CP@"]);
            for e in args[i + 1].as_bytes().split(|&c| c == b':') {
                rec(&mut out, &[b"cp", e]);
                let p = child_cwd.join(os(e));
                if String::from_utf8_lossy(e).contains("SNAPSHOT") && stamp(&p) != "dir" { snapshot = true }
                if p.extension() == Some(OsStr::new("jar")) { stamps.push(("file".into(), p.with_extension("pom"))) }
                stamps.push(("file".into(), p));
            }
            i += 2;
            continue;
        }
        if i == ii { rec(&mut out, &[b"arg", b"@INIT@"]) } else { rec(&mut out, &[b"arg", a]) }
        for pre in [&b"-javaagent:"[..], b"-Xbootclasspath/a:", b"@"] {
            if let Some(rest) = a.strip_prefix(pre) { let r = rest.split(|&c| c == b'=').next().unwrap(); stamps.push(("file".into(), child_cwd.join(os(r)))) }
        }
        if let Some(c) = a.strip_prefix(b"-Dclojure.compile.path=") {
            let c = child_cwd.join(os(c));
            if let Ok(groups) = fs::read_dir(c.join("META-INF/maven")) {
                for g in groups.flatten() {
                    for a in fs::read_dir(g.path()).into_iter().flatten().flatten() {
                        let p = a.path().join("pom.properties");
                        if p.is_file() { rec(&mut out, &[b"pom", p.as_os_str().as_bytes(), &fs::read(&p).map_err(|e| e.to_string())?]) }
                    }
                }
            }
            if inp.java_dirs.is_empty() {
                stamps.push(("file".into(), c.clone()));
                stamps.push(("tree".into(), c.join("META-INF/maven")));
            } else { stamps.push(("tree".into(), c)) }
        }
        if let Some(c) = a.strip_prefix(b"-Djava.library.path=") { for d in c.split(|&c| c == b':') { stamps.push(("tree".into(), child_cwd.join(os(d)))) } }
        i += 1;
    }
    if !cp_seen { return Err("no -classpath in the java command".into()) }
    // lein's own jar, however the lein script located it
    for v in ["CLASSPATH", "LEIN_JAR", "LEIN_JVM_OPTS"] {
        if let Some(s) = get(child, v) {
            for part in s.as_bytes().split(|&c| c == b':' || c == b' ') { if part.ends_with(b".jar") { stamps.push(("file".into(), cwd.join(os(part)))) } }
        }
    }
    let ipath = fs::canonicalize(&args[ii]).map_err(|e| e.to_string())?;
    rec(&mut out, &[b"init", ipath.as_os_str().as_bytes(), &init]);
    let skip = |k: &OsString| ["SHLVL", "_", "OLDPWD", "TRAMPOLINE_FILE"].iter().any(|s| k == s) || k.as_bytes().starts_with(b"LEINLAUNCH_");
    for (k, v) in child { if !skip(k) && orig.get(k) != Some(v) { rec(&mut out, &[b"setenv", k.as_bytes(), v.as_bytes()]) } }
    for k in orig.keys() { if !skip(k) && !child.contains_key(k) { rec(&mut out, &[b"unsetenv", k.as_bytes()]) } }
    for (kind, p) in stamps { rec(&mut out, &[b"stamp", kind.as_bytes(), p.as_os_str().as_bytes(), stamp_kind(&kind, &p).as_bytes()]) }
    if snapshot { rec(&mut out, &[b"day", today().to_string().as_bytes()]) }
    let out = seal(out);
    let plan = dir.join(format!("{}.plan", inp.key));
    mkdirs(&dir).and_then(|_| write_atomic(&plan, &out)).map_err(|e| e.to_string())?;
    if inp.pinned.is_none() {
        let rel = cache_dir(orig).join("rel").join(&inp.relkey);
        mkdirs(&rel).and_then(|_| write_atomic(&rel.join(format!("{}.plan", fnv(root.as_os_str().as_bytes()))), &out)).map_err(|e| e.to_string())?;
        // keep what javac produced, if it started from an empty directory in this very run
        if let (false, Some(c)) = (inp.java_dirs.is_empty() || inp.javac_impure, field("javac-fresh").first()) {
            let c = PathBuf::from(os(c));
            let cp: Vec<PathBuf> = parse_recs(&out).iter().filter(|r| r[0] == b"cp").map(|r| child_cwd.join(os(&r[1]))).collect();
            let server_compile = args.iter().find_map(|a| a.as_bytes().strip_prefix(b"-Dclojure.compile.path=")).map(|p| child_cwd.join(os(p)));
            if server_compile.as_ref() == Some(&c) && !rel.join("javac").is_dir() {
                match javac_sees_only_sources(&cp, &root, &c, &inp.java_dirs) {
                    Err(e) => say(&format!("javac output not kept for other worktrees: {}", e)),
                    Ok(()) => {
                        let tmp = rel.join(format!("javac-tmp-{}", unique()));
                        let copied = outputs(&c).into_iter().try_for_each(|(r, f)| {
                            let to = tmp.join(r);
                            if let Some(d) = to.parent() { mkdirs(d)? }
                            fs::copy(f, to).map(|_| ())
                        });
                        if copied.is_err() || fs::rename(&tmp, rel.join("javac")).is_err() { let _ = fs::remove_dir_all(&tmp); }
                    }
                }
            }
        }
    }
    start_javac(orig, &inp, &largs, &root, &cwd, &plan);
    if let Some(tool) = image_tool(orig) {
        let p = load_plan(&plan, &inp.key)?;
        if always_starts(&tool) { start_keeper(orig, &tool, p, &root, &cwd, &largs, 2); } else { start_build(orig, &tool, &p, &plan, &root); }
    }
    Ok(())
}

// ---------- javac in the background ----------
// A worktree that was compiled before we saw it never runs javac in front of us, so the next worktree would have
// nothing to copy. Then the real lein compiles once more, with its own options and classpath, into an empty
// folder in the cache: update-in points :compile-path and :target-path there, nothing is written to the worktree.
fn wants_javac(env: &Env, inp: &Inputs) -> Option<PathBuf> {
    if inp.java_dirs.is_empty() || inp.javac_impure || inp.pinned.is_some() { return None }
    let rel = cache_dir(env).join("rel").join(&inp.relkey);
    if rel.join("javac").is_dir() || rel.join("javac-failed").exists() { return None }
    Some(rel)
}
fn start_javac(env: &Env, inp: &Inputs, args: &[OsString], root: &Path, cwd: &Path, plan: &Path) {
    let Some(rel) = wants_javac(env, inp) else { return };
    if mkdirs(&rel).is_err() { return }
    let (jvm, wall) = (std::process::id() as i32, SystemTime::now() - std::time::Duration::from_secs(2)); // this process becomes the REPL
    background(None, || javac_helper(env, args, root, cwd, plan, jvm, wall));
}
fn javac_lock(env: &Env) -> PathBuf { cache_dir(env).join(".javac.lock") }
/// A start begins: the background javac run of an earlier one would compete with it, and is ended. (This start asks for a new one if it is still
/// wanted.) Whoever holds the lock is that run, waiting or at work, and leads a process group of its own; without a holder nothing is touched.
fn stop_javac(env: &Env) {
    let Ok(f) = fs::OpenOptions::new().read(true).write(true).open(javac_lock(env)) else { return };
    if f.try_lock().is_ok() { return }
    if let Some(g) = fs::read_to_string(javac_lock(env)).ok().and_then(|t| t.trim().parse::<i32>().ok()).filter(|&g| g > 1) { unsafe { kill(-g, 9); } }
}
/// Makes the environment and the working directory of this process the given ones.
fn enter(e: &Env, cwd: &Path) {
    for (k, _) in std::env::vars_os() { if !e.contains_key(&k) { std::env::remove_var(k) } }
    for (k, v) in e { std::env::set_var(k, v) }
    let _ = std::env::set_current_dir(cwd);
}
fn javac_helper(env: &Env, args: &[OsString], root: &Path, cwd: &Path, plan: &Path, jvm: i32, wall: SystemTime) -> ! {
    // one such run at a time, on the whole machine; the one that this start ended lets go of the lock in a moment
    let Ok(mut lock) = fs::OpenOptions::new().create(true).write(true).mode(0o600).open(javac_lock(env)) else { exit(1) };
    let mut tries = 0;
    while lock.try_lock().is_err() { tries += 1; if tries > 40 { exit(0) } nap(50) }
    let _ = lock.set_len(0).and_then(|_| std::io::Write::write_all(&mut lock, format!("{}\n", std::process::id()).as_bytes()));
    // not while the REPL loads: it wants all cores. Its port file comes when it listens; then it gets a moment to answer
    let begun = std::time::Instant::now();
    let port = || [cwd, root].iter().any(|d| fs::metadata(d.join(".nrepl-port")).and_then(|m| m.modified()).map(|t| t >= wall).unwrap_or(false));
    while alive(jvm) && !port() && begun.elapsed().as_secs() < 1800 { nap(200) }
    nap(5000);
    enter(env, cwd);
    let Ok(inp) = inputs(env, args, root, cwd) else { exit(1) };
    let Some(rel) = wants_javac(env, &inp) else { exit(0) };
    for d in fs::read_dir(&rel).into_iter().flatten().flatten().map(|d| d.path()) { if d.file_name().map(|n| n.as_bytes().starts_with(b"javac-build-")).unwrap_or(false) { let _ = fs::remove_dir_all(d); } } // of runs that were ended
    let tmp = rel.join(format!("javac-build-{}", unique()));
    let r = javac_into(env, &inp, args, root, cwd, plan, &rel, &tmp);
    if let Err(e) = &r { let _ = fs::write(rel.join("javac-failed"), format!("{}\n", e)); }
    let _ = fs::remove_dir_all(&tmp);
    exit(if r.is_ok() { 0 } else { 1 })
}
fn javac_into(env: &Env, inp: &Inputs, args: &[OsString], root: &Path, cwd: &Path, plan: &Path, rel: &Path, tmp: &Path) -> R<()> {
    let recs = read_plan(plan)?;
    let cp: Vec<PathBuf> = recs.iter().filter(|r| r[0] == b"cp").map(|r| cwd.join(os(&r[1]))).collect();
    let compile = recs.iter().filter(|r| r[0] == b"arg").find_map(|r| r[1].strip_prefix(b"-Dclojure.compile.path=".as_slice())).map(|c| cwd.join(os(c))).ok_or("no compile path in the plan")?;
    javac_sees_only_sources(&cp, root, &compile, &inp.java_dirs)?;
    mkdirs(tmp).map_err(|e| e.to_string())?;
    // a Clojure string literal, for update-in to read
    let lit = |p: PathBuf| -> R<String> { let s = p.to_str().ok_or("cache path is not UTF-8")?; if s.contains(['"', '\\']) { return Err("cache path has a quote or backslash".into()) } Ok(format!("\"{}\"", s)) };
    let log = fs::File::create(rel.join("javac.log")).map_err(|e| e.to_string())?;
    let log2 = log.try_clone().map_err(|e| e.to_string())?;
    let lein = real_lein(env, cwd).ok_or("cannot find the real lein")?;
    let mut c = Command::new("nice");
    c.args(["-n", "19"]).arg(lein);
    if args.first().map(|a| a == "with-profile").unwrap_or(false) { c.args(&args[..2.min(args.len())]); }
    c.args(["update-in", ":", "assoc", ":compile-path"]).arg(lit(tmp.join("classes"))?).arg(":target-path").arg(lit(tmp.join("target"))?).args(["--", "javac"]);
    let ok = c.env_clear().envs(env).current_dir(cwd).stdin(std::process::Stdio::null()).stdout(log).stderr(log2).status().map_err(|e| e.to_string())?;
    if !ok.success() { return Err(format!("lein javac failed, see {}", rel.join("javac.log").display())) }
    let classes = tmp.join("classes");
    if !outputs(&classes).iter().any(|(r, _)| r.extension() == Some(OsStr::new("class"))) { return Err(format!("lein javac wrote no classes, see {}", rel.join("javac.log").display())) }
    let _ = fs::remove_dir_all(classes.join("META-INF/maven"));
    // the sources must be what they were when this started
    let after = inputs(env, args, root, cwd)?;
    if after.relkey != inp.relkey { return Ok(()) }
    fs::rename(&classes, rel.join("javac")).map_err(|e| e.to_string())
}

// ---------- optional image tool: TOOL check|start|build PLAN IMAGEDIR ----------
fn image_tool(env: &Env) -> Option<PathBuf> {
    if let Some(t) = get(env, "LEINLAUNCH_IMAGE_TOOL") { return Some(t.into()) }
    let home = get(env, "HOME")?;
    fs::read_to_string(Path::new(home).join(".config/leinlaunch/image-tool")).ok().map(|s| PathBuf::from(s.trim())).filter(|p| !p.as_os_str().is_empty())
}
// Depends on the JDK, the JVM options that change compiled or cached classes, and the jars; never on the root.
fn image_dir(env: &Env, p: &Plan, root: &Path) -> PathBuf {
    let mut b = Vec::new();
    rec(&mut b, &[b"jdk", p.jdk.as_bytes()]);
    let r = root.as_os_str().as_bytes();
    let mut i = 1;
    while i < p.argv.len() {
        let a = p.argv[i].as_bytes();
        if a == b"clojure.main" { break }
        if a == b"-classpath" || a == b"-cp" { i += 2; continue }
        if !a.starts_with(b"-D") || a.starts_with(b"-Dclojure.compiler.") || a.starts_with(b"-Dclojure.spec.") || a.starts_with(b"-Dfile.encoding=") {
            rec(&mut b, &[b"opt", &replace(a, r, b"@ROOT@")]);
        }
        i += 1;
    }
    let ids: BTreeMap<&Path, &str> = p.stamps.iter().map(|(q, v)| (q.as_path(), v.as_str())).collect();
    for e in &p.cp {
        let q = p.cwd.join(e);
        if q.extension() != Some(OsStr::new("jar")) { continue }
        match q.strip_prefix(root) {
            // a jar inside the project: its identity is its content, not its inode
            Ok(rel) => rec(&mut b, &[b"own-jar", rel.as_os_str().as_bytes(), fnv(&fs::read(&q).unwrap_or_default()).as_bytes()]),
            Err(_) => rec(&mut b, &[b"jar", q.as_os_str().as_bytes(), ids.get(q.as_path()).copied().unwrap_or("").as_bytes()]),
        }
    }
    image_home(env).join(fnv(&b))
}
fn image_home(env: &Env) -> PathBuf { get(env, "LEINLAUNCH_IMAGE_HOME").map(PathBuf::from).unwrap_or_else(|| cache_dir(env).with_file_name("leinlaunch-images")) }
// clj-image keeps its own keys below one folder, and its start never fails: without an image it loads from source.
fn always_starts(tool: &Path) -> bool { tool.file_name() == Some(OsStr::new("clj-image")) && tool.is_file() }
fn plan_env(env: &Env, p: &Plan) -> Env {
    let mut e = env.clone();
    for (k, v) in &p.setenv { e.insert(k.clone(), v.clone()); }
    for k in &p.unset { e.remove(k); }
    e.remove(OsStr::new("LEINLAUNCH_STATE"));
    e
}
fn may_build(env: &Env) -> bool { get(env, "LEINLAUNCH_NO_BUILD").is_none() }
fn tool_run(tool: &Path, what: &str, plan: &Path, dir: &Path, e: &Env, cwd: &Path) -> bool {
    Command::new(tool).arg(what).arg(plan).arg(dir).env_clear().envs(e).current_dir(cwd).status().map(|s| s.success()).unwrap_or(false)
}
// Another image tool than clj-image: built in the background, at low priority, one at a time on the machine.
fn start_build(env: &Env, tool: &Path, p: &Plan, plan: &Path, root: &Path) {
    if !may_build(env) { return }
    let dir = image_dir(env, p, root);
    if mkdirs(&dir).is_err() { return }
    let Ok(log) = fs::OpenOptions::new().create(true).append(true).mode(0o600).open(dir.join("build.log")) else { return };
    let e = plan_env(env, p);
    background(Some(log), || {
        lower_priority();
        let Ok(lock) = fs::OpenOptions::new().create(true).write(true).mode(0o600).open(image_home(env).join(".build.lock")) else { exit(1) };
        if lock.try_lock().is_ok() { tool_run(tool, "build", plan, &dir, &e, &p.cwd); }
    });
}

// ---------- the keeper: images are built before they are needed (clj-image only) ----------
// One small process behind each REPL. It looks at the files of the class path every few seconds. An image of the present state is
// asked for (1) after a start that was not exact, (2) when the files have been quiet for a minute, (3) when the REPL is gone.
// Builds are queued on the machine: one at a time, the newest request first. A change of the files cancels the build.
// Below the image home: by-state/ID = "built GEN" or "seen GEN" (ID covers the content of all files, see state_id), queue/PID, now (what is
// being built), keepers/ROOT (the newest keeper of a worktree), pins/NAME (images that the disk limit spares), build.log, keeper.log.
// Nothing here decides what a start may use: that is clj-image's comparison of every file. A wrong ID can only cost time.
#[derive(Clone, PartialEq, Default)]
struct Look { code: String, other: String }
struct Keeper<'a> { env: &'a Env, tool: &'a Path, home: PathBuf, root: &'a Path, cwd: &'a Path, args: &'a [OsString], quiet: u64, jvm: i32, mode: usize }
enum Built { Yes, No, Changed }

fn secs(env: &Env, k: &str, default: u64) -> u64 { get(env, k).and_then(|v| v.to_str()).and_then(|v| v.parse().ok()).unwrap_or(default) }
fn nap(ms: u64) { std::thread::sleep(std::time::Duration::from_millis(ms)) }
fn alive(pid: i32) -> bool { pid > 0 && unsafe { kill(pid, 0) } == 0 }
fn millis() -> u128 { SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0) }

/// The project's files on the class path: (entry, path in it, path). Without lein's pom and git's own files.
fn project_files(p: &Plan) -> Vec<(OsString, PathBuf, PathBuf)> {
    let mut out = vec![];
    for e in &p.cp {
        let d = p.cwd.join(e);
        if d.extension() == Some(OsStr::new("jar")) || !d.is_dir() { continue }
        for (r, f) in files_under(&d) {
            if r.starts_with("META-INF/maven") || r.components().any(|c| c.as_os_str() == ".git") || r.file_name() == Some(OsStr::new(".DS_Store")) { continue } // the Finder's
            out.push((e.clone(), r, f));
        }
    }
    out
}
fn is_code(f: &Path) -> bool { matches!(f.extension().and_then(|x| x.to_str()), Some("clj" | "cljc" | "class" | "java")) }
fn look(p: &Plan, root: &Path) -> Look {
    let (mut code, mut other) = (vec![], vec![]);
    let mut add = |f: &Path, c: bool| { let to = if c { &mut code } else { &mut other }; rec(to, &[f.as_os_str().as_bytes(), stamp(f).as_bytes()]) };
    for (_, _, f) in project_files(p) { let c = is_code(&f); add(&f, c) }
    for n in ["project.clj", "profiles.clj"] { add(&root.join(n), true) }
    Look { code: fnv(&code), other: fnv(&other) }
}
/// Everything that an exact image depends on, by content and without the worktree's own path.
fn state_id(env: &Env, tool: &Path, p: &Plan, root: &Path) -> String {
    let mut b = Vec::new();
    let r = root.as_os_str().as_bytes();
    rec(&mut b, &[b"tool", content_tree(tool.parent().and_then(|d| d.parent()).unwrap_or(tool)).as_bytes()]);
    rec(&mut b, &[b"env", image_dir(env, p, root).as_os_str().as_bytes()]); // jdk, options, jars
    for k in ["LC_ALL", "LC_CTYPE", "LANG", "JDK_JAVA_OPTIONS", "JAVA_TOOL_OPTIONS"] { rec(&mut b, &[k.as_bytes(), get(env, k).map(|v| v.as_bytes()).unwrap_or(b"")]) }
    for a in p.argv.iter().take_while(|a| *a != "clojure.main") { rec(&mut b, &[b"arg", &replace(a.as_bytes(), r, b"@ROOT@")]) }
    for e in &p.cp { rec(&mut b, &[b"cp", &replace(e.as_bytes(), r, b"@ROOT@")]) }
    for (e, rel, f) in project_files(p) { rec(&mut b, &[&replace(e.as_bytes(), r, b"@ROOT@"), rel.as_os_str().as_bytes(), fnv(&fs::read(&f).unwrap_or_default()).as_bytes()]) }
    fnv(&b)
}
/// All files of an image are there with the sizes that its meta file gives ("123../../../tool/KEY/img.jar;456image.jar;...;999total").
fn whole(gen: &Path) -> bool {
    if gen.join("failed").exists() { return false }
    let Ok(m) = fs::read_to_string(gen.join("meta")) else { return false };
    let mut n = 0;
    for part in m.lines().next().unwrap_or("").split(';') {
        let (size, name) = part.split_at(part.bytes().take_while(|b| b.is_ascii_digit()).count());
        if name == "total" || name.is_empty() { continue }
        if fs::metadata(gen.join(name)).map(|m| m.len().to_string() != size).unwrap_or(true) { return false }
        n += 1;
    }
    n > 0
}
fn image_of(home: &Path, id: &str) -> Option<(String, PathBuf)> {
    let t = fs::read_to_string(home.join("by-state").join(id)).ok()?;
    let (kind, gen) = t.trim_end().split_once(' ')?;
    Some((kind.to_string(), PathBuf::from(gen))).filter(|x| whole(&x.1))
}
fn note_image(home: &Path, id: &str, kind: &str, gen: &Path) {
    let d = home.join("by-state");
    let _ = mkdirs(&d).and_then(|_| write_atomic(&d.join(id), format!("{} {}\n", kind, gen.display()).as_bytes()));
}
fn all_images(home: &Path) -> Vec<PathBuf> {
    let list = |d: &Path| -> Vec<PathBuf> { fs::read_dir(d).into_iter().flatten().flatten().map(|e| e.path()).collect() };
    list(&home.join("images")).iter().flat_map(|k| list(k)).filter(|g| g.file_name().map(|n| n.as_bytes().starts_with(b"gen-") && !n.as_bytes().ends_with(b".dead")).unwrap_or(false) && g.join("meta").is_file()).collect()
}
/// Notes a failure of the state's image; true if there may be another one.
fn another_image(home: &Path, id: &str, failed: bool) -> bool {
    let f = home.join("failed").join(id);
    let mut n: u32 = fs::read_to_string(&f).ok().and_then(|t| t.trim().parse().ok()).unwrap_or(0);
    if failed { n += 1; let _ = mkdirs(&home.join("failed")).and_then(|_| write_atomic(&f, n.to_string().as_bytes())); }
    n < 2
}
fn in_use(gen: &Path) -> bool { fs::read_dir(gen.join("users")).into_iter().flatten().flatten().any(|u| u.file_name().to_str().and_then(|n| n.parse().ok()).map(alive).unwrap_or(false)) }
fn used_by(home: &Path, pid: i32) -> Option<PathBuf> { all_images(home).into_iter().find(|g| g.join("users").join(pid.to_string()).exists()) }
fn touch_used(gen: &Path) { let _ = fs::write(gen.join("used"), b""); }
fn disk(d: &Path) -> u64 { files_under(d).iter().map(|(_, f)| fs::metadata(f).map(|m| m.blocks() * 512).unwrap_or(0)).sum() }
/// Drops the least recently used images above the limit; never one in use, one that is pinned, or $spare.
fn limit_disk(env: &Env, home: &Path, spare: &Path) {
    let limit = secs(env, "FASTLEIN_DISK_MB", secs(env, "FASTLEIN_DISK_GB", 20) * 1000) * 1_000_000;
    let pinned: Vec<PathBuf> = fs::read_dir(home.join("pins")).into_iter().flatten().flatten().filter_map(|e| fs::read_to_string(e.path()).ok()).map(|t| PathBuf::from(t.trim_end())).collect();
    let when = |g: &Path| if g.join("failed").exists() { None } else { ["used", "meta"].iter().filter_map(|n| fs::metadata(g.join(n)).ok()?.modified().ok()).max() }; // one set aside goes first
    let mut all: Vec<(Option<SystemTime>, PathBuf, u64)> = all_images(home).into_iter().map(|g| (when(&g), disk(&g), g)).map(|(t, s, g)| (t, g, s)).collect();
    all.sort();
    let mut total: u64 = all.iter().map(|x| x.2).sum();
    for (_, g, size) in &all {
        if total <= limit { break }
        if g == spare || pinned.contains(g) || in_use(g) { continue }
        // renamed first, so that no start can choose it; a start that registered just before gets it back
        let dead = g.with_file_name(format!("{}.dead", g.file_name().unwrap_or_default().to_string_lossy()));
        if fs::rename(g, &dead).is_err() { continue }
        if in_use(&dead) { let _ = fs::rename(&dead, g); continue }
        let _ = fs::remove_dir_all(&dead);
        total -= size;
        say(&format!("disk limit: dropped {} ({} MB)", g.display(), size / 1_000_000));
    }
    if total > limit { say(&format!("disk limit: {} MB in use although the limit is {} MB; the rest is in use, pinned or new", total / 1_000_000, limit / 1_000_000)) }
    for e in fs::read_dir(home.join("by-state")).into_iter().flatten().flatten() {
        if fs::read_to_string(e.path()).ok().and_then(|t| t.trim_end().split_once(' ').map(|x| !Path::new(x.1).join("meta").is_file())).unwrap_or(true) { let _ = fs::remove_file(e.path()); }
    }
}
/// Waits for this request's turn and builds. "changed" is asked every other second and ends it.
fn build_state(env: &Env, tool: &Path, home: &Path, p: &Plan, plan: &Path, root: &Path, force: bool, changed: &mut dyn FnMut() -> bool) -> (Built, Option<PathBuf>) {
    let before = look(p, root); // before the ID: a change from here on means that the image is not noted under it
    let id = state_id(env, tool, p, root);
    let have = |id: &str| image_of(home, id).filter(|x| !force || x.0 == "built");
    if let Some((_, g)) = have(&id) { return (Built::Yes, Some(g)) }
    if !another_image(home, &id, false) { say(&format!("no image of {}: two of the same content died while starting (fastlein :on allows new ones)", root.display())); return (Built::No, None) }
    let (queue, me, since) = (home.join("queue"), std::process::id(), millis());
    let mine = queue.join(me.to_string());
    let Ok(lock) = mkdirs(&queue).and_then(|_| fs::OpenOptions::new().create(true).write(true).mode(0o600).open(home.join(".build.lock"))) else { return (Built::No, None) };
    let _ = write_atomic(&mine, format!("{} {}\n", since, root.display()).as_bytes());
    let done = |r: Built, g: Option<PathBuf>| { let _ = fs::remove_file(&mine); (r, g) };
    loop {
        let newer = fs::read_dir(&queue).into_iter().flatten().flatten().any(|e| {
            let Some(pid) = e.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { return false };
            if pid == me { return false }
            if !alive(pid as i32) { let _ = fs::remove_file(e.path()); return false }
            fs::read_to_string(e.path()).ok().and_then(|t| t.split(' ').next()?.parse::<u128>().ok()).map(|t| (t, pid) > (since, me)).unwrap_or(false)
        });
        if !newer && lock.try_lock().is_ok() { break }
        nap(2000);
        if changed() { return done(Built::Changed, None) }
    }
    if let Some((_, g)) = have(&id) { return done(Built::Yes, Some(g)) }
    let (now, log) = (home.join("now"), home.join("build.log"));
    let _ = fs::rename(&log, home.join("build.log.old"));
    let Ok(out) = fs::File::create(&log) else { return done(Built::No, None) };
    let Ok(err) = out.try_clone() else { return done(Built::No, None) };
    say(&format!("building an image of {}", root.display()));
    let started = std::time::Instant::now();
    let child = Command::new(tool).arg("build").arg(plan).arg(home).env_clear().envs(plan_env(env, p)).env("CLJ_IMAGE_JOBS", "1").env("CLJ_IMAGE_KEEP", "100000")
        .current_dir(&p.cwd).stdin(std::process::Stdio::null()).stdout(out).stderr(err).process_group(0).spawn();
    let Ok(mut child) = child else { return done(Built::No, None) };
    let _ = write_atomic(&now, format!("{} {} {}\n", child.id(), me, root.display()).as_bytes());
    let status = loop {
        nap(if started.elapsed().as_secs() < 2 { 200 } else { 2000 });
        if let Ok(Some(s)) = child.try_wait() { break Some(s) }
        if changed() {
            let group = -(child.id() as i32);
            unsafe { kill(group, 15); }
            for _ in 0..50 { nap(200); if !matches!(child.try_wait(), Ok(None)) { break } }
            unsafe { kill(group, 9); }
            let _ = child.wait();
            break None
        }
    };
    let _ = fs::remove_file(&now);
    let Some(status) = status else { say("the files changed; build given up"); return done(Built::Changed, None) };
    let gen = fs::read_to_string(&log).ok().and_then(|t| t.lines().rev().find_map(|l| l.strip_prefix("clj-image: image published: ").map(PathBuf::from)));
    let (true, Some(gen)) = (status.success(), gen) else { say(&format!("the build failed, see {}", log.display())); return done(Built::No, None) };
    say(&format!("image of {} ready after {} s", root.display(), started.elapsed().as_secs()));
    if look(p, root) != before { return done(Built::Changed, None) }
    note_image(home, &id, "built", &gen);
    limit_disk(env, home, &gen);
    done(Built::Yes, Some(gen))
}
// ---------- starts that did not come up ----------
// starts/ROOT remembers, for each worktree, the last start until its REPL listens. (The JVM notes that itself, in ROOT.PID.up; for plain Clojure
// the port file has to do.) A start that finds the last one dead before that knows that it failed, whoever watched. The same files then
// go down a ladder: image; source with the image tool's compiler; plain Clojure. If they come up from source, the image was at fault: it is set
// aside for all worktrees and built anew, twice at most for the same content. If plain Clojure dies too, the project is at fault and the image
// stays in use. With other files the image is tried once more; after a second failure this worktree avoids it. A JVM that was stopped
// while it started counts as failed.
const MODES: [&str; 3] = ["image", "tool", "plain"];
#[derive(Default)]
struct Starts { file: PathBuf, last: Option<Last>, suspect: Option<Suspect>, avoid: Vec<String>, blocked: Option<(Look, usize)> }
struct Last { at: u128, pid: i32, mode: usize, look: Option<Look>, gen: Option<PathBuf> }
struct Suspect { count: u32, gen: Option<PathBuf>, look: Option<Look>, mode: usize } // mode: how the same files load next
fn up_note(home: &Path, root: &Path, pid: i32) -> PathBuf { home.join("starts").join(format!("{}.{}.up", fnv(root.as_os_str().as_bytes()), pid)) }
impl Starts {
    fn read(home: &Path, root: &Path) -> Starts {
        let file = home.join("starts").join(fnv(root.as_os_str().as_bytes()));
        let mut s = Starts { file, ..Starts::default() };
        for f in parse_recs(&fs::read(&s.file).unwrap_or_default()) {
            let t = |i: usize| f.get(i).map(|x| String::from_utf8_lossy(x).into_owned()).unwrap_or_default();
            let path = |i: usize| Some(PathBuf::from(os(f.get(i).map(|x| x.as_slice()).unwrap_or(b"")))).filter(|p| !p.as_os_str().is_empty());
            let look = |i: usize| Some(Look { code: t(i), other: t(i + 1) }).filter(|l| !l.code.is_empty());
            let mode = |i: usize| MODES.iter().position(|m| *m == t(i)).unwrap_or(2);
            match f[0].as_slice() {
                b"last" => s.last = Some(Last { pid: t(1).parse().unwrap_or(0), mode: mode(2), gen: path(3), look: look(4), at: t(6).parse().unwrap_or(0) }),
                b"suspect" => s.suspect = Some(Suspect { count: t(1).parse().unwrap_or(1), gen: path(2), look: look(3), mode: mode(5) }),
                b"avoid" => s.avoid.push(t(1)),
                b"blocked" => s.blocked = look(1).map(|l| (l, mode(3))),
                _ => {}
            }
        }
        s
    }
    fn write(&self) {
        let mut b = Vec::new();
        let l = |l: &Option<Look>| l.clone().unwrap_or_default();
        let g = |g: &Option<PathBuf>| g.as_ref().map(|g| g.as_os_str().as_bytes().to_vec()).unwrap_or_default();
        if let Some(x) = &self.last { rec(&mut b, &[b"last", x.pid.to_string().as_bytes(), MODES[x.mode].as_bytes(), &g(&x.gen), l(&x.look).code.as_bytes(), l(&x.look).other.as_bytes(), x.at.to_string().as_bytes()]) }
        if let Some(x) = &self.suspect { rec(&mut b, &[b"suspect", x.count.to_string().as_bytes(), &g(&x.gen), l(&x.look).code.as_bytes(), l(&x.look).other.as_bytes(), MODES[x.mode].as_bytes()]) }
        for a in &self.avoid { rec(&mut b, &[b"avoid", a.as_bytes()]) }
        if let Some((x, m)) = &self.blocked { rec(&mut b, &[b"blocked", x.code.as_bytes(), x.other.as_bytes(), MODES[*m].as_bytes()]) }
        let _ = self.file.parent().map(mkdirs);
        let _ = write_atomic(&self.file, &b);
    }
    /// Called by a start before it becomes the JVM: judges the last start, decides how this one loads (index into MODES).
    fn begin(&mut self, home: &Path, p: &Plan, root: &Path) -> usize {
        let now = std::cell::OnceCell::new();
        let same = |l: &Option<Look>| l.as_ref().map(|l| l == now.get_or_init(|| look(p, root))).unwrap_or(true);
        let alike = |s: &Suspect, l: &Option<Look>| s.look.is_none() || s.look == *l;
        if let Some(l) = self.last.take() {
            let note = up_note(home, root, l.pid);
            if note.exists() { // it came up, but was stopped before anyone behind it looked
                let _ = fs::remove_file(note);
                if l.mode == 0 && self.suspect.as_ref().map(|s| s.gen.is_none() || s.gen == l.gen).unwrap_or(false) { self.suspect = None }
            } else if alive(l.pid) && millis() < l.at + 3_600_000 { // another REPL of this worktree is starting; nothing to learn from it yet
                self.last = Some(l)
            } else if l.mode == 0 {
                let gen = l.gen.or_else(|| used_by(home, l.pid));
                let count = self.suspect.take().filter(|s| gen.is_some() && s.gen == gen).map(|s| s.count).unwrap_or(0) + 1;
                self.suspect = Some(Suspect { count, mode: if gen.is_some() { 1 } else { 2 }, gen, look: l.look });
            } else if l.mode == 1 {
                match &mut self.suspect {
                    Some(s) if alike(s, &l.look) => s.mode = 2,
                    s => *s = Some(Suspect { count: 1, gen: None, look: l.look, mode: 2 }),
                }
            } else if self.suspect.as_ref().map(|s| alike(s, &l.look)).unwrap_or(false) {
                say("the last start died with plain Clojure as well, so neither the image nor its compiler is at fault; using images again");
                self.suspect = None;
            }
        }
        let mut mode = 0;
        if let Some((b, m)) = self.blocked.take() {
            if same(&Some(b.clone())) {
                say("two starts of these files died that should not have; loading from source until the files change (fastlein :on tries images again)");
                self.blocked = Some((b, m));
                mode = m;
            }
        }
        if let Some(s) = &self.suspect {
            if same(&s.look) {
                if s.mode > mode {
                    say(if s.mode == 1 { "the last start from an image ended before its REPL was up; the same files now load from source" }
                        else { "the last start ended before its REPL was up; the same files now load with plain Clojure" });
                    mode = s.mode;
                }
            } else if s.count > 1 {
                if let Some(g) = &s.gen {
                    say(&format!("two starts from {} ended before their REPL was up; not using it here any more", g.display()));
                    self.avoid.extend(g.file_name().map(|n| n.to_string_lossy().into_owned()));
                }
                self.suspect = None;
            }
        }
        mode
    }
}
impl Keeper<'_> {
    /// Switched off, uninstalled, or the worktree is gone.
    fn unwanted(&self) -> bool {
        let off = std::env::current_exe().ok().and_then(|e| e.parent().map(|d| d.join("off").exists())).unwrap_or(false);
        off || !self.tool.is_file() || !self.home.is_dir() || !self.root.join("project.clj").is_file()
    }
    fn plan_now(&self) -> R<(Plan, PathBuf)> {
        let inp = inputs(self.env, self.args, self.root, self.cwd)?;
        let path = cache_dir(self.env).join(fnv(self.root.as_os_str().as_bytes())).join(format!("{}.plan", inp.key));
        if let Ok(p) = load_plan(&path, &inp.key) { return Ok((p, path)) }
        from_sibling(self.env, &inp, self.root, &path)?;
        load_plan(&path, &inp.key).map(|p| (p, path))
    }
    fn run(&self, first: Plan, report: Option<PathBuf>) {
        let mut plan = first;
        let mut seen = look(&plan, self.root);
        lower_priority();
        let dir = self.home.join("keepers");
        let me = std::process::id().to_string();
        let mine = dir.join(fnv(self.root.as_os_str().as_bytes()));
        let _ = mkdirs(&dir).and_then(|_| write_atomic(&mine, me.as_bytes()));
        let replaced = || fs::read_to_string(&mine).ok().map(|t| t != me && t.parse().map(alive).unwrap_or(false)).unwrap_or(false);
        // Not in the start's way: until the REPL listens, or the JVM is gone. No report counts as "not exact".
        let mut from_source = None;
        let (begun, wall) = (std::time::Instant::now(), SystemTime::now() - std::time::Duration::from_secs(2));
        let mut reported = None;
        let mine_is_last = |s: &Starts| s.last.as_ref().map(|l| l.pid == self.jvm).unwrap_or(false);
        let mut noted = false;
        let note = up_note(&self.home, self.root, self.jvm);
        let mut used = None;
        let up = loop {
            if from_source.is_none() {
                from_source = report.as_ref().and_then(|r| fs::read_to_string(r).ok()).filter(|t| t.ends_with('\n')).and_then(|t| t.split(' ').next()?.parse::<u32>().ok());
                if from_source.is_some() { reported = Some(std::time::Instant::now()); }
            }
            if used.is_none() && self.mode == 0 { used = used_by(&self.home, self.jvm); }
            if !noted && (used.is_some() || begun.elapsed().as_secs() >= 1 || !alive(self.jvm)) {
                noted = true;
                let mut s = Starts::read(&self.home, self.root);
                if mine_is_last(&s) { if let Some(l) = &mut s.last { l.look = Some(seen.clone()); l.gen = used.clone(); } s.write(); }
            }
            if note.exists() { break true }
            if fs::metadata(self.cwd.join(".nrepl-port")).or_else(|_| fs::metadata(self.root.join(".nrepl-port"))).and_then(|m| m.modified()).map(|t| t >= wall).unwrap_or(false) { break true }
            if !alive(self.jvm) { break false }
            // a REPL that writes no port file
            if reported.map(|t| t.elapsed().as_secs() > 20).unwrap_or(false) || begun.elapsed().as_secs() > 1800 { break true }
            if used.is_none() && begun.elapsed().as_secs() > 300 { break true }
            nap(if reported.is_some() { 40 } else { 200 }); // a REPL may be used and stopped within a second; that is no failed start
        };
        if let Some(g) = &used { touch_used(g) }
        let mut starts = Starts::read(&self.home, self.root);
        if mine_is_last(&starts) && up {
            starts.last = None;
            if let Some(s) = starts.suspect.take() {
                let same = s.look.as_ref().map(|l| *l == seen).unwrap_or(true);
                if (self.mode == 0 && (s.gen.is_none() || s.gen == used)) || s.look.is_none() { } // cleared; or nobody knows which files died: that proves nothing against the image
                else if self.mode == 0 || !same { starts.suspect = Some(s) }
                else {
                    // the same files come up in another way
                    let id = state_id(self.env, self.tool, &plan, self.root);
                    if let (1, Some(g)) = (s.mode, &s.gen) {
                        let _ = fs::write(g.join("failed"), b"");
                        let again = another_image(&self.home, &id, true);
                        say(&format!("{} is not used any more: a start from it ended before its REPL was up, the same files came up from source; {}", g.display(), if again { "building another one" } else { "the second one of these files, so no other is built" }));
                        if !again { starts.blocked = Some((seen.clone(), 1)); }
                    } else if !another_image(&self.home, &format!("{}.tool", id), true) {
                        say("twice a start of these files from source ended before its REPL was up, but plain Clojure works: using that until they change");
                        starts.blocked = Some((seen.clone(), 2));
                        let _ = another_image(&self.home, &id, true); let _ = another_image(&self.home, &id, true); // no images either
                    }
                }
            }
            starts.write();
            let _ = fs::remove_file(&note);
        }
        let mut handled = Look::default(); // the state that has an image, or that cannot get one
        let mut force = true;
        if let (Some(0), Some(g)) = (from_source, &used) {
            if whole(g) && look(&plan, self.root) == seen {
                let id = state_id(self.env, self.tool, &plan, self.root);
                if look(&plan, self.root) == seen { // an edit while the files were read would give the image a wrong name
                    if image_of(&self.home, &id).is_none() { note_image(&self.home, &id, "seen", g) }
                    handled = seen.clone();
                }
            }
        }
        let mut now = handled != seen;
        let mut since = std::time::Instant::now();  // of the last change
        let mut code_since = since;
        let mut gone: Option<std::time::Instant> = None;
        let idle = (self.quiet / 6).clamp(1, 10) * 1000;
        loop {
            if self.unwanted() { break }
            if let Some(r) = &report { let _ = fs::remove_file(r); }
            if gone.is_none() && !alive(self.jvm) { gone = Some(std::time::Instant::now()); now = true; if let Some(g) = &used { touch_used(g) } }
            let l = look(&plan, self.root);
            if l != seen {
                since = std::time::Instant::now();
                if l.code != seen.code { code_since = since; }
                seen = l.clone(); force = false;
            }
            if l == handled || gone.is_some() && replaced() { if gone.is_some() { break } }
            else if now || since.elapsed().as_secs() >= self.quiet || code_since.elapsed().as_secs() >= self.quiet * 10 {
                now = false;
                match self.plan_now() {
                    Err(e) => { say(&format!("no image of {}: {}", self.root.display(), e)); handled = l }
                    Ok((p, path)) => {
                        // files that a program writes all the time do not cancel a build when only they change
                        let noisy = since.elapsed().as_secs() < self.quiet && gone.is_none();
                        let (r, _) = build_state(self.env, self.tool, &self.home, &p, &path, self.root, force, &mut || { let n = look(&p, self.root); n.code != l.code || !noisy && n != l || self.unwanted() });
                        force = false; plan = p;
                        match r { Built::Changed => since = std::time::Instant::now(), _ => handled = l }
                    }
                }
                continue
            }
            if gone.map(|g| g.elapsed().as_secs() > 3600).unwrap_or(false) { break }
            nap(idle);
        }
        let _ = report.map(fs::remove_file);
        if !replaced() { let _ = fs::remove_file(&mine); }
    }
}
/// Starts the keeper behind the REPL whose process this one becomes. Returns the file in which the JVM reports how many load units
/// it took from source.
fn start_keeper(env: &Env, tool: &Path, plan: Plan, root: &Path, cwd: &Path, args: &[OsString], mode: usize) -> Option<PathBuf> {
    if !may_build(env) { return None }
    let home = image_home(env);
    mkdirs(&home).ok()?;
    let logf = home.join("keeper.log");
    if fs::metadata(&logf).map(|m| m.len() > 1_000_000).unwrap_or(false) { let _ = fs::rename(&logf, home.join("keeper.log.old")); }
    let log = fs::OpenOptions::new().create(true).append(true).mode(0o600).open(logf).ok()?;
    let report = home.join(format!("report-{}", unique()));
    if mode < 2 && report.to_str().map(|r| r.contains(char::is_whitespace)).unwrap_or(true) { return None } // it travels in a list split at blanks
    let report = Some(report).filter(|_| mode < 2);
    let k = Keeper { env, tool, home, root, cwd, args, quiet: secs(env, "FASTLEIN_QUIET", 60).max(1), jvm: std::process::id() as i32, mode };
    let r = report.clone();
    background(Some(log), || k.run(plan, r));
    report
}
/// leinlaunch __build PLAN PIN: the image of a plan's state, now; prints its folder. The disk limit spares it until PIN names another.
fn build_command(env: &Env, args: &[OsString]) -> ! {
    let run = || -> R<PathBuf> {
        let (Some(path), Some(pin)) = (args.first().map(PathBuf::from), args.get(1)) else { return Err("usage: leinlaunch __build PLAN PIN".into()) };
        let recs = read_plan(&path)?;
        let one = |k: &[u8]| recs.iter().find(|r| r[0] == k && r.len() > 1).map(|r| os(&r[1])).ok_or("damaged plan");
        let p = load_plan(&path, &one(b"key")?.to_string_lossy())?;
        let (tool, home) = (image_tool(env).ok_or("no image tool")?, image_home(env));
        mkdirs(&home).map_err(|e| e.to_string())?;
        let (_, gen) = build_state(env, &tool, &home, &p, &path, Path::new(&one(b"root")?), false, &mut || false);
        let gen = gen.ok_or("no image was built")?;
        let _ = mkdirs(&home.join("pins")).and_then(|_| write_atomic(&home.join("pins").join(pin), format!("{}\n", gen.display()).as_bytes()));
        Ok(gen)
    };
    match run() { Ok(g) => { println!("{}", g.display()); exit(0) } Err(e) => { say(&e); exit(1) } }
}

// lein's javac subprocess: its form says (.mkdirs (clojure.java.io/file "COMPILE-PATH"))
fn fresh_javac_dir(args: &[OsString]) -> Option<PathBuf> {
    let i = args.windows(3).position(|w| w[0] == "clojure.main" && w[1] == "-i")? + 2;
    let form = String::from_utf8_lossy(&fs::read(&args[i]).ok()?).into_owned();
    if !form.contains("getSystemJavaCompiler") { return None }
    let rest = &form[form.find("(clojure.java.io/file \"")? + "(clojure.java.io/file \"".len()..];
    let dir = &rest[..rest.find('"')?];
    if dir.contains('\\') { return None }
    let dir = std::env::current_dir().ok()?.join(dir);
    if outputs(&dir).is_empty() { Some(dir) } else { None }
}

fn shim(state_file: OsString) -> ! {
    let mut child: Env = std::env::vars_os().collect();
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let data = fs::read(&state_file).unwrap_or_default();
    let state = parse_recs(&data);
    let mut orig = Env::new();
    for r in &state { if r[0] == b"env" && r.len() == 3 { orig.insert(os(&r[1]), os(&r[2])); } }
    // give the child exactly what plain lein would have given it
    child.remove(OsStr::new("LEINLAUNCH_STATE"));
    child.remove(OsStr::new("LEINLAUNCH_DEPTH"));
    let wrapper_java = state.iter().find(|r| r[0] == b"wrapper-java" && r.len() == 2).map(|r| os(&r[1]));
    match wrapper_java.as_ref().or(orig.get(OsStr::new("JAVA_CMD"))) { Some(v) => { child.insert("JAVA_CMD".into(), v.clone()); } None => { child.remove(OsStr::new("JAVA_CMD")); } }
    let java = wrapper_java.as_deref().or_else(|| get(&orig, "JAVA_CMD")).unwrap_or(OsStr::new("java")).to_owned();
    let ljc = get(&orig, "LEIN_JAVA_CMD").unwrap_or(&java).to_owned();
    child.insert("LEIN_JAVA_CMD".into(), ljc);
    if !orig.is_empty() && is_server(&args) { // other calls are javac etc.
        if let Err(e) = capture(&state, &child, &orig, &args) { say(&format!("not cached: {}", e)) }
        let _ = fs::remove_file(&state_file);
    } else if !data.is_empty() {
        if let Some(d) = fresh_javac_dir(&args) {
            let mut r = Vec::new();
            rec(&mut r, &[b"javac-fresh", d.as_os_str().as_bytes()]);
            let _ = fs::OpenOptions::new().append(true).open(&state_file).and_then(|mut f| f.write_all(&r));
        }
    }
    let err = Command::new(&java).args(&args).env_clear().envs(&child).exec();
    say(&format!("cannot exec {}: {}", java.to_string_lossy(), err));
    exit(127)
}

fn plain_lein(env: &Env, args: &[OsString]) -> ! {
    let cwd = std::env::current_dir().unwrap_or_else(|_| ".".into());
    let Some(lein) = real_lein(env, &cwd) else { say("cannot find the real lein on PATH (or in ~/.config/leinlaunch/real-lein)"); exit(127) };
    let depth: u32 = get(env, "LEINLAUNCH_DEPTH").and_then(|d| d.to_str()).and_then(|d| d.parse().ok()).unwrap_or(0);
    if depth > 8 { say("lein keeps calling back into leinlaunch; set ~/.config/leinlaunch/real-lein"); exit(127) }
    let err = Command::new(lein).args(args).env("LEINLAUNCH_DEPTH", (depth + 1).to_string()).exec();
    say(&format!("cannot exec lein: {}", err));
    exit(127)
}

// ---------- "lein repl" without a terminal ----------
#[repr(C)]
struct PollFd { fd: i32, events: i16, revents: i16 }
#[cfg(target_os = "macos")] type NFds = u32;
#[cfg(not(target_os = "macos"))] type NFds = std::ffi::c_ulong;
extern "C" { fn poll(fds: *mut PollFd, n: NFds, timeout_ms: i32) -> i32; fn dup2(old: i32, new: i32) -> i32; }
fn stdin_ready(ms: i32) -> bool {
    let mut p = PollFd { fd: 0, events: 1 /* POLLIN */, revents: 0 };
    unsafe { poll(&mut p, 1, ms) != 0 }
}
// A pipe or socket on which, so far, nothing has arrived and nobody has hung up.
// Terminals, files, /dev/null, data and EOF all answer no, and go to real lein untouched.
fn silent_pipe(env: &Env) -> bool {
    use std::os::fd::AsFd;
    use std::os::unix::fs::FileTypeExt;
    let Ok(fd) = std::io::stdin().as_fd().try_clone_to_owned() else { return false };
    let Ok(m) = fs::File::from(fd).metadata() else { return false };
    let t = m.file_type();
    if !(t.is_fifo() || t.is_socket()) { return false }
    let ms = get(env, "LEINLAUNCH_PIPE_WAIT_MS").and_then(|v| v.to_str()).and_then(|v| v.parse().ok()).unwrap_or(100);
    !stdin_ready(ms)
}
// Keep reading the pipe so that input which turns up late is reported instead of vanishing.
fn detach_stdin() -> R<()> {
    let me = std::process::id();
    match unsafe { fork() } {
        -1 => return Err(std::io::Error::last_os_error().to_string()),
        0 => {
            if let Ok(null) = fs::OpenOptions::new().write(true).open("/dev/null") { use std::os::fd::AsRawFd; unsafe { dup2(null.as_raw_fd(), 1); } }
            stdin_watch(me)
        }
        _ => {}
    }
    let null = fs::File::open("/dev/null").map_err(|e| e.to_string())?;
    use std::os::fd::AsRawFd;
    if unsafe { dup2(null.as_raw_fd(), 0) } != 0 { return Err("cannot redirect stdin".into()) }
    Ok(())
}
fn stdin_watch(repl_pid: u32) -> ! {
    while std::os::unix::process::parent_id() == repl_pid {
        if !stdin_ready(500) { continue }
        let mut b = [0u8; 256];
        if let Ok(n) = std::io::Read::read(&mut std::io::stdin(), &mut b) {
            if n > 0 { say("WARNING: input arrived on stdin after the REPL was started as a server only; it is NOT being evaluated. Send it over nREPL, or set LEINLAUNCH_PIPE_WAIT_MS higher.") }
        }
        break
    }
    exit(0)
}

// A port file left by a killed REPL would send an editor to a dead port. lein only overwrites it
// once its own server is up, so remove it now, but only if nothing accepts connections there.
fn remove_stale_port(env: &Env, args: &[OsString], root: &Path) {
    use std::net::{TcpStream, ToSocketAddrs};
    let f = root.join(".nrepl-port");
    let Ok(text) = fs::read_to_string(&f) else { return };
    let dead = match text.trim().parse::<u16>() {
        Err(_) => fs::metadata(&f).and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).map(|d| d.as_secs() > 5).unwrap_or(false),
        Ok(port) => {
            let mut hosts: Vec<String> = vec!["127.0.0.1".into(), "::1".into()];
            if let Some(h) = get(env, "LEIN_REPL_HOST") { hosts.push(h.to_string_lossy().into_owned()) }
            if let Some(i) = args.iter().position(|a| a == ":host") { if let Some(h) = args.get(i + 1) { hosts.push(h.to_string_lossy().into_owned()) } }
            for c in ["project.clj", "profiles.clj", ".nrepl.edn"] {
                let t = fs::read_to_string(root.join(c)).unwrap_or_default();
                for key in [":host \"", ":bind \""] { for part in t.split(key).skip(1) { if let Some(h) = part.split('"').next() { hosts.push(h.into()) } } }
            }
            hosts.iter().all(|h| (h.as_str(), port).to_socket_addrs().map(|mut a| a.all(|a|
                match TcpStream::connect_timeout(&a, std::time::Duration::from_millis(500)) {
                    // refused, or no such address family here: nobody is listening. A timeout proves nothing.
                    Err(e) => e.kind() != std::io::ErrorKind::TimedOut,
                    Ok(_) => false,
                })).unwrap_or(true))
        }
    };
    if dead && fs::read_to_string(&f).map(|t| t == text).unwrap_or(false) { let _ = fs::remove_file(&f); }
}

// (index of the task, arguments from "repl" on) if this invocation starts a REPL server
fn repl_start(args: &[OsString]) -> Option<usize> {
    let at = if args.first().map(|a| a == "with-profile").unwrap_or(false) { 2 } else { 0 };
    if args.get(at).map(|a| a != "repl").unwrap_or(true) { return None }
    match args.get(at + 1) { None => Some(at), Some(s) if s == ":start" || s == ":headless" => Some(at), _ => None }
}

fn main() {
    let env: Env = std::env::vars_os().collect();
    if std::env::args_os().next().map(|a| Path::new(&a).file_name() == Some(OsStr::new("java-shim"))).unwrap_or(false) {
        shim(env.get(OsStr::new("LEINLAUNCH_STATE")).cloned().unwrap_or_default())
    }
    let mut args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let invoked = std::env::args_os().next().unwrap_or_default();
    let as_lein = Path::new(&invoked).file_name() == Some(OsStr::new("lein"));
    let ours = !as_lein; // installed as "lein", every word belongs to lein
    if ours && args.first().map(|a| a == "__build").unwrap_or(false) { build_command(&env, &args[1..]) }
    let plan_only = ours && args.first().map(|a| a == "plan").unwrap_or(false);
    if plan_only { args.remove(0); }
    // every task but starting a REPL goes to lein untouched and unmentioned
    let Some(at) = repl_start(&args) else {
        if plan_only { say("only 'repl' starts have plans"); exit(3) }
        plain_lein(&env, &args)
    };
    if !plan_only {
        if let Some(root) = std::env::current_dir().and_then(fs::canonicalize).ok().and_then(|c| find_root(&c)) {
            if !args.iter().any(|a| a == ":socket") { remove_stale_port(&env, &args, &root) }
        }
    }
    if args.get(at + 1).map(|a| a != ":headless").unwrap_or(true) {
        // "lein repl": with anything to read, lein's own client is wanted; with a silent pipe only the server is
        if !plan_only {
            if !silent_pipe(&env) { plain_lein(&env, &args) }
            if let Err(e) = detach_stdin() { say(&format!("using plain lein: {}", e)); plain_lein(&env, &args) }
            say("stdin is a silent pipe: starting the nREPL server only, as 'repl :headless'");
        }
        if args.len() > at + 1 { args[at + 1] = ":headless".into() } else { args.push(":headless".into()) }
    }
    let fall = |why: &str| -> ! {
        say(&format!("using plain lein: {}", why));
        if plan_only { exit(3) }
        plain_lein(&env, &args)
    };
    if !lein_args_ok(&args) { fall("unsupported repl arguments; only repl :headless with :host, :port or :socket is cached") }
    if !plan_only { stop_javac(&env) }
    let cwd = match std::env::current_dir().and_then(fs::canonicalize) { Ok(c) => c, Err(_) => fall("no working directory") };
    let root = match find_root(&cwd) { Some(r) => r, None => fall("no project.clj; run it inside a project") };
    let inp = match inputs(&env, &args, &root, &cwd) { Ok(i) => i, Err(e) => fall(&e) };
    let dir = cache_dir(&env).join(fnv(root.as_os_str().as_bytes()));
    let path = dir.join(format!("{}.plan", inp.key));
    let mut loaded = load_plan(&path, &inp.key);
    let mut why_not_sibling = String::new();
    if loaded.is_err() {
        match from_sibling(&env, &inp, &root, &path) {
            Ok(from) => { say(&format!("reusing the plan of {}", from.display())); loaded = load_plan(&path, &inp.key) }
            Err(e) => why_not_sibling = e,
        }
    }
    let why = match loaded {
        Ok(p) => {
            if plan_only { println!("{}", path.display()); exit(0) }
            start_javac(&env, &inp, &args, &root, &cwd, &path);
            fall(&exec_plan(&env, p, &path, &root, &cwd, &args))
        }
        Err(e) => if why_not_sibling.is_empty() || why_not_sibling == "no sibling plan" { e } else { format!("{}; sibling not reused: {}", e, why_not_sibling) },
    };
    if plan_only { say(&format!("miss: {}", why)); exit(3) }
    say(&format!("miss ({}): running lein and recording its launch", why));
    // prepare capture
    let cache = cache_dir(&env);
    let shim_path = cache.join("java-shim");
    let exe = match std::env::current_exe() { Ok(e) => e, Err(_) => fall("cannot find own executable") };
    let state = cache.join(format!("state-{}", unique()));
    let mut s = Vec::new();
    rec(&mut s, &[b"root", root.as_os_str().as_bytes()]);
    rec(&mut s, &[b"cwd", cwd.as_os_str().as_bytes()]);
    rec(&mut s, &[b"dir", dir.as_os_str().as_bytes()]);
    rec(&mut s, &[b"key", inp.key.as_bytes()]);
    for a in &args { rec(&mut s, &[b"arg", a.as_bytes()]) }
    if let Some(j) = &inp.wrapper_java { rec(&mut s, &[b"wrapper-java", j.as_bytes()]) }
    for (k, v) in &env { rec(&mut s, &[b"env", k.as_bytes(), v.as_bytes()]) }
    // state files left by runs that never reached the REPL JVM
    if let Ok(rd) = fs::read_dir(&cache) {
        for e in rd.flatten() {
            let old = e.file_name().to_string_lossy().starts_with("state-") && e.metadata().ok().and_then(|m| m.modified().ok()).and_then(|t| t.elapsed().ok()).map(|d| d.as_secs() > 86400).unwrap_or(false);
            if old { let _ = fs::remove_file(e.path()); }
        }
    }
    let prepared = mkdirs(&cache).and_then(|_| {
        if fs::read_link(&shim_path).map(|t| t != exe).unwrap_or(true) {
            let tmp = cache.join(format!("shim-tmp-{}", unique()));
            std::os::unix::fs::symlink(&exe, &tmp)?;
            fs::rename(&tmp, &shim_path)?;
        }
        write_new(&state, &s)
    });
    if let Err(e) = prepared { fall(&format!("cannot prepare cache: {}; make LEINLAUNCH_CACHE (default ~/.cache/leinlaunch) writable", e)) }
    let Some(lein) = real_lein(&env, &cwd) else { fall("cannot find the real lein") };
    let ljc = get(&env, "LEIN_JAVA_CMD").or(inp.wrapper_java.as_deref()).or_else(|| get(&env, "JAVA_CMD")).unwrap_or(OsStr::new("java"));
    let err = Command::new(lein).args(&args).env("LEIN_JAVA_CMD", ljc).env("JAVA_CMD", &shim_path).env("LEINLAUNCH_STATE", &state).exec();
    say(&format!("cannot exec lein: {}", err));
    exit(127)
}
