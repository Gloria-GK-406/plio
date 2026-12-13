mod apng;
use image::{
    DynamicImage, ImageDecoder, ImageError, ImageFormat, ImageReader, ImageResult, Limits,
    error::DecodingError, metadata::Orientation,
};
use std::io::Cursor;
use tiff::tags::{ExtraSamples, Tag};

/// The oriented first frame, with straight alpha and a matching color profile.
/// Capture and edits use the same pixels for the payload and thumbnail.
pub(crate) struct Raster {
    pub pixels: DynamicImage,
    pub format: ImageFormat,
    color: SourceColor,
}

impl Raster {
    pub fn decode(bytes: &[u8]) -> ImageResult<Self> {
        #[cfg(test)]
        super::tests::pause_image_decode();
        let format = image::guess_format(bytes)?;
        let mut limits = Limits::default();
        limits.max_image_width = Some(16384);
        limits.max_image_height = Some(16384);
        limits.max_alloc = Some(128 * 1024 * 1024);
        if format == ImageFormat::Png {
            return apng::first_frame(bytes, limits);
        }
        let mut reader = ImageReader::with_format(Cursor::new(bytes), format);
        reader.limits(limits.clone());
        let mut decoder = reader.into_decoder()?;
        let orientation = decoder.orientation()?;
        let color = SourceColor {
            icc: decoder.icc_profile()?,
            ..Default::default()
        };
        let mut pixels = still(decoder, limits)?;
        if format == ImageFormat::Tiff && pixels.has_alpha() && associated_alpha(bytes)? {
            convert_alpha(&mut pixels, Alpha::Straight);
        }
        Ok(Self::new(pixels, format, orientation, color))
    }

    fn new(
        mut pixels: DynamicImage,
        format: ImageFormat,
        orientation: Orientation,
        mut color: SourceColor,
    ) -> Self {
        pixels.apply_orientation(orientation);
        // A decoder can convert e.g. CMYK to RGB. Never relabel those samples as CMYK.
        let model = if pixels.color().has_color() {
            b"RGB "
        } else {
            b"GRAY"
        };
        color.icc = color.icc.filter(|icc| icc.get(16..20) == Some(model));
        Self {
            pixels,
            format,
            color,
        }
    }

    pub fn png(&mut self) -> ImageResult<Vec<u8>> {
        self.color.encode(&mut self.pixels)
    }

    pub fn thumbnail(mut self) -> ImageResult<Vec<u8>> {
        let (width, height) = (self.pixels.width(), self.pixels.height());
        if width <= 480 && height <= 480 {
            return self.png();
        }
        // Average premultiplied colors so transparent pixels don't darken edges.
        convert_alpha(&mut self.pixels, Alpha::Associated);
        let mut thumb = self.pixels.thumbnail(width.min(480), height.min(480));
        convert_alpha(&mut thumb, Alpha::Straight);
        self.color.encode(&mut thumb)
    }
}

/// Color interpretation travels with the samples, including PNG fallbacks
/// for readers that do not recognize the higher-priority cICP or iCCP.
#[derive(Default)]
struct SourceColor {
    icc: Option<Vec<u8>>,
    cicp: Option<png::CodingIndependentCodePoints>,
    srgb: Option<png::SrgbRenderingIntent>,
    gamma: Option<png::ScaledFloat>,
    chromaticities: Option<png::SourceChromaticities>,
}

