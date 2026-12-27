//! One running llama.cpp server with one model in it, as in Sources/GuffyCore/Engine.swift.
use crate::{chat, gguf::shown, lock};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[derive(Clone)]
pub struct Location {
    pub server: PathBuf,
    pub name: String,
}

pub const SERVER: &str = if cfg!(windows) { "llama-server.exe" } else { "llama-server" };

/// The packed engine first, then a llama.cpp the person installed, which may be newer.
pub fn locations(resources: &Path) -> Vec<Location> {
    let mut list = vec![(resources.join("engine").join(SERVER), format!("packed llama.cpp {}", crate::report::ENGINE_BUILD))];
    if let Some(path) = std::env::var_os("GUFFY_ENGINE") {
        list.push((path.into(), "the engine in GUFFY_ENGINE".into()));
    }
    if cfg!(unix) {
        list.push(("/usr/local/bin/llama-server".into(), "the llama.cpp on this computer".into()));
        list.push(("/usr/bin/llama-server".into(), "the llama.cpp on this computer".into()));
    }
    list.into_iter().filter(|(p, _)| p.is_file()).map(|(server, name)| Location { server, name }).collect()
}

pub enum State {
    Ready,
    Failed(String),
}

pub struct Engine {
    pub key: String,
    pub name: String,
    port: Arc<Mutex<Option<u16>>>,
    log: Arc<Mutex<String>>,
    stopped: Arc<AtomicBool>,
    /// Closing this pipe stops the server.
    lifeline: Option<ChildStdin>,
    child: Arc<Mutex<Child>>,
}

