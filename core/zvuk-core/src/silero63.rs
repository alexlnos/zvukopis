//! Import precisely the same immutable TorchScript archive as the Mac app.
//! Only read known uncompressed tensor slices. Never evaluate TorchScript.
use crate::{CoreError, Result, Storage};
use std::path::Path;

pub const REV: &str = "63d4a2a7bfce8cd9bb39ed8fa0afcb5236d73e01";
pub const BYTES: u64 = 2_241_404;
const DIGEST: &str = "07b3e9d41c520f59db3ca3f38fb944eb87e641bc3108ba14254f062b3fd9b24a";
const TENSORS: &[(&str, usize, &[usize])] = &[
    ("frontend.stft_basis", 192, &[256, 258]),
    ("enc.0.conv.weight", 264512, &[3, 129, 128]),
    ("enc.0.conv.bias", 462784, &[128]),
    ("enc.1.conv.weight", 463424, &[3, 128, 64]),
    ("enc.1.conv.bias", 561856, &[64]),
    ("enc.2.conv.weight", 562240, &[3, 64, 64]),
    ("enc.2.conv.bias", 611520, &[64]),
    ("enc.3.conv.weight", 611904, &[3, 64, 128]),
    ("enc.3.conv.bias", 710336, &[128]),
    ("lstm.weight_ih", 710976, &[128, 512]),
    ("lstm.weight_hh", 973248, &[128, 512]),
    ("lstm.bias_ih", 1235520, &[512]),
    ("lstm.bias_hh", 1237696, &[512]),
    ("head.weight", 1239872, &[128]),
    ("head.bias", 1240512, &[1]),
];

struct Gguf(Vec<u8>);
impl Gguf {
    fn u32(&mut self, n: u32) {
        self.0.extend(n.to_le_bytes())
    }
    fn size(&mut self, n: usize) {
        self.0.extend((n as u64).to_le_bytes())
    }
    fn text(&mut self, s: &str) {
        self.size(s.len());
        self.0.extend(s.as_bytes())
    }
    fn pair(&mut self, key: &str, s: &str) {
        self.text(key);
        self.u32(8);
        self.text(s)
    }
    fn number(&mut self, key: &str, n: u32) {
        self.text(key);
        self.u32(4);
        self.u32(n)
    }
    fn align(&mut self) {
        self.0.resize(self.0.len().next_multiple_of(32), 0)
    }
}

pub fn convert(path: &Path) -> Result<()> {
    if path.metadata()?.len() != BYTES || Storage::checksum(path)? != DIGEST {
        return Err(CoreError::InvalidModel);
    }
    let weights = std::fs::read(path)?;
    if weights.len() != BYTES as usize {
        return Err(CoreError::InvalidModel);
    }
    let mut buf = Gguf(b"GGUF".to_vec());
    buf.u32(3);
    buf.size(TENSORS.len());
    buf.size(30);
    for (k, v) in [
        ("general.architecture", "silero_vad"),
        ("general.name", "Silero VAD v6.3"),
        ("general.basename", "silero-vad"),
        ("general.version", "v6.3"),
        ("general.size_label", "309K"),
        ("general.author", "Silero Team"),
        ("general.organization", "snakers4"),
        ("general.license", "mit"),
        ("general.license.name", "MIT"),
        (
            "general.license.link",
            "https://github.com/snakers4/silero-vad/blob/master/LICENSE",
        ),
        ("general.repo_url", "https://github.com/snakers4/silero-vad"),
        (
            "general.source.url",
            "https://github.com/snakers4/silero-vad/tree/v6.3",
        ),
        (
            "general.description",
            "Silero VAD 16 kHz voice activity detector (STFT, 4-layer conv encoder, LSTM cell, sigmoid head): one speech probability per 32 ms frame.",
        ),
    ] {
        buf.pair(k, v)
    }
    buf.number("general.file_type", 0);
    buf.text("general.tags");
    buf.u32(9);
    buf.u32(8);
    buf.size(1);
    buf.text("voice-activity-detection");
    buf.pair("stt.variant", "silero-vad-v6.3");
    buf.pair("stt.silero_vad.source_sha256", DIGEST);
    for (k, v) in [
        ("stt.frontend.sample_rate", 16000),
        ("stt.frontend.n_fft", 256),
        ("stt.frontend.hop_length", 128),
        ("stt.vad.frame_samples", 512),
        ("stt.silero_vad.context_samples", 64),
        ("stt.silero_vad.reflect_pad", 64),
    ] {
        buf.number(k, v)
    }
    for (name, values) in [
        ("encoder_channels", &[129, 128, 64, 64, 128][..]),
        ("encoder_strides", &[1, 2, 2, 1][..]),
    ] {
        buf.text(&format!("stt.silero_vad.{name}"));
        buf.u32(9);
        buf.u32(5);
        buf.size(values.len());
        for &v in values {
            buf.u32(v)
        }
    }
    buf.number("stt.silero_vad.lstm_hidden", 128);
    for key in [
        "streaming",
        "translate",
        "lang_detect",
        "speaker_diarization",
    ] {
        buf.text(&format!("stt.capability.{key}"));
        buf.u32(7);
        buf.0.push(u8::from(key == "streaming"));
    }
    let mut offset = 0;
    for &(name, _, shape) in TENSORS {
        buf.text(name);
        buf.u32(shape.len() as u32);
        for &n in shape {
            buf.size(n)
        }
        buf.u32(0);
        buf.size(offset);
        offset += 4 * shape.iter().product::<usize>();
    }
    buf.align();
    for &(_, start, shape) in TENSORS {
        buf.0
            .extend(&weights[start..start + 4 * shape.iter().product::<usize>()]);
    }
    buf.align();
    std::fs::write(path, buf.0)?;
    Ok(())
}
