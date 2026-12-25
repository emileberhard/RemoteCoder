use std::fs::File;
use std::io::{self, BufReader};
use std::sync::Arc;

use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use image::codecs::jpeg::JpegEncoder;
use image::codecs::png::{CompressionType, FilterType, PngEncoder};
use image::{DynamicImage, ImageDecoder, ImageEncoder, ImageReader};
use serde::Deserialize;

use super::{DownloadError, FileDownloads, FileSource, normalized_path};

pub(super) const MAX_PREVIEWS: usize = 2;
const MAX_PREVIEW_PIXELS: u32 = 1024;
const MAX_SOURCE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_DECODED_BYTES: u64 = 192 * 1024 * 1024;
const JPEG_QUALITY: u8 = 80;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PreviewRequest {
    path: String,
    max_pixels: u32,
}

struct Preview {
    content_type: &'static str,
    bytes: Vec<u8>,
}

impl FileDownloads {
    pub(crate) async fn preview(&self, request: PreviewRequest) -> Result<Response, DownloadError> {
        let path = normalized_path(&request.path)?;
        let pixels = request.max_pixels.clamp(1, MAX_PREVIEW_PIXELS);
        let render = async {
            let permit = Arc::clone(&self.previews)
                .acquire_owned()
                .await
                .map_err(|_| DownloadError::Draining)?;
            tokio::task::spawn_blocking(move || {
                let _permit = permit;
                render(FileSource::open(path)?.file, pixels)
            })
            .await
            .map_err(|error| DownloadError::Io(io::Error::other(error)))?
        };
        let preview = tokio::select! {
            () = self.shutdown.cancelled() => return Err(DownloadError::Draining),
            preview = render => preview?,
        };
        Ok((
            StatusCode::OK,
            [
                (header::CONTENT_TYPE, preview.content_type),
                (header::CACHE_CONTROL, "no-store"),
            ],
            preview.bytes,
        )
            .into_response())
    }
}

fn unsupported(error: image::ImageError) -> DownloadError {
    match error {
        image::ImageError::IoError(error) => error.into(),
        _ => DownloadError::Unsupported,
    }
}

fn render(file: File, pixels: u32) -> Result<Preview, DownloadError> {
    if file.metadata()?.len() > MAX_SOURCE_BYTES {
        return Err(DownloadError::Unsupported);
    }
    let mut decoder = ImageReader::new(BufReader::new(file))
        .with_guessed_format()?
        .into_decoder()
        .map_err(unsupported)?;
    if decoder.total_bytes() > MAX_DECODED_BYTES {
        return Err(DownloadError::Unsupported);
    }
    let orientation = decoder.orientation().map_err(unsupported)?;
    let rgb_profile = decoder
        .icc_profile()
        .map_err(unsupported)?
        .filter(|profile| profile.get(16..20) == Some(b"RGB "));
    let mut image = DynamicImage::from_decoder(decoder).map_err(unsupported)?;
    if image.width().max(image.height()) > pixels {
        image = image.thumbnail(pixels, pixels);
    }
    image.apply_orientation(orientation);
    let image = image.into_rgba8();
    let opaque = image.pixels().all(|pixel| pixel.0[3] == u8::MAX);
    let mut bytes = Vec::new();
    if opaque {
        let image = DynamicImage::from(image).into_rgb8();
        encode(
            JpegEncoder::new_with_quality(&mut bytes, JPEG_QUALITY),
            rgb_profile,
            image.into(),
        )?;
    } else {
        let encoder =
            PngEncoder::new_with_quality(&mut bytes, CompressionType::Best, FilterType::Adaptive);
        encode(encoder, rgb_profile, image.into())?;
    }
    Ok(Preview {
        content_type: if opaque { "image/jpeg" } else { "image/png" },
        bytes,
    })
}

fn encode(
    mut encoder: impl ImageEncoder,
    profile: Option<Vec<u8>>,
    image: DynamicImage,
) -> Result<(), DownloadError> {
    if let Some(profile) = profile {
        encoder
            .set_icc_profile(profile)
            .map_err(|error| DownloadError::Io(io::Error::other(error)))?;
    }
    image.write_with_encoder(encoder).map_err(unsupported)
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{GenericImageView, Rgb, RgbImage, Rgba, RgbaImage};

    fn saved(image: DynamicImage, name: &str) -> (tempfile::TempDir, File) {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join(name);
        image.save(&path).unwrap();
        let file = File::open(path).unwrap();
        (directory, file)
    }

    #[test]
    fn an_opaque_picture_becomes_a_small_jpeg_and_transparency_stays_png() {
        let opaque = RgbaImage::from_fn(1200, 600, |x, _| Rgba([(x / 5) as u8, 40, 90, 255]));
        let (_directory, file) = saved(opaque.into(), "screenshot.png");
        let preview = render(file, 192).unwrap();
        assert_eq!(preview.content_type, "image/jpeg");
        let decoded = image::load_from_memory(&preview.bytes).unwrap();
        assert_eq!(decoded.dimensions(), (192, 96));

        let see_through = RgbaImage::from_pixel(300, 300, Rgba([10, 20, 30, 128]));
        let (_directory, file) = saved(see_through.into(), "icon.png");
        let preview = render(file, 192).unwrap();
        assert_eq!(preview.content_type, "image/png");
        let decoded = image::load_from_memory(&preview.bytes).unwrap();
        assert_eq!(decoded.get_pixel(5, 5), Rgba([10, 20, 30, 128]));
    }

    #[test]
    fn a_small_picture_keeps_its_size() {
        let (_directory, file) = saved(
            RgbImage::from_pixel(40, 20, Rgb([200, 0, 0])).into(),
            "dot.jpg",
        );
        let preview = render(file, 192).unwrap();
        assert_eq!(
            image::load_from_memory(&preview.bytes)
                .unwrap()
                .dimensions(),
            (40, 20)
        );
    }

    #[test]
    fn a_file_that_is_not_a_known_picture_is_unsupported() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("notes.png");
        std::fs::write(&path, "%PDF-1.7 not a picture").unwrap();
        assert!(matches!(
            render(File::open(path).unwrap(), 192),
            Err(DownloadError::Unsupported)
        ));
    }
}