impl SourceColor {
    fn encode(&self, pixels: &mut DynamicImage) -> ImageResult<Vec<u8>> {
        let mut info = png::Info::with_size(pixels.width(), pixels.height());
        info.icc_profile = self.icc.as_deref().map(Into::into);
        if self.icc.is_none() {
            info.srgb = self.srgb;
        }
        info.source_gamma = self.gamma;
        info.source_chromaticities = self.chromaticities;
        let color = pixels.color();
        info.color_type = match (color.has_color(), color.has_alpha()) {
            (true, true) => png::ColorType::Rgba,
            (true, false) => png::ColorType::Rgb,
            (false, true) => png::ColorType::GrayscaleAlpha,
            (false, false) => png::ColorType::Grayscale,
        };
        info.bit_depth = match color.bytes_per_pixel() / color.channel_count() {
            1 => png::BitDepth::Eight,
            2 => png::BitDepth::Sixteen,
            _ => {
                return Err(ImageError::Unsupported(
                    image::error::UnsupportedError::from_format_and_kind(
                        ImageFormat::Png.into(),
                        image::error::UnsupportedErrorKind::Color(color.into()),
                    ),
                ));
            }
        };
        let mut bytes = Vec::new();
        self.write_png(&mut bytes, info, pixels)
            .map_err(|err| ImageError::IoError(err.into()))?;
        Ok(bytes)
    }

    fn write_png(
        &self,
        bytes: &mut Vec<u8>,
        info: png::Info<'_>,
        pixels: &mut DynamicImage,
    ) -> Result<(), png::EncodingError> {
        let mut encoder = png::Encoder::with_info(bytes, info)?;
        // Match image's standard PNG output for existing byte-based deduplication.
        encoder.set_compression(png::Compression::Fast);
        encoder.set_filter(png::Filter::Adaptive);
        let mut writer = encoder.write_header()?;
        // png 0.18 reads cICP but does not emit it from Info.
        if let Some(c) = self.cicp {
            writer.write_chunk(
                png::chunk::cICP,
                &[
                    c.color_primaries,
                    c.transfer_function,
                    c.matrix_coefficients,
                    u8::from(c.is_video_full_range_image),
                ],
            )?;
        }
        // Reuse the same buffer and restore native order for thumbnail generation.
        swap_png_order(pixels);
        let result = writer.write_image_data(pixels.as_bytes());
        swap_png_order(pixels);
        result?;
        writer.finish()
    }
}

fn swap_png_order(pixels: &mut DynamicImage) {
    let samples: &mut [u16] = match pixels {
        DynamicImage::ImageLuma16(p) => p,
        DynamicImage::ImageLumaA16(p) => p,
        DynamicImage::ImageRgb16(p) => p,
        DynamicImage::ImageRgba16(p) => p,
        _ => return,
    };
    for sample in samples {
        *sample = sample.to_be();
    }
}

fn still(mut decoder: impl ImageDecoder, mut limits: Limits) -> ImageResult<DynamicImage> {
    // Match ImageReader::decode's budget, including the decoded output.
    limits.reserve(decoder.total_bytes())?;
    decoder.set_limits(limits)?;
    DynamicImage::from_decoder(decoder)
}

// image's TIFF decoder exposes raw samples but not their association tag.
fn associated_alpha(bytes: &[u8]) -> ImageResult<bool> {
    let samples = tiff::decoder::Decoder::new(Cursor::new(bytes))
        .and_then(|mut tiff| tiff.find_tag_unsigned_vec::<u16>(Tag::ExtraSamples))
        .map_err(|e| ImageError::Decoding(DecodingError::new(ImageFormat::Tiff.into(), e)))?;
    Ok(samples.as_deref().and_then(|s| s.first()) == Some(&ExtraSamples::AssociatedAlpha.to_u16()))
}

#[derive(Clone, Copy)]
enum Alpha {
    Straight,
    Associated,
}

