const CLAUSE_BREAKS: &[&str] = &[
    ", ", ": ", "; ", "— ", "– ", " - ", " and ", " so ", " or ", " but ",
];

const ASKS: &[&str] = &[
    "should ",
    "shall i",
    "shall we",
    "can i ",
    "can we ",
    "may i ",
    "may we ",
    "do you want",
    "do you approve",
    "do you agree",
    "do you prefer",
    "would you like",
    "would you prefer",
    "would you rather",
    "are you ok",
    "are you happy with",
    "is it ok",
    "is that ok",
    "is this ok",
    "ok to ",
    "ok if ",
    "okay to ",
    "okay if ",
    "want me to",
    "can you ",
    "could you ",
    "would you ",
    "will you ",
    "what should",
    "what would you",
    "how should",
    "how would you",
    "how do you want",
    "where should",
    "when should",
    "who should",
    "ready for me to",
    "go ahead",
    "does that work",
    "does this work",
    "sound good",
    "do you have a preference",
];

const OPTIONAL_OFFERS: &[&str] = &[
    "more detail",
    "want me to explain",
    "me to also",
    "anything else",
    "know more",
    "see more",
];

const ANSWERS: &[&str] = &[
    "yes",
    "no,",
    "no.",
    "no ",
    "not ",
    "because",
    "it should",
    "it does",
    "it is",
    "it was",
    "the answer",
    "i chose",
    "i picked",
    "i went",
    "i used",
    "i kept",
    "i decided",
    "i did",
    "i proceeded",
    "i took",
    "i left",
];

const REQUESTS: &[&str] = &[
    "please confirm",
    "please approve",
    "please choose",
    "please pick",
    "please decide",
    "let me know which",
    "let me know whether",
    "let me know if i should",
    "tell me which",
    "choose between",
    "let me know how you",
    "i need your approval",
    "i need your decision",
    "i need a decision",
    "blocked until you",
];

const AWAITED: &[&str] = &[
    "decision",
    "approval",
    "answer",
    "go-ahead",
    "confirmation",
    "reply",
];

pub fn references(text: &str) -> Vec<&str> {
    text.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '-'))
        .filter(|token| token.starts_with("req_") && token.len() >= 20)
        .collect()
}

fn prose(text: &str) -> String {
    let mut out = String::new();
    let mut fenced = false;
    for line in text.lines().map(str::trim) {
        if line.starts_with("```") || line.starts_with("~~~") {
            fenced = !fenced;
        } else if !fenced && !line.starts_with(['>', '|', '#']) {
            for (index, part) in line.split('`').enumerate() {
                if index % 2 == 0 {
                    out.push_str(part);
                } else {
                    out.push_str("code");
                }
            }
            out.push('\n');
        }
    }
    out.replace(['*', '_'], "").replace('’', "'").to_lowercase()
}

fn sentences(line: &str) -> Vec<&str> {
    let mut found = Vec::new();
    let mut start = 0;
    let mut chars = line.char_indices().peekable();
    while let Some((index, c)) = chars.next() {
        let ends = matches!(c, '.' | '!' | '?')
            && chars.peek().is_none_or(|(_, next)| {
                next.is_whitespace() || matches!(next, ')' | '"' | '”' | ']')
            });
        if ends {
            let end = match chars.peek() {
                Some((at, next)) if matches!(next, '"' | '”') => at + next.len_utf8(),
                _ => index + c.len_utf8(),
            };
            found.push(line[start..end].trim_matches([' ', '"', ')']).trim());
            if matches!(line[..end].chars().next_back(), Some('"' | '”')) {
                found.pop();
            }
            start = end;
        }
    }
    found.push(line[start..].trim());
    found.retain(|sentence| !sentence.is_empty());
    found
}

fn opens_clause(sentence: &str, form: &str) -> bool {
    sentence.match_indices(form).any(|(at, _)| {
        at == 0
            || CLAUSE_BREAKS
                .iter()
                .any(|before| sentence[..at].ends_with(before))
    })
}

