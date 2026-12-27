//! The box the engine runs in: no internet, no writing, and nothing readable but the system's own
//! folders, the engine and the model. `guffy box MODEL... -- TOOL ARGS` runs a tool inside it, so
//! it can be checked from outside, the way `scripts/check-mac.py` checks the Mac's.
use std::path::{Path, PathBuf};
use std::process::Command;

/// The command that runs `tool` in the box. `own` is this program, which builds the box on Linux.
#[allow(unused_variables)]
pub fn command(own: &Path, tool: &Path, parts: &[PathBuf], scratch: &Path, args: &[String]) -> Result<Command, String> {
    #[cfg(target_os = "linux")]
    {
        let mut command = Command::new(own);
        command.arg("box").args(parts).arg("--").arg(tool).args(args);
        Ok(command)
    }
    #[cfg(target_os = "macos")]
    {
        // Only for developing on a Mac. The Mac app itself is the Swift one.
        let engine = tool.canonicalize().map_err(|e| e.to_string())?;
        let folder = engine.parent().ok_or("the engine has no folder")?;
        let mut rules = String::from(
            "(version 1)(allow default)(deny network*)(allow network-bind (local ip \"localhost:*\"))\
             (allow network-inbound (local ip \"localhost:*\"))(deny file-write*)\
             (allow file-write* (subpath (param \"SCRATCH\")) (literal \"/dev/null\") (literal \"/dev/tty\"))(deny mach-lookup)\
             (allow mach-lookup (xpc-service-name \"com.apple.MTLCompilerService\") (global-name \"com.apple.MTLCompilerService\"))\
             (deny file-read-data (subpath \"/Users\") (subpath \"/Volumes\"))\
             (allow file-read-data (subpath (param \"ENGINE\")))(deny process-exec*)\
             (allow process-exec* (literal (param \"SERVER\")))(deny process-fork)",
        );
        let mut command = Command::new("/usr/bin/sandbox-exec");
        command.arg("-D").arg(format!("ENGINE={}", folder.display()));
        command.arg("-D").arg(format!("SERVER={}", engine.display()));
        let scratch = scratch.canonicalize().map_err(|e| e.to_string())?;
        command.arg("-D").arg(format!("SCRATCH={}", scratch.display()));
        let real = parts.iter().filter_map(|p| p.canonicalize().ok());
        for (i, part) in parts.iter().cloned().chain(real).enumerate() {
            rules.push_str(&format!("(allow file-read-data (literal (param \"MODEL{i}\")))"));
            command.arg("-D").arg(format!("MODEL{i}={}", part.display()));
        }
        command.arg("-p").arg(rules).arg(&engine).args(args);
        Ok(command)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        // No box, no engine: a model from a stranger never runs without one.
        Err("Loading a model isn't ready on Windows yet: the box that keeps the engine off the internet and away from your files hasn't been built.".into())
    }
}

/// Closes this process in and becomes `tool`. Returns only if that failed.
#[cfg(target_os = "linux")]
pub fn enter(tool: &Path, parts: &[PathBuf], args: &[String]) -> String {
    use std::os::unix::process::CommandExt;
    match restrict(tool, parts) {
        Ok(()) => format!("llama.cpp didn't start: {}", Command::new(tool).args(args).exec()),
        Err(e) => format!("The box around the engine couldn't be built, so nothing was run. ({e})"),
    }
}

#[cfg(not(target_os = "linux"))]
pub fn enter(_: &Path, _: &[PathBuf], _: &[String]) -> String {
    "This system has no box to run it in.".into()
}

#[cfg(target_os = "linux")]
fn restrict(tool: &Path, parts: &[PathBuf]) -> Result<(), Box<dyn std::error::Error>> {
    use landlock::*;
    let abi = ABI::V1; // Linux 5.13 and later.
    let engine = tool.canonicalize()?;
    let folder = engine.parent().ok_or("the engine has no folder")?;
    let read = AccessFs::ReadFile | AccessFs::ReadDir;
    let run = read | AccessFs::Execute;
    let mut rules = Ruleset::default()
        .set_compatibility(CompatLevel::HardRequirement)
        .handle_access(AccessFs::from_all(abi))?
        .create()?;
    let use_it = AccessFs::ReadFile | AccessFs::WriteFile;
    make_nvidia_devices();
    let mut allowed: Vec<(PathBuf, BitFlags<AccessFs>)> = [
        (folder, run),
        (Path::new("/usr"), run),
        (Path::new("/lib"), run),
        (Path::new("/lib64"), run),
        (Path::new("/etc/ld.so.cache"), AccessFs::ReadFile.into()),
        (Path::new("/proc"), read),
        // What the graphics driver reads to find the card, and Vulkan to find the driver.
        (Path::new("/sys"), read),
        (Path::new("/etc/vulkan"), read),
        (Path::new("/etc/nvidia"), read),
        // Only to list it. Which of its devices may be opened is below.
        (Path::new("/dev/dri"), AccessFs::ReadDir.into()),
        (Path::new("/dev/null"), AccessFs::ReadFile | AccessFs::WriteFile),
        (Path::new("/dev/urandom"), AccessFs::ReadFile.into()),
    ]
    .map(|(path, access)| (path.to_path_buf(), access))
    .into();
    // The devices that compute, not the ones that drive the screen (/dev/dri/card*, nvidia-modeset).
    for (folder, wanted) in [("/dev/dri", renders as fn(&str) -> bool), ("/dev", nvidia)] {
        let Ok(files) = std::fs::read_dir(folder) else { continue };
        allowed.extend(files.flatten().filter(|f| wanted(&f.file_name().to_string_lossy())).map(|f| (f.path(), use_it)));
    }
    for (path, access) in allowed {
        if let Ok(fd) = PathFd::new(path) {
            rules = rules.add_rule(PathBeneath::new(fd, access))?;
        }
    }
    for part in parts {
        rules = rules.add_rule(PathBeneath::new(PathFd::new(part)?, AccessFs::ReadFile))?;
    }
    let status = rules.restrict_self()?;
    if status.ruleset != RulesetStatus::FullyEnforced {
        return Err("this kernel doesn't enforce Landlock".into());
    }
    no_network()
}

