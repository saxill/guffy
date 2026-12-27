//! Everything behind one popup: the same messages as Sources/GuffyCore/Session.swift, so the same
//! page works with both.
use crate::chat::{self, Message, Piece};
use crate::engine::{self, Engine, Location, State};
use crate::fit::{self, Verdict};
use crate::gguf::shown;
use crate::machine::Machine;
use crate::report::Model;
use crate::words;
use serde::Deserialize;
use serde_json::{json, Value};
use std::net::TcpStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

#[derive(Deserialize)]
struct Request {
    #[serde(rename = "do")]
    action: String,
    context: Option<u64>,
    messages: Option<Vec<Message>>,
}

struct Answer {
    socket: TcpStream,
    stopped: Arc<AtomicBool>,
}

#[derive(Default)]
struct Inner {
    model: Option<Arc<Model>>,
    engine: Option<Engine>,
    answer: Option<Answer>,
    /// Goes up with every load and unload, so that late news from an old engine is dropped.
    generation: u64,
}

type Send = Arc<dyn Fn(String) + std::marker::Send + std::marker::Sync>;

#[derive(Clone)]
pub struct Session {
    pub path: String,
    /// This program, which builds the engine's box.
    own: PathBuf,
    resources: PathBuf,
    send: Send,
    inner: Arc<Mutex<Inner>>,
}

impl Session {
    pub fn new(path: String, resources: PathBuf,
               send: impl Fn(String) + std::marker::Send + std::marker::Sync + 'static) -> Session {
        let own = std::env::current_exe().unwrap_or_default();
        Session { path, own, resources, send: Arc::new(send), inner: Arc::default() }
    }

    fn emit(&self, event: Value) {
        (self.send)(event.to_string());
    }