fn key() -> std::io::Result<String> {
    let mut bytes = [0u8; 24];
    #[cfg(unix)]
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    #[cfg(not(unix))]
    {
        use std::hash::{BuildHasher, Hasher};
        for part in bytes.chunks_mut(8) {
            // RandomState is seeded from the system's random numbers.
            let n = std::collections::hash_map::RandomState::new().build_hasher().finish();
            part.copy_from_slice(&n.to_le_bytes()[..part.len()]);
        }
    }
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// The server says which free port it took. The wording has changed between versions.
pub fn port_in(log: &str) -> Option<u16> {
    for words in ["listening on http://127.0.0.1:", "hostname: 127.0.0.1, port: "] {
        let Some(at) = log.find(words) else { continue };
        let rest = &log[at + words.len()..];
        // Wait for the rest of the line, or half a number could be read.
        let Some(end) = rest.find(|c: char| !c.is_ascii_digit()) else { continue };
        if let Ok(port) = rest[..end].parse::<u16>() {
            if port > 0 {
                return Some(port);
            }
        }
    }
    None
}

impl Engine {
    /// `processor` leaves the graphics card alone.
    pub fn start(own: &Path, location: &Location, parts: &[PathBuf], context: u64, processor: bool,
                 on_change: impl FnMut(State) + Send + 'static) -> Result<Engine, String> {
        let first = parts.first().ok_or("no model")?;
        let mut args: Vec<String> = vec!["--model".into(), first.to_string_lossy().into_owned()];
        args.extend(["--ctx-size", &context.to_string(), "--parallel", "1", "--host", "127.0.0.1", "--port", "0",
                     "--no-ui", "--offline", "--no-slots", "--cache-ram", "0"].map(String::from));
        if processor {
            args.extend(["--device", "none"].map(String::from));
        }
        let key = key().map_err(|e| e.to_string())?;
        // The one folder the engine may write in, where its box lets it write at all.
        let scratch = std::env::temp_dir().join(format!("guffy-engine-{}", &key[..16]));
        std::fs::create_dir_all(&scratch).map_err(|e| e.to_string())?;
        let boxed = lock::command(own, &location.server, parts, &scratch, &args)
            .inspect_err(|_| drop(std::fs::remove_dir_all(&scratch)))?;

        // The shell in between watches a pipe from Guffy. If Guffy quits or crashes the pipe closes,
        // and the shell stops the server, so no model is ever left behind in memory.
        let watch = "exec 3<&0\n\"$@\" </dev/null 3<&- &\nserver=$!\n(read -r _ <&3; kill -9 \"$server\"; rm -rf \"$TMPDIR\") >/dev/null 2>&1 &\nexec 3<&-\nwait \"$server\"\n";
        let mut command = Command::new("/bin/sh");
        command.args(["-c", watch, "guffy-engine"]).arg(boxed.get_program()).args(boxed.get_args());
        // A short, known environment. The key goes here so that it doesn't show in the process list.
        command.env_clear().env("LLAMA_API_KEY", &key).env("PATH", "/usr/bin:/bin").env("TMPDIR", &scratch).current_dir("/");
        if let Some(folder) = location.server.parent() {
            command.env("LD_LIBRARY_PATH", folder);
        }
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut child = command.spawn().map_err(|e| {
            let _ = std::fs::remove_dir_all(&scratch);
            format!("llama.cpp didn't start: {e}")
        })?;

        let log = Arc::new(Mutex::new(String::new()));
        let port = Arc::new(Mutex::new(None));
        let stopped = Arc::new(AtomicBool::new(false));
        let pipes: [Option<Box<dyn Read + Send>>; 2] = [
            child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>),
            child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>),
        ];
        let readers: Vec<_> = pipes.into_iter().flatten().map(|mut pipe| {
            let (log, port) = (log.clone(), port.clone());
            std::thread::spawn(move || {
                let mut bytes = [0u8; 4096];
                while let Ok(n @ 1..) = pipe.read(&mut bytes) {
                    let mut log = log.lock().unwrap_or_else(|e| e.into_inner());
                    log.push_str(&String::from_utf8_lossy(&bytes[..n]));
                    if let Some(cut) = log.len().checked_sub(40_000) {
                        let cut = (cut..log.len()).find(|&i| log.is_char_boundary(i)).unwrap_or(0);
                        log.drain(..cut);
                    }
                    let mut port = port.lock().unwrap_or_else(|e| e.into_inner());
                    if port.is_none() {
                        *port = port_in(&log);
                    }
                }
            })
        }).collect();

        let lifeline = child.stdin.take();
        let child = Arc::new(Mutex::new(child));
        {
            let (child, port, log, stopped) = (child.clone(), port.clone(), log.clone(), stopped.clone());
            let parts = parts.to_vec();
            let mut on_change = on_change;
            std::thread::spawn(move || {
                let mut ready = false;
                loop {
                    let ended = !matches!(child.lock().unwrap_or_else(|e| e.into_inner()).try_wait(), Ok(None));
                    if ended || stopped.load(Ordering::SeqCst) {
                        break;
                    }
                    if !ready {
                        let found = *port.lock().unwrap_or_else(|e| e.into_inner());
                        if found.is_some_and(chat::healthy) && !stopped.load(Ordering::SeqCst) {
                            ready = true;
                            on_change(State::Ready);
                        }
                    }
                    std::thread::sleep(Duration::from_millis(250));
                }
                let _ = child.lock().unwrap_or_else(|e| e.into_inner()).wait();
                if !stopped.load(Ordering::SeqCst) {
                    // Let the last lines of the log arrive first, they say what went wrong.
                    for reader in readers {
                        let _ = reader.join();
                    }
                    let log = log.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    let _ = std::fs::remove_dir_all(&scratch);
                    on_change(State::Failed(reason(&log, &parts)));
                }
            });
        }
        let name = if processor { format!("{}, on the processor", location.name) } else { location.name.clone() };
        Ok(Engine { key, name, port, log, stopped, lifeline, child })
    }

    pub fn port(&self) -> Option<u16> {
        *self.port.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn recent_log(&self) -> String {
        self.log.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn stop(&mut self) {
        self.stopped.store(true, Ordering::SeqCst);
        if self.lifeline.take().is_some() {
            // The shell stops the server; wait so that it is gone when this returns.
            let _ = self.child.lock().unwrap_or_else(|e| e.into_inner()).wait();
        }
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.stop();
    }
}

/// llama.cpp's reasons, in plain words.
pub fn reason(log: &str, parts: &[PathBuf]) -> String {
    let text = log.to_lowercase();
    if let Some(rest) = log.split("unknown model architecture: '").nth(1) {
        let name = shown(rest.split('\'').next().unwrap_or(""), false);
        return format!("This llama.cpp doesn't know the model kind “{name}”. A newer one might: install a newer llama.cpp and open the file again.");
    }
    let has = |words: &[&str]| words.iter().any(|w| text.contains(w));
    if has(&["failed to allocate", "out of memory", "insufficient memory", "unable to allocate"]) {
        "There wasn't enough free memory. Close some apps or pick a shorter conversation."
    } else if has(&["box around the engine"]) {
        "This system couldn't build the box that keeps the engine off the internet, so the model wasn't run."
    } else if text.lines().any(|line| {
        (line.contains("operation not permitted") || line.contains("permission denied"))
            && parts.iter().filter_map(|p| p.file_name()).any(|n| line.contains(&n.to_string_lossy().to_lowercase()))
    }) {
        "The system didn't let the engine read the file."
    } else if has(&["error while loading shared libraries", "glibc_"]) {
        "The engine doesn't run on this version of the system."
    } else if has(&["failed to load model", "error loading model"]) {
        "llama.cpp couldn't load this file."
    } else {
        "llama.cpp stopped without saying why."
    }
    .into()
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    /// A server that dies must be reported, though the shell's watcher is still waiting.
    #[test]
    fn a_dead_server_is_reported() {
        let (send, receive) = std::sync::mpsc::channel();
        let server = Location { server: "/usr/bin/false".into(), name: "a test".into() };
        let engine = Engine::start(Path::new("/usr/bin/false"), &server, &["/dev/null".into()], 512, false, move |state| {
            let _ = send.send(state);
        }).unwrap();
        assert!(matches!(receive.recv_timeout(Duration::from_secs(10)), Ok(State::Failed(_))));
        drop(engine);
    }
}
