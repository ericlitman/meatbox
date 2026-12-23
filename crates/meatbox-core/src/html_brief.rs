use crate::{QualityWarning, ValidationIssue};
use url::Url;

pub fn is_html_media_type(media_type: &str) -> bool {
    media_type
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .eq_ignore_ascii_case("text/html")
}

pub struct HtmlBriefReport {
    pub issues: Vec<ValidationIssue>,
    pub warnings: Vec<QualityWarning>,
}

fn entities(mut value: String) -> String {
    for (from, to) in [
        ("&amp;", "&"),
        ("&quot;", "\""),
        ("&#39;", "'"),
        ("&apos;", "'"),
    ] {
        value = value.replace(from, to);
    }
    let mut out = String::new();
    let mut rest = value.as_str();
    while let Some(start) = rest.find("&#") {
        out.push_str(&rest[..start]);
        let Some(end) = rest[start..].find(';') else {
            out.push_str(&rest[start..]);
            break;
        };
        let token = &rest[start + 2..start + end];
        let parsed = token
            .strip_prefix('x')
            .or_else(|| token.strip_prefix('X'))
            .and_then(|v| u32::from_str_radix(v, 16).ok())
            .or_else(|| token.parse().ok())
            .and_then(char::from_u32);
        if let Some(c) = parsed {
            out.push(c);
            rest = &rest[start + end + 1..];
        } else {
            out.push_str(&rest[start..start + end + 1]);
            rest = &rest[start + end + 1..];
        }
    }
    if !rest.is_empty() {
        out.push_str(rest);
    }
    out
}

fn srcset(value: &str) -> Vec<String> {
    let mut values = Vec::new();
    let bytes = value.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        while i < bytes.len() && (bytes[i].is_ascii_whitespace() || bytes[i] == b',') {
            i += 1;
        }
        if i == bytes.len() {
            break;
        }
        let start = i;
        while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let token = value[start..i].trim_end_matches(',');
        if !token.is_empty() {
            values.push(token.to_owned());
        }
        let had_trailing_comma = value[start..i].ends_with(',');
        loop {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i == bytes.len() || bytes[i] == b',' {
                i += usize::from(i < bytes.len());
                break;
            }
            let descriptor_start = i;
            let mut parens = 0usize;
            while i < bytes.len() {
                match bytes[i] {
                    b'(' => parens += 1,
                    b')' => parens = parens.saturating_sub(1),
                    b',' if parens == 0 => break,
                    b' ' | b'\t' | b'\n' | b'\r' | b'\x0c' if parens == 0 => break,
                    _ => {}
                }
                i += 1;
            }
            if had_trailing_comma && descriptor_looks_like_url(&value[descriptor_start..i]) {
                i = descriptor_start;
                break;
            }
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
        }
    }
    values
}

fn descriptor_looks_like_url(value: &str) -> bool {
    let value = value.trim();
    let descriptor = value.strip_suffix(['x', 'w', 'h']).is_some_and(|number| {
        !number.is_empty() && number.bytes().all(|byte| byte.is_ascii_digit())
    });
    !descriptor
}

fn tag_end(value: &str) -> Option<usize> {
    let bytes = value.as_bytes();
    let mut quote = None;
    for (index, byte) in bytes.iter().enumerate() {
        match (quote, byte) {
            (Some(current), value) if current == *value => quote = None,
            (None, b'\'' | b'"') => quote = Some(*byte),
            (None, b'>') => return Some(index),
            _ => {}
        }
    }
    None
}

fn attrs(tag: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let bytes = tag.as_bytes();
    let mut i = 1;
    while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'>' {
        i += 1;
    }
    while i < bytes.len() {
        while i < bytes.len() && (bytes[i].is_ascii_whitespace() || bytes[i] == b'/') {
            i += 1;
        }
        let start = i;
        while i < bytes.len()
            && !bytes[i].is_ascii_whitespace()
            && bytes[i] != b'='
            && bytes[i] != b'>'
        {
            i += 1;
        }
        if start == i {
            break;
        }
        let key = tag[start..i].to_ascii_lowercase();
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() || bytes[i] != b'=' {
            continue;
        }
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let value = if i < bytes.len() && matches!(bytes[i], b'\'' | b'"') {
            let quote = bytes[i];
            i += 1;
            let start = i;
            while i < bytes.len() && bytes[i] != quote {
                i += 1;
            }
            let value = tag[start..i].to_owned();
            i += usize::from(i < bytes.len());
            value
        } else {
            let start = i;
            while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'>' {
                i += 1;
            }
            tag[start..i].to_owned()
        };
        out.push((key, entities(value)));
    }
    out
}

