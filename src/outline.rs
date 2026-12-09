//! Declaration outlines for conventionally formatted sources. Mask literals and
//! comments first so their contents cannot introduce declarations or scope changes.
use std::path::Path;
use std::sync::LazyLock;

use regex::Regex;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Language {
    Rust,
    TypeScript,
    Python,
    Script,
    Go,
    CFamily,
    Kotlin,
}

impl Language {
    pub(crate) fn for_path(path: &Path) -> Option<Self> {
        Some(match path.extension()?.to_str()? {
            "rs" => Self::Rust,
            "py" | "pyi" => Self::Python,
            "ts" | "tsx" => Self::TypeScript,
            "js" | "jsx" | "mjs" | "cjs" => Self::Script,
            "go" => Self::Go,
            "c" | "h" | "cc" | "cpp" | "cxx" | "hpp" | "hh" | "cs" | "java" => Self::CFamily,
            "kt" | "kts" => Self::Kotlin,
            _ => return None,
        })
    }

    pub(crate) fn signatures(self, source: &str) -> Vec<String> {
        let code = mask(source, self);
        if self == Self::Python {
            python(&code)
        } else {
            braced(&code, self)
        }
    }
}

fn quoted_end(bytes: &[u8], start: usize, width: usize, escapes: bool, doubled: bool) -> usize {
    let delimiter = &bytes[start..start + width];
    let mut i = start + width;
    while i < bytes.len() {
        if escapes && bytes[i] == b'\\' {
            i += 2;
        } else if bytes[i..].starts_with(delimiter) {
            i += width;
            if !doubled || !bytes[i..].starts_with(delimiter) {
                return i;
            }
            i += width;
        } else {
            i += 1;
        }
    }
    bytes.len()
}

fn block_end(bytes: &[u8], start: usize, nested: bool) -> usize {
    let mut depth = 1;
    let mut i = start + 2;
    while i + 1 < bytes.len() {
        match &bytes[i..i + 2] {
            b"*/" => {
                depth -= 1;
                if depth == 0 {
                    return i + 2;
                }
                i += 2;
            }
            b"/*" if nested => {
                depth += 1;
                i += 2;
            }
            _ => i += 1,
        }
    }
    bytes.len()
}

// Template interpolations may contain strings, comments and nested templates.
fn template_end(bytes: &[u8], start: usize) -> usize {
    let mut expressions = vec![0usize];
    let mut i = start + 1;
    while let Some(depth) = expressions.last_mut() {
        let Some(&byte) = bytes.get(i) else { break };
        if *depth == 0 {
            match byte {
                b'\\' => i += 2,
                b'`' => {
                    expressions.pop();
                    i += 1;
                }
                b'$' if bytes.get(i + 1) == Some(&b'{') => {
                    *depth = 1;
                    i += 2;
                }
                _ => i += 1,
            }
        } else {
            match byte {
                b'{' => {
                    *depth += 1;
                    i += 1;
                }
                b'}' => {
                    *depth -= 1;
                    i += 1;
                }
                b'`' => {
                    expressions.push(0);
                    i += 1;
                }
                b'\'' | b'"' => i = quoted_end(bytes, i, 1, true, false),
                b'/' if bytes[i..].starts_with(b"/*") => i = block_end(bytes, i, false),
                b'/' if bytes[i..].starts_with(b"//") => {
                    i += bytes[i..]
                        .iter()
                        .position(|&c| c == b'\n')
                        .unwrap_or(bytes.len() - i);
                }
                _ => i += 1,
            }
        }
    }
    i.min(bytes.len())
}

// A regexp can contain unmatched source braces. Only consume a slash in
// expression position, with a closing delimiter on the same line.
fn regexp_end(prefix: &[u8], rest: &[u8]) -> Option<usize> {
    if let Some(last) = prefix.iter().rposition(|c| !c.is_ascii_whitespace()) {
        let before = &prefix[..=last];
        let word = before
            .rsplit(|c| !c.is_ascii_alphanumeric() && *c != b'_')
            .next()?;
        if !b"=(:,[!;&|?{}>".contains(&prefix[last])
            && !matches!(
                word,
                b"return" | b"throw" | b"case" | b"yield" | b"typeof" | b"await"
            )
        {
            return None;
        }
    }
    let mut class = false;
    let mut i = 1;
    while let Some(&c) = rest.get(i) {
        match c {
            b'\r' | b'\n' => break,
            b'\\' => i += 1,
            b'[' => class = true,
            b']' => class = false,
            b'/' if !class => return Some(i + 1),
            _ => {}
        }
        i += 1;
    }
    None
}

