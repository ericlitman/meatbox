use url::Url;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum InlineRun {
    Text(String),
    Code(String),
    Strong(Vec<InlineRun>),
    Emphasis(Vec<InlineRun>),
    Link {
        label: String,
        destination: Url,
        bare: bool,
    },
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct InlineDiagnostics {
    pub bare_url_count: usize,
    pub raw_id_count: usize,
}

pub(crate) fn absolute_url(value: &str) -> Option<Url> {
    let value = value.trim();
    if value.is_empty() || value.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let colon = value.find(':')?;
    if colon == 0
        || !value[..colon].chars().enumerate().all(|(i, c)| {
            (i == 0 && c.is_ascii_alphabetic())
                || (i > 0 && (c.is_ascii_alphanumeric() || "+-.".contains(c)))
        })
    {
        return None;
    }
    let target = &value[colon + 1..];
    if target.is_empty() || target.chars().all(|c| c == '/') {
        return None;
    }
    if matches!(&value[..colon].to_ascii_lowercase()[..], "http" | "https")
        && target.starts_with("///")
    {
        return None;
    }
    let url = Url::parse(value).ok()?;
    if matches!(url.scheme(), "http" | "https") && url.host_str().is_none_or(str::is_empty) {
        return None;
    }
    Some(url)
}

pub(crate) fn shortened_bare_label(url: &Url) -> String {
    if matches!(url.scheme(), "http" | "https") {
        url.host_str()
            .unwrap_or(url.scheme())
            .trim_start_matches('[')
            .trim_end_matches(']')
            .trim_start_matches("www.")
            .to_ascii_lowercase()
    } else {
        url.scheme().to_ascii_lowercase()
    }
}

pub(crate) fn visible_text(runs: &[InlineRun]) -> String {
    runs.iter()
        .map(|run| match run {
            InlineRun::Text(s) | InlineRun::Code(s) => s.clone(),
            InlineRun::Strong(inner) | InlineRun::Emphasis(inner) => visible_text(inner),
            InlineRun::Link { label, .. } => label.clone(),
        })
        .collect()
}

fn boundary(c: char) -> bool {
    !c.is_ascii_alphanumeric() && c != '_'
}
fn delimiter_after(c: Option<char>) -> bool {
    c.is_none_or(|c| !c.is_ascii_alphanumeric() && !"_*/".contains(c))
}
fn trim_punctuation(mut value: String) -> String {
    while value
        .chars()
        .last()
        .is_some_and(|c| ".,!?;:…？！".contains(c))
    {
        value.pop();
    }
    value
}

fn scan_link_end(chars: &[char], start: usize) -> usize {
    let mut i = start;
    let mut parens = 0;
    let mut brackets = 0;
    while i < chars.len() {
        let c = chars[i];
        if c.is_whitespace() || c.is_control() || matches!(c, '"' | '\'' | '<' | '>') {
            break;
        }
        match c {
            '(' => parens += 1,
            ')' if parens == 0 => break,
            ')' => parens -= 1,
            '[' => brackets += 1,
            ']' if brackets == 0 => break,
            ']' => brackets -= 1,
            _ => {}
        }
        i += 1;
    }
    i
}

fn named_link(chars: &[char], cursor: usize) -> Option<(InlineRun, usize)> {
    if chars.get(cursor) != Some(&'[') {
        return None;
    }
    let mut close = cursor + 1;
    while close < chars.len() && chars[close] != ']' {
        if matches!(chars[close], '[' | '\n' | '\r') {
            return None;
        }
        close += 1;
    }
    if close >= chars.len() || chars.get(close + 1) != Some(&'(') {
        return None;
    }
    let label: String = chars[cursor + 1..close]
        .iter()
        .collect::<String>()
        .trim()
        .to_owned();
    let mut depth = 1;
    let mut end = close + 2;
    while end < chars.len() && !matches!(chars[end], '\n' | '\r') {
        match chars[end] {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth == 0 {
                    break;
                }
            }
            _ => {}
        }
        end += 1;
    }
    if end >= chars.len() || matches!(chars.get(end), Some('\n' | '\r')) {
        let mut frag = close + 2;
        while frag < chars.len()
            && !chars[frag].is_whitespace()
            && !matches!(chars[frag], '\n' | '\r')
        {
            frag += 1;
        }
        return Some((InlineRun::Text(chars[cursor..frag].iter().collect()), frag));
    }
    let destination: String = chars[close + 2..end]
        .iter()
        .collect::<String>()
        .trim()
        .to_owned();
    let Some(url) = absolute_url(&destination) else {
        return Some((
            InlineRun::Text(chars[cursor..=end].iter().collect()),
            end + 1,
        ));
    };
    if label.is_empty() {
        return Some((
            InlineRun::Text(chars[cursor..=end].iter().collect()),
            end + 1,
        ));
    }
    Some((
        InlineRun::Link {
            label,
            destination: url,
            bare: false,
        },
        end + 1,
    ))
}

