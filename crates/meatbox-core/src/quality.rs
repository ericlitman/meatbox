use crate::{Availability, DecisionRequest, InteractionSpec};
use serde::Serialize;
use std::collections::HashSet;
use url::Url;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct QualityWarning {
    pub code: &'static str,
    pub path: String,
    pub message: &'static str,
    pub fix: &'static str,
}

pub struct AuthoringDiagnostics {
    pub warnings: Vec<QualityWarning>,
}

impl AuthoringDiagnostics {
    pub fn collect(request: &DecisionRequest, html_warnings: Vec<QualityWarning>) -> Self {
        let mut warnings = request.quality_warnings();
        warnings.extend(html_warnings);
        Self { warnings }
    }
}

fn normalized(text: &str) -> String {
    text.trim_end_matches(|c: char| c.is_whitespace() || ".?!:;,…。？！".contains(c))
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn structured(text: &str) -> bool {
    let mut gap = false;
    for line in text.trim().lines().map(str::trim) {
        if line.is_empty() {
            gap = true;
            continue;
        }
        if gap {
            return true;
        }
        if let Some((marker, _)) = line.split_once(char::is_whitespace) {
            if matches!(
                marker,
                "-" | "*" | "+" | "•" | "#" | "##" | "###" | "####" | "#####" | "######"
            ) || marker.strip_suffix(['.', ')']).is_some_and(digits)
            {
                return true;
            }
        }
    }
    false
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|c| c.is_ascii_digit())
}

fn filename(s: &str) -> Option<(&str, &str)> {
    let (stem, ext) = s.trim().rsplit_once('.')?;
    (!stem.is_empty()
        && !stem.contains(['/', '\\'])
        && !ext.is_empty()
        && ext.bytes().all(|c| c.is_ascii_alphanumeric()))
    .then_some((stem, ext))
}

fn generated(s: &str) -> bool {
    let Some((stem, ext)) = filename(s) else {
        return false;
    };
    let stem = stem.to_ascii_lowercase();
    let hex = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_hexdigit());
    if ext.eq_ignore_ascii_case("html")
        && ["ui-brief-", "brief-"]
            .iter()
            .any(|prefix| stem.strip_prefix(prefix).is_some_and(hex))
    {
        return true;
    }
    if stem.len() == 64 && hex(&stem)
        || stem.split('-').map(str::len).eq([8, 4, 4, 4, 12]) && stem.split('-').all(hex)
    {
        return true;
    }
    if ["img_", "dsc_", "pxl_"].iter().any(|prefix| {
        stem.strip_prefix(prefix)
            .is_some_and(|s| s.split('_').all(digits))
    }) {
        return true;
    }
    ["screenshot", "screen shot"].iter().any(|prefix| {
        stem.strip_prefix(prefix).is_some_and(|suffix| {
            suffix
                .trim_start_matches([' ', '-', '_'])
                .starts_with(|c: char| c.is_ascii_digit())
                && suffix.bytes().filter(u8::is_ascii_digit).count() >= 8
        })
    })
}

fn absolute_url(value: &str) -> Option<Url> {
    let value = value.trim();
    if value.is_empty() || value.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let target = value.get(value.find(':')? + 1..)?;
    if target.is_empty() || target.bytes().all(|byte| byte == b'/') {
        return None;
    }
    let url = Url::parse(value).ok()?;
    if matches!(url.scheme(), "http" | "https") && url.host_str().is_none_or(str::is_empty) {
        return None;
    }
    Some(url)
}

#[derive(Default)]
struct VisibleMarkdown {
    visible: String,
    bare_urls: Vec<String>,
}

