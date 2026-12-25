//! Memory and speed sums, as in Sources/GuffyCore/FitCheck.swift.
use crate::gguf::{Gguf, Tensor, Value};
use crate::machine::Machine;
use serde::Serialize;

#[derive(Serialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub enum Verdict { Fits, Tight, Slow, TooBig }

#[derive(Serialize, Debug)]
pub struct Fit {
    pub context: u64,
    pub weights: u64,
    pub conversation: u64,
    pub working: u64,
    pub verdict: Verdict,
    /// It fits, but not until some open apps are closed.
    pub busy: bool,
    pub slowest: Option<f64>,
    pub fastest: Option<f64>,
}

impl Fit {
    pub fn total(&self) -> u64 {
        self.weights + self.conversation + self.working
    }
}

#[derive(Default)]
pub struct Shape {
    pub layers: u64,
    pub embedding: u64,
    pub vocabulary: u64,
    pub trained_context: u64,
    pub experts: u64,
    pub experts_used: u64,
    full_bytes: u64,
    window_bytes: u64,
    window: u64,
}

/// A product that stops at 2^60 instead of overflowing.
fn times(a: u64, b: u64) -> u64 {
    a.saturating_mul(b).min(1 << 60)
}

/// How often a layer sees everything, for files that don't say.
fn usual_pattern(arch: &str) -> u64 {
    match arch {
        "gemma2" | "gpt-oss" => 2,
        "gemma3" => 6,
        "gemma3n" => 5,
        "plamo3" => 8,
        "cohere2" | "cohere2moe" | "exaone4" | "exaone-moe" | "afmoe" | "olmo2" | "smallthinker" | "llama4" | "mellum" => 4,
        _ => 0,
    }
}

impl Shape {
    pub fn new(file: &Gguf) -> Shape {
        let arch = file.get("general.architecture").and_then(Value::string).unwrap_or("");
        let get = |key: &str| file.get(&format!("{arch}.{key}"));
        let number = |key: &str| get(key).and_then(Value::whole);
        let per_layer = |key: &str, layer: u64| match get(key)? {
            Value::List(_, _, first) => first.get(layer as usize)?.whole(),
            value => value.whole(),
        };
        let layers = number("block_count").unwrap_or(0).min(1_024);
        let embedding = number("embedding_length").unwrap_or(0).min(1 << 20);
        let experts = number("expert_count").unwrap_or(0).min(1 << 16);
        let mut s = Shape {
            layers,
            embedding,
            experts,
            experts_used: number("expert_used_count").unwrap_or(0).min(experts),
            trained_context: number("context_length").unwrap_or(0).min(1 << 32),
            vocabulary: match file.get("tokenizer.ggml.tokens") {
                Some(Value::List(_, count, _)) => *count,
                _ => number("vocab_size").unwrap_or(0).min(1 << 24),
            },
            window: number("attention.sliding_window").unwrap_or(0).min(1 << 32),
            ..Shape::default()
        };
        let pattern = get("attention.sliding_window_pattern");
        let every = pattern.and_then(Value::whole).unwrap_or_else(|| usual_pattern(arch)).min(1 << 16);
        let shared = number("attention.shared_kv_layers").unwrap_or(0).min(layers);
        for layer in 0..layers - shared {
            let heads = per_layer("attention.head_count", layer).unwrap_or(0);
            let kept = per_layer("attention.head_count_kv", layer).unwrap_or(heads).min(1 << 16);
            if kept == 0 {
                continue;
            }
            let windowed = s.window > 0
                && match pattern {
                    Some(Value::List(_, _, first)) => first.get(layer as usize).and_then(Value::whole) == Some(1),
                    _ => every > 0 && layer % every < every - 1,
                };
            let usual = if heads > 0 { embedding / heads } else { 0 };
            let size = |key: &str| {
                let swa = if windowed { number(&format!("attention.{key}_swa")) } else { None };
                swa.or_else(|| number(&format!("attention.{key}"))).unwrap_or(usual).min(1 << 20)
            };
            let bytes = kept * (size("key_length") + size("value_length")) * 2;
            if windowed {
                s.window_bytes += bytes;
            } else {
                s.full_bytes += bytes;
            }
        }
        s
    }