fn mask(source: &str, language: Language) -> String {
    let bytes = source.as_bytes();
    let mut masked = bytes.to_vec();
    let mut i = 0;
    while i < bytes.len() {
        let rest = &bytes[i..];
        let end = match bytes[i] {
            b'#' if language == Language::Python => {
                i + rest.iter().position(|&c| c == b'\n').unwrap_or(rest.len())
            }
            b'/' if language != Language::Python && rest.starts_with(b"//") => {
                i + rest.iter().position(|&c| c == b'\n').unwrap_or(rest.len())
            }
            b'/' if language != Language::Python && rest.starts_with(b"/*") => {
                block_end(bytes, i, language == Language::Kotlin)
            }
            b'/' if language == Language::Script => {
                let Some(length) = regexp_end(&masked[..i], rest) else {
                    i += 1;
                    continue;
                };
                i + length
            }
            b'`' if language == Language::Script => template_end(bytes, i),
            b'`' if language == Language::Go => quoted_end(bytes, i, 1, false, false),
            b'R' if language == Language::CFamily && rest.starts_with(b"R\"") => {
                let Some(n) = rest[2..].iter().take(17).position(|&c| c == b'(') else {
                    i += 1;
                    continue;
                };
                let delimiter = format!("){}\"", &source[i + 2..i + 2 + n]);
                let content = i + 3 + n;
                source[content..]
                    .find(&delimiter)
                    .map_or(bytes.len(), |n| content + n + delimiter.len())
            }
            quote @ (b'\'' | b'"') => {
                let triple = matches!(
                    language,
                    Language::Python | Language::Kotlin | Language::CFamily
                ) && rest.starts_with(&[quote; 3]);
                let verbatim = language == Language::CFamily && i > 0 && bytes[i - 1] == b'@';
                quoted_end(bytes, i, if triple { 3 } else { 1 }, !verbatim, verbatim)
            }
            _ => {
                i += 1;
                continue;
            }
        };
        for c in &mut masked[i..end] {
            if *c != b'\n' {
                *c = b' ';
            }
        }
        // A literal is still an operand. Keep its delimiters so an assignment
        // ending in a string cannot swallow the declaration on the next line.
        let comment = rest.starts_with(b"//") || rest.starts_with(b"/*") || bytes[i] == b'#';
        let docstring = language == Language::Python && rest.starts_with(&[bytes[i]; 3]);
        if !comment && !docstring {
            masked[i] = bytes[i];
            if end > i + 1 && matches!(bytes[end - 1], b'\'' | b'"' | b'`') {
                masked[end - 1] = bytes[end - 1];
            }
        }
        i = end;
    }
    String::from_utf8(masked).expect("mask replaces complete literals with ASCII")
}

fn emit(output: &mut Vec<String>, line: usize, header: &str) {
    let folded = header.split_whitespace().collect::<Vec<_>>().join(" ");
    output.push(format!(
        "L{line} {}",
        crate::tools::clip_chars(&folded, 500)
    ));
}

// Find a delimiter outside parameter lists, annotations and default literals.
fn outer(text: &str, needle: &str) -> Option<usize> {
    let mut depth = 0usize;
    for (i, ch) in text.char_indices() {
        if depth == 0 && text[i..].starts_with(needle) {
            return Some(i);
        }
        match ch {
            '(' | '[' | '{' => depth += 1,
            ')' | ']' | '}' => depth = depth.saturating_sub(1),
            _ => {}
        }
    }
    None
}