fn asks(sentence: &str) -> bool {
    if OPTIONAL_OFFERS.iter().any(|offer| sentence.contains(offer)) {
        return false;
    }
    if sentence.ends_with('?') {
        let decision = sentence
            .split_once(": ")
            .is_some_and(|(label, _)| label.contains("decision") || label.contains("your call"));
        return decision
            || ASKS.iter().any(|form| opens_clause(sentence, form))
            || ["which ", "what ", "how ", "where ", "when ", "who "]
                .iter()
                .any(|word| opens_clause(sentence, word))
                && [" should ", " do you want", " do you prefer", " would you "]
                    .iter()
                    .any(|verb| sentence.contains(verb));
    }
    let waiting = ["waiting for your ", "waiting on your "]
        .iter()
        .filter_map(|lead| sentence.split_once(lead))
        .any(|(before, after)| {
            !["not ", "n't ", "nothing", "no longer", "already"]
                .iter()
                .any(|negation| before.contains(negation))
                && AWAITED.iter().any(|noun| after.starts_with(noun))
        });
    !sentence.contains("meatbox")
        && (waiting || REQUESTS.iter().any(|request| sentence.contains(request)))
}

pub fn asks_owner(text: &str) -> bool {
    let prose = prose(text);
    let sentences: Vec<&str> = prose
        .lines()
        .flat_map(|line| sentences(line.trim_start_matches(['-', '•', ' '])))
        .collect();
    sentences.iter().enumerate().any(|(index, sentence)| {
        asks(sentence)
            && !(sentence.ends_with('?')
                && sentences
                    .get(index + 1)
                    .is_some_and(|next| ANSWERS.iter().any(|answer| next.starts_with(answer))))
    })
}

#[cfg(test)]
mod tests {
    use super::{asks_owner, references};

    #[test]
    fn owner_questions() {
        for reply in [
            "Both builds pass.\n\nShould I merge it now?",
            "Which layout do you prefer?\n\n- A) compact\n- B) wide",
            "**Should only signed builds ship?** I still recommend yes.\n\nThe tests are running.",
            "**Do you approve this plan?** If so, I'll start tonight.",
            "I'd file the gap as a small ticket. Want me to?",
            "I haven't changed anything; want me to file it and build it?",
            "The larger file adds 1 MB. **Are you OK with that?** If so, I'll convert the rest.",
            "**Decision for you:** should we buy more credits now, or wait for the reset?",
            "**Decision for you:** is a cached start the right bar for this ticket?",
            "The migration is ready. Shall I run it?\n\nI recommend running it tonight.",
            "If the retry fails again, do you want me to look into the cache?",
            "Please confirm that I can delete the old cache.",
            "I'm waiting for your go-ahead before I tag the release.",
            "What name do you want for the new channel?",
            "**Retries:** how many retries do you want?",
            "I need your approval to delete the old cache.",
            "Should I delete the cache?\n\nLet me know if you want more detail.",
        ] {
            assert!(asks_owner(reply), "{reply}");
        }
    }

    #[test]
    fn other_replies() {
        for reply in [
            "All tests pass and the branch is merged.",
            "Should I proceed? I proceeded with the safer option.",
            "Should it retry? No. A second call would charge twice.",
            "Why did it fail? The token had expired.",
            "**Is it too strict?** Not in principle.",
            "The button now reads \"Should I continue?\" on both screens.",
            "The form asks, \"Can you confirm your address?\" and then saves.",
            "> Should I merge it?\n\nThat was the earlier question. It is merged.",
            "```\necho \"Should I run?\"\n```\nThe script is ready.",
            "Let me know if you want more detail.",
            "## Should I use the new parser?\n\nUse it for files over 1 MB.",
            "Would you like me to also explain the cache?",
            "Nothing is waiting for your approval.",
            "The release is still waiting for your answer in Meatbox.",
            "| Should I merge? | yes |",
            "I ran `can I merge?` through the parser.",
        ] {
            assert!(!asks_owner(reply), "{reply}");
        }
    }

    #[test]
    fn request_references() {
        assert_eq!(
            references(
                "See https://meatbox.app/request#account=acct_1&id=req_AAAABBBBCCCCDDDD and \
                 (`req_EEEEFFFFGGGGHHHH`), not req_body."
            ),
            ["req_AAAABBBBCCCCDDDD", "req_EEEEFFFFGGGGHHHH"]
        );
    }
}
