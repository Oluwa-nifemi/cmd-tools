//! cljfmt.config and the option merging at the top of cljfmt.core/reformat-form.
use crate::edn::{self, Dialect, Value};
use crate::jregex::Regex;
use crate::options::*;

/// One line describing why the configuration cannot be used (exit code 3).
#[derive(Debug)]
pub struct ConfigError(pub String);

const DEFAULT_FILE_PATTERN: &str = r"\.(?:clj[csx]?|bb)$";

const INDENTS: [&str; 3] = [
    include_str!("../resources/cljfmt/indents/clojure.clj"),
    include_str!("../resources/cljfmt/indents/compojure.clj"),
    include_str!("../resources/cljfmt/indents/fuzzy.clj"),
];
const ALIGNED: &str = include_str!("../resources/cljfmt/aligned_forms/clojure.clj");
const BLANK_LINE: &str = include_str!("../resources/cljfmt/blank_line_forms/clojure.clj");

/// Every key that stock reads from the merged option map.
const KNOWN_KEYS: &[&str] = &[
    "alias-map", "align-binding-columns?", "align-form-columns?", "align-map-columns?",
    "align-single-column-lines?", "aligned-forms", "ansi?", "blank-line-forms",
    "blank-lines-separate-alignment?", "config", "extra-aligned-forms", "extra-blank-line-forms",
    "extra-indents", "file-pattern", "function-arguments-indentation", "help",
    "indent-line-comments?", "indentation?", "indents", "insert-missing-whitespace?",
    "legacy/merge-indents?", "max-column-alignment-gap", "normalize-newlines-at-file-end?",
    "parallel?", "paths", "project-root", "quiet?", "read-clj-config-files?", "refer-map",
    "remove-blank-lines-in-forms?", "remove-consecutive-blank-lines?",
    "remove-multiple-non-indenting-spaces?", "remove-surrounding-whitespace?",
    "remove-trailing-whitespace?", "sort-ns-references?", "split-keypairs-over-multiple-lines?",
    "verbose?", "version",
];

/// default-config, without the three tables of forms
fn default_value(key: &str) -> Value {
    let s = |x: &str| Value::Str(x.to_string());
    match key {
        "indentation?" | "insert-missing-whitespace?" | "remove-consecutive-blank-lines?"
        | "remove-surrounding-whitespace?" | "remove-trailing-whitespace?" | "ansi?" => Value::Bool(true),
        "align-binding-columns?" | "align-map-columns?" | "align-single-column-lines?"
        | "blank-lines-separate-alignment?" | "indent-line-comments?" | "normalize-newlines-at-file-end?"
        | "remove-multiple-non-indenting-spaces?" | "sort-ns-references?"
        | "split-keypairs-over-multiple-lines?" | "parallel?" => Value::Bool(false),
        "function-arguments-indentation" => Value::Keyword { ns: None, name: "community".into() },
        "project-root" => s("."),
        "paths" => Value::Vector(vec![s("src"), s("test"), s("project.clj")]),
        "file-pattern" => Value::Regex(Regex::new(DEFAULT_FILE_PATTERN).expect("default file pattern")),
        _ => Value::Nil,
    }
}

/// The config file's map plus what the command line overrides.
#[derive(Default)]
pub struct Config {
    entries: Vec<(String, Value)>,
    /// where the entries came from, for messages
    source: String,
    unsupported: Option<String>,
    /// --max-column-alignment-gap was given (it takes no argument and sets the value to true)
    pub gap_flag: bool,
}

impl Config {
    fn user(&self, key: &str) -> Option<&Value> {
        self.entries.iter().find(|e| e.0 == key).map(|e| &e.1)
    }

    /// The merged value of a key: the file's or the command line's, else the default.
    pub fn get(&self, key: &str) -> Value {
        self.user(key).cloned().unwrap_or_else(|| default_value(key))
    }

    /// A command line flag.
    pub fn set(&mut self, key: &str, value: Value) {
        match self.entries.iter_mut().find(|e| e.0 == key) {
            Some(e) => e.1 = value,
            None => self.entries.push((key.to_string(), value)),
        }
    }

    pub fn error(&self, msg: &str) -> ConfigError {
        let msg = msg.replace('\r', "").replace('\n', " ");
        if self.source.is_empty() {
            ConfigError(format!("Invalid configuration: {}", msg))
        } else {
            ConfigError(format!("Invalid config file {}: {}", self.source, msg))
        }
    }
}