fn bare_link(chars: &[char], cursor: usize) -> Option<(InlineRun, usize)> {
    if cursor > 0 && !boundary(chars[cursor - 1]) {
        return None;
    }
    if !chars[cursor].is_ascii_alphabetic() {
        return None;
    }
    let mut colon = cursor + 1;
    while colon < chars.len()
        && (chars[colon].is_ascii_alphanumeric() || "+-.".contains(chars[colon]))
    {
        colon += 1;
    }
    if chars.get(colon..colon + 3) != Some(&[':', '/', '/']) {
        return None;
    }
    let end = scan_link_end(chars, colon + 3);
    let candidate = trim_punctuation(chars[cursor..end].iter().collect());
    let url = absolute_url(&candidate)?;
    let next = cursor + candidate.chars().count();
    Some((
        InlineRun::Link {
            label: shortened_bare_label(&url),
            destination: url,
            bare: true,
        },
        next,
    ))
}

fn code_end(chars: &[char], cursor: usize) -> Option<usize> {
    if chars[cursor] != '`' {
        return None;
    }
    let end = (cursor + 1..chars.len()).find(|&i| chars[i] == '`')?;
    (end > cursor + 1
        && !chars[cursor + 1..end]
            .iter()
            .any(|c| matches!(c, '\n' | '\r')))
    .then_some(end)
}

fn strong(chars: &[char], cursor: usize) -> Option<(InlineRun, usize)> {
    if chars.get(cursor..cursor + 2) != Some(&['*', '*'])
        || cursor + 2 >= chars.len()
        || (cursor > 0 && !delimiter_after(Some(chars[cursor - 1])))
        || chars[cursor + 2].is_whitespace()
        || matches!(chars[cursor + 2], '*' | '/' | '\n' | '\r')
    {
        return None;
    }
    let mut j = cursor + 2;
    while j + 1 < chars.len() {
        if matches!(chars[j], '\n' | '\r') {
            return None;
        }
        if let Some(end) = code_end(chars, j) {
            j = end + 1;
            continue;
        }
        if let Some((InlineRun::Link { .. }, end)) = named_link(chars, j) {
            j = end;
            continue;
        }
        if chars[j] == '*'
            && chars[j + 1] == '*'
            && j > cursor + 2
            && !chars[j - 1].is_whitespace()
            && !matches!(chars[j - 1], '*' | '/')
            && delimiter_after(chars.get(j + 2).copied())
        {
            let inner = parse_inline(&chars[cursor + 2..j].iter().collect::<String>());
            return Some((InlineRun::Strong(inner), j + 2));
        }
        j += 1;
    }
    None
}

