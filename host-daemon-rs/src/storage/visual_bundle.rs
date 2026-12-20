use cssparser::{ParseError, Parser, Token as CssToken};
use std::cell::RefCell;
use std::collections::HashMap;
use std::ops::Range;
use std::path::{Path, PathBuf};

use lol_html::{HtmlRewriter, MemorySettings, Settings, element};
use url::Url;

use super::visual_store::MAX_FILES;
const PARSER_MEMORY_BYTES: usize = 8 * 1024 * 1024;

pub(super) struct LocalMedia {
    paths: Vec<PathBuf>,
    occurrences: Vec<Occurrence>,
}

struct Occurrence {
    range: Range<usize>,
    image: usize,
}

impl LocalMedia {
    pub(super) fn find(html: &str, source: Option<&Path>) -> Result<Self, String> {
        let base = source
            .map(|source| {
                Url::from_file_path(source)
                    .map_err(|()| format!("{} is not an absolute file path", source.display()))
            })
            .transpose()?;
        let mut paths = Vec::new();
        let mut indices = HashMap::new();
        let mut occurrences = Vec::new();
        let mut errors = Vec::new();
        for range in image_values(html)? {
            let value = html
                .get(range.clone())
                .ok_or("an image reference is not on a character boundary")?;
            let Some(resolved) = local_reference(base.as_ref(), value) else {
                continue;
            };
            let path = match resolved {
                Ok(path) => path,
                Err(reason) => {
                    errors.push(format!("- {}: {reason}", value.trim()));
                    continue;
                }
            };
            let image = match indices.get(&path) {
                Some(&image) => image,
                None if paths.len() == (MAX_FILES - 1) => {
                    errors.push(format!(
                        "- too many local assets, at most {MAX_FILES} files including the page"
                    ));
                    break;
                }
                None => {
                    indices.insert(path.clone(), paths.len());
                    paths.push(path);
                    paths.len() - 1
                }
            };
            occurrences.push(Occurrence { range, image });
        }
        if !errors.is_empty() {
            return Err(format!(
                "Local media references could not be resolved:\n{}",
                errors.join("\n")
            ));
        }
        occurrences.sort_by_key(|occurrence| occurrence.range.start);
        if occurrences
            .windows(2)
            .any(|pair| pair[0].range.end > pair[1].range.start)
        {
            return Err("image references overlap".into());
        }
        Ok(Self { paths, occurrences })
    }

    pub(super) fn paths(&self) -> &[PathBuf] {
        &self.paths
    }

    pub(super) fn occurrences(&self) -> usize {
        self.occurrences.len()
    }

    pub(super) fn rewrite(&self, html: &str, urls: &[String]) -> Vec<u8> {
        let mut output = Vec::with_capacity(html.len());
        let mut copied = 0;
        for occurrence in &self.occurrences {
            output.extend_from_slice(&html.as_bytes()[copied..occurrence.range.start]);
            output.extend_from_slice(urls[occurrence.image].as_bytes());
            copied = occurrence.range.end;
        }
        output.extend_from_slice(&html.as_bytes()[copied..]);
        output
    }
}

pub(super) fn validate_html(html: &str) -> anyhow::Result<()> {
    anyhow::ensure!(
        !html.contains('\0')
            && html
                .as_bytes()
                .windows(2)
                .any(|p| p[0] == b'<' && p[1].is_ascii_alphabetic()),
        "Expected HTML without NUL bytes"
    );
    Ok(())
}

fn image_values(html: &str) -> Result<Vec<Range<usize>>, String> {
    let ranges = RefCell::new(Vec::new());
    let css = RefCell::new(String::new());
    let error = "Publish a directory containing index.html for local scripts, stylesheets, fonts, frames and source sets";
    let mut rewriter = HtmlRewriter::new(
        Settings::new()
            .with_strict(true)
            .with_memory_settings(
                MemorySettings::new().with_max_allowed_memory_usage(PARSER_MEMORY_BYTES),
            )
            .append_element_content_handler(lol_html::text!("style", |chunk| {
                let mut style = css.borrow_mut();
                style.push_str(chunk.as_str());
                if chunk.last_in_text_node() {
                    validate_css(&style).map_err(|_| error)?;
                    style.clear();
                }
                Ok(())
            }))
            .append_element_content_handler(element!("*", |element| {
                let tag = element.tag_name();
                for attribute in element.attributes() {
                    let name = attribute.name();
                    let value = attribute.value();
                    if name == "style" && validate_css(&value).is_err()
                        || matches!(name.as_str(), "srcset" | "imagesrcset")
                            && source_set_urls(&value).into_iter().any(host_file)
                        || (name == "src"
                            && matches!(tag.as_str(), "script" | "iframe" | "track" | "embed")
                            || name == "href" && tag == "link")
                            && host_file(&value)
                    {
                        return Err(error.into());
                    }
                    let bundled = match tag.as_str() {
                        "img" => name == "src",
                        "video" => name == "poster" || name == "src",
                        "audio" | "source" => name == "src",
                        "image" => name == "href" || name == "xlink:href",
                        _ => false,
                    };
                    if bundled && let Some(location) = attribute.value_source_location() {
                        ranges.borrow_mut().push(location.bytes());
                    }
                }
                Ok(())
            })),
        |_: &[u8]| {},
    );
    rewriter
        .write(html.as_bytes())
        .and_then(|()| rewriter.end())
        .map_err(|error| format!("Could not find image references in the HTML: {error}"))?;
    Ok(ranges.into_inner())
}