fn convert_alpha(image: &mut DynamicImage, target: Alpha) {
    fn convert<T: image::Primitive + Into<f64>>(samples: &mut [T], channels: usize, target: Alpha) {
        let max = T::DEFAULT_MAX_VALUE.into();
        for pixel in samples.chunks_exact_mut(channels) {
            let (alpha, colors) = pixel.split_last_mut().unwrap();
            let a = (*alpha).into();
            if a == max {
                continue;
            }
            let scale = match target {
                Alpha::Associated => a / max,
                Alpha::Straight if a == 0.0 => 0.0,
                Alpha::Straight => max / a,
            };
            for sample in colors {
                let value = ((*sample).into() * scale).min(max);
                *sample = T::from(if max > 1.0 { value.round() } else { value }).unwrap();
            }
        }
    }
    match image {
        DynamicImage::ImageLumaA8(p) => convert(p, 2, target),
        DynamicImage::ImageLumaA16(p) => convert(p, 2, target),
        DynamicImage::ImageRgba8(p) => convert(p, 4, target),
        DynamicImage::ImageRgba16(p) => convert(p, 4, target),
        DynamicImage::ImageRgba32F(p) => convert(p, 4, target),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use png::{BitDepth, ColorType};

    fn animation(color: ColorType, depth: BitDepth, partial: bool) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, 256, 128);
        encoder.set_color(color);
        encoder.set_depth(depth);
        encoder.set_animated(1, 0).unwrap();
        encoder.set_sep_def_img(partial).unwrap();
        let mut writer = encoder.write_header().unwrap();
        let pixel = [1, 2, 3, 4, 5, 6, 7, 8];
        let sample = &pixel[..color.samples() * depth as usize / 8];
        if partial {
            writer
                .write_image_data(&vec![0; sample.len() * 256 * 128])
                .unwrap();
            writer.set_frame_dimension(252, 124).unwrap();
            writer.set_frame_position(2, 2).unwrap();
            let mut frame = sample.repeat(252 * 124);
            for (y, row) in frame.chunks_exact_mut(252 * sample.len()).enumerate() {
                row[0] = y as u8;
            }
            writer.write_image_data(&frame).unwrap();
        } else {
            writer.write_image_data(&sample.repeat(256 * 128)).unwrap();
        }
        writer.finish().unwrap();
        bytes
    }

    #[test]
    fn image_apng_fits_one_canvas_and_rejects_one_byte_less() {
        for (color, depth, partial, bytes_per_pixel) in [
            (ColorType::Rgba, BitDepth::Sixteen, false, 8),
            (ColorType::Rgba, BitDepth::Eight, true, 4),
            (ColorType::Rgb, BitDepth::Eight, false, 3),
            (ColorType::Rgb, BitDepth::Eight, true, 4),
            (ColorType::Rgb, BitDepth::Sixteen, false, 6),
            (ColorType::Grayscale, BitDepth::Eight, false, 1),
            (ColorType::Grayscale, BitDepth::Sixteen, false, 2),
            (ColorType::GrayscaleAlpha, BitDepth::Eight, true, 2),
            (ColorType::GrayscaleAlpha, BitDepth::Sixteen, true, 4),
        ] {
            let data = animation(color, depth, partial);
            let mut limits = Limits::default();
            let budget = 256 * 128 * bytes_per_pixel;
            limits.max_alloc = Some(budget);
            let mut frame = apng::first_frame(&data, limits.clone()).unwrap();
            let still = frame.png().unwrap();
            let decoded = image::load_from_memory(&still).unwrap();
            assert_eq!(decoded.as_bytes().len() as u64, budget);
            assert_eq!(decoded, frame.pixels);
            if partial {
                let rgba = decoded.to_rgba8();
                assert_eq!(rgba.get_pixel(1, 2).0, [0; 4]);
                assert_eq!(rgba.get_pixel(254, 125).0, [0; 4]);
                assert_eq!(rgba.get_pixel(2, 1).0, [0; 4]);
                assert_eq!(rgba.get_pixel(253, 126).0, [0; 4]);
                if color == ColorType::Rgb {
                    assert_eq!(rgba.get_pixel(2, 125).0, [123, 2, 3, 255]);
                    assert_eq!(rgba.get_pixel(253, 125).0, [1, 2, 3, 255]);
                }
            }
            limits.max_alloc = Some(budget - 1);
            assert!(matches!(
                apng::first_frame(&data, limits),
                Err(ImageError::Limits(_))
            ));
        }
    }
}