fn emphasis(chars: &[char], cursor: usize) -> Option<(InlineRun, usize)> {
    if chars.get(cursor) != Some(&'*')
        || chars.get(cursor + 1) == Some(&'*')
        || cursor + 1 >= chars.len()
        || (cursor > 0 && !delimiter_after(Some(chars[cursor - 1])))
        || chars[cursor + 1].is_whitespace()
        || matches!(chars[cursor + 1], '*' | '/' | '\n' | '\r')
    {
        return None;
    }
    let mut j = cursor + 1;
    while j < chars.len() {
        if matches!(chars[j], '\n' | '\r') {
            return None;
        }
        if let Some(end) = code_end(chars, j) {
            j = end + 1;
            continue;
        }
        if let Some((InlineRun::Link { .. }, end)) = named_link(chars, j) {
            j = end;
            continue;
        }
        if chars[j] != '*' {
            j += 1;
            continue;
        }
        if j > cursor + 1
            && !chars[j - 1].is_whitespace()
            && !matches!(chars[j - 1], '*' | '/')
            && delimiter_after(chars.get(j + 1).copied())
        {
            let inner = parse_inline(&chars[cursor + 1..j].iter().collect::<String>());
            return Some((InlineRun::Emphasis(inner), j + 1));
        }
        return None;
    }
    None
}

pub(crate) fn parse_inline(source: &str) -> Vec<InlineRun> {
    let chars: Vec<char> = source.chars().collect();
    let mut runs = Vec::new();
    let mut text = String::new();
    let flush = |runs: &mut Vec<InlineRun>, text: &mut String| {
        if !text.is_empty() {
            let value = std::mem::take(text);
            if let Some(InlineRun::Text(previous)) = runs.last_mut() {
                previous.push_str(&value);
            } else {
                runs.push(InlineRun::Text(value));
            }
        }
    };
    let mut cursor = 0;
    while cursor < chars.len() {
        let found = code_end(&chars, cursor)
            .map(|end| {
                (
                    InlineRun::Code(chars[cursor + 1..end].iter().collect()),
                    end + 1,
                )
            })
            .or_else(|| named_link(&chars, cursor))
            .or_else(|| bare_link(&chars, cursor))
            .or_else(|| strong(&chars, cursor))
            .or_else(|| emphasis(&chars, cursor));
        if let Some((run, end)) = found {
            flush(&mut runs, &mut text);
            if let InlineRun::Text(value) = run {
                if let Some(InlineRun::Text(previous)) = runs.last_mut() {
                    previous.push_str(&value);
                } else {
                    runs.push(InlineRun::Text(value));
                }
            } else {
                runs.push(run);
            }
            cursor = end;
        } else {
            text.push(chars[cursor]);
            cursor += 1;
        }
    }
    flush(&mut runs, &mut text);
    runs
}

fn bare_urls_in_plain(source: &str) -> usize {
    let chars: Vec<char> = source.chars().collect();
    let mut count = 0;
    let mut cursor = 0;
    while cursor < chars.len() {
        if let Some((InlineRun::Link { bare: true, .. }, end)) = bare_link(&chars, cursor) {
            count += 1;
            cursor = end;
        } else {
            cursor += 1;
        }
    }
    count
}
fn diagnostics_runs(runs: &[InlineRun]) -> InlineDiagnostics {
    let mut out = InlineDiagnostics::default();
    for run in runs {
        match run {
            InlineRun::Link { bare: true, .. } => out.bare_url_count += 1,
            InlineRun::Link {
                label, bare: false, ..
            } => {
                out.bare_url_count += bare_urls_in_plain(label);
                out.raw_id_count += raw_id_count(label);
            }
            InlineRun::Text(s) => {
                out.bare_url_count += bare_urls_in_plain(s);
                out.raw_id_count += raw_id_count(s);
            }
            InlineRun::Strong(inner) | InlineRun::Emphasis(inner) => {
                let nested = diagnostics_runs(inner);
                out.bare_url_count += nested.bare_url_count;
                out.raw_id_count += nested.raw_id_count;
            }
            InlineRun::Code(_) => {}
        }
    }
    out
}

