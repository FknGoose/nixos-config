//! Minimal RIFF/WAVE reader for `voice-input transcribe` (16 kHz mono input).
//!
//! Supports PCM 8/16/24/32-bit integer and IEEE float32, any channel count
//! (mixed down to mono). Does not resample: tinyasr expects 16 kHz.

pub struct Wav {
    pub sample_rate: u32,
    pub channels: u16,
    pub samples: Vec<f32>,
}

fn u16_at(b: &[u8], off: usize) -> Option<u16> {
    b.get(off..off + 2)
        .map(|s| u16::from_le_bytes([s[0], s[1]]))
}

fn u32_at(b: &[u8], off: usize) -> Option<u32> {
    b.get(off..off + 4)
        .map(|s| u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

pub fn read_wav(path: &str) -> Result<Wav, String> {
    let bytes = std::fs::read(path).map_err(|e| format!("cannot read {path}: {e}"))?;
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(format!("{path}: not a RIFF/WAVE file"));
    }

    let mut format: Option<(u16, u16, u32, u16)> = None; // (tag, channels, rate, bits)
    let mut data: Option<&[u8]> = None;
    let mut off = 12;
    while off + 8 <= bytes.len() {
        let id = &bytes[off..off + 4];
        let size = u32_at(&bytes, off + 4).ok_or("truncated WAV chunk")? as usize;
        let body = off + 8;
        let end = body
            .checked_add(size)
            .filter(|&e| e <= bytes.len())
            .ok_or("truncated WAV chunk")?;
        match id {
            b"fmt " => {
                if size < 16 {
                    return Err(format!("{path}: short fmt chunk"));
                }
                let mut tag = u16_at(&bytes, body).unwrap();
                let channels = u16_at(&bytes, body + 2).unwrap();
                let rate = u32_at(&bytes, body + 4).unwrap();
                let bits = u16_at(&bytes, body + 14).unwrap();
                if tag == 0xFFFE && size >= 40 {
                    // WAVE_FORMAT_EXTENSIBLE: the real format is the first word of the
                    // sub-format GUID at offset 24.
                    tag = u16_at(&bytes, body + 24).unwrap_or(0);
                }
                if channels == 0 {
                    return Err(format!("{path}: zero channels"));
                }
                format = Some((tag, channels, rate, bits));
            }
            b"data" => data = Some(&bytes[body..end]),
            _ => {}
        }
        // Chunks are word aligned.
        off = end + (size & 1);
    }

    let (tag, channels, sample_rate, bits) =
        format.ok_or_else(|| format!("{path}: missing fmt chunk"))?;
    let data = data.ok_or_else(|| format!("{path}: missing data chunk"))?;
    if sample_rate != 16_000 {
        return Err(format!(
            "{path}: sample rate {sample_rate} Hz, expected 16000 Hz"
        ));
    }

    let mut mono = Vec::new();
    let frame_bytes = (channels as usize) * ((bits as usize + 7) / 8);
    if frame_bytes == 0 {
        return Err(format!("{path}: zero frame size"));
    }
    let frames = data.len() / frame_bytes;
    mono.reserve(frames);

    for frame in data.chunks_exact(frame_bytes) {
        let mut sum = 0.0f32;
        for ch in 0..channels as usize {
            let s = &frame[ch * (bits as usize / 8)..];
            let value = match (tag, bits) {
                (1, 8) => (s[0] as f32 - 128.0) / 128.0,
                (1, 16) => i16::from_le_bytes([s[0], s[1]]) as f32 / 32768.0,
                (1, 24) => {
                    let v = i32::from_le_bytes([0, s[0], s[1], s[2]]) >> 8;
                    v as f32 / 8_388_608.0
                }
                (1, 32) => i32::from_le_bytes([s[0], s[1], s[2], s[3]]) as f32 / 2_147_483_648.0,
                (3, 32) => f32::from_le_bytes([s[0], s[1], s[2], s[3]]),
                _ => {
                    return Err(format!(
                        "{path}: unsupported WAV encoding (tag {tag}, {bits} bits)"
                    ))
                }
            };
            sum += value;
        }
        mono.push(sum / channels as f32);
    }

    Ok(Wav {
        sample_rate,
        channels,
        samples: mono,
    })
}
