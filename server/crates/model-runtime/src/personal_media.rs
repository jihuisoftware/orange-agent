//! Shared, bounded decoding of personal uploads. No external process, URL or path.
use orange_protocol::personal_media::{Format, MAX_PIXELS, MAX_SECONDS, MAX_SIDE};
use std::io::Cursor;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    TooLarge,
    Invalid,
    Unsupported,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Details {
    Png {
        width: u32,
        height: u32,
    },
    Wav {
        rate: u32,
        channels: u16,
        duration_ms: u32,
        peaks: Vec<u16>,
    },
    Text {
        characters: usize,
    },
}

pub fn inspect(format: Format, bytes: &[u8]) -> Result<Details, Error> {
    if bytes.len() > format.limit() {
        return Err(Error::TooLarge);
    }
    if bytes.is_empty() {
        return Err(Error::Invalid);
    }
    match format {
        Format::Text => {
            let text = std::str::from_utf8(bytes).map_err(|_| Error::Invalid)?;
            if text.trim().is_empty()
                || text
                    .chars()
                    .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
            {
                return Err(Error::Invalid);
            }
            Ok(Details::Text {
                characters: text.chars().count(),
            })
        }
        Format::Wav => wave(bytes),
        Format::Png => image(bytes),
    }
}

// Only canonical PCM with a single data chunk. Reject metadata, ambiguous
// lengths, partial sample frames and bytes outside the declared RIFF.
fn wave(b: &[u8]) -> Result<Details, Error> {
    if b.len() <= 44 || &b[..4] != b"RIFF" || &b[8..16] != b"WAVEfmt " || &b[36..40] != b"data" {
        return Err(Error::Invalid);
    }
    let word = |i: usize| u16::from_le_bytes([b[i], b[i + 1]]);
    let value = |i: usize| u32::from_le_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]]);
    let rate = value(24);
    let channels = word(22);
    let size = value(40);
    if value(4) as usize != b.len() - 8 || size as usize != b.len() - 44 {
        return Err(Error::Invalid);
    }
    if value(16) != 16
        || word(20) != 1
        || !matches!(channels, 1 | 2)
        || word(34) != 16
        || !(8000..=48000).contains(&rate)
    {
        return Err(Error::Unsupported);
    }
    let block = channels * 2;
    if word(32) != block
        || value(28) != rate * u32::from(block)
        || !size.is_multiple_of(u32::from(block))
    {
        return Err(Error::Invalid);
    }
    let frames = size / u32::from(block);
    if frames > MAX_SECONDS * rate {
        return Err(Error::TooLarge);
    }
    let duration_ms = (u64::from(frames) * 1000).div_ceil(u64::from(rate)) as u32;
    let mut peaks = vec![0u16; 96];
    for (i, frame) in b[44..].chunks_exact(block as usize).enumerate() {
        let n = i * 96 / (frames as usize);
        for sample in frame.chunks_exact(2) {
            let value = i16::from_le_bytes([sample[0], sample[1]]).unsigned_abs();
            peaks[n] = peaks[n].max(value);
        }
    }
    Ok(Details::Wav {
        rate,
        channels,
        duration_ms,
        peaks,
    })
}