    fn inner(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Handles one message from the page. Returns at once except for `look`.
    pub fn receive(&self, line: &str) {
        let Ok(request) = serde_json::from_str::<Request>(line) else { return };
        match request.action.as_str() {
            "look" => self.look(),
            "load" => self.load(request.context.unwrap_or(4_096)),
            "say" => self.say(request.messages.unwrap_or_default()),
            "stop" => {
                if let Some(answer) = &self.inner().answer {
                    answer.stopped.store(true, Ordering::SeqCst);
                    chat::stop(&answer.socket);
                }
            }
            "unload" => self.close(),
            _ => {}
        }
    }

    /// Returns once the engine is gone.
    pub fn close(&self) {
        let engine = {
            let mut inner = self.inner();
            inner.generation += 1;
            if let Some(answer) = inner.answer.take() {
                answer.stopped.store(true, Ordering::SeqCst);
                chat::stop(&answer.socket);
            }
            inner.engine.take()
        };
        drop(engine);
    }

    /// The packed engine, unless the model is too new for it and there is another one here.
    fn engine_for(&self, model: &Model) -> Option<Location> {
        pick(engine::locations(&self.resources), model.report.needs_newer_engine)
    }

    fn look(&self) {
        let model = match Model::open(&self.path) {
            Ok(model) => Arc::new(model),
            Err(problem) => return self.emit(json!({ "event": "unreadable", "text": problem })),
        };
        self.inner().model = Some(model.clone());
        let machine = Machine::current();
        let fits = model.fits(&machine);
        let choices: Vec<Value> = fits.iter().map(|f| {
            let mut choice = json!({ "fit": f, "headline": words::headline(f), "needs": words::size(f.total()),
                "weights": words::size(f.weights), "conversation": words::size(f.conversation), "working": words::size(f.working) });
            if let Some(speed) = words::speed(f) {
                choice["speed"] = speed.into();
            }
            choice
        }).collect();
        let too_big = fits.iter().all(|f| f.verdict == Verdict::TooBig);
        let engine = self.engine_for(&model).is_some();
        let mut event = json!({
            "event": "opened",
            "report": &model.report,
            "mac": { "chip": machine.chip, "appleSilicon": false, "memory": machine.memory, "free": machine.free },
            "macMemory": words::installed(machine.memory),
            "comfortable": words::size(machine.comfortable()),
            "free": words::size(machine.free),
            "choices": choices,
            "suggested": fit::suggested(&fits),
            "canLoad": model.report.no_chat.is_none() && !too_big && engine && !cfg!(windows),
        });
        if cfg!(windows) && model.report.no_chat.is_none() {
            if let Some(notes) = event["report"]["notes"].as_array_mut() {
                notes.push("Chatting isn't ready on Windows yet. Guffy won't run a model until it can keep the engine off the internet and away from your files.".into());
            }
        }
        if cfg!(target_os = "linux") && model.report.no_chat.is_none() {
            if let Some(notes) = event["report"]["notes"].as_array_mut() {
                notes.push("The memory and speed figures are for the processor alone. If Guffy can use your graphics card it does, and is usually faster.".into());
            }
        }
        if too_big {
            if let Some(largest) = model.largest_file(&machine) {
                event["largestFile"] = words::size(largest).into();
            }
        }
        self.emit(event);
    }

    fn load(&self, context: u64) {
        let mut inner = self.inner();
        let Some(model) = inner.model.clone() else { return };
        if model.report.no_chat.is_some() || inner.engine.is_some() {
            return;
        }
        let failed = |text: String| json!({ "event": "failed", "text": text, "details": "" });
        let Some(location) = self.engine_for(&model) else {
            return self.emit(failed("The engine is missing from this copy of Guffy. Download the app again, or install llama.cpp.".into()));
        };
        // Only lengths that were offered, so the page can't ask for something absurd.
        let lengths = fit::choices(model.trained_context());
        let length = lengths.iter().rev().find(|&&n| n <= context).copied().unwrap_or(lengths[0]);
        self.start(&mut inner, model, location, length, false);
    }

    /// Starts the engine. One that can use a graphics card and dies before it is ready gets one more
    /// go without it: a broken driver or a card that is already full mustn't stop a model loading.
    fn start(&self, inner: &mut Inner, model: Arc<Model>, location: Location, length: u64, processor: bool) {
        inner.generation += 1;
        let generation = inner.generation;
        let started = Instant::now();
        let session = self.clone();
        let name = if processor { format!("{}, on the processor", location.name) } else { location.name.clone() };
        self.emit(json!({ "event": "loading", "engine": name }));
        let (again, place) = (model.clone(), location.clone());
        let mut ready = false;
        let engine = Engine::start(&self.own, &location, &model.parts, length, processor, move |state| {
            let mut inner = session.inner();
            if inner.generation != generation {
                return;
            }
            match state {
                State::Ready => {
                    ready = true;
                    let name = inner.engine.as_ref().map(|e| e.name.clone());
                    let mut event = json!({ "event": "ready", "engine": name, "seconds": started.elapsed().as_secs_f64() });
                    if processor {
                        event["note"] = "The graphics card couldn't be used, so this runs on the processor and is slower.".into();
                    }
                    session.emit(event);
                }
                State::Failed(_) if cfg!(target_os = "linux") && !processor && !ready => {
                    drop(inner.engine.take());
                    session.start(&mut inner, again.clone(), place.clone(), length, true);
                }
                State::Failed(reason) => {
                    let engine = inner.engine.take();
                    inner.answer = None;
                    let log = engine.as_ref().map(Engine::recent_log).unwrap_or_default();
                    let skip = log.chars().count().saturating_sub(6_000);
                    let details = shown(&log.chars().skip(skip).collect::<String>(), true);
                    session.emit(json!({ "event": "failed", "text": reason, "details": details }));
                    drop(inner);
                    drop(engine);
                }
            }
        });
        match engine {
            Ok(engine) => inner.engine = Some(engine),
            Err(problem) => self.emit(json!({ "event": "failed", "text": problem, "details": "" })),
        }
    }

    fn say(&self, messages: Vec<Message>) {
        let mut inner = self.inner();
        let Some((port, key)) = inner.engine.as_ref().and_then(|e| Some((e.port()?, e.key.clone()))) else { return };
        if inner.answer.is_some() || messages.is_empty() {
            return;
        }
        let opened = chat::open(port, &key, &messages).and_then(|s| Ok((s.try_clone()?, s)));
        let (handle, socket) = match opened {
            Ok(pair) => pair,
            Err(e) => return self.emit(json!({ "event": "done", "text": format!("The answer didn't start: {e}") })),
        };
        let stopped = Arc::new(AtomicBool::new(false));
        inner.answer = Some(Answer { socket: handle, stopped: stopped.clone() });
        let generation = inner.generation;
        let session = self.clone();
        std::thread::spawn(move || {
            let asked = stopped.clone();
            chat::read(socket, move || asked.load(Ordering::SeqCst), |piece| {
                let mut inner = session.inner();
                // Nothing more is shown once the model has been taken out of memory.
                if inner.generation != generation || inner.answer.is_none() {
                    return;
                }
                let event = match piece {
                    Piece::Text(text) => json!({ "event": "text", "text": text }),
                    Piece::Thinking(text) => json!({ "event": "thinking", "text": text }),
                    Piece::Done(tokens, per_second) => {
                        inner.answer = None;
                        json!({ "event": "done", "tokens": tokens, "perSecond": per_second })
                    }
                    Piece::Failed(text) => {
                        inner.answer = None;
                        json!({ "event": "done", "text": text })
                    }
                };
                session.emit(event);
            });
        });
    }
}

/// The packed engine, unless the model is too new for it: then the first other one.
fn pick(mut all: Vec<Location>, needs_newer: bool) -> Option<Location> {
    let other = all.iter().position(|l| !l.name.starts_with("packed")).filter(|_| needs_newer);
    (!all.is_empty()).then(|| all.swap_remove(other.unwrap_or(0)))
}

#[cfg(test)]
mod picking {
    use super::*;

    #[test]
    fn a_model_too_new_gets_the_first_other_engine() {
        let at = |server: &str, name: &str| Location { server: server.into(), name: name.into() };
        let all = || vec![at("/p", "packed llama.cpp b1"), at("/new", "the engine in GUFFY_ENGINE"), at("/old", "llama.cpp")];
        assert_eq!(pick(all(), true).unwrap().server.to_str(), Some("/new"));
        assert_eq!(pick(all(), false).unwrap().server.to_str(), Some("/p"));
        assert!(pick(vec![], true).is_none());
    }
}