fn scan_visible_markdown(text: &str) -> VisibleMarkdown {
    let chars: Vec<char> = text.chars().collect();
    let mut out = VisibleMarkdown::default();
    let mut next_close = vec![None; chars.len()];
    let mut latest_close = None;
    for i in (0..chars.len()).rev() {
        if chars[i] == ']' {
            latest_close = Some(i);
        }
        next_close[i] = latest_close;
    }
    let mut i = 0;
    let mut code = false;
    while i < chars.len() {
        if chars[i] == '`' {
            code = !code;
            out.visible.push(chars[i]);
            i += 1;
            continue;
        }
        if !code && chars[i] == '[' {
            if let Some(close) = next_close[i] {
                if close + 1 < chars.len() && chars[close + 1] == '(' {
                    let mut depth = 1;
                    let mut end = close + 2;
                    while end < chars.len() {
                        if chars[end] == '(' {
                            depth += 1;
                        }
                        if chars[end] == ')' {
                            depth -= 1;
                            if depth == 0 {
                                break;
                            }
                        }
                        end += 1;
                    }
                    if end < chars.len() {
                        let destination: String = chars[close + 2..end].iter().collect();
                        let label: String = chars[i + 1..close].iter().collect();
                        let label = label.trim();
                        let valid_label = !label.is_empty()
                            && !label.contains(['[', ']'])
                            && !label.contains(['\n', '\r']);
                        if valid_label && absolute_url(&destination).is_some() {
                            let label_scan = scan_visible_markdown(label);
                            out.visible.push_str(&label_scan.visible);
                            out.bare_urls.extend(label_scan.bare_urls);
                            i = end + 1;
                            continue;
                        }
                    }
                }
            }
        }
        if !code
            && (i == 0 || !chars[i - 1].is_ascii_alphanumeric() && chars[i - 1] != '_')
            && chars[i].is_ascii_alphabetic()
        {
            let mut colon = i + 1;
            while colon < chars.len()
                && (chars[colon].is_ascii_alphanumeric() || "+-.".contains(chars[colon]))
            {
                colon += 1;
            }
            if colon + 2 < chars.len() && chars[colon..colon + 3] == [':', '/', '/'] {
                let mut end = colon + 3;
                let mut depth = 0;
                while end < chars.len() && !chars[end].is_whitespace() {
                    if matches!(chars[end], '"' | '\'' | '>') {
                        break;
                    }
                    if chars[end] == '(' {
                        depth += 1;
                    }
                    if chars[end] == ')' {
                        if depth == 0 {
                            break;
                        }
                        depth -= 1;
                    }
                    end += 1;
                }
                let mut destination: String = chars[i..end].iter().collect();
                while destination
                    .chars()
                    .last()
                    .is_some_and(|c| ".,!?;:…？！".contains(c))
                {
                    destination.pop();
                }
                if let Some(url) = absolute_url(&destination) {
                    let label = if matches!(url.scheme(), "http" | "https") {
                        url.host_str()
                            .unwrap_or(url.scheme())
                            .trim_start_matches("www.")
                            .to_ascii_lowercase()
                    } else {
                        url.scheme().to_ascii_lowercase()
                    };
                    out.visible.push_str(&label);
                    let length = destination.chars().count();
                    out.bare_urls.push(destination);
                    i += length;
                    continue;
                }
            }
        }
        out.visible.push(chars[i]);
        i += 1;
    }
    out
}

fn raw_id_count(value: &str) -> usize {
    let chars: Vec<char> = value.chars().collect();
    let mut count = 0;
    let mut code = false;
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '`' {
            code = !code;
            i += 1;
            continue;
        }
        if code {
            i += 1;
            continue;
        }
        let mut offset = i;
        let mut valid_uuid = i == 0 || !chars[i - 1].is_ascii_hexdigit();
        for (segment, length) in [8, 4, 4, 4, 12].into_iter().enumerate() {
            let end = offset + length;
            if end > chars.len() || !chars[offset..end].iter().all(char::is_ascii_hexdigit) {
                valid_uuid = false;
                break;
            }
            offset = end;
            if segment < 4 {
                if offset >= chars.len() || chars[offset] != '-' {
                    valid_uuid = false;
                    break;
                }
                offset += 1;
            }
        }
        if valid_uuid && (offset == chars.len() || !chars[offset].is_ascii_hexdigit()) {
            count += 1;
        }
        if chars[i].is_ascii_hexdigit() {
            let start = i;
            while i < chars.len() && chars[i].is_ascii_hexdigit() {
                i += 1;
            }
            if i - start >= 32 {
                count += 1;
            }
            continue;
        }
        i += 1;
    }
    count
}

