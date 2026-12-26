use crate::{comparisons::inspect_image, QualityWarning, ValidationIssue};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::io::Cursor;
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

fn opens_tag(value: &str) -> bool {
    value
        .as_bytes()
        .get(1)
        .is_some_and(|byte| byte.is_ascii_alphabetic() || matches!(byte, b'/' | b'!' | b'?'))
}

fn tag_end(value: &str) -> Option<usize> {
    let mut quote = None;
    let mut starts_value = false;
    for (index, byte) in value.bytes().enumerate() {
        match (quote, byte) {
            (Some(current), byte) if current == byte => quote = None,
            (Some(_), _) => {}
            (None, b'\'' | b'"') if starts_value => quote = Some(byte),
            (None, b'>') => return Some(index),
            _ => {}
        }
        if !byte.is_ascii_whitespace() {
            starts_value = quote.is_none() && byte == b'=';
        }
    }
    None
}

fn closing_tag(value: &str, name: &str) -> Option<usize> {
    value
        .match_indices("</")
        .map(|(index, _)| index)
        .find(|index| {
            let rest = &value.as_bytes()[index + 2..];
            rest.get(..name.len())
                .is_some_and(|found| found.eq_ignore_ascii_case(name.as_bytes()))
                && rest
                    .get(name.len())
                    .is_some_and(|byte| byte.is_ascii_whitespace() || matches!(byte, b'/' | b'>'))
        })
}

pub fn embedded_brief_images(path: String) -> QualityWarning {
    QualityWarning {
        code: "embedded_brief_images",
        path,
        message: "The HTML brief embeds multiple images.",
        fix: "Attach the images as files and use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]} for before/after pairs.",
    }
}

pub fn linked_brief_images(path: String) -> QualityWarning {
    QualityWarning {
        code: "linked_brief_images",
        path,
        message: "Linked HTTPS images can change or disappear after the decision.",
        fix: "Attach linked images as files when they are evidence, using {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]} for pairs.",
    }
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
        out.push((key, value));
    }
    out
}