// ---------------------------------------------------------------- discovery

/// java.io.File's getAbsoluteFile, as a string
pub fn absolute(path: &str) -> String {
    let p = crate::files::java_path(path);
    if p.starts_with('/') {
        return p;
    }
    let cwd = std::env::current_dir().map(|d| d.to_string_lossy().into_owned()).unwrap_or_else(|_| "/".into());
    if p.is_empty() {
        cwd
    } else if cwd == "/" {
        format!("/{}", p)
    } else {
        format!("{}/{}", cwd, p)
    }
}

fn join(dir: &str, name: &str) -> String {
    if dir.ends_with('/') {
        format!("{}{}", dir, name)
    } else {
        format!("{}/{}", dir, name)
    }
}

/// The first directory at or above 'dir' with a config file. .clj files are never read this way
/// (stock ignores --read-clj-config-files here), only warned about.
pub fn find_config_file(dir: &str) -> Option<String> {
    let mut dir = absolute(dir);
    loop {
        let find = |names: &[&'static str]| {
            names.iter().map(|n| (join(&dir, n), *n)).find(|f| std::path::Path::new(&f.0).exists())
        };
        let found = match find(&[".cljfmt.edn", ".cljfmt.clj", "cljfmt.edn", "cljfmt.clj"]) {
            Some((_, name)) if name.ends_with(".clj") => {
                eprintln!(
                    "Warning: .clj config file '{}' detected but --read-clj-config-files is not set. Ignoring config file.",
                    name
                );
                find(&[".cljfmt.edn", "cljfmt.edn"])
            }
            f => f,
        };
        if let Some((path, _)) = found {
            return Some(path);
        }
        match dir.rfind('/') {
            Some(0) if dir.len() > 1 => dir = "/".into(),
            Some(0) | None => return None,
            Some(i) => dir.truncate(i),
        }
    }
}

// ---------------------------------------------------------------- loading

fn form_part_ok(v: &Value) -> bool {
    match v {
        Value::Symbol { name, .. } => !name.starts_with('\''),
        Value::Regex(_) => true,
        _ => false,
    }
}

/// Read a config file (or search the directory named) and check it as cljfmt's spec does.
pub fn load(path: Option<&str>) -> Result<Config, ConfigError> {
    let mut cfg = Config::default();
    let Some(path) = path else { return Ok(cfg) };
    let mut path = crate::files::java_path(path);
    if std::path::Path::new(&absolute(&path)).is_dir() {
        match find_config_file(&path) {
            Some(p) => path = p,
            None => return Ok(cfg),
        }
    }
    cfg.source = path.clone();
    let bytes = std::fs::read(&path).map_err(|e| {
        let e = e.to_string();
        ConfigError(format!("Cannot read config file {}: {}", path, e.split(" (os error").next().unwrap_or("")))
    })?;
    let dialect = match path.rfind('.').map(|i| &path[i + 1..]) {
        Some("clj") => Dialect::Clj,
        Some("edn") => Dialect::Edn,
        _ => return Err(cfg.error("the file name must end in .edn or .clj")),
    };
    let value = edn::read_first(&String::from_utf8_lossy(&bytes), dialect).map_err(|e| cfg.error(&e))?;
    let pairs = match value {
        Value::Nil => return Ok(cfg),
        Value::Map(m) => m,
        v => return Err(cfg.error(&format!("expected a map, got {}", v.pr_str()))),
    };
    for (k, v) in pairs {
        let key = match &k {
            Value::Keyword { ns: None, name } => name.clone(),
            Value::Keyword { ns: Some(ns), name } => format!("{}/{}", ns, name),
            _ => k.pr_str(),
        };
        if !matches!(k, Value::Keyword { .. }) || !KNOWN_KEYS.contains(&key.as_str()) {
            // Stock ignores all other keys, except two that its own code reads: the function that
            // reports, and the map in which it counts results.
            if matches!(key.as_str(), "report" | "results") && matches!(k, Value::Keyword { .. }) {
                cfg.unsupported.get_or_insert(k.pr_str());
            }
            continue;
        }
        if matches!(
            key.as_str(),
            "indents" | "extra-indents" | "aligned-forms" | "extra-aligned-forms" | "blank-line-forms" | "extra-blank-line-forms"
        ) {
            let Value::Map(m) = &v else {
                return Err(cfg.error(&format!(":{} must be a map, got {}", key, v.pr_str())));
            };
            let vectors = key.ends_with("indents");
            for (form, _) in m {
                let ok = match form {
                    Value::Vector(p) if vectors => p.len() == 2 && p.iter().all(form_part_ok),
                    f => form_part_ok(f),
                };
                if !ok {
                    return Err(cfg.error(&format!("invalid key {} in :{}", form.pr_str(), key)));
                }
            }
        }
        cfg.entries.push((key, v));
    }
    // convert-legacy-keys
    if cfg.user("legacy/merge-indents?").is_some_and(Value::truthy) {
        let indents = cfg.user("indents").cloned().unwrap_or(Value::Map(Vec::new()));
        cfg.set("extra-indents", indents);
        cfg.entries.retain(|e| e.0 != "indents" && e.0 != "legacy/merge-indents?");
    }
    Ok(cfg)
}