fn consequential(text: &str) -> bool {
    let text = text.to_lowercase();
    let words: Vec<_> = text
        .split(|c: char| !c.is_alphanumeric() && !matches!(c, '\'' | '’'))
        .filter(|w| !w.is_empty())
        .collect();
    words.iter().enumerate().any(|(i, _)| {
        if let [.., prev] = &words[..i] {
            if matches!(*prev, "no" | "not" | "never" | "without" | "avoid")
                || prev.ends_with("n't")
                || prev.ends_with("n’t")
            {
                return false;
            }
        }
        matches!(
            &words[i..],
            [
                "delete" | "wipe" | "destroy" | "revoke" | "purchase" | "spend" | "charge",
                ..
            ] | ["deploy", "to", "production", ..]
                | ["drop", "database", ..]
                | ["drop", "the", "database", ..]
                | ["publish", "publicly", ..]
                | ["publish", _, "publicly", ..]
                | ["publish", "the", _, "publicly", ..]
                | ["publicly", "publish", ..]
                | ["make", "public", ..]
                | ["make", _, "public", ..]
                | ["make", "the", _, "public", ..]
                | ["publish", "to", "the", "public", ..]
        )
    })
}

impl DecisionRequest {
    pub fn quality_warnings(&self) -> Vec<QualityWarning> {
        let mut warnings = vec![];
        let mut warn = |code, path, message, fix| {
            warnings.push(QualityWarning {
                code,
                path,
                message,
                fix,
            });
        };
        let p = &self.presentation;
        let question = normalized(&p.question);
        let summary = p.summary.as_deref().unwrap_or_default().trim();
        if summary.chars().count() > 240 && !structured(summary) {
            let body = normalized(summary);
            let distinct = [&p.lead, &p.context].into_iter().flatten().any(|s| {
                let s = normalized(s);
                !s.is_empty() && s != question && s != body
            });
            if !distinct {
                warn(
                    "unstructured_summary",
                    "/presentation/summary".into(),
                    "The summary is one long block.",
                    "Add a distinct lead or split the summary into paragraphs or a list.",
                );
            }
        }
        let context = p.context.as_deref().unwrap_or_default().trim();
        let visible_context = scan_visible_markdown(context).visible;
        if visible_context.chars().count() > 240 && !structured(context) {
            warn(
                "unstructured_context",
                "/presentation/context".into(),
                "The context is one long block.",
                "Split the context into Markdown paragraphs, headings or lists, or attach \
                 an HTML brief.",
            );
        }
        for (path, value) in [
            ("/presentation/question", p.question.as_str()),
            ("/presentation/lead", p.lead.as_deref().unwrap_or_default()),
            (
                "/presentation/summary",
                p.summary.as_deref().unwrap_or_default(),
            ),
            (
                "/presentation/context",
                p.context.as_deref().unwrap_or_default(),
            ),
        ] {
            let scanned = scan_visible_markdown(value);
            for _ in scanned.bare_urls {
                warn(
                    "bare_url",
                    path.into(),
                    "This field contains a bare URL.",
                    "Use a named Markdown link such as [the relevant item](absolute-url).",
                );
            }
            for _ in 0..raw_id_count(&scanned.visible) {
                warn(
                    "raw_id",
                    path.into(),
                    "This field contains a raw ID.",
                    "Use a named Markdown link such as [the relevant item](absolute-url).",
                );
            }
        }
        if !matches!(self.interaction, InteractionSpec::Artifact(_))
            && matches!(
                question.as_str(),
                "ship"
                    | "approve"
                    | "which one"
                    | "what do you think"
                    | "should we proceed"
                    | "proceed"
                    | "thoughts"
                    | "ok"
                    | "looks good"
                    | "which"
            )
        {
            warn(
                "vague_question",
                "/presentation/question".into(),
                "The question omits the subject.",
                "Name the action or outcome to decide.",
            );
        }
        for (i, a) in self.evidence.attachments.iter().enumerate() {
            for (key, value) in [
                ("label", a.label.as_deref().unwrap_or_default()),
                ("accessibleDescription", a.accessible_description.as_str()),
            ] {
                if generated(value) {
                    warn(
                        "generated_filename",
                        format!("/evidence/attachments/{i}/{key}"),
                        "This field shows a generated filename.",
                        "Describe the evidence in terms the reader will recognize.",
                    );
                } else if key == "accessibleDescription"
                    && matches!(a.availability, Availability::Present(_))
                {
                    let description = normalized(value);
                    if description == normalized(a.id.as_str())
                        || matches!(
                            description.as_str(),
                            "" | "attachment"
                                | "file"
                                | "image"
                                | "screenshot"
                                | "photo"
                                | "brief"
                                | "html brief"
                                | "n/a"
                                | "placeholder"
                        )
                        || (!value.trim().contains(char::is_whitespace)
                            && filename(value).is_some())
                    {
                        warn(
                            "unhelpful_description",
                            format!("/evidence/attachments/{i}/{key}"),
                            "The description gives no useful detail.",
                            "State what the evidence shows and why it matters to the decision.",
                        );
                    }
                }
            }
        }
        let has_risk = p.if_wrong.as_ref().is_some_and(|s| !s.trim().is_empty());
        let has_recovery = p.to_undo.as_ref().is_some_and(|s| !s.trim().is_empty());
        let mut action = has_risk != has_recovery;
        match &self.interaction {
            InteractionSpec::Permission(_) => action = true,
            InteractionSpec::Choice(spec) => {
                let mut grouped = HashSet::new();
                if let Some(manifest) = &spec.comparison_manifest {
                    for pair in &manifest.pairs {
                        grouped.extend(pair.before_attachment_id.iter());
                        grouped.extend(pair.after_attachment_id.iter());
                    }
                }
                for choice in &spec.choices {
                    grouped.extend(choice.attachment_ids.iter());
                }
                let ungrouped = self
                    .evidence
                    .attachments
                    .iter()
                    .filter(|a| matches!(a.availability, Availability::Present(_)))
                    .filter(|a| {
                        a.media_type
                            .split(';')
                            .next()
                            .unwrap_or_default()
                            .starts_with("image/")
                    })
                    .filter(|a| !grouped.contains(&a.id))
                    .count();
                if ungrouped >= 2 {
                    warn(
                        "ungrouped_images",
                        "/evidence/attachments".into(),
                        "Multiple present images belong to no comparison pair or choice.",
                        "Use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]} for pairs or choices[].attachmentIds for alternatives.",
                    );
                }
                let mut effects = HashSet::new();
                for (i, choice) in spec.choices.iter().enumerate() {
                    let effect = normalized(&choice.effect);
                    let repeats_label = effect == normalized(&choice.label);
                    if effect.is_empty() || !effects.insert(effect) || repeats_label {
                        warn(
                            "repeated_effect",
                            format!("/interaction/choices/{i}/effect"),
                            "The effect does not distinguish this choice.",
                            "Describe the specific result of selecting this option.",
                        );
                    }
                    action =
                        action || consequential(&choice.label) || consequential(&choice.effect);
                }
            }
            InteractionSpec::Response(spec) => {
                action = action
                    || spec
                        .prompt_hint
                        .iter()
                        .chain(spec.suggested_next_steps.iter().flatten())
                        .any(|s| consequential(s));
            }
            InteractionSpec::BuildCheck(_) => {}
            _ => return warnings,
        }
        if action
            || consequential(&p.question)
            || [&p.title, &p.lead, &p.summary, &p.context]
                .into_iter()
                .flatten()
                .any(|s| consequential(s))
        {
            if !has_risk {
                warn(
                    "missing_risk",
                    "/presentation/ifWrong".into(),
                    "The downside is unclear.",
                    "Explain what could go wrong if approved.",
                );
            }
            if !has_recovery {
                warn(
                    "missing_recovery",
                    "/presentation/toUndo".into(),
                    "The recovery plan is unclear.",
                    "Describe how to reverse the action or what is irreversible.",
                );
            }
        }
        warnings
    }
}

