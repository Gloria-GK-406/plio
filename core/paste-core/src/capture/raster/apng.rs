//! Read a still PNG or the first APNG canvas without decoding later frames.
use super::{Raster, SourceColor};
use image::{
    ColorType, ImageDecoder, ImageError, ImageFormat, ImageResult, Limits,
    error::{DecodingError, LimitError, LimitErrorKind},
    metadata::Orientation,
};
use png::{BitDepth, Transformations};
use std::io::Cursor;

fn decoding(error: png::DecodingError) -> ImageError {
    match error {
        png::DecodingError::LimitsExceeded => {
            ImageError::Limits(LimitError::from_kind(LimitErrorKind::InsufficientMemory))
        }
        _ => ImageError::Decoding(DecodingError::new(ImageFormat::Png.into(), error)),
    }
}

type Reader<'a> = png::Reader<Cursor<&'a [u8]>>;

fn open<'a>(
    bytes: &'a [u8],
    limits: &Limits,
    transform: Transformations,
) -> ImageResult<Reader<'a>> {
    let mut decoder = png::Decoder::new_with_limits(
        Cursor::new(bytes),
        png::Limits {
            bytes: limits.max_alloc.unwrap_or(u64::MAX) as usize,
        },
    );
    decoder.set_ignore_text_chunk(true);
    let info = decoder.read_header_info().map_err(decoding)?;
    limits.check_dimensions(info.width, info.height)?;
    decoder.set_transformations(transform);
    let mut reader = decoder.read_info().map_err(decoding)?;
    // Without an fcTL before IDAT the default image is only a cover.
    if reader.info().animation_control.is_some() && reader.info().frame_control.is_none() {
        reader.next_frame_info().map_err(decoding)?;
    }
    Ok(reader)
}

pub(super) fn first_frame(bytes: &[u8], limits: Limits) -> ImageResult<Raster> {
    let mut reader = open(bytes, &limits, Transformations::EXPAND)?;
    let info = reader.info();
    let partial = info
        .frame_control
        .is_some_and(|f| (f.width, f.height) != info.size());
    // Only an inset opaque frame needs an extra channel for the transparent margin.
    // png fixes transforms before fcTL is known. Reopen just the headers in this case.
    if partial
        && matches!(
            reader.output_color_type().0,
            png::ColorType::Rgb | png::ColorType::Grayscale
        )
    {
        drop(reader);
        reader = open(bytes, &limits, Transformations::ALPHA)?;
    }
    let info = reader.info();
    let orientation = info
        .exif_metadata
        .as_deref()
        .and_then(Orientation::from_exif_chunk)
        .unwrap_or(Orientation::NoTransforms);
    let color = SourceColor {
        icc: info.icc_profile.as_deref().map(Vec::from),
        cicp: info.coding_independent_code_points,
        srgb: info.srgb,
        gamma: info.gama_chunk,
        chromaticities: info.chrm_chunk,
    };
    let pixels = super::still(Frame(reader), limits)?;
    Ok(Raster::new(pixels, ImageFormat::Png, orientation, color))
}

// DynamicImage allocates the final typed buffer once, including for 16-bit samples.
struct Frame<'a>(Reader<'a>);

impl ImageDecoder for Frame<'_> {
    fn dimensions(&self) -> (u32, u32) {
        self.0.info().size()
    }

    fn color_type(&self) -> ColorType {
        use png::{BitDepth::*, ColorType::*};
        match self.0.output_color_type() {
            (Grayscale, Eight) => ColorType::L8,
            (Grayscale, Sixteen) => ColorType::L16,
            (GrayscaleAlpha, Eight) => ColorType::La8,
            (GrayscaleAlpha, Sixteen) => ColorType::La16,
            (Rgb, Eight) => ColorType::Rgb8,
            (Rgb, Sixteen) => ColorType::Rgb16,
            (Rgba, Eight) => ColorType::Rgba8,
            (Rgba, Sixteen) => ColorType::Rgba16,
            _ => unreachable!("EXPAND unpacks palette and low-bit samples"),
        }
    }

    fn read_image(mut self, data: &mut [u8]) -> ImageResult<()> {
        let frame = self.0.next_frame(data).map_err(decoding)?;
        let info = self.0.info();
        if let Some(control) = info.frame_control
            && (frame.width, frame.height) != info.size()
        {
            place_frame(info, &frame, control, data);
        }
        if frame.bit_depth == BitDepth::Sixteen {
            for pair in data.as_chunks_mut::<2>().0 {
                *pair = u16::from_be_bytes(*pair).to_ne_bytes();
            }
        }
        Ok(())
    }

    fn read_image_boxed(self: Box<Self>, data: &mut [u8]) -> ImageResult<()> {
        (*self).read_image(data)
    }
}

// Source and over are equivalent on an empty canvas. png validates the rectangle.
// Move rows backwards so a shifted row never overwrites unread samples.
fn place_frame(
    info: &png::Info<'_>,
    frame: &png::OutputInfo,
    control: png::FrameControl,
    data: &mut [u8],
) {
    let stride = data.len() / info.height as usize;
    let src_stride = if info.interlaced {
        stride
    } else {
        frame.line_size
    };
    let left = control.x_offset as usize * (stride / info.width as usize);
    let top = control.y_offset as usize * stride;
    for y in (0..frame.height as usize).rev() {
        let src = y * src_stride;
        let row = top + y * stride;
        let dst = row + left;
        data.copy_within(src..src + frame.line_size, dst);
        data[row..dst].fill(0);
        data[dst + frame.line_size..row + stride].fill(0);
    }
    data[..top].fill(0);
}
