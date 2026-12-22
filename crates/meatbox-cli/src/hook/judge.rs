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

fn strip_noise(text: &str) -> String {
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
        let chars = trimmed.chars();
        for c in chars {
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
    let mut cleaned = out;
    for marker in ["https://", "http://", "meatbox://"] {
        while let Some(start) = cleaned.find(marker) {
            let end = cleaned[start..]
                .find(char::is_whitespace)
                .map_or(cleaned.len(), |offset| start + offset);
            cleaned.replace_range(start..end, " ");
        }
    }
    cleaned
}

fn option_line(line: &str) -> bool {
    let line = line.trim_start();
    line.starts_with("- ")
        || line.starts_with("* ")
        || (line.chars().next().is_some_and(|c| c.is_ascii_digit()) && line.contains('.'))
        || (line.len() >= 2
            && line.as_bytes()[1] == b')'
            && line.as_bytes()[0].is_ascii_alphabetic())
        || line.starts_with('|')
}

fn recommendation_line(line: &str) -> bool {
    let lower = line.trim().to_ascii_lowercase();
    lower.starts_with("i recommend")
        || lower.starts_with("i suggest")
        || lower.starts_with("recommend ")
        || lower.starts_with("suggest ")
}

fn quoted_prompt(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    ["says \"", "said \"", "asked \"", "prompt \"", "reads \""]
        .iter()
        .any(|marker| lower.contains(marker))
}

fn sentence_parts(line: &str) -> Vec<&str> {
    line.split_inclusive(['?', '.', '!']).collect()
}

fn has_owner_form(question: &str) -> bool {
    let lower = question.to_ascii_lowercase();
    [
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
    ]
    .iter()
    .any(|phrase| lower.contains(phrase))
}

fn answered_after_question(question: &str, remainder: &str) -> bool {
    if remainder.trim().is_empty() {
        return false;
    }
    let lower = remainder.trim_start().to_ascii_lowercase();
    lower.starts_with("yes")
        || lower.starts_with("no")
        || lower.starts_with("i ")
        || lower.starts_with("the ")
        || lower.starts_with("it ")
        || lower.starts_with("that ")
        || lower.starts_with("because ")
        || (question.to_ascii_lowercase().contains("which ") && !option_line(remainder))
}

fn candidate_question(lines: &[&str]) -> bool {
    for (line_index, line) in lines.iter().enumerate() {
        if quoted_prompt(line) {
            continue;
        }
        let parts = sentence_parts(line);
        for part in parts {
            let Some(question_mark) = part.find('?') else {
                continue;
            };
            let question = &part[..=question_mark];
            let remainder = &line[line.find('?').unwrap_or(question_mark) + 1..];
            if has_owner_form(question) {
                if !remainder.trim().is_empty() && answered_after_question(question, remainder) {
                    continue;
                }
                if line_index + 1 < lines.len() {
                    let next = lines[line_index + 1];
                    if !option_line(next)
                        && !recommendation_line(next)
                        && answered_after_question(question, next)
                    {
                        continue;
                    }
                }
                return true;
            }
        }
    }
    false
}

pub fn classify(text: &str) -> Classification {
    let cleaned = strip_noise(text);
    let lines: Vec<&str> = cleaned
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    let lower = cleaned.to_ascii_lowercase();
    if lower.contains("already waiting in meatbox") || lower.contains("request is already waiting")
    {
        return Classification::NotAQuestion;
    }
    let mut closing = Vec::new();
    for (index, line) in lines.iter().enumerate() {
        if option_line(line) || recommendation_line(line) {
            closing.push(*line);
            continue;
        }
        if line.contains('?')
            || [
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
                "waiting for your go-ahead",
                "waiting on your go-ahead",
                "choose between",
                "pick option",
            ]
            .iter()
            .any(|phrase| line.to_ascii_lowercase().contains(phrase))
        {
            closing.push(*line);
            if index + 1 == lines.len() {
                break;
            }
            let next = lines[index + 1];
            if !option_line(next)
                && !recommendation_line(next)
                && answered_after_question(line, next)
            {
                closing.pop();
            }
        }
    }
    let tail = closing.join(" ");
    let tail_lower = tail.to_ascii_lowercase();
    if candidate_question(&closing) {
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
        "waiting for your go-ahead",
        "waiting on your go-ahead",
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

#[cfg(test)]
mod tests {
    use super::{classify, Classification};

    #[test]
    fn closing_questions_are_not_limited_by_line_count() {
        let reply = (0..12)
            .map(|index| format!("Context line {index}."))
            .chain(["Should I proceed?".to_owned()])
            .collect::<Vec<_>>()
            .join("\n");
        assert_eq!(classify(&reply), Classification::UnfiledQuestion);
    }

    #[test]
    fn earlier_questions_followed_by_prose_are_not_closing_questions() {
        let reply = "Should I proceed?\nI proceeded with the safer option and recorded the result.";
        assert_eq!(classify(reply), Classification::NotAQuestion);
    }

    #[test]
    fn verifier_hold_examples_classify_as_questions() {
        for reply in [
            "Both builds pass.\n\nShould I merge it now?",
            "Which layout do you prefer?\n\n- A) compact\n- B) wide",
            "Please confirm that I can delete the old cache.",
            "Do you want the blue or the green icon?",
            "The migration is ready. Shall I run it?\n\nI recommend running it tonight.",
            "I'm waiting for your go-ahead before I tag the release.",
        ] {
            assert_eq!(classify(reply), Classification::UnfiledQuestion, "{reply}");
        }
    }
}
