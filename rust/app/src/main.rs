//! Guffy for Windows and Linux: windows that pass messages between the page and a session, and
//! nothing else. The page is the Mac app's own, so the two look and behave alike.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use guffy_core::session::Session;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Mutex};
use tauri::{AppHandle, DragDropEvent, LogicalSize, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent};
use tauri_plugin_dialog::DialogExt;

const POPUP: &str = include_str!("../../../Sources/Guffy/ui/popup.html");
const WELCOME: &str = include_str!("../ui/welcome.html");
/// Gives the page its way to reach us.
const HOST: &str = "window.guffyHost = (line) => window.__TAURI_INTERNALS__.invoke('host', { line, inner: window.innerHeight });";
const WELCOME_LABEL: &str = "welcome";

struct Open {
    path: PathBuf,
    /// Messages are handled one at a time, in order, away from the window's thread.
    messages: mpsc::Sender<String>,
    view: String,
}

#[derive(Default)]
struct Windows(Mutex<HashMap<String, Open>>);

fn main() {
    // `guffy-app box …` and friends belong to the engine's box.
    let args: Vec<std::ffi::OsString> = std::env::args_os().skip(1).collect();
    if args.first().is_some_and(|a| a == "box") {
        let rest: Vec<String> = args[1..].iter().map(|a| a.to_string_lossy().into_owned()).collect();
        let split = rest.iter().position(|a| a == "--").unwrap_or(rest.len());
        let parts: Vec<PathBuf> = rest[..split].iter().map(PathBuf::from).collect();
        if let Some((tool, tail)) = rest.get(split + 1..).and_then(|a| a.split_first()) {
            eprintln!("{}", guffy_core::lock::enter(tool.as_ref(), &parts, tail));
        }
        std::process::exit(1);
    }

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(Windows::default())
        .invoke_handler(tauri::generate_handler![host])
        .register_uri_scheme_protocol("guffy", |_, request| {
            let page = if request.uri().path() == "/welcome.html" { WELCOME } else { POPUP };
            // A fresh nonce each time, so text from a file can never run.
            let page = page
                .replace("NONCE", &nonce())
                .replace("default-src 'none';", "default-src 'none'; connect-src ipc: http://ipc.localhost;");
            tauri::http::Response::builder()
                .header("Content-Type", "text/html; charset=utf-8")
                .body(page.into_bytes())
                .unwrap_or_default()
        })
        .setup(|app| {
            let files: Vec<PathBuf> = std::env::args_os().skip(1).map(PathBuf::from).filter(|p| p.is_file()).collect();
            for file in &files {
                open(app.handle(), file)?;
            }
            if files.is_empty() {
                welcome(app.handle())?;
            }
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("Guffy couldn't start");
}

fn nonce() -> String {
    use std::hash::{BuildHasher, Hasher};
    let random = || std::collections::hash_map::RandomState::new().build_hasher().finish();
    format!("{:016x}{:016x}", random(), random())
}

fn window(app: &AppHandle, label: &str, page: &str, title: &str, width: f64, height: f64) -> tauri::Result<WebviewWindow> {
    let url = format!("guffy://localhost/{page}").parse().map_err(|_| tauri::Error::WindowNotFound)?;
    let window = WebviewWindowBuilder::new(app, label, WebviewUrl::CustomProtocol(url))
        .title(title)
        .inner_size(width, height)
        .center()
        .incognito(true)
        .initialization_script(HOST)
        // The page never goes anywhere else.
        .on_navigation(|url| url.scheme() == "guffy" || url.host_str() == Some("guffy.localhost"))
        .build()?;
    let app = app.clone();
    let label = label.to_string();
    window.on_window_event(move |event| match event {
        WindowEvent::DragDrop(DragDropEvent::Drop { paths, .. }) => {
            for path in paths.iter().filter(|p| is_gguf(p)) {
                let _ = open(&app, path);
            }
        }
        // Dropping the sender ends the session, which stops its engine.
        WindowEvent::Destroyed => {
            app.state::<Windows>().0.lock().unwrap_or_else(|e| e.into_inner()).remove(&label);
        }
        _ => {}
    });
    Ok(window)
}

fn is_gguf(path: &Path) -> bool {
    path.extension().is_some_and(|e| e.eq_ignore_ascii_case("gguf"))
}

fn welcome(app: &AppHandle) -> tauri::Result<()> {
    window(app, WELCOME_LABEL, "welcome.html", "Guffy", 420.0, 260.0).map(|_| ())
}

fn open(app: &AppHandle, path: &Path) -> tauri::Result<()> {
    static NEXT: AtomicUsize = AtomicUsize::new(1);
    let path = std::path::absolute(path)?;
    let windows = app.state::<Windows>();
    let already = windows.0.lock().unwrap_or_else(|e| e.into_inner())
        .iter().find(|(_, o)| o.path == path).map(|(label, _)| label.clone());
    if let Some(window) = already.and_then(|label| app.get_webview_window(&label)) {
        return window.set_focus();
    }

    let label = format!("model-{}", NEXT.fetch_add(1, Ordering::SeqCst));
    let title = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let (sender, receiver) = mpsc::channel::<String>();
    windows.0.lock().unwrap_or_else(|e| e.into_inner())
        .insert(label.clone(), Open { path: path.clone(), messages: sender, view: String::new() });

    let resources = app.path().resource_dir().unwrap_or_default();
    let (handle, own_label) = (app.clone(), label.clone());
    let session = Session::new(path.to_string_lossy().into_owned(), resources, move |line| {
        if let (Some(window), Ok(text)) = (handle.get_webview_window(&own_label), serde_json::to_string(&line)) {
            let _ = window.eval(format!("guffy.receive({text})"));
        }
    });
    std::thread::spawn(move || {
        for line in receiver {
            session.receive(&line);
        }
        session.close();
    });
    window(app, &label, "popup.html", &title, 600.0, 420.0)?;
    if let Some(welcome) = app.get_webview_window(WELCOME_LABEL) {
        let _ = welcome.close();
    }
    Ok(())
}

#[tauri::command]
async fn host(app: AppHandle, window: WebviewWindow, line: String, inner: f64) {
    let ask: serde_json::Value = serde_json::from_str(&line).unwrap_or_default();
    if window.label() == WELCOME_LABEL {
        if ask["do"] == "choose" {
            app.dialog().file().add_filter("GGUF model", &["gguf"]).pick_files(move |files| {
                for path in files.into_iter().flatten().filter_map(|f| f.into_path().ok()) {
                    // Windows are made on the main thread.
                    let handle = app.clone();
                    let _ = app.run_on_main_thread(move || {
                        let _ = open(&handle, &path);
                    });
                }
            });
        }
        return;
    }
    let windows = app.state::<Windows>();
    let mut windows = windows.0.lock().unwrap_or_else(|e| e.into_inner());
    let Some(entry) = windows.get_mut(window.label()) else { return };
    if ask["do"] != "size" {
        let _ = entry.messages.send(line);
        return;
    }
    let view = ask["view"].as_str().unwrap_or("");
    if entry.view == view {
        return;
    }
    entry.view = view.into();
    // On some systems the size that's set includes the title bar, so measure it and add it.
    let bar = match (window.inner_size(), window.scale_factor()) {
        (Ok(size), Ok(scale)) => (f64::from(size.height) / scale - inner).clamp(0.0, 80.0),
        _ => 0.0,
    };
    let size = if view == "popup" {
        LogicalSize::new(600.0, ask["height"].as_f64().unwrap_or(0.0).clamp(220.0, 720.0) + bar)
    } else {
        LogicalSize::new(760.0, 620.0)
    };
    drop(windows);
    let _ = window.set_size(size);
}
