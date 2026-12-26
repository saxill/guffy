//! The same terminal commands as the Swift app: look, json, session and box.
use guffy_core::{lock, machine::Machine, report::Model, session::Session, words};
use std::io::{BufRead, Write};
use std::path::PathBuf;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("box") => return boxed(&args[1..]),
        Some("session") if args.len() == 2 => return session(args[1].clone()),
        _ => {}
    }
    let [command, path] = args.as_slice() else {
        eprintln!("guffy look FILE | guffy json FILE | guffy session FILE");
        return ExitCode::FAILURE;
    };
    let model = match Model::open(path) {
        Ok(model) => model,
        Err(problem) => {
            eprintln!("{problem}");
            return ExitCode::FAILURE;
        }
    };
    let report = &model.report;
    match command.as_str() {
        "json" => match serde_json::to_string_pretty(report) {
            Ok(text) => println!("{text}"),
            Err(_) => return ExitCode::FAILURE,
        },
        "look" => {
            let machine = Machine::current();
            println!("{}\n", report.title);
            for fact in &report.facts {
                println!("  {:<17}{}", fact.label, fact.value);
            }
            println!("\nOn this computer ({}, {}):", machine.chip, words::installed(machine.memory));
            for fit in model.fits(&machine) {
                println!("  {}", words::line(&fit));
            }
            for line in report.problems.iter().chain(&report.notes).chain(&report.no_chat) {
                println!("\n{line}");
            }
            if !report.problems.is_empty() {
                return ExitCode::FAILURE;
            }
        }
        _ => return ExitCode::FAILURE,
    }
    ExitCode::SUCCESS
}

/// `box MODEL TOOL ARGS`: runs a tool inside the engine's box, so it can be checked from outside.
/// The app itself writes `box MODEL... -- TOOL ARGS`, for models in several files.
fn boxed(args: &[String]) -> ExitCode {
    let marked = args.iter().position(|a| a == "--");
    let end = marked.unwrap_or(1).min(args.len());
    let parts: Vec<PathBuf> = args[..end].iter().map(PathBuf::from).collect();
    let Some((tool, rest)) = args.get(end + usize::from(marked.is_some())..).and_then(|a| a.split_first()) else {
        eprintln!("guffy box MODEL TOOL ARGS");
        return ExitCode::FAILURE;
    };
    if cfg!(target_os = "linux") {
        eprintln!("{}", lock::enter(tool.as_ref(), &parts, rest));
        return ExitCode::FAILURE;
    }
    let scratch = std::env::temp_dir().join(format!("guffy-box-{}", std::process::id()));
            let _ = std::fs::create_dir_all(&scratch);
            let ran = lock::command(tool.as_ref(), tool.as_ref(), &parts, &scratch, rest).and_then(|mut c| c.status().map_err(|e| e.to_string()));
            let _ = std::fs::remove_dir_all(&scratch);
            match ran {
        Ok(status) if status.success() => ExitCode::SUCCESS,
        Ok(_) => ExitCode::FAILURE,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

/// Speaks the same messages as the popup, one JSON object per line.
fn session(path: String) -> ExitCode {
    let resources = std::env::var_os("GUFFY_RESOURCES").map(PathBuf::from).unwrap_or_default();
    let session = Session::new(path, resources, |line| {
        let mut out = std::io::stdout().lock();
        let _ = writeln!(out, "{line}").and_then(|_| out.flush());
    });
    for line in std::io::stdin().lock().lines().map_while(Result::ok) {
        session.receive(&line);
    }
    session.close();
    ExitCode::SUCCESS
}
