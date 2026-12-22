#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Classification {
    NotAQuestion,
    UnfiledQuestion,
}

pub fn references(text: &str) -> Vec<String> {
    let mut found = Vec::new();
    for token in text.split(|c: char| c.is_whitespace() || matches!(c, ')' | ']' | '>' | ',' | ';'))
    {
        if token.starts_with("req_")
            && token.len() >= 20
            && token[4..]
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            found.push(token.to_owned());
        }
        for marker in ["meatbox.app/request#", "meatbox://request?"] {
            if let Some(pos) = token.find(marker) {
                if let Some(id) = token[pos + marker.len()..]
                    .split('&')
                    .find_map(|pair| pair.strip_prefix("id="))
                {
                    found.push(id.trim_end_matches(['.', ')', ']']).to_owned());
                }
            }
        }
    }
    found
}

fn clean(text: &str) -> String {
    let mut out = String::new();
    let mut fenced = false;
    let mut inline = false;
    for line in text.lines() {
        let trimmed = line.trim_start();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            fenced = !fenced;
            continue;
        }
        if fenced || trimmed.starts_with('>') {
            continue;
        }
        for c in trimmed.chars() {
            if c == '`' {
                inline = !inline;
                continue;
            }
            if !inline {
                out.push(c);
            }
        }
        out.push('\n');
    }
    out
}

pub fn classify(text: &str) -> Classification {
    let cleaned = clean(text);
    let lower = cleaned.to_ascii_lowercase();
    if lower.contains("already waiting in meatbox") || lower.contains("request is already waiting")
    {
        return Classification::NotAQuestion;
    }
    let optional = [
        "let me know if you want",
        "let me know if you need",
        "let me know if you'd like",
        "want more detail",
        "want me to explain",
        "would you like me to also",
        "if you'd like, i can",
        "happy to",
        "feel free to",
        "need anything else?",
        "anything else?",
    ];
    if optional.iter().any(|phrase| lower.contains(phrase)) {
        return Classification::NotAQuestion;
    }
    let lines: Vec<&str> = cleaned
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    let tail = lines
        .iter()
        .rev()
        .take(8)
        .copied()
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect::<Vec<_>>()
        .join(" ");
    let tail_lower = tail.to_ascii_lowercase();
    let asks = [
        "should i",
        "shall i",
        "can i",
        "may i",
        "do you want",
        "would you like",
        "which ",
        "what should",
        "how would you",
        "ready for me to",
        "want me to proceed",
        "ok to",
        "go ahead",
        "confirm",
        "approve",
    ];
    if tail.contains('?') && asks.iter().any(|phrase| tail_lower.contains(phrase)) {
        return Classification::UnfiledQuestion;
    }
    let narrow = [
        "please confirm",
        "please approve",
        "please choose",
        "please pick",
        "let me know which",
        "let me know whether",
        "let me know if i should",
        "waiting for your decision",
        "waiting on your decision",
        "waiting for your approval",
        "waiting on your approval",
        "choose between",
        "pick option",
    ];
    if narrow.iter().any(|phrase| tail_lower.contains(phrase)) {
        return Classification::UnfiledQuestion;
    }
    if tail.ends_with('?') && (tail_lower.contains(" or ") || tail_lower.contains("which ")) {
        return Classification::UnfiledQuestion;
    }
    Classification::NotAQuestion
}
