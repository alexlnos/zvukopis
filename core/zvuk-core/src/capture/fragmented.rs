//! Recover the complete fragmented MP4 prefix without modifying the recorder's
//! file. Offsets in moof are preserved. Normal MP4s and complete recordings
//! follow the usual zero-copy path in capture::finish.
use crate::{CoreError, Result};
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

fn complete_prefix(file: &mut (impl Read + Seek), length: u64) -> Result<Option<u64>> {
    let mut pos = 0;
    let mut last_complete = None;
    let mut in_fragment = false;
    let mut initialized = false;
    while length - pos >= 8 {
        file.seek(SeekFrom::Start(pos))?;
        let mut head = [0; 8];
        file.read_exact(&mut head)?;
        let (size, header) = match u32::from_be_bytes(head[..4].try_into().unwrap()) {
            0 => {
                // A final open-ended mdat is legal. An unpatched placeholder
                // with zeroed type, on the other hand, is an incomplete box.
                if &head[4..] != b"mdat" {
                    break;
                }
                (length - pos, 8)
            }
            1 if length - pos >= 16 => {
                let mut extended = [0; 8];
                file.read_exact(&mut extended)?;
                (u64::from_be_bytes(extended), 16)
            }
            n => (u64::from(n), 8),
        };
        if size < header || size > length - pos {
            break;
        }
        match &head[4..] {
            b"moov" => initialized = true,
            b"moof" if in_fragment => break,
            b"moof" if initialized => in_fragment = true,
            b"mdat" if in_fragment => {
                if size == header {
                    break;
                }
                last_complete = Some(pos + size);
                in_fragment = false;
            }
            _ => {}
        }
        pos += size;
    }
    if pos == length && !in_fragment {
        return Ok(None);
    }
    if in_fragment && last_complete.is_none() {
        return Err(CoreError::InvalidArgument("Нет полного фрагмента встречи."));
    }
    Ok(last_complete)
}

pub(super) fn recover(input: &Path) -> Result<Option<PathBuf>> {
    let mut file = File::open(input)?;
    let len = file.metadata()?.len();
    let Some(end) = complete_prefix(&mut file, len)? else {
        return Ok(None);
    };
    file.rewind()?;
    let prefix = input.with_file_name("prefix.mp4");
    // A previous attempt might have been interrupted mid-copy. Never follow
    // a stale link or reuse any of its bytes.
    if prefix.symlink_metadata().is_ok() {
        std::fs::remove_file(&prefix)?;
    }
    let mut target = OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&prefix)?;
    if std::io::copy(&mut file.take(end), &mut target)? != end {
        return Err(CoreError::InvalidArgument("Файл встречи изменился."));
    }
    target.sync_all()?;
    Ok(Some(prefix))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    fn prefix(data: &[u8]) -> Result<Option<u64>> {
        complete_prefix(&mut Cursor::new(data), data.len() as u64)
    }
    #[test]
    fn preserves_complete_fragment_and_ignores_torn_tail() {
        let mut data = b"\0\0\0\x08moov\0\0\0\x08moof".to_vec();
        assert!(prefix(&data).is_err());
        data.extend_from_slice(b"\0\0\0\x09mdatX");
        assert_eq!(prefix(&data).unwrap(), None);
        let first = data.len();
        data.extend_from_slice(b"\0\0\0\x08moof\0\0\0\x01mdat\0\0\0\0\0\0\0\x12YY");
        for cut in first + 1..data.len() {
            assert_eq!(prefix(&data[..cut]).unwrap(), Some(first as u64));
        }
        data.extend_from_slice(b"\0\0\0\x08mfra");
        assert_eq!(prefix(&data).unwrap(), None);
        assert_eq!(prefix(b"\0\0\0\x08moov\0\0\0\x09mdatX").unwrap(), None);
    }
}
