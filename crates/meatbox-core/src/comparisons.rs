use crate::{ContentDigest, ValidationIssue};
use serde_json::{json, Value};
use std::io::{Read, Seek, SeekFrom};

pub struct ImageInfo {
    pub media_type: &'static str,
    pub width_px: u32,
    pub height_px: u32,
}

fn read_exact<R: Read>(reader: &mut R, bytes: &mut [u8]) -> Option<()> {
    reader.read_exact(bytes).ok()
}

fn be_u32(bytes: &[u8]) -> u32 {
    u32::from_be_bytes(bytes.try_into().unwrap())
}

fn le_u32(bytes: &[u8]) -> u32 {
    u32::from_le_bytes(bytes.try_into().unwrap())
}

fn png<R: Read>(reader: &mut R) -> Option<ImageInfo> {
    let mut header = [0; 8];
    read_exact(reader, &mut header)?;
    if header != *b"\x89PNG\r\n\x1a\n" {
        return None;
    }
    let mut chunk = [0; 25];
    read_exact(reader, &mut chunk)?;
    if be_u32(&chunk[..4]) != 13 || &chunk[4..8] != b"IHDR" {
        return None;
    }
    let width = be_u32(&chunk[8..12]);
    let height = be_u32(&chunk[12..16]);
    let bit_depth = chunk[16];
    let color_type = chunk[17];
    if width == 0
        || height == 0
        || !matches!(bit_depth, 1 | 2 | 4 | 8 | 16)
        || !matches!(color_type, 0 | 2 | 3 | 4 | 6)
        || chunk[18] != 0
        || chunk[19] != 0
        || chunk[20] > 1
    {
        return None;
    }
    Some(ImageInfo {
        media_type: "image/png",
        width_px: width,
        height_px: height,
    })
}

fn jpeg<R: Read>(reader: &mut R) -> Option<ImageInfo> {
    let mut soi = [0; 2];
    read_exact(reader, &mut soi)?;
    if soi != [0xff, 0xd8] {
        return None;
    }
    loop {
        let mut byte = [0; 1];
        read_exact(reader, &mut byte)?;
        while byte[0] != 0xff {
            read_exact(reader, &mut byte)?;
        }
        read_exact(reader, &mut byte)?;
        while byte[0] == 0xff {
            read_exact(reader, &mut byte)?;
        }
        let marker = byte[0];
        if marker == 0xda || marker == 0xd9 {
            return None;
        }
        if marker == 0x01 || (0xd0..=0xd7).contains(&marker) {
            continue;
        }
        let mut length = [0; 2];
        read_exact(reader, &mut length)?;
        let length = u16::from_be_bytes(length);
        if length < 2 {
            return None;
        }
        if matches!(marker, 0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf) {
            if length < 7 {
                return None;
            }
            let mut frame = [0; 5];
            read_exact(reader, &mut frame)?;
            let height = u16::from_be_bytes([frame[1], frame[2]]) as u32;
            let width = u16::from_be_bytes([frame[3], frame[4]]) as u32;
            if width > 0 && height > 0 {
                return Some(ImageInfo {
                    media_type: "image/jpeg",
                    width_px: width,
                    height_px: height,
                });
            }
            return None;
        }
        let mut remaining = vec![0; usize::from(length - 2)];
        read_exact(reader, &mut remaining)?;
    }
}