    pub fn conversation_bytes(&self, context: u64) -> u64 {
        let windowed = context.min((self.window + 512 + 255) / 256 * 256);
        times(self.full_bytes, context) + times(self.window_bytes, windowed)
    }

    pub fn working_bytes(&self, context: u64) -> u64 {
        self.vocabulary.saturating_mul(2_048).min(1 << 60) + self.embedding * 11_776 + times(context, 1_280) + (200 << 20)
    }
}

/// How many bytes the computer has to read for each new token.
pub struct Load {
    bytes: u64,
    layers: u64,
}

impl Load {
    pub fn new(tensors: &[Tensor], shape: &Shape) -> Load {
        let own_output = tensors.iter().any(|t| t.name == "output.weight");
        let mut total = 0.0;
        for t in tensors {
            let size = t.bytes.unwrap_or(0) as f64;
            if (t.name == "token_embd.weight" && own_output) || t.name.starts_with("v.") || t.name.starts_with("mm.") {
                continue;
            }
            if t.name.contains("_exps.") && shape.experts > 0 && shape.experts_used > 0 {
                total += size * shape.experts_used as f64 / shape.experts as f64;
            } else {
                total += size;
            }
        }
        Load { bytes: total.min(1e15) as u64, layers: shape.layers }
    }

    /// Tokens a second, slowest and fastest. See docs/SPEED.md.
    fn range(&self, machine: &Machine) -> Option<(f64, f64)> {
        let bandwidth = machine.bandwidth.filter(|&b| b > 0.0 && self.bytes > 0)?;
        let recent = ["M5", "M6"].iter().any(|m| machine.chip.contains(m));
        let per_layer = if recent { 0.000_09 } else { 0.000_18 };
        let typical = 1.0 / (self.bytes as f64 / (bandwidth * 1e9 * 0.935) + per_layer * self.layers as f64);
        Some(if machine.apple_silicon { (typical * 0.65, typical * 1.1) } else { (typical * 0.4, typical) })
    }
}

pub fn fit(shape: &Shape, weights: u64, load: &Load, context: u64, machine: &Machine) -> Fit {
    let mut fit = Fit {
        context,
        weights,
        conversation: shape.conversation_bytes(context),
        working: shape.working_bytes(context),
        verdict: Verdict::TooBig,
        busy: false,
        slowest: None,
        fastest: None,
    };
    let need = fit.total();
    if need <= machine.comfortable() {
        fit.verdict = if need <= machine.comfortable() / 100 * 85 { Verdict::Fits } else { Verdict::Tight };
        fit.busy = machine.free > 0 && need > machine.free;
        if let Some((low, high)) = load.range(machine) {
            (fit.slowest, fit.fastest) = (Some(low), Some(high));
        }
    } else if need <= machine.after_system() {
        fit.verdict = Verdict::Slow;
    }
    fit
}

/// The conversation lengths worth offering, up to what the model was trained for.
pub fn choices(trained: u64) -> Vec<u64> {
    if trained == 0 {
        return vec![4_096, 8_192];
    }
    if trained <= 4_096 {
        return vec![trained];
    }
    let mut list: Vec<u64> = (12..=20).map(|p| 1 << p).filter(|&c| c < trained).collect();
    list.push(trained);
    list
}

/// Long enough for a real chat, short enough to leave memory alone.
pub fn suggested(fits: &[Fit]) -> usize {
    let good = |v: Verdict, most: u64| fits.iter().rposition(|f| f.verdict == v && f.context <= most);
    good(Verdict::Fits, 16_384).or_else(|| good(Verdict::Tight, 8_192)).unwrap_or(0)
}

/// The largest file that would still fit, for people whose first try is too big.
pub fn largest_file(shape: &Shape, machine: &Machine) -> Option<u64> {
    let context = if shape.trained_context > 0 { shape.trained_context.min(4_096) } else { 4_096 };
    let other = shape.conversation_bytes(context) + shape.working_bytes(context);
    let room = machine.comfortable() / 100 * 95;
    (room > other + (256 << 20)).then(|| room - other)
}