fn python(source: &str) -> Vec<String> {
    static DECL: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^(class|(?:async\s+)?def)\s+\w+").unwrap());
    let mut output = Vec::new();
    let mut scopes = Vec::<(usize, bool)>::new();
    let mut lines = source
        .lines()
        .enumerate()
        .filter(|(_, l)| !l.trim().is_empty());
    while let Some((line, first)) = lines.next() {
        let indent = first
            .bytes()
            .take_while(|b| matches!(b, b' ' | b'\t'))
            .fold(0, |col, b| {
                if b == b'\t' {
                    (col / 8 + 1) * 8
                } else {
                    col + 1
                }
            });
        while scopes.last().is_some_and(|&(parent, _)| parent >= indent) {
            scopes.pop();
        }
        let mut header = String::new();
        let mut depth = 0usize;
        let mut part = first.trim();
        loop {
            header.push_str(part.trim_end_matches('\\'));
            for c in part.bytes() {
                match c {
                    b'(' | b'[' | b'{' => depth += 1,
                    b')' | b']' | b'}' => depth = depth.saturating_sub(1),
                    _ => {}
                }
            }
            if depth == 0 && !part.ends_with('\\') {
                break;
            }
            let Some((_, next)) = lines.next() else { break };
            header.push(' ');
            part = next.trim();
        }
        if let Some(end) = outer(&header, ":") {
            let visible = indent == 0 || scopes.last().is_some_and(|&(_, allowed)| allowed);
            let decl = visible && DECL.is_match(&header);
            if decl {
                emit(&mut output, line + 1, &header[..=end]);
            }
            scopes.push((indent, visible && (!decl || header.starts_with("class"))));
        }
    }
    output
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Scope {
    Namespace,
    Members,
    GoTypes,
    Body,
}

fn script_header(text: &str, scope: Scope) -> Option<(&str, Scope)> {
    static DECL: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"^(?:(?:export|default|declare|abstract|async)\s+)*",
            r"(function|class|interface|type|enum|namespace)\b"
        ))
        .unwrap()
    });
    static CONST: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^(?:export\s+)?(?:declare\s+)?const\s+[\w$]+").unwrap());
    static METHOD: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"^(?:(?:public|protected|private|static|abstract|override|readonly|async|get|set)\s+)*",
            r"\*?\s*[#$\w]+[?!]?\s*(?:<[^()]*>)?\s*\("
        )).unwrap()
    });
    if let Some(caps) = DECL.captures(text) {
        let block = match &caps[1] {
            "class" | "interface" => Scope::Members,
            "namespace" => Scope::Namespace,
            _ => Scope::Body,
        };
        return Some((text, block));
    }
    if scope == Scope::Namespace && CONST.is_match(text) {
        let mut rhs = text;
        loop {
            let eq = outer(rhs, "=")?;
            rhs = &rhs[eq + 1..];
            if !rhs.starts_with('>') {
                break;
            }
        }
        let end = text.len() - rhs.len() + outer(rhs, "=>")? + 2;
        return Some((&text[..end], Scope::Body));
    }
    (scope == Scope::Members && METHOD.is_match(text)).then_some((text, Scope::Body))
}

fn c_header(text: &str, language: Language) -> Option<(&str, Scope)> {
    static TYPE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"^(?:(?:public|private|protected|internal|static|abstract|sealed|final|partial|",
            r"readonly|ref|file|open|data|value|annotation|companion|inner|expect|actual|inline|export|typedef)\s+)*",
            r"(namespace|class|struct|union|enum|interface|record|object)\b"
        )).unwrap()
    });
    static FUN: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"(?:^|\s)(?:fun|constructor)\b").unwrap());
    static TAG_FUNCTION: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^\s*[\w:]+(?:\s+|\s*[*&]+\s*)(?:\w+::)*\w+\s*$").unwrap());
    let mut decl = text;
    if let Some(template) = decl.strip_prefix("template")
        && let Some((_, after)) = template.split_once('>')
    {
        decl = after.trim_start();
    }
    if decl.starts_with("package ") {
        return Some((text, Scope::Body));
    }
    if let Some(caps) = TYPE.captures(decl) {
        let after = &decl[caps.get(0)?.end()..];
        // In C, "struct Point *make(...)" opens a function body.
        let returns_tag = language == Language::CFamily
            && matches!(&caps[1], "class" | "struct" | "enum" | "union")
            && after
                .split_once('(')
                .is_some_and(|(prefix, _)| TAG_FUNCTION.is_match(prefix));
        if !returns_tag {
            return Some((
                text,
                if &caps[1] == "namespace" {
                    Scope::Namespace
                } else {
                    Scope::Members
                },
            ));
        }
    }
    if language == Language::Kotlin && !FUN.is_match(decl) {
        return None;
    }
    let paren = decl.find('(')?;
    let prefix = decl[..paren].trim();
    let first = prefix
        .split(|c: char| !c.is_alphanumeric() && c != '_')
        .next()?;
    if prefix.is_empty()
        || (prefix.contains('=') && !prefix.contains("operator"))
        || matches!(
            first,
            "if" | "for"
                | "while"
                | "switch"
                | "catch"
                | "return"
                | "else"
                | "do"
                | "try"
                | "throw"
                | "new"
                | "using"
                | "import"
                | "typedef"
                | "sizeof"
                | "static_assert"
                | "assert"
                | "when"
                | "val"
                | "var"
                | "case"
                | "delete"
        )
    {
        return None;
    }
    let end =
        outer(&decl[paren..], "=").map_or(text.len(), |i| text.len() - decl.len() + paren + i);
    Some((text[..end].trim_end(), Scope::Body))
}