pub fn inspect_html_brief(html: &str, attachment_index: usize, name: &str) -> HtmlBriefReport {
    let mut unloadable = Vec::<String>::new();
    let mut embedded = 0usize;
    let mut has_https = false;
    let mut picture = 0usize;
    let mut position = 0usize;
    while let Some(offset) = html[position..].find('<') {
        let start = position + offset;
        let rest = &html[start..];
        if rest.starts_with("<!--") {
            position = start + rest.find("-->").map_or(rest.len(), |n| n + 3);
            continue;
        }
        let Some(end) = tag_end(rest) else {
            break;
        };
        let tag = &rest[..=end];
        let lower = tag.to_ascii_lowercase();
        if lower.starts_with("<!") || lower.starts_with("<?") {
            position = start + end + 1;
            continue;
        }
        let closing = lower.starts_with("</");
        let name_start = if closing { 2 } else { 1 };
        let tag_name = lower[name_start..]
            .split(|c: char| c.is_ascii_whitespace() || c == '>' || c == '/')
            .next()
            .unwrap_or_default();
        if matches!(tag_name, "script" | "style" | "textarea" | "title") && !closing {
            let close = format!("</{tag_name}");
            position = start
                + html[start + end + 1..]
                    .to_ascii_lowercase()
                    .find(&close)
                    .map_or(html.len() - start, |n| end + 1 + n);
            continue;
        }
        if tag_name == "picture" {
            picture = if closing {
                picture.saturating_sub(1)
            } else {
                picture + 1
            };
        }
        if !closing && matches!(tag_name, "img" | "source") {
            let mut image_counted = false;
            for (key, value) in attrs(tag) {
                let values = if key == "src" {
                    vec![value]
                } else if key == "srcset" {
                    srcset(&value)
                } else {
                    continue;
                };
                for value in values {
                    let value = value.trim().to_owned();
                    if value.is_empty() {
                        continue;
                    }
                    let lower_value = value.to_ascii_lowercase();
                    if lower_value.starts_with("data:") {
                        if lower_value.starts_with("data:image/")
                            && (!image_counted && (tag_name == "img" || picture == 0))
                        {
                            embedded += 1;
                            image_counted = true;
                        }
                    } else if lower_value.starts_with("https://")
                        && Url::parse(&value)
                            .ok()
                            .and_then(|u| u.host_str().map(str::len))
                            .is_some_and(|n| n > 0)
                    {
                        has_https = true;
                    } else if !unloadable.contains(&value) {
                        unloadable.push(value);
                    }
                }
            }
        }
        position = start + end + 1;
    }
    let mut issues = Vec::new();
    if !unloadable.is_empty() {
        issues.push(ValidationIssue::new("unloadable_brief_image", format!("/evidence/attachments/{attachment_index}"), format!("HTML brief {name} contains images that cannot load: {}.", unloadable.join(", ")), "Attach images as files and use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]}. Do not embed large images because iPhone briefs are limited to 8 MiB."));
    }
    let mut warnings = Vec::new();
    if embedded >= 2 {
        warnings.push(QualityWarning {
            code: "embedded_brief_images",
            path: format!("/evidence/attachments/{attachment_index}"),
            message: "The HTML brief embeds multiple images.",
            fix: "Attach the images as files and use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]} for before/after pairs.",
        });
    }
    if has_https {
        warnings.push(QualityWarning { code: "linked_brief_images", path: format!("/evidence/attachments/{attachment_index}"), message: "Linked HTTPS images can change or disappear after the decision.", fix: "Attach linked images as files when they are evidence, using {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]} for pairs." });
    }
    HtmlBriefReport { issues, warnings }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_unloadable_and_linked_images() {
        let report = inspect_html_brief(
            r#"<img src="http://example.test/a.png"><img src="https://example.test/b.png"><a href="/ordinary">x</a>"#,
            2,
            "brief",
        );
        assert_eq!(report.issues[0].code, "unloadable_brief_image");
        assert!(report.issues[0]
            .message
            .contains("http://example.test/a.png"));
        assert_eq!(report.warnings[0].code, "linked_brief_images");
    }

    #[test]
    fn counts_embedded_images_once_in_picture() {
        let report = inspect_html_brief(
            r#"<picture><source srcset="data:image/png;base64,a"><img src="data:image/png;base64,b"></picture><img src="data:image/png;base64,c">"#,
            0,
            "brief",
        );
        assert_eq!(report.warnings[0].code, "embedded_brief_images");
    }

    #[test]
    fn parses_srcset_candidates_and_quoted_tag_values() {
        let report = inspect_html_brief(
            r#"<img srcset="data:image/png;base64,AAAA 1x, data:image/png;base64,BBBB 2x"><img srcset="https://c.test/w_200,h_100/a.png 1x"><img srcset="data:image/png;base64,AAAA, http://h.test/missed.png 2x"><img srcset="data:image/png;base64,AAAA, relative.png 2x"><img alt="Home > Settings" src="http://h.test/a.png">"#,
            0,
            "brief",
        );
        assert_eq!(report.issues.len(), 1);
        assert!(report.issues[0]
            .message
            .contains("http://h.test/missed.png"));
        assert!(report.issues[0].message.contains("relative.png"));
        assert!(report.issues[0].message.contains("http://h.test/a.png"));
        assert!(report
            .warnings
            .iter()
            .any(|warning| warning.code == "embedded_brief_images"));
        assert!(report
            .warnings
            .iter()
            .any(|warning| warning.code == "linked_brief_images"));
    }
}