#[cfg(test)]
mod tests {
    use super::{absolute_url, scan_visible_markdown};
    use crate::*;
    use serde_json::json;

    fn choice() -> DecisionRequest {
        let mut r: DecisionRequest = serde_json::from_str(include_str!(
            "../../../skills/meatbox/references/examples/single_choice.json"
        ))
        .unwrap();
        r.presentation.context = None;
        r.presentation.if_wrong = None;
        r.presentation.to_undo = None;
        r
    }

    fn codes(r: &DecisionRequest) -> Vec<&'static str> {
        r.quality_warnings().into_iter().map(|w| w.code).collect()
    }

    #[test]
    fn malformed_named_links_keep_visible_urls() {
        for source in [
            "[](https://valid.example)",
            "[https://example.com](https://valid.example)",
            "[see [https://example.com](https://valid.example)",
        ] {
            let scanned = scan_visible_markdown(source);
            assert!(
                scanned
                    .bare_urls
                    .iter()
                    .any(|url| url == "https://valid.example")
                    || scanned
                        .bare_urls
                        .iter()
                        .any(|url| url == "https://example.com"),
                "{source}"
            );
        }
        for source in ["foo:", "foo://", "mailto:"] {
            assert!(absolute_url(source).is_none(), "{source}");
        }
    }

    #[test]
    fn summary_structure() {
        let mut r = choice();
        let long = "界".repeat(241);
        for (summary, lead, context, warn) in [
            (format!(" {} ", "界".repeat(240)), "", "", false),
            (long.clone(), "  ", "\n", true),
            (
                long.clone(),
                "WHICH interval should the mobile chart use!",
                &long,
                true,
            ),
            (long.clone(), "One day was offline.", "", false),
            (long.clone(), "", "One day was offline.", false),
            (format!("{long}\nordinary wrapping"), "", "", true),
            (format!("{long}\n \nNext paragraph"), "", "", false),
            (format!("{long}\n- First"), "", "", false),
            (format!("## Heading\n{long}"), "", "", false),
            (format!("1. First\n{long}"), "", "", false),
        ] {
            r.presentation.summary = Some(summary);
            r.presentation.lead = Some(lead.into());
            r.presentation.context = Some(context.into());
            assert_eq!(
                codes(&r).contains(&"unstructured_summary"),
                warn,
                "{lead} {context}"
            );
        }
    }

    #[test]
    fn context_structure() {
        let mut r = choice();
        r.presentation.lead = Some("One day was offline.".into());
        r.presentation.summary = Some("The chart shows seven days.".into());
        let long = "界".repeat(241);
        let warning = QualityWarning {
            code: "unstructured_context",
            path: "/presentation/context".into(),
            message: "The context is one long block.",
            fix: "Split the context into Markdown paragraphs, headings or lists, or attach \
                 an HTML brief.",
        };
        for (context, warn) in [
            (None, false),
            (Some("Short.".into()), false),
            (Some("界".repeat(240)), false),
            (Some(format!(" \n{}\t ", "界".repeat(240))), false),
            (Some(long.clone()), true),
            (Some(format!("{long}\nordinary wrapping")), true),
            (Some(format!("{long}\n \nNext paragraph")), false),
            (Some(format!("## Heading\n{long}")), false),
            (Some(format!("{long}\n- First")), false),
            (Some(format!("1. First\n{long}")), false),
            (
                Some(format!("[short](https://example.com/{})", "a".repeat(500))),
                false,
            ),
            (
                Some(format!("[{}](https://example.com)", "界".repeat(241))),
                true,
            ),
        ] {
            r.presentation.context = context;
            let expected = if warn { vec![warning.clone()] } else { vec![] };
            assert_eq!(
                r.quality_warnings(),
                expected,
                "{:?}",
                r.presentation.context
            );
        }
    }

    #[test]
    fn markdown_link_diagnostics_cover_visible_fields_and_ids() {
        let uuid = "123e4567-e89b-12d3-a456-426614174000";
        let hex = "0123456789abcdef0123456789abcdef01234567";
        let values = [
            (
                "/presentation/question",
                format!("See https://example.com and {uuid}"),
            ),
            ("/presentation/lead", format!("See id:{uuid}")),
            ("/presentation/summary", format!("See commit:{hex}")),
            ("/presentation/context", format!("See run-{hex}")),
        ];
        let mut r = choice();
        r.presentation.question = values[0].1.clone();
        r.presentation.lead = Some(values[1].1.clone());
        r.presentation.summary = Some(values[2].1.clone());
        r.presentation.context = Some(values[3].1.clone());
        let warnings = r.quality_warnings();
        for (path, _) in values {
            assert!(
                warnings.iter().any(|warning| warning.path == path),
                "{path}"
            );
        }
        assert!(warnings.iter().any(|warning| warning.code == "bare_url"));
        assert!(warnings.iter().any(|warning| warning.code == "raw_id"));
        assert!(warnings
            .iter()
            .all(|warning| warning.fix.contains("named Markdown link")));

        for value in [
            format!("0X{hex}"),
            format!("sha512:{hex}{hex}{hex}"),
            format!("{uuid}-retry"),
        ] {
            r.presentation.context = Some(value);
            assert!(codes(&r).contains(&"raw_id"));
        }
        r.presentation.question = "Which interval?".into();
        r.presentation.lead = Some("A concise lead.".into());
        r.presentation.summary = Some("A concise summary.".into());
        r.presentation.context = Some(format!("[the commit](https://example.com/{uuid})"));
        assert!(!codes(&r).contains(&"raw_id"));
        r.presentation.context = Some("[https://example.com](https://example.com)".into());
        assert!(codes(&r).contains(&"bare_url"));
        r.presentation.context = Some("[run](https://example.com".into());
        assert!(codes(&r).contains(&"bare_url"));
        for record in [
            include_str!("../../../skills/meatbox/references/examples/artifact.json"),
            include_str!("../../../skills/meatbox/references/examples/blinded_study.json"),
            include_str!("../../../skills/meatbox/references/examples/media_review.json"),
            include_str!("../../../skills/meatbox/references/examples/multi_select.json"),
        ] {
            let mut request: DecisionRequest = serde_json::from_str(record).unwrap();
            request.presentation.question = "Choose an outcome.".into();
            request.presentation.lead = Some("A lead.".into());
            request.presentation.summary = Some("A summary.".into());
            request.presentation.context = Some("https://example.com".into());
            assert!(codes(&request).contains(&"bare_url"));
        }
    }

    #[test]
    fn questions_and_consequences() {
        let mut r = choice();
        for question in [
            "Ship?",
            "APPROVE!",
            " Which   one? ",
            "What do you think?",
            "Should we proceed?",
        ] {
            r.presentation.question = question.into();
            assert_eq!(codes(&r), ["vague_question"]);
        }
        for question in [
            "Ship build 14?",
            "Approve the order?",
            "Replace production release notes?",
            "どの色？",
            "Do not delete",
            "Never wipe",
            "Don't charge",
            "No purchase",
            "Without a deployment",
            "Recharge?",
            "Deleted items?",
        ] {
            r.presentation.question = question.into();
            assert!(codes(&r).is_empty(), "{question}");
        }
        for action in [
            "Delete",
            "Wipe",
            "Destroy",
            "Revoke",
            "Purchase",
            "Spend",
            "Charge",
            "DEPLOY to production",
            "Drop database",
            "Publish publicly",
            "Publish the report publicly",
            "Make the repository public",
        ] {
            r.presentation.question = format!("{action} now?");
            assert_eq!(codes(&r), ["missing_risk", "missing_recovery"], "{action}");
        }
        r.interaction = InteractionSpec::Response(ResponseSpec {
            prompt_hint: None,
            suggested_next_steps: None,
            allow_wrap_up: None,
        });
        assert_eq!(codes(&r), ["missing_risk", "missing_recovery"]);
        r.presentation.question = "Which interval?".into();
        r.presentation.if_wrong = Some("Loss".into());
        assert_eq!(codes(&r), ["missing_recovery"]);
        r.presentation.to_undo = Some("Restore".into());
        r.presentation.if_wrong = None;
        assert_eq!(codes(&r), ["missing_risk"]);
        let mut grant: DecisionRequest = serde_json::from_str(include_str!(
            "../../../skills/meatbox/references/examples/permission.json"
        ))
        .unwrap();
        grant.presentation.if_wrong = None;
        grant.presentation.to_undo = None;
        assert_eq!(codes(&grant), ["missing_risk", "missing_recovery"]);
        let mut build: DecisionRequest = serde_json::from_str(include_str!(
            "../../../skills/meatbox/references/examples/approval.json"
        ))
        .unwrap();
        assert!(codes(&build).is_empty());
        build.presentation.question = "Deploy to production now?".into();
        assert_eq!(codes(&build), ["missing_risk", "missing_recovery"]);
        for record in [
            include_str!("../../../skills/meatbox/references/examples/artifact.json"),
            include_str!("../../../skills/meatbox/references/examples/blinded_study.json"),
            include_str!("../../../skills/meatbox/references/examples/media_review.json"),
            include_str!("../../../skills/meatbox/references/examples/multi_select.json"),
        ] {
            let mut r: DecisionRequest = serde_json::from_str(record).unwrap();
            r.presentation.question = "Delete the database?".into();
            assert!(codes(&r).is_empty());
            if matches!(r.interaction, InteractionSpec::Artifact(_)) {
                r.presentation.question = "Ship?".into();
                assert!(codes(&r).is_empty());
            }
        }
    }

    #[test]
    fn attachment_names() {
        let mut r: DecisionRequest = serde_json::from_str(include_str!(
            "../../../skills/meatbox/references/examples/permission.json"
        ))
        .unwrap();
        for (description, expected) in [
            ("ui-brief-abcd.html", "generated_filename"),
            ("brief-123.html", "generated_filename"),
            (
                "7f77e533-b439-4e8f-b43f-df027276a1a0.png",
                "generated_filename",
            ),
            (&format!("{}.png", "a".repeat(64)), "generated_filename"),
            ("IMG_0241.JPG", "generated_filename"),
            ("DSC_1001.jpeg", "generated_filename"),
            ("PXL_20261113_210000.png", "generated_filename"),
            (
                "Screenshot 2026-12-19 at 4.15.30 PM.png",
                "generated_filename",
            ),
            ("architecture.png", "unhelpful_description"),
            ("a", "unhelpful_description"),
            ("   ", "unhelpful_description"),
            ("Image.", "unhelpful_description"),
            ("A diagram of the queue.", ""),
            ("Queue layout in architecture.png", ""),
            ("The file IMG_0241.JPG shows the queue.", ""),
        ] {
            let a = &mut r.evidence.attachments[0];
            a.label = Some("architecture.png".into());
            a.accessible_description = description.into();
            assert_eq!(
                codes(&r),
                if expected.is_empty() {
                    vec![]
                } else {
                    vec![expected]
                },
                "{description}"
            );
        }
        r.evidence.attachments[0].availability = Availability::Missing(MissingMedia {
            reason: "Lost".into(),
        });
        r.evidence.attachments[0].accessible_description.clear();
        assert!(codes(&r).is_empty());
    }

    #[test]
    fn warns_on_two_present_ungrouped_images() {
        let base: serde_json::Value = serde_json::from_str(include_str!(
            "../../../skills/meatbox/references/examples/single_choice.json"
        ))
        .unwrap();
        let present = serde_json::json!({
            "kind":"present","digest":format!("sha256:{}", "a".repeat(64)),"byteSize":1});
        let missing = serde_json::json!({"kind":"missing","reason":"Not captured"});
        let pair = serde_json::json!({"comparisonManifest":{"pairs":[{"id":"p","name":"Phone",
            "beforeAttachmentId":"image-0","afterAttachmentId":"image-1","isException":false}]}});
        let none = serde_json::json!({});
        let response = serde_json::json!({"kind":"response"});
        let cases = [
            ("no images", vec![], &none, false, false),
            ("one image", vec![&present], &none, false, false),
            ("two images", vec![&present, &present], &none, false, true),
            ("one missing", vec![&present, &missing], &none, false, false),
            ("paired", vec![&present, &present], &pair, false, false),
            ("pair and one image", vec![&present; 3], &pair, false, false),
            ("pair and two images", vec![&present; 4], &pair, false, true),
            (
                "attached to a choice",
                vec![&present, &present],
                &none,
                true,
                false,
            ),
            (
                "response",
                vec![&present, &present],
                &response,
                false,
                false,
            ),
        ];
        for (case, images, interaction, on_choice, warns) in cases {
            let mut value = base.clone();
            let ids: Vec<_> = (0..images.len()).map(|i| format!("image-{i}")).collect();
            value["evidence"]["attachments"] = ids
                .iter()
                .zip(images)
                .map(|(id, availability)| {
                    serde_json::json!({"id":id,"mediaType":"image/png","label":id,
                        "accessibleDescription":"Chart","blindSafe":false,
                        "availability":availability})
                })
                .collect();
            if on_choice {
                value["interaction"]["choices"][0]["attachmentIds"] = serde_json::json!(ids);
            }
            if interaction.get("kind").is_some() {
                value["interaction"] = interaction.clone();
            } else if let Some(manifest) = interaction.get("comparisonManifest") {
                value["interaction"]["comparisonManifest"] = manifest.clone();
            }
            let request: DecisionRequest = serde_json::from_value(value).unwrap();
            let found = request
                .quality_warnings()
                .into_iter()
                .find(|warning| warning.code == "ungrouped_images");
            assert_eq!(found.is_some(), warns, "{case}");
            assert!(
                found.is_none_or(|warning| warning.fix.contains("comparisons")),
                "{case}"
            );
        }
    }

    #[test]
    fn ordered_advice_does_not_change_validation_or_content() {
        let mut r = choice();
        r.presentation.question = "Ship?".into();
        r.presentation.summary = Some("界".repeat(241));
        let InteractionSpec::Choice(spec) = &mut r.interaction else {
            unreachable!()
        };
        spec.choices[0].label = "Delete old data".into();
        spec.choices[0].effect = " delete old  DATA! ".into();
        spec.choices[1].effect = "Delete old data.".into();
        let mut third = spec.choices[1].clone();
        third.id = "other".into();
        third.effect.clear();
        spec.choices.push(third);
        let grant: DecisionRequest = serde_json::from_str(include_str!(
            "../../../skills/meatbox/references/examples/permission.json"
        ))
        .unwrap();
        r.evidence = grant.evidence;
        r.evidence.attachments[0].label = Some("brief-cafe.html".into());
        r.evidence.attachments[0].accessible_description = "attachment".into();
        r.revision.content_digest = canonical_content_digest(&r).unwrap();
        let raw = json!(r);
        let at = r.revision.updated_at;
        let r = checked_request(&raw, at).unwrap();
        let warnings = r.quality_warnings();
        assert_eq!(
            warnings
                .iter()
                .map(|w| (w.code, w.path.as_str()))
                .collect::<Vec<_>>(),
            [
                ("unstructured_summary", "/presentation/summary"),
                ("vague_question", "/presentation/question"),
                ("generated_filename", "/evidence/attachments/0/label"),
                (
                    "unhelpful_description",
                    "/evidence/attachments/0/accessibleDescription"
                ),
                ("repeated_effect", "/interaction/choices/0/effect"),
                ("repeated_effect", "/interaction/choices/1/effect"),
                ("repeated_effect", "/interaction/choices/2/effect"),
                ("missing_risk", "/presentation/ifWrong"),
                ("missing_recovery", "/presentation/toUndo"),
            ]
        );
        assert!(warnings
            .iter()
            .all(|w| !w.message.is_empty() && !w.fix.is_empty()));
        assert_eq!(json!(r), raw);
        assert!(validate_publish(&raw, at).is_empty());
        assert_eq!(
            canonical_content_digest(&r).unwrap(),
            r.revision.content_digest
        );
    }
}