fn webp<R: Read>(reader: &mut R, byte_size: u64) -> Option<ImageInfo> {
    let mut header = [0; 12];
    read_exact(reader, &mut header)?;
    if &header[..4] != b"RIFF"
        || u64::from(le_u32(&header[4..8])) != byte_size.checked_sub(8)?
        || &header[8..12] != b"WEBP"
    {
        return None;
    }
    let mut chunk = [0; 8];
    read_exact(reader, &mut chunk)?;
    let chunk_size = le_u32(&chunk[4..8]) as usize;
    match &chunk[..4] {
        b"VP8 " => {
            if chunk_size < 10 {
                return None;
            }
            let mut data = [0; 10];
            read_exact(reader, &mut data)?;
            if data[3..6] != [0x9d, 0x01, 0x2a] {
                return None;
            }
            let width = u16::from_le_bytes([data[6], data[7]]) as u32 & 0x3fff;
            let height = u16::from_le_bytes([data[8], data[9]]) as u32 & 0x3fff;
            if width == 0 || height == 0 {
                return None;
            }
            Some(ImageInfo {
                media_type: "image/webp",
                width_px: width,
                height_px: height,
            })
        }
        b"VP8L" => {
            if chunk_size < 5 {
                return None;
            }
            let mut data = [0; 5];
            read_exact(reader, &mut data)?;
            if data[0] != 0x2f {
                return None;
            }
            let bits = u32::from_le_bytes([data[1], data[2], data[3], data[4]]);
            Some(ImageInfo {
                media_type: "image/webp",
                width_px: (bits & 0x3fff) + 1,
                height_px: ((bits >> 14) & 0x3fff) + 1,
            })
        }
        b"VP8X" => {
            if chunk_size < 10 {
                return None;
            }
            let mut data = [0; 10];
            read_exact(reader, &mut data)?;
            let width =
                1 + u32::from(data[4]) + (u32::from(data[5]) << 8) + (u32::from(data[6]) << 16);
            let height =
                1 + u32::from(data[7]) + (u32::from(data[8]) << 8) + (u32::from(data[9]) << 16);
            Some(ImageInfo {
                media_type: "image/webp",
                width_px: width,
                height_px: height,
            })
        }
        _ => None,
    }
}

fn gif<R: Read>(reader: &mut R) -> Option<ImageInfo> {
    let mut header = [0; 10];
    read_exact(reader, &mut header)?;
    if !matches!(&header[..6], b"GIF87a" | b"GIF89a") {
        return None;
    }
    let width = u16::from_le_bytes([header[6], header[7]]) as u32;
    let height = u16::from_le_bytes([header[8], header[9]]) as u32;
    (width > 0 && height > 0).then_some(ImageInfo {
        media_type: "image/gif",
        width_px: width,
        height_px: height,
    })
}

pub fn inspect_image<R: Read + Seek>(reader: &mut R, byte_size: u64) -> Option<ImageInfo> {
    reader.seek(SeekFrom::Start(0)).ok()?;
    let mut prefix = [0; 12];
    read_exact(reader, &mut prefix)?;
    reader.seek(SeekFrom::Start(0)).ok()?;
    if prefix.starts_with(b"\x89PNG") {
        png(reader)
    } else if prefix.starts_with(&[0xff, 0xd8]) {
        jpeg(reader)
    } else if prefix.starts_with(b"RIFF") {
        webp(reader, byte_size)
    } else if prefix.starts_with(b"GIF") {
        gif(reader)
    } else {
        None
    }
}

#[derive(Clone, Copy)]
pub enum ComparisonSource {
    Cli,
    Mcp,
}

pub struct ResolvedImage {
    pub digest: ContentDigest,
    pub byte_size: u64,
    pub media_type: &'static str,
    pub width_px: u32,
    pub height_px: u32,
}

pub enum ResolveError {
    InvalidDigest,
    MissingFile(String),
    NotImage,
}

fn form(source: ComparisonSource) -> &'static str {
    match source {
        ComparisonSource::Cli => "Use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"before.png\",\"after\":\"after.png\",\"changes\":\"What changed\"}]} or --compare 'Name|BEFORE|AFTER|CHANGES'.",
        ComparisonSource::Mcp => "Use {\"comparisons\":[{\"name\":\"Name\",\"before\":\"sha256:...\",\"after\":\"sha256:...\",\"changes\":\"What changed\"}]} with prepare_upload.",
    }
}

fn text(value: &Value) -> Option<&str> {
    value.as_str().filter(|s| !s.trim().is_empty())
}

