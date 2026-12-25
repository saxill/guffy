//! The same sentences as Sources/GuffyCore/Words.swift.
use crate::fit::{Fit, Verdict};

pub fn installed(bytes: u64) -> String {
    format!("{:.0} GB", bytes as f64 / (1u64 << 30) as f64)
}

pub fn speed(fit: &Fit) -> Option<String> {
    let (low, high) = (fit.slowest?, fit.fastest?);
    if low >= 150.0 {
        return Some("more than 150 tokens a second".into());
    }
    let places = if high < 10.0 { 1 } else { 0 };
    Some(format!("{low:.places$} to {high:.places$} tokens a second"))
}

pub fn line(fit: &Fit) -> String {
    let verdict = match fit.verdict {
        Verdict::Fits => "Fits",
        Verdict::Tight => "Just fits",
        Verdict::Slow => "Fits, but it will be slow",
        Verdict::TooBig => "Too big",
    };
    let context = format!("{} tokens", grouped(fit.context));
    let speed = speed(fit).map(|s| format!("about {s} (estimate)")).unwrap_or_default();
    format!("{context:<17} needs {:<8} {verdict:<26}{speed}", size(fit.total()))
}

fn scaled(n: u64, units: &[(f64, &str)], below: f64) -> Option<String> {
    units.iter().find(|(scale, _)| n as f64 >= *scale).map(|(scale, unit)| {
        let value = n as f64 / scale;
        let places = if value < below { 1 } else { 0 };
        format!("{value:.places$} {unit}")
    })
}

pub fn size(bytes: u64) -> String {
    scaled(bytes, &[(1e12, "TB"), (1e9, "GB"), (1e6, "MB"), (1e3, "KB")], 10.0)
        .unwrap_or_else(|| format!("{bytes} bytes"))
}

pub fn count(n: u64) -> String {
    scaled(n, &[(1e12, "trillion"), (1e9, "billion"), (1e6, "million"), (1e3, "thousand")], 100.0)
        .unwrap_or_else(|| n.to_string())
}

pub fn grouped(n: u64) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, d) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(d);
    }
    out
}

pub fn headline(fit: &Fit) -> &'static str {
    match fit.verdict {
        Verdict::Fits => "Fits this computer",
        Verdict::Tight => "Just fits this computer",
        Verdict::Slow => "Fits, but it will be slow",
        Verdict::TooBig => "Too big for this computer",
    }
}