#[cfg(target_os = "linux")]
fn renders(name: &str) -> bool {
    name.starts_with("renderD")
}

#[cfg(target_os = "linux")]
fn nvidia(name: &str) -> bool {
    let card = name.strip_prefix("nvidia").is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
    card || matches!(name, "nvidiactl" | "nvidia-uvm" | "nvidia-uvm-tools")
}

/// NVIDIA's driver makes its device files when something first asks, through a helper that has to
/// run as root. Nothing in the box can become root, so ask before it is closed.
#[cfg(target_os = "linux")]
fn make_nvidia_devices() {
    let there = ["/dev/nvidiactl", "/dev/nvidia0", "/dev/nvidia-uvm"].iter().all(|p| Path::new(p).exists());
    if !there && Path::new("/proc/driver/nvidia").exists() {
        // Card 0, and the compute (uvm) devices. If this fails the engine runs without the card.
        let _ = Command::new("/usr/bin/nvidia-modprobe").args(["-c", "0", "-u"]).status();
    }
}

/// The server may wait for connections and answer them. It may not make one, or send anything
/// anywhere by address.
#[cfg(target_os = "linux")]
fn no_network() -> Result<(), Box<dyn std::error::Error>> {
    use seccompiler::*;
    use std::collections::BTreeMap;
    let arg = |index, op, value| SeccompCondition::new(index, SeccompCmpArgLen::Dword, op, value);
    let mut rules: BTreeMap<i64, Vec<SeccompRule>> = BTreeMap::new();
    for call in [libc::SYS_connect, libc::SYS_sendmsg, libc::SYS_sendmmsg, libc::SYS_io_uring_setup, libc::SYS_ptrace] {
        rules.insert(call, vec![]);
    }
    // sendto with an address. Without one it is how `send` works on an accepted connection.
    rules.insert(libc::SYS_sendto, vec![SeccompRule::new(vec![SeccompCondition::new(
        4, SeccompCmpArgLen::Qword, SeccompCmpOp::Ne, 0)?])?]);
    // Only internet stream sockets: no UDP, no raw packets, no talking to other programs' sockets.
    let mut sockets = vec![SeccompRule::new(vec![
        arg(0, SeccompCmpOp::Ne, libc::AF_INET as u64)?,
        arg(0, SeccompCmpOp::Ne, libc::AF_INET6 as u64)?,
    ])?];
    for kind in [libc::SOCK_DGRAM, libc::SOCK_RAW, libc::SOCK_SEQPACKET] {
        sockets.push(SeccompRule::new(vec![arg(1, SeccompCmpOp::MaskedEq(0xf), kind as u64)?])?);
    }
    rules.insert(libc::SYS_socket, sockets);
    let filter = SeccompFilter::new(
        rules,
        SeccompAction::Allow,
        SeccompAction::Errno(libc::EPERM as u32),
        std::env::consts::ARCH.try_into()?,
    )?;
    let program: BpfProgram = filter.try_into()?;
    apply_filter_all_threads(&program)?;
    #[cfg(target_arch = "x86_64")]
    no_x32()?;
    Ok(())
}

/// The filter above knows calls by their usual numbers. A kernel with the x32 ABI also takes each
/// one with bit 30 set, so those are all refused.
#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
fn no_x32() -> Result<(), Box<dyn std::error::Error>> {
    use seccompiler::{apply_filter_all_threads, sock_filter};
    let op = |code: u32, jt, jf, k| sock_filter { code: code as u16, jt, jf, k };
    let program = vec![
        // The call's number is the first thing in what the filter is given.
        op(libc::BPF_LD | libc::BPF_W | libc::BPF_ABS, 0, 0, 0),
        op(libc::BPF_JMP | libc::BPF_JSET | libc::BPF_K, 0, 1, 0x4000_0000),
        op(libc::BPF_RET | libc::BPF_K, 0, 0, libc::SECCOMP_RET_ERRNO | libc::EPERM as u32),
        op(libc::BPF_RET | libc::BPF_K, 0, 0, libc::SECCOMP_RET_ALLOW),
    ];
    apply_filter_all_threads(&program)?;
    Ok(())
}