fn slug(name: &str, index: usize) -> String {
    let mut out = String::new();
    let mut separator = false;
    for c in name.chars() {
        if c.is_ascii_alphanumeric() {
            if separator && !out.is_empty() {
                out.push('-');
            }
            out.push(c.to_ascii_lowercase());
            separator = false;
        } else {
            separator = true;
        }
    }
    if out.is_empty() {
        format!("pair-{}", index + 1)
    } else {
        out
    }
}

pub fn expand_comparisons<F>(
    manifest: &mut Value,
    source: ComparisonSource,
    mut resolve: F,
) -> Result<(), Vec<ValidationIssue>>
where
    F: FnMut(&str) -> Result<ResolvedImage, ResolveError>,
{
    let Some(raw) = manifest.get("comparisons").cloned() else {
        return Ok(());
    };
    let mut issues = Vec::new();
    if manifest
        .pointer("/interaction/comparisonManifest")
        .is_some_and(|v| !v.is_null())
    {
        issues.push(ValidationIssue::new(
            "comparisons_conflict",
            "/comparisons",
            "comparisons conflicts with interaction.comparisonManifest. Pick one form.",
            form(source),
        ));
    }
    if manifest.pointer("/interaction/kind") != Some(&json!("choice")) {
        issues.push(ValidationIssue::new(
            "invalid_comparisons",
            "/comparisons",
            "comparisons requires a choice interaction.",
            form(source),
        ));
    }
    let Some(items) = raw.as_array() else {
        issues.push(ValidationIssue::new(
            "invalid_comparisons",
            "/comparisons",
            "comparisons must be a non-empty array of {name, before, after, changes}.",
            form(source),
        ));
        return Err(issues);
    };
    if items.is_empty() {
        issues.push(ValidationIssue::new(
            "invalid_comparisons",
            "/comparisons",
            "comparisons must be a non-empty array of {name, before, after, changes}.",
            form(source),
        ));
        return Err(issues);
    }
    let mut pairs = Vec::new();
    let mut names = std::collections::HashSet::new();
    for (i, item) in items.iter().enumerate() {
        let label = text(&item["name"]).map_or_else(
            || format!("pair #{}", i + 1),
            |s| format!("pair \"{}\"", s.trim()),
        );
        let Some(object) = item.as_object() else {
            issues.push(ValidationIssue::new(
                "invalid_comparisons",
                format!("/comparisons/{i}"),
                format!("{label} must be an object with name, before, after and changes."),
                form(source),
            ));
            continue;
        };
        for key in object
            .keys()
            .filter(|key| !matches!(key.as_str(), "name" | "before" | "after" | "changes"))
        {
            issues.push(ValidationIssue::new(
                "unknown_field",
                format!("/comparisons/{i}/{key}"),
                format!("{label} has unknown field {key}. Use name, before, after and changes."),
                form(source),
            ));
        }
        let name = text(&item["name"]);
        let changes = text(&item["changes"]);
        for (field, value, code) in [
            ("name", name, "missing_comparison_name"),
            ("changes", changes, "missing_comparison_changes"),
        ] {
            if value.is_none() {
                issues.push(ValidationIssue::new(
                    code,
                    format!("/comparisons/{i}/{field}"),
                    format!("{label} requires a non-blank {field}."),
                    form(source),
                ));
            }
        }
        if let Some(name) = name {
            let key = name
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .to_lowercase();
            if !names.insert(key) {
                issues.push(ValidationIssue::new(
                    "duplicate_comparison_name",
                    format!("/comparisons/{i}/name"),
                    format!("{label} repeats a comparison name."),
                    form(source),
                ));
            }
        }
        let (Some(name), Some(changes), Some(before), Some(after)) =
            (name, changes, text(&item["before"]), text(&item["after"]))
        else {
            for (field, value) in [("before", &item["before"]), ("after", &item["after"])] {
                if text(value).is_none() {
                    issues.push(ValidationIssue::new(
                        "missing_comparison_image",
                        format!("/comparisons/{i}/{field}"),
                        format!("{label} requires a non-blank {field} image."),
                        form(source),
                    ));
                }
            }
            continue;
        };
        let mut images = Vec::new();
        for (field, token) in [("before", before), ("after", after)] {
            match resolve(token) {
                Ok(image) => images.push((field, image)),
                Err(ResolveError::InvalidDigest) => issues.push(ValidationIssue::new(
                    "missing_comparison_file",
                    format!("/comparisons/{i}/{field}"),
                    format!("{label} {field} is not a valid digest: {token}."),
                    form(source),
                )),
                Err(ResolveError::MissingFile(reason)) => issues.push(ValidationIssue::new(
                    "missing_comparison_file",
                    format!("/comparisons/{i}/{field}"),
                    format!("{label} {field} is missing: {reason}."),
                    form(source),
                )),
                Err(ResolveError::NotImage) => issues.push(ValidationIssue::new(
                    "invalid_comparison_image",
                    format!("/comparisons/{i}/{field}"),
                    format!("{label} {field} is not a supported raster image: {token}."),
                    form(source),
                )),
            }
        }
        if images.len() == 2 {
            pairs.push((name.trim().to_owned(), changes.trim().to_owned(), images));
        }
    }
    if let Some(count) = manifest
        .pointer("/evidence/declaredItemCount")
        .and_then(Value::as_u64)
    {
        if count != pairs.len() as u64 {
            issues.push(ValidationIssue::new(
                "incomplete_baseline",
                "/evidence/declaredItemCount",
                format!(
                    "declaredItemCount is {count}, but comparisons contains {} pairs.",
                    pairs.len()
                ),
                "Set declaredItemCount to the number of comparison pairs.",
            ));
        }
    }
    if let Some(evidence) = manifest.get("evidence") {
        if !evidence.is_object() {
            issues.push(ValidationIssue::new(
                "invalid_evidence",
                "/evidence",
                "evidence must be an object with an attachments array.",
                "Set evidence to {\"attachments\":[]}.",
            ));
        } else if evidence
            .get("attachments")
            .is_some_and(|attachments| !attachments.is_array())
        {
            issues.push(ValidationIssue::new(
                "invalid_evidence",
                "/evidence/attachments",
                "evidence.attachments must be an array.",
                "Set evidence.attachments to an array of attachment objects.",
            ));
        }
    }
    if !issues.is_empty() {
        return Err(issues);
    }
    let object = manifest.as_object_mut().unwrap();
    let evidence = object
        .entry("evidence")
        .or_insert_with(|| json!({"attachments":[]}));
    let Some(evidence) = evidence.as_object_mut() else {
        return Err(vec![ValidationIssue::new(
            "invalid_evidence",
            "/evidence",
            "evidence must be an object with an attachments array.",
            "Set evidence to {\"attachments\":[]}.",
        )]);
    };
    let attachments = evidence.entry("attachments").or_insert_with(|| json!([]));
    let Some(attachments) = attachments.as_array_mut() else {
        return Err(vec![ValidationIssue::new(
            "invalid_evidence",
            "/evidence/attachments",
            "evidence.attachments must be an array.",
            "Set evidence.attachments to an array of attachment objects.",
        )]);
    };
    let mut used = attachments
        .iter()
        .filter_map(|a| a["id"].as_str())
        .map(str::to_owned)
        .collect::<std::collections::HashSet<_>>();
    let mut manifest_pairs = Vec::new();
    for (index, (name, changes, images)) in pairs.into_iter().enumerate() {
        let base = slug(&name, index);
        let mut suffix = 1;
        let (pair_id, before_id, after_id) = loop {
            let id = if suffix == 1 {
                base.clone()
            } else {
                format!("{base}-{suffix}")
            };
            let before = format!("{id}-before");
            let after = format!("{id}-after");
            if ![&id, &before, &after].into_iter().any(|v| used.contains(v)) {
                break (id, before, after);
            }
            suffix += 1;
        };
        used.extend([pair_id.clone(), before_id.clone(), after_id.clone()]);
        for (((_, image), id), side) in images
            .into_iter()
            .zip([before_id.clone(), after_id.clone()])
            .zip(["before", "after"])
        {
            attachments.push(json!({"id":id,"mediaType":image.media_type,"label":format!("{name} {side}"),"accessibleDescription":format!("{name}, {side}. What changed: {changes}"),"widthPx":image.width_px,"heightPx":image.height_px,"blindSafe":false,"availability":{"kind":"present","digest":image.digest,"byteSize":image.byte_size}}));
        }
        manifest_pairs.push(json!({"id":pair_id,"name":name,"beforeAttachmentId":before_id,"afterAttachmentId":after_id,"isException":false,"exceptionSummary":changes}));
    }
    manifest["evidence"]["declaredItemCount"] = json!(manifest_pairs.len());
    manifest["interaction"]["comparisonManifest"] = json!({"pairs":manifest_pairs});
    manifest.as_object_mut().unwrap().remove("comparisons");
    Ok(())
}

