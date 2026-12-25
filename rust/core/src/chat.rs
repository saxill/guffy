//! Talks to the engine on this computer. Plain HTTP over a local socket; no proxy is consulted.
use serde::{Deserialize, Serialize};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::time::Duration;

#[derive(Serialize, Deserialize, Clone)]
pub struct Message {
    pub role: String,
    pub content: String,
}

pub enum Piece {
    Text(String),
    Thinking(String),
    /// Tokens written and how many a second, both measured by llama.cpp.
    Done(u64, f64),
    Failed(String),
}

fn connect(port: u16) -> std::io::Result<TcpStream> {
    TcpStream::connect_timeout(&([127, 0, 0, 1], port).into(), Duration::from_secs(5))
}

pub fn healthy(port: u16) -> bool {
    let ask = || -> std::io::Result<bool> {
        let mut socket = connect(port)?;
        socket.set_read_timeout(Some(Duration::from_secs(5)))?;
        socket.write_all(b"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")?;
        let mut first = String::new();
        BufReader::new(socket).read_line(&mut first)?;
        Ok(first.split_whitespace().nth(1) == Some("200"))
    };
    ask().unwrap_or(false)
}

/// Undoes HTTP's chunked encoding.
struct Chunked<R> {
    inner: R,
    left: u64,
    done: bool,
}

impl<R: BufRead> Read for Chunked<R> {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        while self.left == 0 && !self.done {
            let mut line = String::new();
            if self.inner.read_line(&mut line)? == 0 {
                return Err(std::io::ErrorKind::UnexpectedEof.into());
            }
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            self.left = u64::from_str_radix(line.split(';').next().unwrap_or(""), 16)
                .map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidData))?;
            self.done = self.left == 0;
        }
        let most = out.len().min(self.left as usize);
        let n = self.inner.read(&mut out[..most])?;
        if n == 0 && most > 0 {
            return Err(std::io::ErrorKind::UnexpectedEof.into());
        }
        self.left -= n as u64;
        Ok(n)
    }
}

/// Opens the connection, so that the caller can keep a handle to close it with.
pub fn open(port: u16, key: &str, messages: &[Message]) -> std::io::Result<TcpStream> {
    let body = serde_json::json!({ "messages": messages, "stream": true }).to_string();
    let mut socket = connect(port)?;
    write!(socket, "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n\
        Authorization: Bearer {key}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len())?;
    Ok(socket)
}

pub fn stop(socket: &TcpStream) {
    let _ = socket.shutdown(Shutdown::Both);
}

/// Reads one answer. `stopped` says whether the person asked for it to end.
pub fn read(socket: TcpStream, stopped: impl Fn() -> bool, mut piece: impl FnMut(Piece)) {
    let (mut tokens, mut per_second) = (0, 0.0);
    let result = (|| -> std::io::Result<Option<String>> {
        let mut reader = BufReader::new(socket);
        let mut line = String::new();
        reader.read_line(&mut line)?;
        let status: u16 = line.split_whitespace().nth(1).and_then(|s| s.parse().ok()).ok_or(std::io::ErrorKind::InvalidData)?;
        let mut chunked = false;
        loop {
            line.clear();
            if reader.read_line(&mut line)? == 0 || line.trim().is_empty() {
                break;
            }
            let header = line.to_ascii_lowercase();
            chunked |= header.starts_with("transfer-encoding:") && header.contains("chunked");
        }
        let body: Box<dyn Read> = if chunked { Box::new(Chunked { inner: reader, left: 0, done: false }) } else { Box::new(reader) };
        let mut body = BufReader::new(body);
        if status != 200 {
            let mut reply = Vec::new();
            body.take(1 << 20).read_to_end(&mut reply)?;
            let message = serde_json::from_slice::<serde_json::Value>(&reply).ok()
                .and_then(|v| v["error"]["message"].as_str().map(|m| crate::gguf::shown(m, false)));
            return Ok(Some(message.unwrap_or_else(|| format!("llama.cpp answered with error {status}."))));
        }
        let mut bytes = Vec::new();
        loop {
            bytes.clear();
            if (&mut body).take(1 << 22).read_until(b'\n', &mut bytes)? == 0 {
                return Ok(None);
            }
            let Some(data) = bytes.strip_prefix(b"data: ") else { continue };
            let Ok(chunk) = serde_json::from_slice::<serde_json::Value>(data) else { continue };
            if let Some(message) = chunk["error"]["message"].as_str() {
                return Ok(Some(crate::gguf::shown(message, false)));
            }
            tokens = chunk["timings"]["predicted_n"].as_u64().unwrap_or(tokens);
            per_second = chunk["timings"]["predicted_per_second"].as_f64().unwrap_or(per_second);
            let delta = &chunk["choices"][0]["delta"];
            if let Some(t) = delta["reasoning_content"].as_str().filter(|t| !t.is_empty()) {
                piece(Piece::Thinking(t.into()));
            }
            if let Some(t) = delta["content"].as_str().filter(|t| !t.is_empty()) {
                piece(Piece::Text(t.into()));
            }
        }
    })();
    match result {
        Ok(Some(problem)) => piece(Piece::Failed(problem)),
        Err(e) if !stopped() => piece(Piece::Failed(format!("The answer stopped early: {e}"))),
        _ => piece(Piece::Done(tokens, per_second)),
    }
}
