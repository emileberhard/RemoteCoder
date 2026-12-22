use std::cell::RefCell;
use std::io::Read as _;

use lol_html::html_content::TextType;
use lol_html::{HtmlRewriter, Settings, doc_text, element};

use super::visual_store::{Resource, resolve};
use crate::config::HostPaths;

const LIMIT_BYTES: usize = 6_000;
const BREAKS: &str = "p,div,li,h1,h2,h3,h4,h5,h6,tr,td,th,br,section,article,button,summary,details,label,option,text";

pub(crate) fn read(paths: &HostPaths, digest: &str) -> Option<String> {
    let Resource::File(mut file, _, _) = resolve(paths, digest, Some("index.html")).ok()?? else {
        return None;
    };
    let mut html = Vec::new();
    file.read_to_end(&mut html).ok()?;
    visible_text(&html)
}

fn visible_text(html: &[u8]) -> Option<String> {
    let text = RefCell::new(String::new());
    let mut rewriter = HtmlRewriter::new(
        Settings::new()
            .append_element_content_handler(element!(BREAKS, |_| {
                text.borrow_mut().push('\n');
                Ok(())
            }))
            .append_document_content_handler(doc_text!(|chunk| {
                if chunk.text_type() == TextType::Data {
                    text.borrow_mut()
                        .push_str(&chunk.as_str().replace('\n', " "));
                }
                Ok(())
            })),
        |_: &[u8]| {},
    );
    rewriter.write(html).ok()?;
    rewriter.end().ok()?;
    let text = text
        .into_inner()
        .replace("&nbsp;", " ")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&amp;", "&");
    let mut lines = text
        .lines()
        .map(|line| line.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    if lines.len() > LIMIT_BYTES {
        let kept = lines.floor_char_boundary(LIMIT_BYTES);
        let left_out = lines.len() - kept;
        lines.truncate(kept);
        lines.push_str(&format!("\n[… {left_out} bytes of this visual left out …]"));
    }
    (!lines.is_empty()).then_some(lines)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_text_a_person_could_read_is_kept() {
        let page = b"<html><head><title>Plan</title><style>p{color:red}</style></head><body><h1>Two &amp; three</h1><p>First\n  line</p><script>const hidden = '<p>no</p>';</script><button>Ship</button></body></html>";
        assert_eq!(
            visible_text(page).as_deref(),
            Some("Two & three\nFirst line\nShip")
        );
        assert_eq!(visible_text(b"<script>draw()</script>"), None);
    }
}