// ---------------------------------------------------------------- options

fn entries_of(v: Option<&Value>) -> &[(Value, Value)] {
    match v {
        Some(Value::Map(m)) => m,
        _ => &[],
    }
}

/// (merge base extra), with the entries of 'extra' first unless 'base_first'
fn merge(base: Vec<(Value, Value)>, extra: &[(Value, Value)], base_first: bool) -> Vec<(Value, Value)> {
    let mut base: Vec<(Value, Value)> = base.into_iter().filter(|b| !extra.iter().any(|e| e.0.equals(&b.0))).collect();
    if base_first {
        base.extend_from_slice(extra);
        base
    } else {
        let mut out = extra.to_vec();
        out.append(&mut base);
        out
    }
}

fn resource(texts: &[&str]) -> Vec<(Value, Value)> {
    let mut out = Vec::new();
    for t in texts {
        match edn::read_first(t, Dialect::Clj) {
            Ok(Value::Map(m)) => out.extend(m),
            _ => unreachable!("embedded resource"),
        }
    }
    out
}

fn part(v: &Value) -> Part {
    match v {
        Value::Regex(r) => Part::Re(r.clone()),
        Value::Symbol { name, .. } => Part::Name(name.clone()),
        v => Part::Name(v.to_str()),
    }
}

fn key_of(v: &Value) -> Key {
    match v {
        Value::Regex(r) => Key::Re(r.clone()),
        Value::Symbol { ns, name } => Key::Sym { ns: ns.clone(), name: name.clone() },
        Value::Vector(p) => Key::Pair(part(&p[0]), part(&p[1])),
        v => Key::Sym { ns: None, name: v.to_str() },
    }
}

fn seq_of(v: &Value) -> Option<&[Value]> {
    match v {
        Value::Vector(x) | Value::List(x) => Some(x),
        Value::Set(x) if x.len() <= 1 => Some(x),
        _ => None,
    }
}

fn rule(v: &Value) -> Result<Rule, String> {
    let bad = |why: &str| Err(format!("{} in indent rule {}", why, v.pr_str()));
    let (Value::Vector(r) | Value::List(r)) = v else {
        return bad("not a vector");
    };
    let int = |i: usize| match r.get(i) {
        Some(Value::Int(n)) => Some(*n),
        _ => None,
    };
    let kind = match r.first() {
        Some(Value::Keyword { ns: None, name }) => name.as_str(),
        _ => "",
    };
    match kind {
        "inner" => match (int(1), r.get(2)) {
            (Some(depth), None | Some(Value::Nil)) if depth >= 0 => Ok(Rule::Inner { depth, idx: None }),
            (Some(depth), Some(Value::Int(i))) if depth >= 0 => Ok(Rule::Inner { depth, idx: Some(*i) }),
            _ => bad("bad depth or index"),
        },
        "block" => match int(1) {
            Some(idx) => Ok(Rule::Block { idx }),
            None => bad("missing index"),
        },
        "default" => Ok(Rule::Default),
        _ => bad("unknown rule type"),
    }
}

