mod daemon;
mod wav;

use std::env;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::time::Duration;

const CLIENT_TIMEOUT: Duration = Duration::from_millis(3000);

fn runtime_dir() -> PathBuf {
    env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn socket_path() -> PathBuf {
    runtime_dir().join("voice-input.sock")
}

fn send_command(command: &str) -> Result<String, String> {
    let path = socket_path();
    let mut stream = UnixStream::connect(&path)
        .map_err(|e| format!("cannot connect to {}: {e}", path.display()))?;
    stream
        .set_read_timeout(Some(CLIENT_TIMEOUT))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(CLIENT_TIMEOUT))
        .map_err(|e| e.to_string())?;

    writeln!(stream, "{command}").map_err(|e| format!("cannot send command: {e}"))?;
    let mut reply = String::new();
    stream
        .read_to_string(&mut reply)
        .map_err(|e| format!("no reply from daemon: {e}"))?;

    let line = reply.lines().next().unwrap_or("").trim();
    if let Some(rest) = line.strip_prefix("ok ") {
        Ok(rest.to_string())
    } else if let Some(rest) = line.strip_prefix("error ") {
        Err(rest.to_string())
    } else {
        Err(format!("unexpected reply: {line}"))
    }
}

fn run_client(command: &str) -> ! {
    match send_command(command) {
        Ok(state) => {
            println!("{state}");
            std::process::exit(0);
        }
        Err(err) => {
            eprintln!("voice-input: {err}");
            std::process::exit(1);
        }
    }
}

fn json_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// Output for waybar's `custom/voice` module (`return-type: json`).
fn run_waybar() -> ! {
    // Never trust a stale state file: if the daemon is gone, show nothing
    // instead of a stuck "REC" indicator.
    let (text, class, tooltip) = match send_command("status") {
        Ok(state) => match state.as_str() {
            "recording" => (
                "󰍬 REC",
                "recording",
                "Recording — Mod+S to stop, Mod+Shift+S to copy, Mod+Ctrl+S to cancel",
            ),
            "processing" => ("󰍬 …", "processing", "Transcribing…"),
            "preview" => (
                "󰍬 ✓",
                "preview",
                "Ready — Mod+S: send, Mod+Shift+S: copy, Mod+Ctrl+S: cancel",
            ),
            _ => ("", "", "Voice input: idle"),
        },
        Err(_) => ("", "", "Voice input daemon is not running"),
    };
    println!(
        "{{\"text\":\"{}\",\"class\":\"{}\",\"tooltip\":\"{}\"}}",
        json_escape(text),
        json_escape(class),
        json_escape(tooltip)
    );
    std::process::exit(0);
}

fn parse_flag(args: &[String], name: &str) -> Option<String> {
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if arg == name {
            return iter.next().cloned();
        }
        if let Some(value) = arg.strip_prefix(&format!("{name}=")) {
            return Some(value.to_string());
        }
    }
    None
}

/// First argument that is not a flag and not the value of `--model-dir`.
fn positional_file(args: &[String]) -> Option<String> {
    let mut skip_value = false;
    for arg in args {
        if skip_value {
            skip_value = false;
            continue;
        }
        if arg == "--model-dir" {
            skip_value = true;
            continue;
        }
        if arg.starts_with('-') {
            continue;
        }
        return Some(arg.clone());
    }
    None
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("daemon") => {
            let rest = &args[1..];
            let model_dir = parse_flag(rest, "--model-dir")
                .or_else(|| env::var("VOICE_INPUT_MODEL_DIR").ok())
                .or_else(|| option_env!("VOICE_INPUT_MODEL_DIR").map(str::to_string))
                .unwrap_or_else(|| "/usr/share/voice-input/models".to_string());
            let inject = parse_flag(rest, "--inject")
                .or_else(|| env::var("VOICE_INPUT_INJECT").ok())
                .unwrap_or_else(|| "wtype".to_string());
            daemon::run(PathBuf::from(model_dir), daemon::Inject::parse(&inject));
        }
        Some("toggle") => run_client("toggle"),
        Some("start") => run_client("start"),
        Some("stop") => run_client("stop"),
        Some("cancel") => run_client("cancel"),
        Some("copy") => run_client("copy"),
        Some("status") => run_client("status"),
        Some("waybar") => run_waybar(),
        Some("transcribe") => {
            let rest = &args[1..];
            let model_dir = parse_flag(rest, "--model-dir")
                .or_else(|| env::var("VOICE_INPUT_MODEL_DIR").ok())
                .or_else(|| option_env!("VOICE_INPUT_MODEL_DIR").map(str::to_string))
                .unwrap_or_else(|| "/usr/share/voice-input/models".to_string());
            let Some(file) = positional_file(rest) else {
                eprintln!("usage: voice-input transcribe <file.wav> [--model-dir DIR]");
                std::process::exit(2);
            };
            daemon::transcribe_file(PathBuf::from(model_dir), &file);
        }
        Some("-h" | "--help" | "help") | None => {
            println!(
                "voice-input {}\n\n\
                 usage:\n  voice-input daemon [--model-dir DIR] [--inject wtype|clipboard]\n\
                   voice-input toggle|start|stop|cancel|copy|status\n\
                   voice-input waybar\n\
                   voice-input transcribe <file.wav> [--model-dir DIR]\n\n\
                 preview: Mod+S sends, Mod+Shift+S copies, Mod+Ctrl+S cancels",
                env!("CARGO_PKG_VERSION")
            );
        }
        Some(command) => {
            eprintln!("voice-input: unknown command '{command}' (try --help)");
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_escape_escapes_control_characters() {
        assert_eq!(json_escape("a\"b\\c\nd"), "a\\\"b\\\\c\\nd");
    }

    #[test]
    fn transcribe_flags_parse() {
        let args = vec![
            "sample.wav".to_string(),
            "--model-dir".to_string(),
            "/models".to_string(),
        ];
        assert_eq!(parse_flag(&args, "--model-dir").as_deref(), Some("/models"));
    }
}
