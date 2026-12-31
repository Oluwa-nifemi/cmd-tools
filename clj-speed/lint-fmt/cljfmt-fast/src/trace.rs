//! Per-file errors.

/// The node that did not get as many values as it needs ("%s node expects %d value%s.").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Meta,
    RawMeta,
    Var,
    Eval,
    Uneval,
    Deref,
    Quote,
    SyntaxQuote,
    Unquote,
    UnquoteSplicing,
    /// `#tag form`
    ReaderMacro,
    /// `#?x form` where the char after `#?` is neither `(` nor `@`: the part that is read first
    CondTag,
    /// the form after `#?` or `#?@`
    CondBody,
}

/// Why a file could not be formatted.
#[derive(Clone, Debug)]
pub struct FormatError {
    /// the exception's message; if `fatal`, preceded by the Java class of the Error
    pub message: String,
    /// stock raises a java.lang.Error here, which it does not catch: the whole process dies
    pub fatal: bool,
}
