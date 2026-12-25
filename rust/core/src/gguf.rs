//! Reads the description at the start of a `.gguf` file.
//!
//! These files come from strangers. Every length, count and offset is compared with what is
//! really in the file before it is used, sums are checked for overflow, nothing is allocated
//! from a number in the file, and reading stops at fixed limits.
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use unicode_general_category::{get_general_category, GeneralCategory as G};

const HEADER: u64 = 256 << 20;
const FIELDS: u64 = 65_536;
const TENSORS: u64 = 262_144;
const KEY_LENGTH: u64 = 65_535;
const TENSOR_NAME: u64 = 1_024;
pub const KEPT_TEXT: usize = 262_144;
const KEPT_LIST: u64 = 1_024;
const KEPT_LIST_TEXT: usize = 256;

type Result<T> = std::result::Result<T, String>;
const ENDS_EARLY: &str = "The file ends in the middle of its own description. The download was cut short.";

#[derive(Debug)]
pub enum Value {
    Unsigned(u64),
    Signed(i64),
    Number(f64),
    /// A 32-bit number, kept apart so it can be widened the way Swift does.
    Flag(bool),
    Text(String, u64),
    List(&'static str, u64, Vec<Value>),
}

impl Value {
    pub fn type_name(&self) -> String {
        match self {
            Value::Unsigned(_) | Value::Signed(_) => "whole number".into(),
            Value::Number(_) => "number".into(),
            Value::Flag(_) => "yes/no".into(),
            Value::Text(..) => "text".into(),
            Value::List(kind, ..) => format!("list of {kind}"),
        }
    }
    pub fn whole(&self) -> Option<u64> {
        match *self {
            Value::Unsigned(n) => Some(n),
            Value::Signed(n) => u64::try_from(n).ok(),
            Value::Flag(on) => Some(on as u64),
            _ => None,
        }
    }
    pub fn string(&self) -> Option<&str> {
        match self {
            Value::Text(s, _) => Some(s),
            _ => None,
        }
    }
}

/// How ggml stores numbers: `block` numbers take `bytes` bytes. From llama.cpp b13171.
pub fn tensor_type(id: u32) -> Option<(&'static str, u64, u64)> {
    Some(match id {
        0 => ("F32", 1, 4), 1 => ("F16", 1, 2), 2 => ("Q4_0", 32, 18), 3 => ("Q4_1", 32, 20),
        6 => ("Q5_0", 32, 22), 7 => ("Q5_1", 32, 24), 8 => ("Q8_0", 32, 34), 9 => ("Q8_1", 32, 36),
        10 => ("Q2_K", 256, 84), 11 => ("Q3_K", 256, 110), 12 => ("Q4_K", 256, 144),
        13 => ("Q5_K", 256, 176), 14 => ("Q6_K", 256, 210), 15 => ("Q8_K", 256, 292),
        16 => ("IQ2_XXS", 256, 66), 17 => ("IQ2_XS", 256, 74), 18 => ("IQ3_XXS", 256, 98),
        19 => ("IQ1_S", 256, 50), 20 => ("IQ4_NL", 32, 18), 21 => ("IQ3_S", 256, 110),
        22 => ("IQ2_S", 256, 82), 23 => ("IQ4_XS", 256, 136), 24 => ("I8", 1, 1), 25 => ("I16", 1, 2),
        26 => ("I32", 1, 4), 27 => ("I64", 1, 8), 28 => ("F64", 1, 8), 29 => ("IQ1_M", 256, 56),
        30 => ("BF16", 1, 2), 34 => ("TQ1_0", 256, 54), 35 => ("TQ2_0", 256, 66),
        39 => ("MXFP4", 32, 17), 40 => ("NVFP4", 64, 36), 41 => ("Q1_0", 128, 18),
        42 => ("Q2_0", 64, 18), 43 => ("F8_E4M3", 1, 1),
        _ => return None,
    })
}

pub struct Tensor {
    pub name: String,
    pub shape: Vec<u64>,
    pub type_id: u32,
    pub offset: u64,
    pub elements: u64,
    /// Unknown when the file uses a number format this version doesn't know.
    pub bytes: Option<u64>,
}

impl Tensor {
    pub fn type_name(&self) -> String {
        tensor_type(self.type_id).map_or_else(|| format!("type {}", self.type_id), |t| t.0.to_string())
    }
}

pub struct Gguf {
    pub file_size: u64,
    pub version: u32,
    /// In the file's order.
    pub fields: Vec<(String, Value)>,
    index: HashMap<String, usize>,
    pub tensors: Vec<Tensor>,
    /// How long the file has to be to hold every tensor it lists.
    pub expected_size: u64,
}

/// Safe to show: hidden and direction-changing characters are written out.
pub fn shown(text: &str, keep_lines: bool) -> String {
    let mut out = String::new();
    for c in text.chars() {
        let hidden = matches!(get_general_category(c),
            G::Control | G::Format | G::LineSeparator | G::ParagraphSeparator | G::PrivateUse);
        if !hidden || c == '\u{200D}' || (keep_lines && (c == '\n' || c == '\t')) {
            out.push(c);
        } else {
            out.push_str(&format!("‹{:X}›", c as u32));
        }
    }
    out
}

/// Reads forward through a file and never past its end or the header limit.
struct Reader {
    file: File,
    size: u64,
    position: u64,
    buffer: Vec<u8>,
    start: u64,
}

impl Reader {
    fn new(path: &Path) -> Result<Reader> {
        let mut options = std::fs::OpenOptions::new();
        options.read(true);
        // O_NONBLOCK: a pipe with a .gguf name must not hang the app.
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            #[cfg(target_os = "linux")]
            options.custom_flags(0o4000);
            #[cfg(target_os = "macos")]
            options.custom_flags(0x4);
        }
        let file = options.open(path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                "The file isn't there any more.".to_string()
            } else {
                format!("The computer didn't let Guffy read this file ({e}).")
            }
        })?;
        match file.metadata() {
            Ok(m) if m.is_file() => Ok(Reader { file, size: m.len(), position: 0, buffer: Vec::new(), start: 0 }),
            _ => Err("This is a folder or a device, not a file.".into()),
        }
    }

    fn remaining(&self) -> u64 {
        self.size.min(HEADER) - self.position
    }

    fn need(&self, count: u64) -> Result<()> {
        if count <= self.remaining() {
            return Ok(());
        }
        if self.size > HEADER && count <= self.size - self.position {
            return Err("The file's description is larger than 256 MB. No real model needs that, so Guffy stopped reading.".into());
        }
        Err(ENDS_EARLY.into())
    }

    /// `count` bytes at `position`. The caller has checked `remaining`.
    fn bytes(&mut self, count: usize) -> Result<&[u8]> {
        if self.position < self.start || self.position - self.start + count as u64 > self.buffer.len() as u64 {
            let wanted = (count.max(1 << 18) as u64).min(self.size - self.position);
            self.buffer.clear();
            self.file.seek(SeekFrom::Start(self.position)).map_err(|_| ENDS_EARLY.to_string())?;
            (&mut self.file).take(wanted).read_to_end(&mut self.buffer).map_err(|_| ENDS_EARLY.to_string())?;
            self.start = self.position;
        }
        let from = (self.position - self.start) as usize;
        self.buffer.get(from..from + count).ok_or_else(|| ENDS_EARLY.to_string())
    }

    fn skip(&mut self, count: u64) -> Result<()> {
        self.need(count)?;
        self.position += count;
        Ok(())
    }

    fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        self.need(N as u64)?;
        let mut out = [0; N];
        out.copy_from_slice(self.bytes(N)?);
        self.position += N as u64;
        Ok(out)
    }
    fn u8(&mut self) -> Result<u8> { Ok(u8::from_le_bytes(self.array()?)) }
    fn u16(&mut self) -> Result<u16> { Ok(u16::from_le_bytes(self.array()?)) }
    fn u32(&mut self) -> Result<u32> { Ok(u32::from_le_bytes(self.array()?)) }
    fn u64(&mut self) -> Result<u64> { Ok(u64::from_le_bytes(self.array()?)) }

    /// The text, cut to `keep` bytes, and its full length in the file.
    fn text(&mut self, max: u64, keep: usize) -> Result<(String, u64)> {
        let length = self.u64()?;
        if length > max {
            return Err(format!("The file has a name of {length} characters, which can't be right. It is damaged."));
        }
        self.need(length)?;
        let kept = length.min(keep as u64) as usize;
        let text = String::from_utf8_lossy(self.bytes(kept)?).into_owned();
        self.position += length;
        Ok((text, length))
    }
}

