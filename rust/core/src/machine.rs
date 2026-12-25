//! What this computer has to offer a model. Linux and Windows; macOS is here only to compare
//! the Rust core with the Swift app while developing.

#[derive(Debug)]
pub struct Machine {
    pub chip: String,
    pub apple_silicon: bool,
    pub memory: u64,
    pub free: u64,
    pub graphics: Option<u64>,
    /// Gigabytes the memory can move in a second.
    pub bandwidth: Option<f64>,
}

impl Machine {
    pub fn comfortable(&self) -> u64 {
        self.graphics.unwrap_or(u64::MAX).min(self.after_system())
    }
    pub fn after_system(&self) -> u64 {
        const GIB: u64 = 1 << 30;
        let system = (self.memory / 100 * 15).max(2 * GIB).min(6 * GIB);
        self.memory.saturating_sub(system)
    }

    pub fn current() -> Machine {
        let (chip, memory, free) = os::read();
        Machine { chip: tidy(&chip), apple_silicon: false, memory, free, graphics: None, bandwidth: time_memory() }
    }
}

/// "Intel(R) Core(TM) i7-9750H CPU @ 2.60GHz" to "Intel Core i7-9750H".
fn tidy(chip: &str) -> String {
    let name = chip.replace("(R)", "").replace("(TM)", "");
    let name = name.split('@').next().unwrap_or("").replace(" CPU", " ");
    name.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Times how fast a few threads can read memory.
fn time_memory() -> Option<f64> {
    let words: usize = 256 << 17;
    let threads = std::thread::available_parallelism().map_or(2, |n| n.get()).clamp(2, 4);
    let memory = vec![1u64; words];
    let share = words / threads;
    let mut best = f64::INFINITY;
    for _ in 0..2 {
        let start = std::time::Instant::now();
        let total: u64 = std::thread::scope(|scope| {
            let workers: Vec<_> = memory
                .chunks_exact(share)
                .take(threads)
                .map(|part| scope.spawn(move || std::hint::black_box(part).iter().fold(0u64, |a, &b| a.wrapping_add(b))))
                .collect();
            workers.into_iter().map(|w| w.join().unwrap_or(0)).sum()
        });
        if std::hint::black_box(total) != (share * threads) as u64 {
            return None;
        }
        best = best.min(start.elapsed().as_secs_f64());
    }
    Some((share * threads * 8) as f64 / best / 1e9)
}

#[cfg(target_os = "linux")]
mod os {
    pub fn read() -> (String, u64, u64) {
        let info = std::fs::read_to_string("/proc/meminfo").unwrap_or_default();
        let kib = |name: &str| {
            info.lines()
                .find_map(|l| l.strip_prefix(name))
                .and_then(|l| l.split_whitespace().next()?.parse::<u64>().ok())
                .unwrap_or(0)
        };
        let cpu = std::fs::read_to_string("/proc/cpuinfo").unwrap_or_default();
        let chip = cpu
            .lines()
            .find(|l| l.starts_with("model name"))
            .and_then(|l| l.split(':').nth(1))
            .unwrap_or("Unknown chip");
        (chip.into(), kib("MemTotal:") * 1024, kib("MemAvailable:") * 1024)
    }
}

#[cfg(windows)]
mod os {
    #[repr(C)]
    struct Status {
        length: u32,
        load: u32,
        total: u64,
        available: u64,
        rest: [u64; 5],
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GlobalMemoryStatusEx(status: *mut Status) -> i32;
    }
    pub fn read() -> (String, u64, u64) {
        let mut s = Status { length: std::mem::size_of::<Status>() as u32, load: 0, total: 0, available: 0, rest: [0; 5] };
        // SAFETY: `s` has the layout of MEMORYSTATUSEX and its length is set.
        let ok = unsafe { GlobalMemoryStatusEx(&mut s) } != 0;
        let chip = std::env::var("PROCESSOR_IDENTIFIER").unwrap_or_else(|_| "Unknown chip".into());
        (chip, if ok { s.total } else { 0 }, if ok { s.available } else { 0 })
    }
}

#[cfg(target_os = "macos")]
mod os {
    fn sysctl(name: &str) -> String {
        std::process::Command::new("/usr/sbin/sysctl")
            .args(["-n", name])
            .output()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .unwrap_or_default()
    }
    pub fn read() -> (String, u64, u64) {
        (sysctl("machdep.cpu.brand_string"), sysctl("hw.memsize").parse().unwrap_or(0), 0)
    }
}
