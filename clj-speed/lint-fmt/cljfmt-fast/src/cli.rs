//! cljfmt.main with the parts of clojure.tools.cli 1.2.245 that it uses.
use crate::config::{self, Config, ConfigError};
use crate::edn::{pr_string, Value};
use crate::jregex::Regex;
use crate::options::Options;

#[derive(Debug)]
pub enum Outcome {
    Run { fix: bool, opts: Options, paths_given: bool },
    Exit { stdout: String, stderr: String, code: i32 },
}

const VERSION: &str = "0.16.4";

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    /// no argument, no default
    Plain,
    /// --[no-]name with a default
    Toggle,
    /// no argument, with a default
    Flag,
    /// takes an argument
    Arg(&'static str),
}

struct Spec {
    short: &'static str,
    /// without "--" and "[no-]"
    name: &'static str,
    /// the key in the option map
    key: &'static str,
    kind: Kind,
    default: bool,
    desc: &'static str,
}

const fn spec(short: &'static str, name: &'static str, key: &'static str, kind: Kind, default: bool) -> Spec {
    Spec { short, name, key, kind, default, desc: "" }
}

const fn toggle(name: &'static str, key: &'static str) -> Spec {
    spec("", name, key, Kind::Toggle, true)
}

const SPECS: &[Spec] = &[
    spec("-h", "help", "help", Kind::Plain, false),
    spec("", "version", "version", Kind::Plain, false),
    spec("-q", "quiet", "quiet?", Kind::Plain, false),
    spec("-v", "verbose", "verbose?", Kind::Plain, false),
    toggle("align-form-columns", "align-form-columns?"),
    toggle("align-map-columns", "align-map-columns?"),
    toggle("blank-lines-separate-alignment", "blank-lines-separate-alignment?"),
    spec("", "max-column-alignment-gap", "max-column-alignment-gap", Kind::Flag, true),
    toggle("ansi", "ansi?"),
    spec("", "config", "config", Kind::Arg("CONFIG_FILE"), false),
    spec("", "file-pattern", "file-pattern", Kind::Arg("FILE_PATTERN"), true),
    Spec {
        short: "",
        name: "function-arguments-indentation",
        key: "function-arguments-indentation",
        kind: Kind::Arg("STYLE"),
        default: true,
        desc: "STYLE may be community, cursive, or zprint",
    },
    toggle("indentation", "indentation?"),
    toggle("indent-line-comments", "indent-line-comments?"),
    toggle("insert-missing-whitespace", "insert-missing-whitespace?"),
    toggle("parallel", "parallel?"),
    spec("", "project-root", "project-root", Kind::Arg("PROJECT_ROOT"), true),
    toggle("remove-consecutive-blank-lines", "remove-consecutive-blank-lines?"),
    toggle("remove-multiple-non-indenting-spaces", "remove-multiple-non-indenting-spaces?"),
    toggle("remove-surrounding-whitespace", "remove-surrounding-whitespace?"),
    toggle("remove-trailing-whitespace", "remove-trailing-whitespace?"),
    toggle("normalize-newlines-at-file-end", "normalize-newlines-at-file-end?"),
    toggle("sort-ns-references", "sort-ns-references?"),
    toggle("split-keypairs-over-multiple-lines", "split-keypairs-over-multiple-lines?"),
    toggle("read-clj-config-files", "read-clj-config-files?"),
];

struct Token {
    long: bool,
    opt: String,
    arg: Option<String>,
}

#[derive(Default)]
struct Parsed {
    /// (key, value) of the options given, in order
    flags: Vec<(&'static str, Value)>,
    arguments: Vec<String>,
    errors: Vec<String>,
}

/// #"^--\S+="
fn long_with_value(a: &str) -> bool {
    let Some(rest) = a.strip_prefix("--") else { return false };
    let end = rest.find([' ', '\t', '\n', '\x0b', '\x0c', '\r']).unwrap_or(rest.len());
    rest[..end].char_indices().any(|(i, c)| i > 0 && c == '=')
}

fn tokenize(args: &[String]) -> (Vec<Token>, Vec<String>) {
    let mut tokens = Vec::new();
    let mut rest = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "--" {
            rest.extend(it.by_ref().cloned());
        } else if long_with_value(a) {
            let (o, v) = a.split_once('=').unwrap();
            tokens.push(Token { long: true, opt: o.to_string(), arg: Some(v.to_string()) });
        } else if let Some(name) = a.strip_prefix("--") {
            let required = SPECS.iter().any(|s| matches!(s.kind, Kind::Arg(_)) && s.name == name);
            let arg = if required { it.next().cloned() } else { None };
            tokens.push(Token { long: true, opt: a.clone(), arg });
        } else if a.len() > 1 && a.starts_with('-') && !a[1..].starts_with(['\n', '\r', '\u{85}', '\u{2028}', '\u{2029}']) {
            for c in a[1..].chars() {
                tokens.push(Token { long: false, opt: format!("-{}", c), arg: None });
            }
        } else {
            rest.push(a.clone());
        }
    }
    (tokens, rest)
}

