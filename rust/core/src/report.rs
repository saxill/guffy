//! Everything the popup shows about a file, as in Sources/GuffyCore/ModelReport.swift.
use crate::fit::{self, Fit, Load, Shape};
use crate::gguf::{shown, Gguf, Tensor, Value, KEPT_TEXT};
use crate::machine::Machine;
use crate::words;
use serde::Serialize;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// The llama.cpp release that is packed, and whose model kinds known-models.txt lists.
pub const ENGINE_BUILD: &str = "b13171";
const MOST_TENSOR_ROWS: usize = 5_000;
const BIG: u64 = 1 << 60;

#[derive(Serialize)]
pub struct Fact { pub label: String, pub value: String }
#[derive(Serialize)]
pub struct TypeShare { #[serde(rename = "type")] pub kind: String, pub tensors: usize, pub bytes: u64 }
#[derive(Serialize)]
pub struct FieldRow { pub key: String, #[serde(rename = "type")] pub kind: String, pub value: String }
#[derive(Serialize)]
pub struct TensorRow {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub shape: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
}
#[derive(Serialize)]
pub struct Template { pub name: String, pub text: String, pub cut: bool }

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Report {
    pub file: String,
    pub folder: String,
    pub bytes: u64,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quantization: Option<String>,
    pub parameters: u64,
    pub architecture: String,
    pub trained_context: u64,
    pub facts: Vec<Fact>,
    pub types: Vec<TypeShare>,
    pub templates: Vec<Template>,
    pub fields: Vec<FieldRow>,
    pub tensors: Vec<TensorRow>,
    pub tensor_count: usize,
    pub problems: Vec<String>,
    pub notes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub no_chat: Option<String>,
    pub needs_newer_engine: bool,
}

pub struct Model {
    pub report: Report,
    /// Every file the model is made of, the first part first.
    pub parts: Vec<PathBuf>,
    shape: Shape,
    load: Load,
    weights: u64,
}

fn cut_short(file: &Gguf) -> String {
    format!("The file is incomplete: {} of {} is here. Download it again or let the download finish.",
        words::size(file.file_size), words::size(file.expected_size))
}

struct Split {
    count: u64,
    found: Vec<(u64, PathBuf)>,
    missing: Vec<u64>,
}

/// Large models are cut into files named "name-00001-of-00003.gguf".
fn split(path: &Path, file: &Gguf) -> Option<Split> {
    let name = path.file_name()?.to_str()?;
    let total = file.get("split.count")?.whole().filter(|&t| t > 1 && t <= 999)?;
    if !name.to_lowercase().ends_with(".gguf") || name.len() < 20 {
        return None;
    }
    let base = name.get(..name.len() - 20)?;
    let tail = name.get(name.len() - 20..name.len() - 5)?;
    if !tail.starts_with('-') || tail.get(6..10)? != "-of-" || tail.get(10..)?.parse::<u64>().ok()? != total {
        return None;
    }
    let own = tail.get(1..6)?.parse::<u64>().ok().filter(|&n| n >= 1 && n <= total)?;
    let mut s = Split { count: total, found: Vec::new(), missing: Vec::new() };
    for number in 1..=total {
        let part = path.with_file_name(format!("{base}-{number:05}-of-{total:05}.gguf"));
        if number == own {
            s.found.push((number, path.to_path_buf()));
        } else if part.exists() {
            s.found.push((number, part));
        } else {
            s.missing.push(number);
        }
    }
    Some(s)
}

impl Model {
    pub fn open(path: &str) -> Result<Model, String> {
        // Links aren't followed: model caches keep the real names only on their links.
        let path = std::path::absolute(path).map_err(|e| e.to_string())?;
        let mut main = Gguf::open(&path)?;
        let opened_complete = main.is_complete();
        let opened_cut = cut_short(&main);
        let split = split(&path, &main);

        let mut problems = Vec::new();
        let mut bytes = main.file_size;
        let mut tensors = std::mem::take(&mut main.tensors);
        if let Some(split) = &split {
            let mut first = None;
            for (number, part) in split.found.iter().filter(|(_, p)| *p != path) {
                match Gguf::open(part) {
                    Ok(mut file) => {
                        tensors.append(&mut file.tensors);
                        bytes += file.file_size;
                        if !file.is_complete() {
                            problems.push(cut_short(&file));
                        }
                        if *number == 1 {
                            first = Some(file);
                        }
                    }
                    Err(problem) => problems.push(format!("Part {number} of {}: {problem}", split.count)),
                }
            }
            // The description is in the first part.
            if let Some(first) = first {
                main = first;
            }
            if !split.missing.is_empty() {
                let list: Vec<String> = split.missing.iter().take(6).map(u64::to_string).collect();
                let more = if split.missing.len() > 6 { format!(" and {} more", split.missing.len() - 6) } else { String::new() };
                problems.insert(0, format!("This model comes in {} files. Missing from this folder: part {}{more}.", split.count, list.join(", ")));
            }
        }
        if !opened_complete {
            problems.insert(0, opened_cut);
        }

        let shape = Shape::new(&main);
        let load = Load::new(&tensors, &shape);
        let weights = tensors.iter().fold(0, |sum: u64, t| (sum + t.bytes.unwrap_or(0).min(BIG)).min(BIG));
        let count = split.as_ref().map_or(1, |s| s.count);
        let report = describe(&path, &main, &tensors, bytes, &shape, problems, count);
        let parts = split.map_or_else(|| vec![path.clone()], |s| s.found.into_iter().map(|(_, p)| p).collect());
        Ok(Model { report, parts, shape, load, weights })
    }