fn supported_data_image(uri: &str) -> bool {
    let Some((head, payload)) = uri.split_once(',') else {
        return false;
    };
    let Ok(bytes) = STANDARD.decode(payload) else {
        return false;
    };
    let Some(info) = inspect_image(&mut Cursor::new(&bytes), bytes.len() as u64) else {
        return false;
    };
    let complete = match info.media_type {
        "image/png" => bytes.ends_with(b"\0\0\0\0IEND\xaeB`\x82"),
        "image/jpeg" => bytes.ends_with(&[0xff, 0xd9]),
        "image/webp" => true,
        _ => false,
    };
    complete
        && head.eq_ignore_ascii_case(&format!("data:{};base64", info.media_type))
        && u64::from(info.width_px) * u64::from(info.height_px) <= 4096 * 4096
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
        if !opens_tag(rest) {
            position = start + 1;
            continue;
        }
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
            let body = start + end + 1;
            position = closing_tag(&html[body..], tag_name).map_or(html.len(), |n| body + n);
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
                for raw in values {
                    let value = entities(raw.clone()).trim().to_owned();
                    if value.is_empty() {
                        continue;
                    }
                    let lower_value = value.to_ascii_lowercase();
                    if lower_value.starts_with("data:") {
                        if !supported_data_image(raw.trim()) {
                            let head = value.split(',').next().unwrap_or_default().to_owned();
                            if !unloadable.contains(&head) {
                                unloadable.push(head);
                            }
                        } else if !image_counted && (tag_name == "img" || picture == 0) {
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
        issues.push(ValidationIssue::new("unloadable_brief_image", format!("/evidence/attachments/{attachment_index}"), format!("HTML brief {name} contains images that cannot load: {}.", unloadable.join(", ")), "Attach images as files and use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]}."));
    }
    let mut warnings = Vec::new();
    let path = format!("/evidence/attachments/{attachment_index}");
    if embedded >= 2 {
        warnings.push(embedded_brief_images(path.clone()));
    }
    if has_https {
        warnings.push(linked_brief_images(path));
    }
    HtmlBriefReport { issues, warnings }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG: &str = concat!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk",
        "+A8AAQUBAScY42YAAAAASUVORK5CYII="
    );
    const JPEG: &str = concat!(
        "/9j//gAQTGF2YzYyLjI4LjEwMgD/2wBDAAg+Pkk+SVVVVVVVVWRdZGhoaGRkZGRoaGhwcHCDg4NwcHBo",
        "aHBwfHyDg4+Tj4eHg4eTk5ubm7q6srLZ2eD/////xABLAAEBAAAAAAAAAAAAAAAAAAAACAEBAAAAAAAA",
        "AAAAAAAAAAAAABABAAAAAAAAAAAAAAAAAAAAABEBAAAAAAAAAAAAAAAAAAAAAP/AABEIAAEAAQMBEgAC",
        "EgADEgD/2gAMAwEAAhEDEQA/AJ/AB//Z"
    );
    const WEBP: &str = "UklGRhoAAABXRUJQVlA4TA4AAAAvAAAAAAcQEf0PRET/Aw==";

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
        let png = format!("data:image/png;base64,{PNG}");
        let report = inspect_html_brief(
            &format!(
                r#"<picture><source srcset="{png}"><img src="{png}"></picture><img src="{png}">"#
            ),
            0,
            "brief",
        );
        assert_eq!(report.warnings[0].code, "embedded_brief_images");
    }

    #[test]
    fn parses_srcset_candidates_and_quoted_tag_values() {
        let png = format!("data:image/png;base64,{PNG}");
        let report = inspect_html_brief(
            &format!(
                r#"<img srcset="{png} 1x, {png} 2x"><img srcset="https://c.test/w_200,h_100/a.png 1x"><img srcset="{png}, http://h.test/missed.png 2x"><img srcset="{png}, relative.png 2x"><img alt="Home > Settings" src="http://h.test/a.png">"#
            ),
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
    #[test]
    fn classifies_brief_images() {
        let png = format!("data:image/png;base64,{PNG}");
        let truncated_png = PNG.strip_suffix("RK5CYII=").unwrap();
        let unpadded_png = PNG.trim_end_matches('=');
        let jpeg_bytes = STANDARD.decode(JPEG).unwrap();
        let truncated_jpeg = STANDARD.encode(jpeg_bytes.strip_suffix(&[0xff, 0xd9]).unwrap());
        let resized_png = |width: u32, height: u32| {
            let mut bytes = STANDARD.decode(PNG).unwrap();
            bytes[16..20].copy_from_slice(&width.to_be_bytes());
            bytes[20..24].copy_from_slice(&height.to_be_bytes());
            STANDARD.encode(bytes)
        };
        let image = |uri: String| format!(r#"<img src="{uri}">"#);
        let cases: Vec<(&str, String, &[&str], &[&str])> = vec![
            ("http", r#"<img src="http://h.test/a.png">"#.into(), &["http://h.test/a.png"], &[]),
            ("file", r#"<img src="file:///tmp/a.png">"#.into(), &["file:///tmp/a.png"], &[]),
            ("relative", r#"<img src="shots/a.png">"#.into(), &["shots/a.png"], &[]),
            ("protocol-relative", r#"<img src="//h.test/a.png">"#.into(), &["//h.test/a.png"], &[]),
            ("unquoted", "<img src=shots/a.png>".into(), &["shots/a.png"], &[]),
            ("https", r#"<img src="https://h.test/a.png">"#.into(), &[], &["linked_brief_images"]),
            ("no image", "<p>Text</p>".into(), &[], &[]),
            ("ordinary link", r#"<a href="http://h.test/">x</a>"#.into(), &[], &[]),
            ("one embedded", format!(r#"<img src="{png}">"#), &[], &[]),
            (
                "two embedded",
                format!(r#"<img src="{png}"><img src="{png}">"#),
                &[],
                &["embedded_brief_images"],
            ),
            ("comment", r#"<!-- <img src="a.png"> -->"#.into(), &[], &[]),
            ("script", r#"<script>"<img src='a.png'>"</script>"#.into(), &[], &[]),
            ("style", r#"<style>/* <img src="a.png"> */</STYLE >"#.into(), &[], &[]),
            (
                "image after a script",
                r#"<script>a</scripted></SCRIPT><img src="a.png">"#.into(),
                &["a.png"],
                &[],
            ),
            (
                "less-than before an apostrophe",
                r#"<p>p95 < 200 ms, so it's fine</p><img src="http://h.test/a.png"><img src="b.png">"#
                    .into(),
                &["http://h.test/a.png", "b.png"],
                &[],
            ),
            ("less-than before a tag", r#"<p>p95 < <img src="a.png"></p>"#.into(), &["a.png"], &[]),
            ("less-than before a digit", r#"1 <2 it's <img src="a.png">"#.into(), &["a.png"], &[]),
            ("trailing less-than", r#"<img src="a.png"> <"#.into(), &["a.png"], &[]),
            ("stray quote in a tag", r#"<p it's><img src="a.png">"#.into(), &["a.png"], &[]),
            ("base64 SVG", image("data:image/svg+xml;base64,PHN2Zy8+".into()), &["data:image/svg+xml;base64"], &[]),
            ("utf8 SVG", image("data:image/svg+xml;utf8,<svg>PAYLOAD</svg>".into()), &["data:image/svg+xml;utf8"], &[]),
            ("GIF", image("data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7".into()), &["data:image/gif;base64"], &[]),
            ("PNG declared as JPEG", image(format!("data:image/jpeg;base64,{PNG}")), &["data:image/jpeg;base64"], &[]),
            ("unrecognised bytes", image("data:image/png;base64,AAAA".into()), &["data:image/png;base64"], &[]),
            ("stray trailing bits", image("data:image/png;base64,BB==".into()), &["data:image/png;base64"], &[]),
            ("missing padding", image(format!("data:image/png;base64,{unpadded_png}")), &["data:image/png;base64"], &[]),
            ("entity padding", image(format!("data:image/png;base64,{unpadded_png}&#61;")), &["data:image/png;base64"], &[]),
            ("truncated PNG", image(format!("data:image/png;base64,{truncated_png}")), &["data:image/png;base64"], &[]),
            ("truncated JPEG", image(format!("data:image/jpeg;base64,{truncated_jpeg}")), &["data:image/jpeg;base64"], &[]),
            ("no comma", image("data:image/png;base64".into()), &["data:image/png;base64"], &[]),
            ("too many pixels", image(format!("data:image/png;base64,{}", resized_png(4097, 4096))), &["data:image/png;base64"], &[]),
            ("complete JPEG", image(format!("data:image/jpeg;base64,{JPEG}")), &[], &[]),
            ("complete WebP", image(format!("data:image/webp;base64,{WEBP}")), &[], &[]),
            ("upper-case head", image(format!("DATA:IMAGE/PNG;BASE64,{PNG}")), &[], &[]),
            ("most pixels", image(format!("data:image/png;base64,{}", resized_png(4096, 4096))), &[], &[]),
        ];
        for (case, html, addresses, codes) in cases {
            let report = inspect_html_brief(&html, 0, "brief");
            assert_eq!(report.issues.is_empty(), addresses.is_empty(), "{case}");
            for address in addresses {
                assert!(report.issues[0].message.contains(address), "{case}");
                assert!(!report.issues[0].message.contains("PAYLOAD"), "{case}");
            }
            let found: Vec<_> = report.warnings.iter().map(|warning| warning.code).collect();
            assert_eq!(found, codes, "{case}");
        }
    }
}