fn unknown_value(kind: u32) -> String {
    format!("The description uses an unknown kind of value ({kind}). The file is damaged or newer than this app.")
}
const NESTED: &str = "The file has a list inside a list, which GGUF readers don't accept.";

fn value(r: &mut Reader, kind: u32, in_list: bool) -> Result<Value> {
    Ok(match kind {
        0 => Value::Unsigned(r.u8()?.into()),
        1 => Value::Signed((r.u8()? as i8).into()),
        2 => Value::Unsigned(r.u16()?.into()),
        3 => Value::Signed((r.u16()? as i16).into()),
        4 => Value::Unsigned(r.u32()?.into()),
        5 => Value::Signed((r.u32()? as i32).into()),
        6 => Value::Number(f32::from_bits(r.u32()?).into()),
        7 => Value::Flag(r.u8()? != 0),
        8 => {
            let (text, length) = r.text(u64::MAX, if in_list { KEPT_LIST_TEXT } else { KEPT_TEXT })?;
            Value::Text(text, length)
        }
        9 if in_list => return Err(NESTED.into()),
        9 => list(r)?,
        10 => Value::Unsigned(r.u64()?),
        11 => Value::Signed(r.u64()? as i64),
        12 => Value::Number(f64::from_bits(r.u64()?)),
        _ => return Err(unknown_value(kind)),
    })
}