fn local_reference(base: Option<&Url>, value: &str) -> Option<Result<PathBuf, &'static str>> {
    let trimmed = value.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('#')
        || trimmed
            .get(..5)
            .is_some_and(|scheme| scheme.eq_ignore_ascii_case("data:"))
    {
        return None;
    }
    let url = match base {
        Some(base) => base.join(trimmed).ok()?,
        None if trimmed.starts_with('/') => Url::parse("file:///").ok()?.join(trimmed).ok()?,
        None => match Url::parse(trimmed) {
            Err(url::ParseError::RelativeUrlWithoutBase) => {
                return Some(Err(
                    "inline HTML has no directory, so give local images an absolute path",
                ));
            }
            parsed => parsed.ok()?,
        },
    };
    if url.scheme() != "file"
        || url.host_str().is_some_and(|host| !host.is_empty())
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    if trimmed.contains('&') {
        return Some(Err("percent-encode & as %26"));
    }
    Some(url.to_file_path().map_err(|()| "not a local file path"))
}

fn host_file(value: &str) -> bool {
    let value = value.trim();
    if value.is_empty() || value.starts_with('#') || value.starts_with("//") {
        return false;
    }
    match value
        .find(':')
        .filter(|colon| !value[..*colon].contains(['/', '?', '#']))
    {
        Some(colon) => value[..colon].eq_ignore_ascii_case("file"),
        None => true,
    }
}

fn source_set_urls(value: &str) -> Vec<&str> {
    let mut urls = Vec::new();
    let mut rest = value;
    loop {
        rest = rest.trim_start_matches(|c: char| c.is_ascii_whitespace() || c == ',');
        if rest.is_empty() {
            return urls;
        }
        let end = rest
            .find(|c: char| c.is_ascii_whitespace())
            .unwrap_or(rest.len());
        let url = &rest[..end];
        rest = &rest[end..];
        if let Some(url) = url.strip_suffix(',') {
            urls.push(url.trim_end_matches(','));
            continue;
        }
        urls.push(url);
        let mut parenthesized = false;
        let descriptors = rest
            .find(|c: char| {
                match c {
                    '(' => parenthesized = true,
                    ')' => parenthesized = false,
                    _ => {}
                }
                c == ',' && !parenthesized
            })
            .unwrap_or(rest.len());
        rest = &rest[descriptors..];
    }
}

fn validate_css(css: &str) -> Result<(), bool> {
    let mut parser = Parser::new(css);
    css_tokens(&mut parser, 0, false).map_err(|error| match error.kind {
        cssparser::ParseErrorKind::Custom(local) => local,
        cssparser::ParseErrorKind::Basic(_) => false,
    })
}

