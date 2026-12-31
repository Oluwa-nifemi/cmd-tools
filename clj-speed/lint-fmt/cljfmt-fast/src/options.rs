//! The option set of cljfmt 0.16.4 after config file, defaults and command line are merged.
use crate::jregex::Regex;

/// One element of a form key: a symbol (only its `name` counts) or a regex.
#[derive(Clone, Debug)]
pub enum Part {
    Name(String),
    Re(Regex),
}

/// A key of :indents, :aligned-forms or :blank-line-forms.
#[derive(Clone, Debug)]
pub enum Key {
    Sym { ns: Option<String>, name: String },
    Re(Regex),
    Pair(Part, Part),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Rule {
    /// [:inner depth] or [:inner depth idx]
    Inner { depth: i64, idx: Option<i64> },
    /// [:block idx]
    Block { idx: i64 },
    /// [:default]
    Default,
}

/// Which arguments of a form :aligned-forms / :blank-line-forms applies to.
#[derive(Clone, Debug, PartialEq)]
pub enum Indexes {
    All,
    Set(Vec<i64>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArgIndent {
    Community,
    Cursive,
    Zprint,
}

#[derive(Clone, Debug)]
pub struct Options {
    // --- tool options
    pub paths: Vec<String>,
    pub project_root: Option<String>,
    pub file_pattern: Regex,
    pub ansi: bool,
    pub parallel: bool,
    pub quiet: bool,
    pub verbose: bool,
    // --- formatting options, names as in cljfmt without the question mark
    /// :indents merged with :extra-indents, already in the order of cljfmt's `indent-order` sort.
    pub indents: Vec<(Key, Vec<Rule>)>,
    /// :aligned-forms merged with :extra-aligned-forms
    pub aligned_forms: Vec<(Key, Indexes)>,
    /// :blank-line-forms merged with :extra-blank-line-forms
    pub blank_line_forms: Vec<(Key, Indexes)>,
    /// after cljfmt's `stringify-map`
    pub alias_map: Vec<(String, String)>,
    pub refer_map: Vec<(String, String)>,
    pub function_arguments_indentation: ArgIndent,
    pub max_column_alignment_gap: Option<i64>,
    pub align_binding_columns: bool,
    pub align_form_columns: bool,
    pub align_map_columns: bool,
    pub align_single_column_lines: bool,
    pub blank_lines_separate_alignment: bool,
    pub indent_line_comments: bool,
    pub indentation: bool,
    pub normalize_newlines_at_file_end: bool,
    pub insert_missing_whitespace: bool,
    pub remove_blank_lines_in_forms: bool,
    pub remove_consecutive_blank_lines: bool,
    pub remove_multiple_non_indenting_spaces: bool,
    pub remove_surrounding_whitespace: bool,
    pub remove_trailing_whitespace: bool,
    pub sort_ns_references: bool,
    pub split_keypairs_over_multiple_lines: bool,
}