fn list(r: &mut Reader) -> Result<Value> {
    let kind = r.u32()?;
    let count = r.u64()?;
    let (name, size) = match kind {
        0 | 1 => ("numbers", 1),
        2 | 3 => ("numbers", 2),
        4..=6 => ("numbers", 4),
        7 => ("yes/no", 1),
        8 => ("texts", 8),
        10..=12 => ("numbers", 8),
        9 => return Err(NESTED.into()),
        _ => return Err(unknown_value(kind)),
    };
    if count > r.remaining() / size {
        return Err(format!("The file claims a list of {count} entries but ends before that. It is damaged or cut short."));
    }
    let kept = count.min(KEPT_LIST);
    let mut first = Vec::new();
    for _ in 0..kept {
        first.push(value(r, kind, true)?);
    }
    if kind == 8 {
        for _ in kept..count {
            let length = r.u64()?;
            r.skip(length)?;
        }
    } else {
        r.skip((count - kept) * size)?;
    }
    Ok(Value::List(name, count, first))
}

/// Says what the file really is when it isn't a GGUF.
fn check_magic(r: &mut Reader) -> Result<()> {
    if r.size == 0 {
        return Err("This file is empty. The download probably didn't start.".into());
    }
    let count = r.remaining().min(512) as usize;
    let start = r.bytes(count)?.to_vec();
    if start.starts_with(b"GGUF") {
        if r.size < 24 {
            return Err("This file stops right after its first bytes. The download was cut short.".into());
        }
        r.u32()?;
        return Ok(());
    }
    let text = String::from_utf8_lossy(&start).to_lowercase();
    Err(if text.starts_with("version https://git-lfs") {
        "This is a Git LFS pointer, a small text file that stands in for the model. Run “git lfs pull” in that folder, or download the file itself."
    } else if text.contains("<!doctype html") || text.contains("<html") {
        "This is a web page saved under a model's name. Download the file again, and use the page's download button."
    } else if start.iter().all(|&b| b == 0) {
        "This file starts with nothing but zeros. The download probably didn't finish."
    } else if ["ggml", "lmgg", "tjgg", "fmgg", "algg"].iter().any(|m| text.starts_with(m)) {
        "This is a GGML file, the older format from before GGUF. llama.cpp no longer reads it."
    } else if start.starts_with(&[0x50, 0x4B, 0x03, 0x04]) {
        "This is a zip archive or a PyTorch model, not a GGUF file."
    } else {
        "This isn't a GGUF file. It has the name, but not the contents."
    }
    .into())
}