pub fn repeated_images(expanded: &Value) -> Vec<ValidationIssue> {
    let empty = Vec::new();
    let list = |path| {
        expanded
            .pointer(path)
            .and_then(Value::as_array)
            .unwrap_or(&empty)
    };
    let attachments = list("/evidence/attachments");
    let digest = |attachment: &Value| {
        attachment["availability"]["digest"]
            .as_str()
            .map(str::to_owned)
    };
    let mut paired = std::collections::HashMap::new();
    let mut paired_ids = std::collections::HashSet::new();
    for pair in list("/interaction/comparisonManifest/pairs") {
        for (side, key) in [
            ("before", "beforeAttachmentId"),
            ("after", "afterAttachmentId"),
        ] {
            let Some(id) = pair[key].as_str() else {
                continue;
            };
            paired_ids.insert(id);
            if let Some(digest) = attachments.iter().find(|a| a["id"] == id).and_then(digest) {
                paired
                    .entry(digest)
                    .or_insert((pair["name"].as_str().unwrap_or_default(), side));
            }
        }
    }
    attachments
        .iter()
        .enumerate()
        .filter(|(_, a)| a["id"].as_str().is_none_or(|id| !paired_ids.contains(id)))
        .filter_map(|(index, a)| {
            let (name, side) = paired.get(&digest(a)?)?;
            let id = a["id"].as_str().unwrap_or("without an id");
            Some(ValidationIssue::new(
                "repeated_comparison_image",
                format!("/evidence/attachments/{index}"),
                format!("Attachment {id} repeats the {side} image of pair \"{name}\"."),
                "comparisons already attaches its images. Remove this attachment and its ID from every choice's attachmentIds.",
            ))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn inspects_headers_from_any_cursor_position() {
        let png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x02\0\0\0\x03\x08\x06\0\0\0\0\0\0\0";
        let mut cursor = Cursor::new(png.to_vec());
        cursor.set_position(4);
        let info = inspect_image(&mut cursor, png.len() as u64).unwrap();
        assert_eq!(
            (info.media_type, info.width_px, info.height_px),
            ("image/png", 2, 3)
        );
        assert!(inspect_image(&mut Cursor::new(b"<svg/>".to_vec()), 6).is_none());
    }

    #[test]
    fn rejects_short_jpeg_sof_and_zero_dimension_vp8() {
        let short_sof = [0xff, 0xd8, 0xff, 0xc0, 0, 2];
        assert!(
            inspect_image(&mut Cursor::new(short_sof.to_vec()), short_sof.len() as u64).is_none()
        );

        let zero_width_vp8 =
            b"RIFF\x16\0\0\0WEBPVP8 \x0a\0\0\0\0\x9d\x01\x2a\0\0\x30\0\0\0".to_vec();
        assert!(inspect_image(
            &mut Cursor::new(zero_width_vp8.clone()),
            zero_width_vp8.len() as u64
        )
        .is_none());
    }

    #[test]
    fn inspects_webp_variants_and_interlaced_png() {
        let vp8 = b"RIFF\x16\0\0\0WEBPVP8 \x0a\0\0\0\0\0\0\x9d\x01\x2a\x40\0\x30\0".to_vec();
        let vp8l_bits = (63u32) | (47u32 << 14);
        let vp8l = [
            b"RIFF\x11\0\0\0WEBPVP8L".as_slice(),
            &5u32.to_le_bytes(),
            &[0x2f],
            &vp8l_bits.to_le_bytes(),
        ]
        .concat();
        let mut vp8x = b"RIFF\x16\0\0\0WEBPVP8X\x0a\0\0\0".to_vec();
        vp8x.extend_from_slice(&[0, 0, 0, 0, 63, 0, 0, 47, 0, 0]);
        let vp8_info = inspect_image(&mut Cursor::new(vp8), 30).unwrap();
        let vp8l_info = inspect_image(&mut Cursor::new(vp8l), 25).unwrap();
        assert_eq!((vp8_info.width_px, vp8l_info.height_px), (64, 48));
        let info = inspect_image(&mut Cursor::new(vp8x.clone()), vp8x.len() as u64).unwrap();
        assert_eq!((info.width_px, info.height_px), (64, 48));

        let interlaced = [
            b"\x89PNG\r\n\x1a\n".as_slice(),
            &13u32.to_be_bytes(),
            b"IHDR",
            &2u32.to_be_bytes(),
            &3u32.to_be_bytes(),
            &[8, 6, 0, 0, 1],
            &[0; 4],
        ]
        .concat();
        let info = inspect_image(
            &mut Cursor::new(interlaced.clone()),
            interlaced.len() as u64,
        )
        .unwrap();
        assert_eq!((info.width_px, info.height_px), (2, 3));
    }

    #[test]
    fn malformed_evidence_is_reported_without_panicking() {
        let digest: ContentDigest =
            "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                .parse()
                .unwrap();
        for evidence in [json!({"attachments":null}), json!({"attachments":{}})] {
            let mut manifest = json!({"interaction":{"kind":"choice"},
                "evidence":evidence,"comparisons":[
                    {"name":"Phone","before":"before","after":"after","changes":"Labels"}]});
            let error = expand_comparisons(&mut manifest, ComparisonSource::Cli, |_| {
                Ok(ResolvedImage {
                    digest: digest.clone(),
                    byte_size: 1,
                    media_type: "image/png",
                    width_px: 1,
                    height_px: 1,
                })
            })
            .unwrap_err();
            assert!(error.iter().any(|issue| issue.code == "invalid_evidence"));
        }
    }

    #[test]
    fn reports_each_comparison_error_with_pair_and_field() {
        let digest: ContentDigest =
            "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                .parse()
                .unwrap();
        let mut resolve = |token: &str| match token {
            "missing" => Err(ResolveError::MissingFile("missing".into())),
            "svg" => Err(ResolveError::NotImage),
            "bad" => Err(ResolveError::InvalidDigest),
            _ => Ok(ResolvedImage {
                digest: digest.clone(),
                byte_size: 1,
                media_type: "image/png",
                width_px: 1,
                height_px: 1,
            }),
        };
        let cases = [
            (
                json!({"name":"","before":"ok","after":"ok","changes":"x"}),
                "missing_comparison_name",
                "name",
            ),
            (
                json!({"name":"Phone","before":"ok","after":"ok","changes":""}),
                "missing_comparison_changes",
                "changes",
            ),
            (
                json!({"name":"Phone","before":"","after":"ok","changes":"x"}),
                "missing_comparison_image",
                "before",
            ),
            (
                json!({"name":"Phone","before":"ok","after":"","changes":"x"}),
                "missing_comparison_image",
                "after",
            ),
            (
                json!({"name":"Phone","before":"missing","after":"ok","changes":"x"}),
                "missing_comparison_file",
                "before",
            ),
            (
                json!({"name":"Phone","before":"svg","after":"ok","changes":"x"}),
                "invalid_comparison_image",
                "before",
            ),
            (
                json!({"name":"Phone","before":"bad","after":"ok","changes":"x"}),
                "missing_comparison_file",
                "before",
            ),
        ];
        for (pair, code, field) in cases {
            let mut manifest = json!({"interaction":{"kind":"choice"},"comparisons":[pair]});
            let issues =
                expand_comparisons(&mut manifest, ComparisonSource::Mcp, &mut resolve).unwrap_err();
            let pair_name = if code == "missing_comparison_name" {
                "pair #1"
            } else {
                "Phone"
            };
            assert!(
                issues.iter().any(|issue| issue.code == code
                    && issue.message.contains(pair_name)
                    && issue.message.contains(field)
                    && issue.fix.contains("comparisons")),
                "{issues:?}"
            );
        }
        let mut duplicate = json!({"interaction":{"kind":"choice"},"comparisons":[
            {"name":"Phone","before":"ok","after":"ok","changes":"x"},
            {"name":" phone ","before":"ok","after":"ok","changes":"y"}]});
        let issues =
            expand_comparisons(&mut duplicate, ComparisonSource::Mcp, &mut resolve).unwrap_err();
        assert!(issues
            .iter()
            .any(|issue| issue.code == "duplicate_comparison_name"
                && issue.message.contains("phone")
                && issue.message.contains("name")));
        let mut conflict = json!({"interaction":{"kind":"choice","comparisonManifest":{"pairs":[]}},
            "comparisons":[{"name":"Phone","before":"ok","after":"ok","changes":"x"}]});
        let issues =
            expand_comparisons(&mut conflict, ComparisonSource::Mcp, &mut resolve).unwrap_err();
        assert!(issues
            .iter()
            .any(|issue| issue.code == "comparisons_conflict"));
        let mut non_choice = json!({"interaction":{"kind":"response"},
            "comparisons":[{"name":"Phone","before":"ok","after":"ok","changes":"x"}]});
        let issues =
            expand_comparisons(&mut non_choice, ComparisonSource::Mcp, &mut resolve).unwrap_err();
        assert!(issues.iter().any(|issue| issue.message.contains("choice")));
    }

    #[test]
    fn expands_a_pair_deterministically() {
        let digest: ContentDigest =
            "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                .parse()
                .unwrap();
        let mut manifest = json!({"interaction":{"kind":"choice"},"comparisons":[{"name":"Phone weekly","before":"before.png","after":"after.png","changes":"Daily labels"}]});
        expand_comparisons(&mut manifest, ComparisonSource::Cli, |_| {
            Ok(ResolvedImage {
                digest: digest.clone(),
                byte_size: 10,
                media_type: "image/png",
                width_px: 2,
                height_px: 3,
            })
        })
        .unwrap();
        assert!(manifest.get("comparisons").is_none());
        assert_eq!(
            manifest["evidence"]["attachments"][0]["id"],
            "phone-weekly-before"
        );
        for (index, side) in ["before", "after"].into_iter().enumerate() {
            assert_eq!(
                manifest["evidence"]["attachments"][index]["accessibleDescription"],
                format!("Phone weekly, {side}. What changed: Daily labels")
            );
        }
        assert_eq!(
            manifest["interaction"]["comparisonManifest"]["pairs"][0]["exceptionSummary"],
            "Daily labels"
        );
    }
    #[test]
    fn recognizes_images_by_content() {
        let jpeg = [0xff, 0xd8, 0xff, 0xc0, 0, 11, 8, 0, 3, 0, 2, 1, 1, 0x11, 0];
        let cases: [(&str, &[u8], Option<&str>); 6] = [
            ("jpeg", &jpeg, Some("image/jpeg")),
            ("gif87a", b"GIF87a\x02\0\x03\0\0\0\0", Some("image/gif")),
            ("gif89a", b"GIF89a\x02\0\x03\0\0\0\0", Some("image/gif")),
            ("text", b"Weekly averages hide the outage.", None),
            ("html", b"<!doctype html><title>Brief</title>", None),
            ("empty", b"", None),
        ];
        for (case, bytes, media_type) in cases {
            let info = inspect_image(&mut Cursor::new(bytes), bytes.len() as u64);
            assert_eq!(info.as_ref().map(|i| i.media_type), media_type, "{case}");
            if let Some(info) = info {
                assert_eq!((info.width_px, info.height_px), (2, 3), "{case}");
            }
        }
    }

    fn resolved(_: &str) -> Result<ResolvedImage, ResolveError> {
        Ok(ResolvedImage {
            digest: format!("sha256:{}", "a".repeat(64)).parse().unwrap(),
            byte_size: 1,
            media_type: "image/png",
            width_px: 1,
            height_px: 1,
        })
    }

    fn named(names: &[&str]) -> Value {
        let pairs: Vec<_> = names
            .iter()
            .map(|name| json!({"name":name,"before":"b","after":"a","changes":"x"}))
            .collect();
        json!({"interaction":{"kind":"choice"},"comparisons":pairs})
    }

    #[test]
    fn derives_distinct_pair_ids() {
        for (names, ids) in [
            (["Log in", "Login"], ["log-in", "login"]),
            (["Log in", "Log-in"], ["log-in", "log-in-2"]),
            (["週間", "日別"], ["pair-1", "pair-2"]),
        ] {
            let mut manifest = named(&names);
            expand_comparisons(&mut manifest, ComparisonSource::Cli, resolved).unwrap();
            let pairs = &manifest["interaction"]["comparisonManifest"]["pairs"];
            for (index, id) in ids.iter().enumerate() {
                assert_eq!(pairs[index]["id"], *id);
                assert_eq!(pairs[index]["name"], names[index]);
                assert_eq!(pairs[index]["beforeAttachmentId"], format!("{id}-before"));
            }
        }
    }

    #[test]
    fn keeps_existing_attachments_and_avoids_their_ids() {
        let existing = json!({"id":"phone-before","label":"Existing"});
        let mut manifest = named(&["Phone"]);
        manifest["evidence"] = json!({"attachments":[existing],"declaredItemCount":1});
        expand_comparisons(&mut manifest, ComparisonSource::Cli, resolved).unwrap();
        let attachments = manifest["evidence"]["attachments"].as_array().unwrap();
        assert_eq!(attachments.len(), 3);
        assert_eq!(attachments[0], existing);
        assert_eq!(attachments[1]["id"], "phone-2-before");
        assert_eq!(manifest["evidence"]["declaredItemCount"], 1);
    }

    #[test]
    fn rejects_unknown_fields_and_wrong_counts() {
        let mut layout = named(&["Phone"]);
        layout["comparisons"][0]["layout"] = json!("stacked");
        let mut count = named(&["Phone"]);
        count["evidence"] = json!({"attachments":[],"declaredItemCount":2});
        for (mut manifest, code, text) in [
            (
                layout,
                "unknown_field",
                "pair \"Phone\" has unknown field layout",
            ),
            (count, "incomplete_baseline", "declaredItemCount is 2"),
        ] {
            let issues =
                expand_comparisons(&mut manifest, ComparisonSource::Cli, resolved).unwrap_err();
            assert!(
                issues
                    .iter()
                    .any(|i| i.code == code && i.message.contains(text)),
                "{issues:?}"
            );
        }
    }

    #[test]
    fn names_the_pair_an_attachment_repeats() {
        let present = |id: &str, fill: &str| json!({"id":id,"availability":{"kind":"present","digest":format!("sha256:{}", fill.repeat(64))}});
        let mut manifest = named(&["Phone"]);
        manifest["evidence"] =
            json!({"attachments":[present("copy", "a"),present("other", "b"),{"id":"gone"}]});
        expand_comparisons(&mut manifest, ComparisonSource::Cli, resolved).unwrap();
        let issues = repeated_images(&manifest);
        assert_eq!(issues.len(), 1);
        assert_eq!(issues[0].path, "/evidence/attachments/0");
        assert_eq!(
            issues[0].message,
            "Attachment copy repeats the before image of pair \"Phone\"."
        );

        let mut shared = named(&["Phone", "Desktop"]);
        expand_comparisons(&mut shared, ComparisonSource::Cli, resolved).unwrap();
        assert!(repeated_images(&shared).is_empty());
    }
}