/// The merged indents in the order of (sort-by indent-order ..).
fn indents(cfg: &Config, strict: bool) -> Result<Vec<(Key, Vec<Rule>)>, ConfigError> {
    let user = cfg.user("indents");
    let extra = entries_of(cfg.user("extra-indents"));
    let merged = match user {
        // Among keys that sort alike, stock's order is that of its hash map (random for regexes,
        // mostly the user's first), or the order written for maps of up to 8 entries.
        Some(v) => {
            let base = entries_of(Some(v));
            merge(base.to_vec(), extra, base.len() + extra.len() <= 8)
        }
        None => merge(resource(&INDENTS), extra, false),
    };
    let mut out = Vec::with_capacity(merged.len());
    for (k, v) in &merged {
        let rules: Result<Vec<Rule>, String> = match seq_of(v) {
            Some(r) if !r.is_empty() => r.iter().map(rule).collect(),
            _ => Err(format!("indent rules of {} must be a non-empty vector, got {}", k.pr_str(), v.pr_str())),
        };
        let rules = match rules {
            Ok(r) => r,
            Err(e) if strict => return Err(cfg.error(&e)),
            Err(_) => continue,
        };
        let max_depth = rules.iter().fold(0, |m, r| match r {
            Rule::Inner { depth, .. } => m.max(*depth),
            _ => m,
        });
        let order = match k {
            Value::Symbol { ns: Some(_), .. } => Some(0),
            Value::Symbol { .. } => Some(1),
            Value::Regex(_) => Some(2),
            _ => None,
        };
        let text: Vec<u16> = match k {
            Value::Regex(r) => r.pattern().encode_utf16().collect(),
            k => k.pr_str().encode_utf16().collect(),
        };
        out.push(((std::cmp::Reverse(max_depth), order, text), (key_of(k), rules)));
    }
    out.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(out.into_iter().map(|e| e.1).collect())
}

fn form_indexes(cfg: &Config, key: &str, extra_key: &str, default: &str, used: bool) -> Result<Vec<(Key, Indexes)>, ConfigError> {
    let base = match cfg.user(key) {
        Some(v) => entries_of(Some(v)).to_vec(),
        None => resource(&[default]),
    };
    let mut out = Vec::new();
    for (k, v) in merge(base, entries_of(cfg.user(extra_key)), true) {
        let indexes = match &v {
            Value::Keyword { ns: None, name } if name == "all" => Some(Indexes::All),
            Value::Nil => Some(Indexes::Set(Vec::new())),
            Value::Vector(x) | Value::List(x) | Value::Set(x) => x
                .iter()
                .map(|i| match i {
                    Value::Int(n) => Some(*n),
                    _ => None,
                })
                .collect::<Option<Vec<i64>>>()
                .map(Indexes::Set),
            _ => None,
        };
        match indexes {
            Some(i) => out.push((key_of(&k), i)),
            None if used => {
                return Err(cfg.error(&format!("expected :all or argument indexes for {}, got {}", k.pr_str(), v.pr_str())))
            }
            None => {}
        }
    }
    Ok(out)
}

/// cljfmt's stringify-map
fn string_map(cfg: &Config, key: &str) -> Result<Vec<(String, String)>, ConfigError> {
    let v = cfg.get(key);
    let pairs: Option<Vec<(&Value, &Value)>> = match &v {
        Value::Nil => Some(Vec::new()),
        Value::Map(m) => Some(m.iter().map(|(k, v)| (k, v)).collect()),
        Value::Vector(x) | Value::List(x) => x
            .iter()
            .map(|p| match p {
                Value::Vector(p) if p.len() == 2 => Some((&p[0], &p[1])),
                _ => None,
            })
            .collect(),
        _ => None,
    };
    let Some(pairs) = pairs else {
        return Err(cfg.error(&format!(":{} must be a map, got {}", key, v.pr_str())));
    };
    let mut out: Vec<(String, String)> = Vec::new();
    for (k, v) in pairs {
        let (k, v) = (k.to_str(), v.to_str());
        match out.iter_mut().find(|e| e.0 == k) {
            Some(e) => e.1 = v,
            None => out.push((k, v)),
        }
    }
    Ok(out)
}