impl Gguf {
    pub fn get(&self, key: &str) -> Option<&Value> {
        self.index.get(key).map(|&i| &self.fields[i].1)
    }

    pub fn is_complete(&self) -> bool {
        self.file_size >= self.expected_size
    }

    pub fn open(path: &Path) -> Result<Gguf> {
        let mut r = Reader::new(path)?;
        check_magic(&mut r)?;
        let version = r.u32()?;
        if version == 1 {
            return Err("This file uses the first version of GGUF from 2023, which llama.cpp no longer reads.".into());
        }
        if (1..=3).contains(&version.swap_bytes()) {
            return Err("This file is written for big-endian computers. It won't run here.".into());
        }
        if version != 2 && version != 3 {
            return Err(format!("This file says it is GGUF version {version}. This app knows versions 2 and 3."));
        }
        let tensor_count = r.u64()?;
        let field_count = r.u64()?;
        // The shortest possible entry is 13 bytes for a field and 24 for a tensor.
        if field_count > FIELDS || field_count > r.remaining() / 13 {
            return Err(format!("The file claims {field_count} description fields, which can't be right. It is damaged or not a real model."));
        }
        if tensor_count > TENSORS || tensor_count > r.remaining() / 24 {
            return Err(format!("The file claims {tensor_count} tensors, which can't be right. It is damaged or cut short."));
        }

        let mut fields = Vec::new();
        let mut index = HashMap::new();
        for _ in 0..field_count {
            let key = r.text(KEY_LENGTH, 256)?.0;
            let kind = r.u32()?;
            let found = value(&mut r, kind, false)?;
            if index.insert(key.clone(), fields.len()).is_some() {
                return Err(format!("The file lists “{}” twice. It is damaged or made to mislead.", shown(&key, false)));
            }
            fields.push((key, found));
        }

        let alignment = index.get("general.alignment").and_then(|&i| fields[i].1.whole()).unwrap_or(32);
        if alignment == 0 || alignment > 1 << 20 || !alignment.is_power_of_two() {
            return Err(format!("The file asks for an impossible data layout ({alignment}). It is damaged."));
        }

        let mut tensors = Vec::new();
        let mut names = HashSet::new();
        for _ in 0..tensor_count {
            let name = r.text(TENSOR_NAME, 1_024)?.0;
            let label = shown(&name, false);
            if !names.insert(name.clone()) {
                return Err(format!("The file lists the tensor “{label}” twice. It is damaged."));
            }
            let dimensions = r.u32()?;
            if dimensions > 4 {
                return Err(format!("The tensor “{label}” has {dimensions} dimensions. A model has at most 4."));
            }
            let impossible = || format!("The tensor “{label}” claims an impossible size. The file is damaged.");
            let mut shape = Vec::new();
            let mut elements: u64 = 1;
            for _ in 0..dimensions {
                let size = r.u64()?;
                elements = elements.checked_mul(size).filter(|&n| n <= i64::MAX as u64).ok_or_else(impossible)?;
                shape.push(size);
            }
            let type_id = r.u32()?;
            let offset = r.u64()?;
            if offset % alignment != 0 {
                return Err(format!("The tensor “{label}” starts in the wrong place. The file is damaged."));
            }
            let mut bytes = None;
            if let Some((_, block, width)) = tensor_type(type_id) {
                if shape.first().copied().unwrap_or(1) % block != 0 {
                    return Err(format!("The tensor “{label}” doesn't match its number format. The file is damaged."));
                }
                bytes = Some((elements / block).checked_mul(width).ok_or_else(impossible)?);
            }
            tensors.push(Tensor { name, shape, type_id, offset, elements, bytes });
        }

        let start = r.position.div_ceil(alignment) * alignment;
        let mut end = if tensors.is_empty() { r.position } else { start };
        for t in &tensors {
            let to = start.checked_add(t.offset).and_then(|from| from.checked_add(t.bytes.unwrap_or(0))).ok_or_else(|| {
                format!("The tensor “{}” points far outside the file. The file is damaged.", shown(&t.name, false))
            })?;
            end = end.max(to);
        }
        Ok(Gguf { file_size: r.size, version, fields, index, tensors, expected_size: end })
    }
}