fn finish(
    header: &mut String,
    line: usize,
    language: Language,
    scope: Scope,
    out: &mut Vec<String>,
) -> Scope {
    let text = header.trim();
    if scope == Scope::GoTypes && !text.is_empty() {
        emit(out, line, &format!("type {text}"));
        header.clear();
        return Scope::Body;
    }
    if language == Language::CFamily && text.starts_with("extern ") && text.ends_with('"') {
        header.clear();
        return Scope::Namespace;
    }
    let decl = match language {
        Language::Script => script_header(text, scope),
        Language::Go if scope == Scope::Namespace => matches!(
            text.split([' ', '\t', '(']).next(),
            Some("package" | "type" | "func")
        )
        .then_some((text, Scope::Body)),
        Language::CFamily | Language::Kotlin => c_header(text, language),
        _ => None,
    };
    let mut block = Scope::Body;
    if let Some((signature, kind)) = decl {
        emit(out, line, signature);
        block = kind;
    }
    header.clear();
    block
}

fn braced(source: &str, language: Language) -> Vec<String> {
    let mut lines = source
        .lines()
        .enumerate()
        .map(|(n, line)| (n + 1, line.trim()))
        .filter(|(_, line)| !line.is_empty())
        .peekable();
    let mut scopes = vec![Scope::Namespace];
    let mut output = Vec::new();
    let mut header = String::new();
    let mut start = 1;
    let mut group = 0usize;
    let mut type_braces = 0usize;
    while let Some((number, mut line)) = lines.next() {
        if language == Language::CFamily && line.starts_with('#') {
            while line.ends_with('\\') {
                let Some((_, next)) = lines.next() else { break };
                line = next;
            }
            continue;
        }
        if group == 0 && header.is_empty() {
            // Ignore standalone annotations (including masked quoted arguments).
            if line.starts_with('@')
                && (!line.contains(char::is_whitespace)
                    || line.find('(').is_some_and(|i| {
                        !line[..i].contains(char::is_whitespace)
                            && outer(&line[i..], " ").is_none()
                            && line.ends_with(')')
                    }))
            {
                continue;
            }
            if language == Language::CFamily {
                for label in ["public:", "private:", "protected:"] {
                    if let Some(after) = line.strip_prefix(label) {
                        line = after.trim_start();
                    }
                }
                if line.starts_with('[') && line.ends_with(']') {
                    continue;
                }
            }
        }
        for c in line.chars() {
            let scope = *scopes.last().expect("root scope");
            if scope == Scope::Body {
                match c {
                    '{' => scopes.push(Scope::Body),
                    '}' => {
                        scopes.pop();
                    }
                    _ => {}
                }
                continue;
            }
            // A TypeScript object in a return type (or a generic argument)
            // belongs to the signature, even if it precedes an arrow or body.
            if type_braces > 0 {
                match c {
                    '{' => type_braces += 1,
                    '}' => type_braces -= 1,
                    _ => {}
                }
                header.push(c);
                continue;
            }
            if group == 0 {
                match c {
                    '{' if language == Language::Script
                        && header.trim_end().ends_with([':', '<', '|', '&']) =>
                    {
                        type_braces = 1;
                        header.push(c);
                        continue;
                    }
                    '(' if language == Language::Go
                        && scope == Scope::Namespace
                        && header.trim() == "type" =>
                    {
                        scopes.push(Scope::GoTypes);
                        header.clear();
                        continue;
                    }
                    ')' if scope == Scope::GoTypes => {
                        finish(&mut header, start, language, scope, &mut output);
                        scopes.pop();
                        continue;
                    }
                    '{' => {
                        let block = finish(&mut header, start, language, scope, &mut output);
                        scopes.push(block);
                        continue;
                    }
                    '}' | ';' => {
                        finish(&mut header, start, language, scope, &mut output);
                        if c == '}' && scopes.len() > 1 {
                            scopes.pop();
                        }
                        continue;
                    }
                    _ => {}
                }
            }
            match c {
                '(' | '[' => group += 1,
                ')' | ']' => group = group.saturating_sub(1),
                _ => {}
            }
            if header.is_empty() {
                if c.is_whitespace() {
                    continue;
                }
                start = number;
            }
            header.push(c);
        }
        if header.is_empty() {
            continue;
        }
        let continuation = group != 0
            || type_braces != 0
            || language == Language::CFamily
            || header.ends_with(['=', ':', ',', '.', '|', '&', '<'])
            || header
                .split_whitespace()
                .all(|w| matches!(w, "export" | "default" | "declare" | "abstract" | "async"))
            || lines.peek().is_some_and(|(_, next)| {
                next.starts_with(['{', '(', ':', '|', '&'])
                    || next.starts_with("=>")
                    || next.starts_with("extends ")
                    || next.starts_with("implements ")
            });
        if continuation {
            header.push(' ');
        } else {
            finish(
                &mut header,
                start,
                language,
                *scopes.last().unwrap(),
                &mut output,
            );
        }
    }
    finish(
        &mut header,
        start,
        language,
        *scopes.last().unwrap(),
        &mut output,
    );
    output
}