pub(crate) fn diagnostics(source: &str) -> InlineDiagnostics {
    diagnostics_runs(&parse_inline(source))
}

pub(crate) fn raw_id_count(source: &str) -> usize {
    let bytes = source.as_bytes();
    let mut count = 0;
    let mut i = 0;
    while i < bytes.len() {
        if i > 0 && bytes[i - 1].is_ascii_hexdigit() {
            i += 1;
            continue;
        }
        let start = i;
        while i < bytes.len() && bytes[i].is_ascii_hexdigit() {
            i += 1;
        }
        let len = i - start;
        if len >= 32 {
            count += 1;
            continue;
        }
        if len == 8 && i < bytes.len() && bytes[i] == b'-' {
            let mut pos = i;
            let mut ok = true;
            for segment in [4, 4, 4, 12] {
                pos += 1;
                if pos + segment > bytes.len()
                    || !bytes[pos..pos + segment].iter().all(u8::is_ascii_hexdigit)
                {
                    ok = false;
                    break;
                }
                pos += segment;
            }
            if ok && (pos == bytes.len() || !bytes[pos].is_ascii_hexdigit()) {
                count += 1;
                i = pos;
                continue;
            }
        }
        if start == i {
            i += 1;
        }
    }
    count
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    struct Fixture {
        input: String,
        runs: Vec<FixtureRun>,
        visible: String,
        #[serde(rename = "bareUrls")]
        bare_urls: usize,
        #[serde(rename = "rawIds")]
        raw_ids: usize,
    }

    #[derive(Deserialize)]
    #[serde(untagged)]
    enum FixtureRun {
        Text { text: String },
        Code { code: String },
        Strong { strong: Vec<FixtureRun> },
        Emphasis { emphasis: Vec<FixtureRun> },
        Link { link: FixtureLink },
    }

    #[derive(Deserialize)]
    struct FixtureLink {
        label: String,
        destination: String,
    }

    fn expected(run: FixtureRun, input: &str) -> InlineRun {
        match run {
            FixtureRun::Text { text } => InlineRun::Text(text),
            FixtureRun::Code { code } => InlineRun::Code(code),
            FixtureRun::Strong { strong } => {
                InlineRun::Strong(strong.into_iter().map(|run| expected(run, input)).collect())
            }
            FixtureRun::Emphasis { emphasis } => InlineRun::Emphasis(
                emphasis
                    .into_iter()
                    .map(|run| expected(run, input))
                    .collect(),
            ),
            FixtureRun::Link { link } => InlineRun::Link {
                label: link.label,
                destination: absolute_url(&link.destination).unwrap(),
                bare: !input.contains(&format!("]({})", link.destination)),
            },
        }
    }

    #[test]
    fn background_fixture_matches_parser_and_diagnostics() {
        let fixtures: Vec<Fixture> = serde_json::from_str(include_str!(
            "../../../fixtures/synthetic/contract/v1/background-markdown.json"
        ))
        .unwrap();
        for fixture in fixtures {
            let parsed = parse_inline(&fixture.input);
            assert_eq!(
                parsed,
                fixture
                    .runs
                    .into_iter()
                    .map(|run| expected(run, &fixture.input))
                    .collect::<Vec<_>>(),
                "{}",
                fixture.input
            );
            assert_eq!(visible_text(&parsed), fixture.visible, "{}", fixture.input);
            let diagnostics = diagnostics(&fixture.input);
            assert_eq!(
                diagnostics.bare_url_count, fixture.bare_urls,
                "{}",
                fixture.input
            );
            assert_eq!(
                diagnostics.raw_id_count, fixture.raw_ids,
                "{}",
                fixture.input
            );
        }
    }

    #[test]
    fn matched_invalid_named_links_are_plain_fragments() {
        for source in [
            "[run](/workflows?run=1)",
            "[run](https://a.com https://b.com)",
        ] {
            assert_eq!(parse_inline(source), vec![InlineRun::Text(source.into())]);
        }
    }
}