    pub fn trained_context(&self) -> u64 {
        self.shape.trained_context
    }

    pub fn largest_file(&self, machine: &Machine) -> Option<u64> {
        fit::largest_file(&self.shape, machine)
    }

    pub fn fits(&self, machine: &Machine) -> Vec<Fit> {
        fit::choices(self.shape.trained_context)
            .into_iter()
            .map(|c| fit::fit(&self.shape, self.weights, &self.load, c, machine))
            .collect()
    }
}

/// A number written the way Swift writes it.
fn number(n: f64) -> String {
    if n.is_nan() {
        "nan".into()
    } else if n.is_infinite() {
        if n > 0.0 { "inf".into() } else { "-inf".into() }
    } else if n != 0.0 && (n.abs() < 1e-4 || n.abs() > (1u64 << 53) as f64) {
        let text = format!("{n:e}");
        let (digits, power) = text.split_once('e').unwrap_or((&text, "0"));
        let power: i32 = power.parse().unwrap_or(0);
        format!("{digits}e{}{:02}", if power < 0 { '-' } else { '+' }, power.abs())
    } else {
        format!("{n:?}")
    }
}

fn preview(value: &Value) -> String {
    match value {
        Value::Unsigned(n) => n.to_string(),
        Value::Signed(n) => n.to_string(),
        Value::Number(n) => number(*n),
        Value::Flag(on) => if *on { "yes" } else { "no" }.into(),
        Value::Text(s, length) => {
            let short: String = s.chars().take(400).collect();
            let short = shown(&short, false);
            if s.chars().count() > 400 { format!("{short}… ({} characters)", words::grouped(*length)) } else { short }
        }
        Value::List(_, count, first) => {
            let start: Vec<String> = first.iter().take(8).map(preview).collect();
            let start = start.join(", ");
            if *count > 8 { format!("{start}, … ({} in all)", words::grouped(*count)) } else { start }
        }
    }
}

fn file_type_name(id: u64) -> Option<&'static str> {
    Some(match id {
        0 => "F32", 1 => "F16", 2 => "Q4_0", 3 => "Q4_1", 7 => "Q8_0", 8 => "Q5_0", 9 => "Q5_1",
        10 => "Q2_K", 11 => "Q3_K_S", 12 => "Q3_K_M", 13 => "Q3_K_L", 14 => "Q4_K_S", 15 => "Q4_K_M",
        16 => "Q5_K_S", 17 => "Q5_K_M", 18 => "Q6_K", 19 => "IQ2_XXS", 20 => "IQ2_XS", 21 => "Q2_K_S",
        22 => "IQ3_XS", 23 => "IQ3_XXS", 24 => "IQ1_S", 25 => "IQ4_NL", 26 => "IQ3_S", 27 => "IQ3_M",
        28 => "IQ2_S", 29 => "IQ2_M", 30 => "IQ4_XS", 31 => "IQ1_M", 32 => "BF16", 36 => "TQ1_0",
        37 => "TQ2_0", 38 => "MXFP4", 39 => "NVFP4", 40 => "Q1_0", 41 => "Q2_0", 42 => "F8_E4M3",
        _ => return None,
    })
}

const EMBEDDERS: &[&str] = &["bert", "modern-bert", "nomic-bert", "nomic-bert-moe", "neo-bert", "jina-bert-v2",
    "jina-bert-v3", "eurobert", "gemma-embedding", "gemma-embedding2", "llama-embed", "t5encoder"];
const VOICES: &[&str] = &["wavtokenizer-dec", "qwen3tts", "pockettts", "moshi", "zonos3", "kokoro", "tiny-voca"];
const PICTURES: &[&str] = &["flux", "flux2", "sd1", "sd2", "sdxl", "sd3", "wan", "hunyuanvideo", "hunyuan-video",
    "ltxv", "auraflow", "qwen_image", "z_image", "lumina2", "hidream", "cosmos", "pixart", "chroma"];

/// Why this can't be chatted with, and whether it needs a newer engine.
fn chat_kind(file: &Gguf, arch: &str, tensors: &[Tensor]) -> (Option<&'static str>, bool) {
    let kind = file.get("general.type").and_then(Value::string);
    let pooling = file.get(&format!("{arch}.pooling_type")).and_then(Value::whole).unwrap_or(0);
    let reason = if arch == "clip" || kind == Some("mmproj") {
        "This is the part of a model that sees pictures. It works beside the main model file and can't chat by itself."
    } else if kind == Some("adapter") {
        "This is a LoRA adapter, a small change to another model. It can't run without that model."
    } else if kind == Some("imatrix") {
        "This is a table used while shrinking models, not a model."
    } else if tensors.is_empty() {
        "There are no tensors inside, only a description. There is nothing to run."
    } else if EMBEDDERS.contains(&arch) || (1..=3).contains(&pooling) {
        "This model turns text into numbers for search. It doesn't write answers."
    } else if pooling == 4 {
        "This model scores search results. It doesn't write answers."
    } else if VOICES.contains(&arch) {
        "This model makes sound, not text."
    } else if PICTURES.contains(&arch) {
        "This model makes pictures. llama.cpp can't run it, but tools like ComfyUI can."
    } else {
        let known = include_str!("known-models.txt").lines().any(|l| l == arch);
        return (None, !known);
    };
    (Some(reason), false)
}

fn describe(path: &Path, file: &Gguf, tensors: &[Tensor], bytes: u64, shape: &Shape, problems: Vec<String>, parts: u64) -> Report {
    let text = |key: &str| {
        let value = shown(file.get(key)?.string()?, false);
        let value = value.trim();
        (!value.is_empty()).then(|| value.chars().take(300).collect::<String>())
    };
    let arch = text("general.architecture").unwrap_or_else(|| "unknown".into());
    let parameters = tensors.iter().fold(0, |sum: u64, t| (sum + t.elements.min(BIG)).min(BIG));

    let mut by_type: BTreeMap<String, (usize, u64)> = BTreeMap::new();
    for t in tensors {
        let entry = by_type.entry(t.type_name()).or_default();
        *entry = (entry.0 + 1, (entry.1 + t.bytes.unwrap_or(0).min(BIG)).min(BIG));
    }
    let mut types: Vec<TypeShare> = by_type.into_iter().map(|(kind, (tensors, bytes))| TypeShare { kind, tensors, bytes }).collect();
    types.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.kind.cmp(&b.kind)));
    let quantization = file.get("general.file_type").and_then(Value::whole)
        .and_then(|id| file_type_name(id & !1_024))
        .map(String::from)
        .or_else(|| types.first().map(|t| t.kind.clone()));

    let mut facts = Vec::new();
    let mut add = |label: &str, value: Option<String>| {
        if let Some(value) = value.filter(|v| !v.is_empty()) {
            facts.push(Fact { label: label.into(), value });
        }
    };
    add("Kind", Some(arch.clone()));
    add("Parameters", (parameters > 0).then(|| words::count(parameters)));
    add("Quantization", quantization.clone());
    add("Trained context", (shape.trained_context > 0).then(|| format!("{} tokens", words::grouped(shape.trained_context))));
    add("Layers", (shape.layers > 0).then(|| words::grouped(shape.layers)));
    add("Experts", (shape.experts > 0).then(|| format!("{}, {} at a time", shape.experts, shape.experts_used)));
    add("Vocabulary", (shape.vocabulary > 0).then(|| format!("{} tokens", words::grouped(shape.vocabulary))));
    add("Made by", text("general.author").or_else(|| text("general.organization")));
    add("Converted by", text("general.quantized_by"));
    add("License", text("general.license.name").or_else(|| text("general.license")));
    add("Source", text("general.source.url").or_else(|| text("general.source.repo_url"))
        .or_else(|| text("general.url")).or_else(|| text("general.repo_url")));
    add("Files", (parts > 1).then(|| format!("{parts} parts")));
    add("GGUF version", Some(file.version.to_string()));

    let templates: Vec<Template> = file.fields.iter().filter_map(|(key, value)| {
        let name = if key == "tokenizer.chat_template" {
            "default".into()
        } else {
            shown(key.strip_prefix("tokenizer.chat_template.")?, false)
        };
        match value {
            Value::Text(body, length) => Some(Template { name, text: shown(body, true), cut: *length > KEPT_TEXT as u64 }),
            _ => None,
        }
    }).collect();

    let (reason, needs_newer_engine) = chat_kind(file, &arch, tensors);
    let mut no_chat = reason.map(String::from);
    if !problems.is_empty() {
        no_chat = no_chat.or_else(|| Some("The file has to be complete before it can load.".into()));
    }
    let mut notes = Vec::new();
    if no_chat.is_none() && needs_newer_engine {
        notes.push(format!("The packed llama.cpp doesn't know this kind of model (“{arch}”). If you have a newer llama.cpp on this computer, Guffy uses that."));
    }
    if no_chat.is_none() && !needs_newer_engine && templates.is_empty() {
        notes.push("There's no chat template inside, so this may be a base model. It might continue your text instead of answering.".into());
    }
    if tensors.iter().any(|t| t.bytes.is_none()) {
        notes.push("Some tensors use a number format this version doesn't know, so the memory check is too low.".into());
    }

    let name = |p: Option<&std::ffi::OsStr>| shown(&p.map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(), false);
    Report {
        file: name(path.file_name()),
        folder: name(path.parent().map(Path::as_os_str)),
        bytes,
        title: text("general.name").unwrap_or_else(|| name(path.file_stem())),
        quantization,
        parameters,
        architecture: arch,
        trained_context: shape.trained_context,
        facts,
        types,
        templates,
        fields: file.fields.iter().map(|(k, v)| FieldRow { key: shown(k, false), kind: v.type_name(), value: preview(v) }).collect(),
        tensors: tensors.iter().take(MOST_TENSOR_ROWS).map(|t| TensorRow {
            name: shown(&t.name, false),
            kind: t.type_name(),
            shape: t.shape.iter().map(u64::to_string).collect::<Vec<_>>().join(" × "),
            bytes: t.bytes,
        }).collect(),
        tensor_count: tensors.len(),
        problems,
        notes,
        no_chat,
        needs_newer_engine,
    }
}