fn parse_opts(args: &[String]) -> Parsed {
    let (tokens, arguments) = tokenize(args);
    let mut p = Parsed { arguments, ..Parsed::default() };
    for t in tokens {
        let found = SPECS.iter().find_map(|s| {
            if !t.long {
                return (s.short == t.opt).then_some((s, false));
            }
            let name = t.opt.strip_prefix("--")?;
            if s.name == name {
                Some((s, false))
            } else if s.kind == Kind::Toggle && name.strip_prefix("no-") == Some(s.name) {
                Some((s, true))
            } else {
                None
            }
        });
        let Some((s, negated)) = found else {
            p.errors.push(format!("Unknown option: {}", pr_string(&t.opt)));
            continue;
        };
        let value = match s.kind {
            Kind::Arg(example) => {
                let Some(arg) = &t.arg else {
                    p.errors.push(format!("Missing required argument for {}", pr_string(&format!("{} {}", t.opt, example))));
                    continue;
                };
                let joined = pr_string(&format!("{} {}", t.opt, arg));
                match s.name {
                    "file-pattern" => match Regex::new(arg) {
                        Ok(r) => Value::Regex(r),
                        Err(e) => {
                            p.errors.push(format!(
                                "Error while parsing option {}: java.util.regex.PatternSyntaxException: {}",
                                joined, e
                            ));
                            continue;
                        }
                    },
                    "function-arguments-indentation" => {
                        if !["community", "cursive", "zprint"].contains(&arg.as_str()) {
                            p.errors.push(format!(
                                "Failed to validate {}: Must be one of community, cursive, or zprint",
                                joined
                            ));
                            continue;
                        }
                        Value::Keyword { ns: None, name: arg.clone() }
                    }
                    _ => Value::Str(arg.clone()),
                }
            }
            _ => Value::Bool(!negated),
        };
        p.flags.push((s.key, value));
    }
    p
}

fn utf16_len(s: &str) -> usize {
    s.encode_utf16().count()
}

fn summary(cfg: &Config) -> Result<String, ConfigError> {
    let parts: Vec<[String; 3]> = SPECS
        .iter()
        .map(|s| {
            let long = match s.kind {
                Kind::Toggle => format!("--[no-]{}", s.name),
                _ => format!("--{}", s.name),
            };
            let mut opt = if s.short.is_empty() { format!("    {}", long) } else { format!("{}, {}", s.short, long) };
            if let Kind::Arg(example) = s.kind {
                opt = format!("{} {}", opt, example);
            }
            let default = if !s.default {
                String::new()
            } else if s.name == "function-arguments-indentation" {
                style_name(cfg)?
            } else {
                match cfg.get(s.key) {
                    Value::Nil => "nil".into(),
                    v => v.to_str(),
                }
            };
            Ok([opt, default, s.desc.to_string()])
        })
        .collect::<Result<_, ConfigError>>()?;
    let widths: Vec<usize> = (0..3).map(|c| parts.iter().map(|p| utf16_len(&p[c])).max().unwrap_or(0)).collect();
    let lines: Vec<String> = parts
        .iter()
        .map(|p| {
            let mut line = String::new();
            for (cell, w) in p.iter().zip(&widths) {
                line.push_str("  ");
                line.push_str(cell);
                line.push_str(&" ".repeat(w - utf16_len(cell)));
            }
            line.trim_end().to_string()
        })
        .collect();
    Ok(lines.join("\n"))
}

/// (name (:function-arguments-indentation defaults)), which stock evaluates on every run
fn style_name(cfg: &Config) -> Result<String, ConfigError> {
    match cfg.get("function-arguments-indentation") {
        Value::Keyword { name, .. } | Value::Symbol { name, .. } => Ok(name),
        Value::Str(s) => Ok(s),
        v => Err(cfg.error(&format!(":function-arguments-indentation must be :community, :cursive or :zprint, got {}", v.pr_str()))),
    }
}

fn exit(stdout: String, stderr: String, code: i32) -> Outcome {
    Outcome::Exit { stdout, stderr, code }
}

fn run(args: &[String]) -> Result<Outcome, ConfigError> {
    let parsed = parse_opts(args);
    let config_arg = parsed.flags.iter().rev().find(|f| f.0 == "config").map(|f| f.1.to_str());
    let config_file = match config_arg {
        Some(p) => Some(crate::files::java_path(&p)),
        None => config::find_config_file(""),
    };
    let mut cfg = config::load(config_file.as_deref())?;
    style_name(&cfg)?;

    if !parsed.errors.is_empty() {
        return Ok(exit(String::new(), format!("[{}]\n", parsed.errors.join(" ")), 1));
    }
    let given = |k: &str| parsed.flags.iter().any(|f| f.0 == k);
    if given("version") {
        return Ok(exit(format!("cljfmt {}\n", VERSION), String::new(), 0));
    }
    let mut arguments = parsed.arguments.iter();
    let command = arguments.next();
    let Some(command) = command.filter(|_| !given("help")) else {
        let mut out = String::from("Usage:\n\tcljfmt (check | fix) [PATHS...]\n");
        if let Some(f) = &config_file {
            out += &format!("Config:\n\t{}\n", config::absolute(f));
        }
        out += &format!("Options:\n{}\n", summary(&cfg)?);
        return Ok(exit(out, String::new(), 0));
    };
    let fix = match command.as_str() {
        "check" => false,
        "fix" => true,
        c => return Ok(exit(String::new(), format!("Unknown cljfmt command: {}\n", c), 1)),
    };
    let paths: Vec<String> = arguments.cloned().collect();
    let missing = |p: &&String| p.as_str() != "-" && std::fs::metadata(crate::files::java_path(p)).is_err();
    if let Some(p) = paths.iter().find(missing) {
        return Ok(exit(String::new(), format!("No such file: {}\n", p), 1));
    }
    for (key, value) in parsed.flags {
        if key == "max-column-alignment-gap" {
            cfg.gap_flag = true;
        } else {
            cfg.set(key, value);
        }
    }
    let opts = config::to_options(&cfg, &paths)?;
    Ok(Outcome::Run { fix, opts, paths_given: !paths.is_empty() })
}

pub fn parse(args: &[String]) -> Outcome {
    run(args).unwrap_or_else(|e| exit(String::new(), format!("{}\n", e.0), 3))
}