fn css_tokens(
    parser: &mut Parser<'_>,
    depth: usize,
    image_strings: bool,
) -> Result<(), ParseError<bool>> {
    if depth > 128 {
        return Err(ParseError::custom(false));
    }
    while let Ok(token) = parser.next().cloned() {
        match token {
            CssToken::AtKeyword(name) if name.eq_ignore_ascii_case("import") => {
                if let Ok(url) = parser.try_parse(|import| import.expect_string().cloned())
                    && host_file(&url)
                {
                    return Err(ParseError::custom(true));
                }
            }
            CssToken::UnquotedUrl(url) if host_file(&url) => return Err(ParseError::custom(true)),
            CssToken::QuotedString(url) if image_strings && host_file(&url) => {
                return Err(ParseError::custom(true));
            }
            CssToken::Function(name) if name.eq_ignore_ascii_case("url") => {
                parser.parse_nested_block(|nested| match nested.expect_string() {
                    Ok(url) if host_file(url) => Err(ParseError::custom(true)),
                    _ => Ok(()),
                })?;
            }
            CssToken::Function(name) => {
                let image_strings = name.eq_ignore_ascii_case("image-set")
                    || name.eq_ignore_ascii_case("-webkit-image-set")
                    || name.eq_ignore_ascii_case("src")
                    || name.eq_ignore_ascii_case("image");
                parser.parse_nested_block(|nested| css_tokens(nested, depth + 1, image_strings))?;
            }
            CssToken::ParenthesisBlock
            | CssToken::SquareBracketBlock
            | CssToken::CurlyBracketBlock => {
                parser.parse_nested_block(|nested| css_tokens(nested, depth + 1, image_strings))?;
            }
            _ => {}
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dependencies_need_an_explicit_root() {
        for html in [
            "<script src='a.js'></script>",
            "<style>body{background:url(x.png)}</style>",
            "<img srcset='photo.png 1x'>",
        ] {
            assert!(LocalMedia::find(html, None).is_err());
        }
    }

    fn found(html: &str) -> Vec<(String, PathBuf)> {
        let images = LocalMedia::find(html, Some(Path::new("/visuals/page.html"))).unwrap();
        images
            .occurrences
            .iter()
            .map(|occurrence| {
                (
                    html[occurrence.range.clone()].to_owned(),
                    images.paths[occurrence.image].clone(),
                )
            })
            .collect()
    }

    #[test]
    fn local_paths_resolve_against_the_source_and_everything_else_is_left_alone() {
        let html = r##"<img src="/abs/a.png"><img src='file:///abs/b%20c.png'>
<img src=rel/d.png><img src="../up.png"><img src="data:image/png;base64,AA==">
<img src="#frag"><img src=""><img src="https://example.com/x.png"><img src="//host/x.png">
<img src="x.png?q=1"><img src="blob:abc">"##;
        assert_eq!(
            found(html),
            [
                ("/abs/a.png".into(), PathBuf::from("/abs/a.png")),
                (
                    "file:///abs/b%20c.png".into(),
                    PathBuf::from("/abs/b c.png")
                ),
                ("rel/d.png".into(), PathBuf::from("/visuals/rel/d.png")),
                ("../up.png".into(), PathBuf::from("/up.png")),
            ]
        );
    }

    #[test]
    fn only_real_image_positions_are_found_including_template_and_foreign_object() {
        let html = r#"<script>const s = "<img src='/script.png'>";</script>
<style>/* <img src="/style.png"> */</style><!-- <img src="/comment.png"> -->
&lt;img src="/escaped.png"&gt;<textarea><img src="/textarea.png"></textarea>
<template><img src="/template.png"></template>
<svg><image href="/svg.png"/><image xlink:href="/xlink.png"/>
<foreignObject><div><img src="/foreign.png"></div></foreignObject></svg>
<video poster="/poster.png" src="/video.mp4"></video><iframe src="https://example.org/frame.html"></iframe>
<img alt="/alt.png" data-src="/data.png" src=/last.png>"#;
        let paths = found(html)
            .into_iter()
            .map(|(_, path)| path.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        assert_eq!(
            paths,
            [
                "/template.png",
                "/svg.png",
                "/xlink.png",
                "/foreign.png",
                "/poster.png",
                "/video.mp4",
                "/last.png"
            ]
        );
    }

    #[test]
    fn references_with_ampersands_and_too_many_images_fail_with_every_reason() {
        let error = LocalMedia::find(
            r#"<img src="/a&amp;b.png"><img src="/c&d.png"><img src="https://x/?a&b">"#,
            Some(Path::new("/v/page.html")),
        )
        .err()
        .unwrap();
        assert!(
            error.contains("/a&amp;b.png: percent-encode & as %26"),
            "{error}"
        );
        assert!(
            error.contains("/c&d.png: percent-encode & as %26"),
            "{error}"
        );
        assert!(!error.contains("https"), "{error}");
        let many = (0..=(MAX_FILES - 1))
            .map(|index| format!("<img src=\"/{index}.png\">"))
            .collect::<String>();
        let error = LocalMedia::find(&many, Some(Path::new("/v/page.html")))
            .err()
            .unwrap();
        assert!(error.contains("too many local assets"), "{error}");
        let repeated = "<img src=\"/same.png\">".repeat(100);
        let images = LocalMedia::find(&repeated, Some(Path::new("/v/page.html"))).unwrap();
        assert_eq!((images.paths().len(), images.occurrences()), (1, 100));
    }

    #[test]
    fn splicing_replaces_exactly_the_values_in_every_quoting_style() {
        let html = "<p>é</p><img src=\"/a.png\"><img src='/b.png' alt=x><img src=/a.png>";
        let images = LocalMedia::find(html, Some(Path::new("/v/page.html"))).unwrap();
        let output = images.rewrite(html, &["a".into(), "b".into()]);
        assert_eq!(
            String::from_utf8(output).unwrap(),
            "<p>é</p><img src=\"a\"><img src='b' alt=x><img src=a>"
        );
    }
}