fn image(b: &[u8]) -> Result<Details, Error> {
    if b.len() < 45 || !b.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err(Error::Invalid);
    }
    let mut pos = 8;
    let mut data = false;
    let mut end = false;
    let mut chunks = 0;
    while pos < b.len() {
        let h = b.get(pos..pos + 8).ok_or(Error::Invalid)?;
        let size = u32::from_be_bytes(h[..4].try_into().map_err(|_| Error::Invalid)?) as usize;
        let crc = (pos + 8).checked_add(size).ok_or(Error::Invalid)?;
        let next = crc.checked_add(4).ok_or(Error::Invalid)?;
        if next > b.len() || b[crc..next] != crc32fast::hash(&b[pos + 4..crc]).to_be_bytes() {
            return Err(Error::Invalid);
        }
        chunks += 1;
        if chunks > 8192 {
            return Err(Error::TooLarge);
        }
        match &h[4..] {
            b"IHDR" if pos == 8 && size == 13 => {
                let width = u32::from_be_bytes(b[16..20].try_into().map_err(|_| Error::Invalid)?);
                let height = u32::from_be_bytes(b[20..24].try_into().map_err(|_| Error::Invalid)?);
                if width == 0 || height == 0 {
                    return Err(Error::Invalid);
                }
                if width > MAX_SIDE || height > MAX_SIDE || width * height > MAX_PIXELS {
                    return Err(Error::TooLarge);
                }
                if b[24] != 8 || !matches!(b[25], 2 | 6) || b[26..29] != [0, 0, 0] {
                    return Err(Error::Unsupported);
                }
            }
            b"IDAT" if pos > 8 => data = true,
            b"IEND" if size == 0 && data && next == b.len() => end = true,
            b"sRGB" if pos > 8 && !data && size == 1 => {}
            b"pHYs" if pos > 8 && !data && size == 9 => {}
            b"gAMA" if pos > 8 && !data && size == 4 => {}
            b"cHRM" if pos > 8 && !data && size == 32 => {}
            _ => return Err(Error::Unsupported),
        }
        pos = next;
    }
    if !end {
        return Err(Error::Invalid);
    }
    let mut decoder = png::Decoder::new(Cursor::new(b));
    decoder.set_limits(png::Limits {
        bytes: 40 * 1024 * 1024,
    });
    let mut reader = decoder.read_info().map_err(|_| Error::Invalid)?;
    let size = reader
        .output_buffer_size()
        .filter(|n| *n <= MAX_PIXELS as usize * 4)
        .ok_or(Error::TooLarge)?;
    let mut pixels = vec![0; size];
    let info = reader.next_frame(&mut pixels).map_err(|_| Error::Invalid)?;
    if info.buffer_size() != size {
        return Err(Error::Invalid);
    }
    reader.finish().map_err(|_| Error::Invalid)?;
    Ok(Details::Png {
        width: info.width,
        height: info.height,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn small_png() -> Vec<u8> {
        let mut data = Vec::new();
        {
            let mut encoder = png::Encoder::new(&mut data, 2, 1);
            encoder.set_color(png::ColorType::Rgb);
            encoder.set_depth(png::BitDepth::Eight);
            encoder
                .write_header()
                .expect("header")
                .write_image_data(&[1, 2, 3, 4, 5, 6])
                .expect("pixels");
        }
        data
    }
    fn sound() -> Vec<u8> {
        let mut raw = b"RIFF".to_vec();
        raw.extend(40u32.to_le_bytes());
        raw.extend(b"WAVEfmt ");
        raw.extend(16u32.to_le_bytes());
        raw.extend([1, 0, 1, 0]);
        raw.extend(16000u32.to_le_bytes());
        raw.extend(32000u32.to_le_bytes());
        raw.extend([2, 0, 16, 0]);
        raw.extend(b"data");
        raw.extend(4u32.to_le_bytes());
        raw.extend([0, 128, 255, 127]);
        raw
    }
    #[test]
    fn canonical_pcm_and_corruption() {
        let b = sound();
        let Details::Wav {
            rate,
            channels,
            duration_ms,
            peaks,
        } = inspect(Format::Wav, &b).expect("WAV")
        else {
            panic!("type")
        };
        assert_eq!(
            (rate, channels, duration_ms, peaks[0]),
            (16000, 1, 1, 32768)
        );
        for index in [0, 4, 8, 12, 16, 20, 22, 24, 28, 32, 34, 36, 40] {
            let mut bad = b.clone();
            bad[index] ^= 0xff;
            assert!(inspect(Format::Wav, &bad).is_err());
        }
        for n in 0..b.len() {
            assert!(inspect(Format::Wav, &b[..n]).is_err());
        }
        assert!(inspect(Format::Wav, &small_png()).is_err());
    }
    #[test]
    fn verified_pixels_reject_trailing_bytes_bad_crc_and_bombs() {
        let b = small_png();
        assert_eq!(
            inspect(Format::Png, &b),
            Ok(Details::Png {
                width: 2,
                height: 1
            })
        );
        for n in 0..b.len() {
            assert!(inspect(Format::Png, &b[..n]).is_err());
        }
        let mut bad = b.clone();
        bad[42] ^= 1;
        assert!(inspect(Format::Png, &bad).is_err());
        let mut trailing = b.clone();
        trailing.extend(b"unexpected");
        assert!(inspect(Format::Png, &trailing).is_err());
        let mut large = b;
        large[16..20].copy_from_slice(&u32::MAX.to_be_bytes());
        let crc = crc32fast::hash(&large[12..29]);
        large[29..33].copy_from_slice(&crc.to_be_bytes());
        assert_eq!(inspect(Format::Png, &large), Err(Error::TooLarge));
    }
    #[test]
    fn documents_are_text_only() {
        assert_eq!(
            inspect(Format::Text, "橙子\n".as_bytes()),
            Ok(Details::Text { characters: 3 })
        );
        for b in [b"\x7fELF".as_slice(), b"a\0b", b"\xff", b" \t"] {
            assert!(inspect(Format::Text, b).is_err());
        }
        assert_eq!(
            inspect(Format::Text, &vec![b'a'; 65537]),
            Err(Error::TooLarge)
        );
    }
}