/// The options of a run. 'cli_paths' are the paths of the command line.
pub fn to_options(cfg: &Config, cli_paths: &[String]) -> Result<Options, ConfigError> {
    if let Some(k) = &cfg.unsupported {
        return Err(cfg.error(&format!("the key {} is not supported", k)));
    }
    let on = |k: &str| cfg.get(k).truthy();
    let wrong = |k: &str, want: &str| cfg.error(&format!(":{} must be {}, got {}", k, want, cfg.get(k).pr_str()));

    let paths = if !cli_paths.is_empty() {
        cli_paths.to_vec()
    } else {
        let v = cfg.get("paths");
        let strings: Option<Vec<String>> = match &v {
            Value::Nil => Some(Vec::new()),
            Value::Vector(x) | Value::List(x) | Value::Set(x) => x
                .iter()
                .map(|p| match p {
                    Value::Str(s) => Some(s.clone()),
                    _ => None,
                })
                .collect(),
            _ => None,
        };
        let strings = strings.ok_or_else(|| wrong("paths", "a vector of strings"))?;
        // (set paths) of a set is the same set, and check walks it in that order too
        match v {
            Value::Set(_) => crate::files::hash_set_order(&strings).into_iter().map(str::to_string).collect(),
            _ => strings,
        }
    };
    let project_root = match cfg.get("project-root") {
        Value::Str(s) => Some(s),
        Value::Nil | Value::Bool(false) => None,
        _ => return Err(wrong("project-root", "a string")),
    };
    let Value::Regex(file_pattern) = cfg.get("file-pattern") else {
        return Err(wrong("file-pattern", "a regex (#re \"...\")"));
    };

    let indentation = on("indentation?");
    let align_map_columns = on("align-map-columns?");
    let align_form_columns = on("align-form-columns?");
    let function_arguments_indentation = match cfg.get("function-arguments-indentation") {
        Value::Keyword { ns: None, name } if name == "community" => ArgIndent::Community,
        Value::Keyword { ns: None, name } if name == "cursive" => ArgIndent::Cursive,
        Value::Keyword { ns: None, name } if name == "zprint" => ArgIndent::Zprint,
        _ if !indentation => ArgIndent::Community,
        _ => return Err(wrong("function-arguments-indentation", ":community, :cursive or :zprint")),
    };
    // Some(0) stands for a value that trips the assertion in pad-to-position
    let max_column_alignment_gap = if cfg.gap_flag {
        Some(0)
    } else {
        match cfg.get("max-column-alignment-gap") {
            Value::Nil => None,
            Value::Int(n) if n > 0 => Some(n),
            _ if align_map_columns || align_form_columns => {
                return Err(wrong("max-column-alignment-gap", "a positive integer or nil"))
            }
            _ => None,
        }
    };

    Ok(Options {
        paths,
        project_root,
        file_pattern,
        ansi: on("ansi?"),
        parallel: on("parallel?"),
        quiet: on("quiet?"),
        verbose: on("verbose?"),
        indents: indents(cfg, indentation)?,
        aligned_forms: form_indexes(cfg, "aligned-forms", "extra-aligned-forms", ALIGNED, align_form_columns)?,
        blank_line_forms: form_indexes(
            cfg,
            "blank-line-forms",
            "extra-blank-line-forms",
            BLANK_LINE,
            on("remove-blank-lines-in-forms?"),
        )?,
        alias_map: string_map(cfg, "alias-map")?,
        refer_map: string_map(cfg, "refer-map")?,
        function_arguments_indentation,
        max_column_alignment_gap,
        align_binding_columns: on("align-binding-columns?"),
        align_form_columns,
        align_map_columns,
        align_single_column_lines: on("align-single-column-lines?"),
        blank_lines_separate_alignment: on("blank-lines-separate-alignment?"),
        indent_line_comments: on("indent-line-comments?"),
        indentation,
        normalize_newlines_at_file_end: on("normalize-newlines-at-file-end?"),
        insert_missing_whitespace: on("insert-missing-whitespace?"),
        remove_blank_lines_in_forms: on("remove-blank-lines-in-forms?"),
        remove_consecutive_blank_lines: on("remove-consecutive-blank-lines?"),
        remove_multiple_non_indenting_spaces: on("remove-multiple-non-indenting-spaces?"),
        remove_surrounding_whitespace: on("remove-surrounding-whitespace?"),
        remove_trailing_whitespace: on("remove-trailing-whitespace?"),
        sort_ns_references: on("sort-ns-references?"),
        split_keypairs_over_multiple_lines: on("split-keypairs-over-multiple-lines?"),
    })
}
