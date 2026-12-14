use std::fs::OpenOptions;
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::OpenOptionsExt;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::files::upload::StoredUpload;

const LEVEL_COUNT: usize = 64;

#[derive(Clone, Deserialize, Serialize)]
pub(super) struct Wave {
    pub(super) duration_ms: u64,
    pub(super) peaks: Vec<u16>,
}

struct Pcm {
    rate: u32,
    channels: u16,
}

fn u32_at(bytes: &[u8; 16], index: usize) -> u32 {
    u32::from_le_bytes([
        bytes[index],
        bytes[index + 1],
        bytes[index + 2],
        bytes[index + 3],
    ])
}

fn format(bytes: [u8; 16]) -> Option<Pcm> {
    let channels = u16::from_le_bytes([bytes[2], bytes[3]]);
    let rate = u32_at(&bytes, 4);
    let frame_bytes = u16::from_le_bytes([bytes[12], bytes[13]]);
    (bytes[0..2] == [1, 0]
        && bytes[14..16] == [16, 0]
        && channels > 0
        && channels.checked_mul(2) == Some(frame_bytes)
        && rate > 0
        && rate.checked_mul(u32::from(frame_bytes)) == Some(u32_at(&bytes, 8)))
    .then_some(Pcm { rate, channels })
}

fn pcm_data(file: &mut (impl Read + Seek), bytes: u64) -> io::Result<Option<(Pcm, u64, u64)>> {
    if bytes < 44 {
        return Ok(None);
    }
    let mut header = [0; 12];
    file.read_exact(&mut header)?;
    if &header[..4] != b"RIFF"
        || &header[8..] != b"WAVE"
        || u64::from(u32::from_le_bytes([
            header[4], header[5], header[6], header[7],
        ])) + 8
            != bytes
    {
        return Ok(None);
    }
    let mut pcm = None;
    let mut offset = 12;
    for _ in 0..64 {
        if offset + 8 > bytes {
            break;
        }
        file.seek(SeekFrom::Start(offset))?;
        let mut chunk = [0; 8];
        file.read_exact(&mut chunk)?;
        let length = u64::from(u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]));
        let start = offset + 8;
        offset = start + length + length % 2;
        if offset > bytes {
            break;
        }
        match &chunk[..4] {
            b"fmt " if length >= 16 => {
                let mut header = [0; 16];
                file.read_exact(&mut header)?;
                pcm = format(header);
            }
            b"data" => {
                return Ok(pcm
                    .filter(|pcm| length != 0 && length % (u64::from(pcm.channels) * 2) == 0)
                    .map(|pcm| (pcm, start, length)));
            }
            _ => {}
        }
    }
    Ok(None)
}

pub(super) fn inspect(upload: &StoredUpload) -> io::Result<Option<Wave>> {
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&upload.path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.len() != upload.bytes {
        return Err(io::Error::from(io::ErrorKind::InvalidData));
    }
    let Some((pcm, start, data_bytes)) = pcm_data(&mut file, upload.bytes)? else {
        return Ok(None);
    };
    file.rewind()?;
    let channels = u64::from(pcm.channels);
    let frames = data_bytes / (2 * channels);
    let mut hash = Sha256::new();
    let mut peaks = vec![0; LEVEL_COUNT];
    let mut offset = 0;
    let mut buffer = [0; 64 * 1024];
    while offset < upload.bytes {
        let length = (upload.bytes - offset).min(buffer.len() as u64) as usize;
        let block = &mut buffer[..length];
        file.read_exact(block)?;
        hash.update(&*block);
        let first = offset.max(start);
        let end = (offset + length as u64).min(start + data_bytes);
        if first < end {
            let data = &block[(first - offset) as usize..(end - offset) as usize];
            let (samples, _) = data.as_chunks::<2>();
            for (index, &sample) in samples.iter().enumerate() {
                let sample_index = (first - start) / 2 + index as u64;
                let frame = sample_index / channels;
                let bin = (frame * LEVEL_COUNT as u64 / frames) as usize;
                let peak = i16::from_le_bytes(sample).unsigned_abs();
                peaks[bin] = peaks[bin].max(peak);
            }
        }
        offset += length as u64;
    }
    if file.read(&mut buffer[..1])? != 0 || crate::ids::lower_hex(&hash.finalize()) != upload.sha256
    {
        return Err(io::Error::from(io::ErrorKind::InvalidData));
    }
    let duration_ms = frames * 1000 / u64::from(pcm.rate);
    Ok(Some(Wave { duration_ms, peaks }))
}
