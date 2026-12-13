//! Daemon, Unix-socket protocol, audio capture and inference worker.

use std::env;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use tinyasr::{Event as AsrEvent, Files, Models, Options, Session, Transcription, Word};

use crate::socket_path;

const SAMPLE_RATE: usize = 16_000;
const MIN_RECORDING_SAMPLES: usize = SAMPLE_RATE / 10; // 100 ms

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum State {
    Idle,
    Recording,
    Processing,
    Preview,
}

impl State {
    fn as_str(self) -> &'static str {
        match self {
            State::Idle => "idle",
            State::Recording => "recording",
            State::Processing => "processing",
            State::Preview => "preview",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Inject {
    Wtype,
    Clipboard,
}

impl Inject {
    pub fn parse(value: &str) -> Inject {
        if value.eq_ignore_ascii_case("clipboard") {
            Inject::Clipboard
        } else {
            Inject::Wtype
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum AudioFormat {
    S16,
    F32,
}

impl AudioFormat {
    fn bytes_per_sample(self) -> usize {
        match self {
            AudioFormat::S16 => 2,
            AudioFormat::F32 => 4,
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub(crate) enum CommandVerb {
    Toggle,
    Start,
    Stop,
    Cancel,
    Copy,
    Status,
}

impl CommandVerb {
    fn parse(line: &str) -> Option<CommandVerb> {
        match line.trim() {
            "toggle" => Some(CommandVerb::Toggle),
            "start" => Some(CommandVerb::Start),
            "stop" => Some(CommandVerb::Stop),
            "cancel" => Some(CommandVerb::Cancel),
            "copy" => Some(CommandVerb::Copy),
            "status" => Some(CommandVerb::Status),
            _ => None,
        }
    }
}

pub(crate) enum Event {
    Command(CommandVerb, Sender<Result<String, String>>),
    RecorderEof(u64),
    RecorderLimit(u64),
    InferenceDone(u64, Result<String, String>),
    PreviewText(u64, String),
}

enum Job {
    StartLive { generation: u64 },
    Push { pcm: Vec<f32>, generation: u64 },
    Run { pcm: Vec<f32>, generation: u64 },
}

struct Recording {
    child: Child,
    reader: Option<JoinHandle<()>>,
    buffer: Arc<Mutex<Vec<u8>>>,
}

/// The GTK layer-shell preview. `tx` feeds newline-delimited
/// `status<TAB>text` updates to a writer thread; closing it closes the
/// overlay's stdin, which makes the overlay exit.
struct Overlay {
    tx: Sender<String>,
    child: Child,
}

impl Overlay {
    fn spawn() -> Option<Overlay> {
        let mut child = match Command::new("voice-overlay")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::inherit())
            .spawn()
        {
            Ok(child) => child,
            Err(e) => {
                eprintln!("voice-input: cannot start voice-overlay: {e}");
                return None;
            }
        };
        let mut stdin = child.stdin.take()?;
        let (tx, rx) = mpsc::channel::<String>();
        thread::spawn(move || {
            for line in rx {
                if writeln!(stdin, "{line}").is_err() || stdin.flush().is_err() {
                    break;
                }
            }
        });
        Some(Overlay { tx, child })
    }

    fn update(&self, status: &str, text: &str) {
        let line = text.replace(['\n', '\r', '\t'], " ");
        let _ = self.tx.send(format!("{status}\t{line}"));
    }

    fn close(self) {
        let Overlay { tx, mut child } = self;
        drop(tx);
        let deadline = Instant::now() + Duration::from_millis(300);
        while Instant::now() < deadline {
            match child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(10)),
                Err(_) => break,
            }
        }
        let _ = child.kill();
        let _ = child.wait();
    }
}

struct Daemon {
    state: State,
    generation: u64,
    recording: Option<Recording>,
    jobs: SyncSender<Job>,
    events: Sender<Event>,
    inject: Inject,
    format: AudioFormat,
    max_bytes: usize,
    preview: Option<String>,
    pending_copy: bool,
    live_text: String,
    live_generation: Arc<AtomicU64>,
    overlay: Option<Overlay>,
}

struct Settings {
    inject: Inject,
    format: AudioFormat,
    max_bytes: usize,
    beam: usize,
    langs: Vec<String>,
}

pub fn run(model_dir: PathBuf, inject: Inject) {
    let settings = match Settings::from_env(inject) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("voice-input: {e}");
            std::process::exit(1);
        }
    };

    let models = match load_models(&model_dir) {
        Ok(m) => m,
        Err(e) => {
            notify(&format!("Voice input: {e}"));
            eprintln!("voice-input: {e}");
            std::process::exit(1);
        }
    };

    if let Ok(path) = socket_path().try_exists() {
        if path && UnixStream::connect(socket_path()).is_ok() {
            eprintln!(
                "voice-input: daemon already running at {}",
                socket_path().display()
            );
            std::process::exit(1);
        }
    }
    let _ = fs::remove_file(socket_path());

    let listener = match UnixListener::bind(socket_path()) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("voice-input: cannot bind {}: {e}", socket_path().display());
            std::process::exit(1);
        }
    };
    let _ = fs::set_permissions(socket_path(), fs::Permissions::from_mode(0o600));

    let (event_tx, event_rx) = mpsc::channel::<Event>();
    let (job_tx, job_rx) = mpsc::sync_channel::<Job>(64);
    let live_generation = Arc::new(AtomicU64::new(0));

    {
        let models = models;
        let event_tx = event_tx.clone();
        let langs = settings.langs.clone();
        let beam = settings.beam;
        let live_generation = Arc::clone(&live_generation);
        thread::spawn(move || {
            inference_worker(models, job_rx, event_tx, langs, beam, live_generation)
        });
    }

    let server_tx = event_tx.clone();
    thread::spawn(move || socket_server(listener, server_tx));

    let mut daemon = Daemon {
        state: State::Idle,
        generation: 0,
        recording: None,
        jobs: job_tx,
        events: event_tx,
        inject: settings.inject,
        format: settings.format,
        max_bytes: settings.max_bytes,
        preview: None,
        pending_copy: false,
        live_text: String::new(),
        live_generation,
        overlay: None,
    };
    daemon.publish_state();

    while let Ok(event) = event_rx.recv() {
        daemon.handle(event);
    }
}

impl Settings {
    fn from_env(inject: Inject) -> Result<Settings, String> {
        let format = match env::var("VOICE_INPUT_AUDIO_FORMAT")
            .unwrap_or_else(|_| "s16".to_string())
            .to_ascii_lowercase()
            .as_str()
        {
            "s16" | "i16" => AudioFormat::S16,
            "f32" => AudioFormat::F32,
            other => return Err(format!("unknown VOICE_INPUT_AUDIO_FORMAT: {other}")),
        };
        let max_secs = env::var("VOICE_INPUT_MAX_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|&v| v > 0)
            .unwrap_or(120);
        let beam = env::var("VOICE_INPUT_BEAM")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(4)
            .clamp(1, 16);
        let langs = env::var("VOICE_INPUT_LANGS")
            .unwrap_or_else(|_| "en,ru".to_string())
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .collect();

        Ok(Settings {
            inject,
            format,
            max_bytes: max_secs as usize * SAMPLE_RATE * format.bytes_per_sample(),
            beam,
            langs,
        })
    }
}

fn load_models(dir: &Path) -> Result<Models, String> {
    let read = |name: &str| -> Result<Vec<u8>, String> {
        let path = dir.join(name);
        fs::read(&path).map_err(|e| format!("cannot read {}: {e}", path.display()))
    };
    let asr = read("en-ru-uk.tzf")?;
    let vad = read("silero_vad.onnx")?;
    let para = read("tinypar.tpar")?;

    let mut models = Models::load(Files {
        asr: &asr,
        vad: &vad,
    })
    .map_err(|e| format!("cannot load recognition model: {e}"))?;
    models
        .set_para(Some(&para))
        .map_err(|e| format!("cannot load paragraph model: {e}"))?;
    let threads = env::var("VOICE_INPUT_THREADS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(1);
    if threads > 1 {
        models.set_threads(threads);
    }
    Ok(models)
}

#[derive(Default)]
struct LiveState {
    committed: Vec<Word>,
    partial: Vec<Word>,
    last: String,
}

impl LiveState {
    fn apply(&mut self, events: Vec<AsrEvent>) -> Option<String> {
        for event in events {
            match event {
                AsrEvent::Commit(words) => {
                    self.committed.extend(words);
                    self.partial.clear();
                }
                AsrEvent::Replace(words) => {
                    self.committed = words;
                    self.partial.clear();
                }
                AsrEvent::Partial { open, tail } => {
                    self.partial = open;
                    self.partial.extend(tail);
                }
                AsrEvent::Language(_) | AsrEvent::Eou { .. } => {}
            }
        }
        let mut text = String::new();
        append_words(&self.committed, &mut text);
        append_words(&self.partial, &mut text);
        if text == self.last {
            None
        } else {
            self.last = text.clone();
            Some(text)
        }
    }
}

fn inference_worker(
    models: Models,
    jobs: Receiver<Job>,
    events: Sender<Event>,
    langs: Vec<String>,
    beam: usize,
    live_generation: Arc<AtomicU64>,
) {
    let lang_refs: Vec<&str> = langs.iter().map(String::as_str).collect();
    let mut live: Option<Session<'_>> = None;
    let mut state = LiveState::default();
    while let Ok(job) = jobs.recv() {
        match job {
            Job::StartLive { generation } => {
                if generation != live_generation.load(Ordering::SeqCst) {
                    live = None;
                    continue;
                }
                let options = Options {
                    // The live pass is a rough preview; the second pass below
                    // uses the full beam width and tinypar.
                    beam: 2,
                    low_cpu: true,
                    ..Default::default()
                };
                live = Some(Session::new(&models, &lang_refs, options));
                state = LiveState::default();
            }
            Job::Push { pcm, generation } => {
                if generation != live_generation.load(Ordering::SeqCst) {
                    continue;
                }
                if let Some(session) = live.as_mut() {
                    let events_now = session.push(&pcm);
                    if let Some(text) = state.apply(events_now) {
                        let _ = events.send(Event::PreviewText(generation, text));
                    }
                }
            }
            Job::Run {
                mut pcm,
                generation,
            } => {
                live = None;
                let result = recognize(&models, &pcm, &lang_refs, beam);
                pcm.fill(0.0);
                drop(pcm);
                let _ = events.send(Event::InferenceDone(generation, result));
            }
        }
    }
}

fn recognize(models: &Models, pcm: &[f32], langs: &[&str], beam: usize) -> Result<String, String> {
    let mut out = String::new();
    let mut transcription = Transcription::new(models, pcm, langs, beam);
    for piece in &mut transcription {
        append_words(&piece, &mut out);
    }
    Ok(out)
}

/// Render words from the model, honoring `join` and the paragraph model's
/// synthetic `"\n"` / `"\n\n"` words.
fn append_words(words: &[Word], out: &mut String) {
    for word in words {
        if word.text.starts_with('\n') {
            out.push_str(&word.text);
            continue;
        }
        let no_space = word.join
            || out.is_empty()
            || out.ends_with(char::is_whitespace)
            || out.ends_with('"')
            || out.ends_with('«');
        if !no_space && !word.text.is_empty() {
            out.push(' ');
        }
        out.push_str(&word.text);
    }
}

/// Drop control characters (keeping paragraph breaks) and trailing whitespace,
/// so that typing never emits an accidental Enter.
fn sanitize(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '\n' => out.push('\n'),
            '\r' => {}
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    while out.chars().last().is_some_and(|c| c.is_whitespace()) {
        out.pop();
    }
    out
}

/// `wtype -` turns every `\n` into a physical Enter, which would send a chat
/// message or run a command mid-dictation. Paragraph breaks are only safe for
/// clipboard injection.
fn flatten_for_typing(text: String, inject: Inject) -> String {
    if inject == Inject::Wtype {
        text.replace("\n\n", "\n").replace('\n', " ")
    } else {
        text
    }
}

/// Convert the capture buffer to mono f32 and wipe it in place, so that no
/// audio stays in memory after the transcription.
///
/// Without `--raw`, `pw-record -` writes a Sun AU (`.snd`) container with
/// big-endian samples; with `--raw` (what the daemon uses) or a WAV file the
/// samples are little-endian on x86_64. Both are handled here so a custom
/// `VOICE_INPUT_AUDIO_CMD` cannot silently produce byte-swapped noise.
fn pcm_from_bytes(bytes: &mut Vec<u8>, format: AudioFormat) -> Vec<f32> {
    let pcm = if bytes.starts_with(b".snd") {
        au_to_f32(bytes).unwrap_or_else(|| decode_pcm(strip_wav_header(bytes), format))
    } else {
        decode_pcm(strip_wav_header(bytes), format)
    };
    wipe(bytes);
    pcm
}

fn decode_pcm(raw: &[u8], format: AudioFormat) -> Vec<f32> {
    match format {
        AudioFormat::S16 => raw
            .chunks_exact(2)
            .map(|c| i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0)
            .collect(),
        AudioFormat::F32 => raw
            .chunks_exact(4)
            .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect(),
    }
}

/// Sun AU header: magic, data offset, size, encoding, rate, channels; 16-bit
/// linear (3) and float32 (6) samples are big-endian.
fn au_to_f32(bytes: &[u8]) -> Option<Vec<f32>> {
    if bytes.len() < 24 {
        return None;
    }
    let offset = u32::from_be_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) as usize;
    let encoding = u32::from_be_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]);
    let data = bytes.get(offset..)?;
    match encoding {
        3 => Some(
            data.chunks_exact(2)
                .map(|c| i16::from_be_bytes([c[0], c[1]]) as f32 / 32768.0)
                .collect(),
        ),
        6 => Some(
            data.chunks_exact(4)
                .map(|c| f32::from_be_bytes([c[0], c[1], c[2], c[3]]))
                .collect(),
        ),
        _ => None,
    }
}

/// `pw-record --raw -` writes headerless PCM; tolerate a RIFF/WAVE header
/// from a custom capture command anyway.
fn strip_wav_header(bytes: &[u8]) -> &[u8] {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return bytes;
    }
    let mut off = 12;
    while off + 8 <= bytes.len() {
        let id = &bytes[off..off + 4];
        let size = u32::from_le_bytes([
            bytes[off + 4],
            bytes[off + 5],
            bytes[off + 6],
            bytes[off + 7],
        ]) as usize;
        let body = off + 8;
        let end = body.saturating_add(size).min(bytes.len());
        if id == b"data" {
            return &bytes[body..end];
        }
        off = end + (size & 1);
    }
    bytes
}

fn wipe(bytes: &mut Vec<u8>) {
    bytes.fill(0);
    bytes.clear();
}

impl Daemon {
    fn handle(&mut self, event: Event) {
        match event {
            Event::Command(verb, reply) => {
                let result = self.execute(verb);
                let _ = reply.send(result);
            }
            Event::RecorderEof(generation) => self.on_recorder_eof(generation),
            Event::RecorderLimit(generation) => self.on_recorder_limit(generation),
            Event::InferenceDone(generation, result) => self.on_inference_done(generation, result),
            Event::PreviewText(generation, text) => {
                if self.state == State::Recording && generation == self.generation {
                    self.live_text = text.clone();
                    if std::env::var_os("VOICE_INPUT_DEBUG").is_some() {
                        eprintln!("voice-input: live: {text}");
                    }
                    if let Some(overlay) = &self.overlay {
                        overlay.update("Listening…", &text);
                    }
                }
            }
        }
    }

    fn execute(&mut self, verb: CommandVerb) -> Result<String, String> {
        match verb {
            CommandVerb::Toggle => {
                match self.state {
                    State::Idle => self.start_recording()?,
                    State::Recording => self.stop_recording()?,
                    State::Preview => self.commit_preview(self.inject)?,
                    // Ignore: never run two inferences at once.
                    State::Processing => {}
                }
            }
            CommandVerb::Start => {
                if self.state == State::Idle {
                    self.start_recording()?;
                }
            }
            CommandVerb::Stop => {
                if self.state == State::Recording {
                    self.stop_recording()?;
                }
            }
            CommandVerb::Cancel => self.cancel(),
            CommandVerb::Copy => match self.state {
                State::Preview => self.commit_preview(Inject::Clipboard)?,
                State::Recording => {
                    self.pending_copy = true;
                    self.stop_recording()?;
                }
                State::Processing => self.pending_copy = true,
                State::Idle => {}
            },
            CommandVerb::Status => {}
        }
        Ok(self.state.as_str().to_string())
    }

    fn start_recording(&mut self) -> Result<(), String> {
        self.generation += 1;
        let generation = self.generation;
        let buffer = Arc::new(Mutex::new(Vec::new()));
        let custom_audio = env::var("VOICE_INPUT_AUDIO_CMD").is_ok();

        let mut command = match env::var("VOICE_INPUT_AUDIO_CMD") {
            Ok(shell) => {
                let mut c = Command::new("sh");
                c.arg("-c").arg(shell);
                c
            }
            Err(_) => {
                let mut c = Command::new("pw-record");
                let format = match self.format {
                    AudioFormat::S16 => "s16",
                    AudioFormat::F32 => "f32",
                };
                c.args([
                    "--raw",
                    "--rate",
                    "16000",
                    "--channels",
                    "1",
                    "--format",
                    format,
                    "-",
                ]);
                c
            }
        };
        command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());

        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(e) => {
                notify(&format!("Voice input: cannot start recorder: {e}"));
                return Err(format!("cannot start recorder: {e}"));
            }
        };
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "recorder has no stdout".to_string())?;

        self.preview = None;
        self.pending_copy = false;
        self.live_text.clear();
        self.live_generation.store(generation, Ordering::SeqCst);
        self.close_overlay();
        self.overlay = Overlay::spawn();
        if let Some(overlay) = &self.overlay {
            overlay.update("Listening…", "");
        }
        if std::env::var_os("VOICE_INPUT_DEBUG").is_some() {
            eprintln!("voice-input: live={}", !custom_audio);
        }
        if !custom_audio {
            let _ = self.jobs.send(Job::StartLive { generation });
        }

        let worker_buffer = Arc::clone(&buffer);
        let events = self.events.clone();
        let jobs = self.jobs.clone();
        let max_bytes = self.max_bytes;
        let format = self.format;
        let live = !custom_audio;
        let reader = thread::spawn(move || {
            let mut source = BufReader::new(stdout);
            let mut chunk = [0u8; 8192];
            let mut pending: Vec<u8> = Vec::new();
            let sample_bytes = format.bytes_per_sample();
            loop {
                match source.read(&mut chunk) {
                    Ok(0) => {
                        let _ = events.send(Event::RecorderEof(generation));
                        break;
                    }
                    Ok(n) => {
                        let (taken, full) = {
                            let mut buf = worker_buffer.lock().unwrap();
                            let room = max_bytes.saturating_sub(buf.len());
                            let taken = n.min(room);
                            buf.extend_from_slice(&chunk[..taken]);
                            (taken, buf.len() >= max_bytes)
                        };
                        if live && taken > 0 {
                            pending.extend_from_slice(&chunk[..taken]);
                            let complete = pending.len() / sample_bytes * sample_bytes;
                            if complete > 0 {
                                let pcm = decode_pcm(&pending[..complete], format);
                                pending.drain(..complete);
                                let _ = jobs.try_send(Job::Push { pcm, generation });
                            }
                        }
                        if full {
                            let _ = events.send(Event::RecorderLimit(generation));
                            break;
                        }
                    }
                    Err(_) => {
                        let _ = events.send(Event::RecorderEof(generation));
                        break;
                    }
                }
            }
        });

        self.recording = Some(Recording {
            child,
            reader: Some(reader),
            buffer,
        });
        self.set_state(State::Recording);
        Ok(())
    }

    fn stop_recording(&mut self) -> Result<(), String> {
        self.live_generation.store(0, Ordering::SeqCst);
        let mut bytes = self.take_audio();
        let pcm = pcm_from_bytes(&mut bytes, self.format);
        if pcm.len() < MIN_RECORDING_SAMPLES {
            notify("Voice input: nothing recorded");
            self.close_overlay();
            self.set_state(State::Idle);
            return Ok(());
        }
        let peak = pcm.iter().fold(0.0f32, |acc, sample| acc.max(sample.abs()));
        eprintln!(
            "voice-input: recorded {:.2}s ({} samples), peak {:.3}",
            pcm.len() as f32 / SAMPLE_RATE as f32,
            pcm.len(),
            peak
        );
        if let Some(overlay) = &self.overlay {
            overlay.update("Processing…", &self.live_text);
        }
        self.set_state(State::Processing);
        let generation = self.generation;
        if self.jobs.send(Job::Run { pcm, generation }).is_err() {
            notify("Voice input: inference worker is gone");
            self.close_overlay();
            self.set_state(State::Idle);
            return Err("inference worker is gone".to_string());
        }
        Ok(())
    }

    /// Stop the capture process gracefully so that its buffered samples reach
    /// the pipe, then read the rest and return the raw PCM bytes.
    ///
    /// SIGKILL is the last resort: it can drop the last syllable that
    /// `pw-record` still has in its stdout buffer.
    fn take_audio(&mut self) -> Vec<u8> {
        let Some(mut recording) = self.recording.take() else {
            return Vec::new();
        };
        terminate_child(&mut recording.child);
        if let Some(reader) = recording.reader.take() {
            let _ = reader.join();
        }
        let mut buffer = recording.buffer.lock().unwrap();
        let bytes = std::mem::take(&mut *buffer);
        buffer.clear();
        bytes
    }

    fn cancel(&mut self) {
        // Invalidate any inference still running in the worker.
        self.generation += 1;
        self.live_generation.store(0, Ordering::SeqCst);
        self.preview = None;
        self.pending_copy = false;
        if self.state == State::Recording {
            let mut bytes = self.take_audio();
            wipe(&mut bytes);
        }
        self.close_overlay();
        if self.state != State::Idle {
            self.set_state(State::Idle);
        }
    }

    fn on_recorder_eof(&mut self, generation: u64) {
        if self.state != State::Recording || generation != self.generation {
            return;
        }
        let mut bytes = self.take_audio();
        wipe(&mut bytes);
        self.close_overlay();
        notify("Voice input: microphone stream ended");
        self.set_state(State::Idle);
    }

    fn on_recorder_limit(&mut self, generation: u64) {
        if self.state != State::Recording || generation != self.generation {
            return;
        }
        notify("Voice input: recording limit reached");
        let _ = self.stop_recording();
    }

    fn on_inference_done(&mut self, generation: u64, result: Result<String, String>) {
        if self.state != State::Processing || generation != self.generation {
            return;
        }
        match result {
            Ok(text) => {
                let text = sanitize(&text);
                if text.is_empty() {
                    notify("Voice input: no speech recognized");
                    self.close_overlay();
                    self.set_state(State::Idle);
                } else {
                    if self.pending_copy {
                        self.pending_copy = false;
                        self.preview = Some(text);
                        let _ = self.commit_preview(Inject::Clipboard);
                        return;
                    }
                    self.preview = Some(text.clone());
                    if let Some(overlay) = &self.overlay {
                        overlay.update(
                            "Ready — Mod+S: send, Mod+Shift+S: copy, Mod+Ctrl+S: cancel",
                            &text,
                        );
                    }
                    self.set_state(State::Preview);
                }
            }
            Err(e) => {
                notify(&format!("Voice input: transcription failed: {e}"));
                self.close_overlay();
                self.set_state(State::Idle);
            }
        }
    }

    fn commit_preview(&mut self, mode: Inject) -> Result<(), String> {
        let Some(text) = self.preview.clone() else {
            self.close_overlay();
            self.set_state(State::Idle);
            return Ok(());
        };
        let injected = match mode {
            Inject::Wtype => flatten_for_typing(text.clone(), Inject::Wtype),
            Inject::Clipboard => text.clone(),
        };

        // Hide the preview before typing: the overlay must not cover the
        // target window, and the user needs a moment to release Mod.
        self.close_overlay();
        if mode == Inject::Wtype {
            thread::sleep(Duration::from_millis(120));
        }

        let result = self.type_text(&injected, mode);
        match &result {
            Ok(()) if mode == Inject::Clipboard => notify("Voice input: text copied to clipboard"),
            Ok(()) => {}
            Err(e) => notify(&format!("Voice input: cannot send text: {e}")),
        }
        match result {
            Ok(()) => {
                self.preview = None;
                self.set_state(State::Idle);
                Ok(())
            }
            Err(e) => {
                // Keep the dictated text available for clipboard retrieval.
                self.set_state(State::Preview);
                self.open_preview_overlay(&format!("Send failed — {e}"), &text);
                Err(e)
            }
        }
    }

    fn open_preview_overlay(&mut self, status: &str, text: &str) {
        self.overlay = Overlay::spawn();
        if let Some(overlay) = &self.overlay {
            overlay.update(status, text);
        }
    }

    fn type_text(&self, text: &str, mode: Inject) -> Result<(), String> {
        if let Ok(shell) = env::var("VOICE_INPUT_TYPER_CMD") {
            let mut command = Command::new("sh");
            command.arg("-c").arg(shell);
            return run_with_stdin(&mut command, text);
        }
        match mode {
            Inject::Clipboard => run_with_stdin(&mut Command::new("wl-copy"), text),
            Inject::Wtype => {
                let mut command = Command::new("wtype");
                command.arg("-");
                run_with_stdin(&mut command, text)
            }
        }
    }

    fn close_overlay(&mut self) {
        if let Some(overlay) = self.overlay.take() {
            overlay.close();
        }
    }

    fn set_state(&mut self, state: State) {
        self.state = state;
        self.publish_state();
    }

    fn publish_state(&self) {
        let _ = Command::new("pkill")
            .args(["-RTMIN+9", "waybar"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

const SIGTERM: i32 = 15;

fn terminate_child(child: &mut Child) {
    unsafe {
        kill(child.id() as i32, SIGTERM);
    }

    let deadline = Instant::now() + Duration::from_millis(500);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return,
            Ok(None) => {}
            Err(_) => break,
        }
        if Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    let _ = child.kill();
    let _ = child.wait();
}

fn run_with_stdin(command: &mut Command, text: &str) -> Result<(), String> {
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    let mut child = command.spawn().map_err(|e| e.to_string())?;
    {
        let mut stdin = child.stdin.take().ok_or("no stdin")?;
        stdin
            .write_all(text.as_bytes())
            .map_err(|e| format!("cannot write to typer: {e}"))?;
    }
    let output = child.wait_with_output().map_err(|e| e.to_string())?;
    if output.status.success() {
        Ok(())
    } else {
        let stderr = String::from_utf8_lossy(&output.stderr);
        Err(format!(
            "typer exited with {}: {}",
            output.status,
            stderr.trim()
        ))
    }
}

fn notify(message: &str) {
    let _ = Command::new("notify-send")
        .args([
            "-a",
            "voice-osd",
            "-h",
            "string:x-canonical-private-synchronous:voice-osd",
            message,
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

fn socket_server(listener: UnixListener, events: Sender<Event>) {
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let events = events.clone();
        thread::spawn(move || handle_connection(stream, events));
    }
}

fn handle_connection(stream: UnixStream, events: Sender<Event>) {
    let mut writer = match stream.try_clone() {
        Ok(w) => w,
        Err(_) => return,
    };
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    if reader.read_line(&mut line).is_err() {
        return;
    }
    let Some(verb) = CommandVerb::parse(&line) else {
        let _ = writeln!(writer, "error unknown command");
        return;
    };
    let (reply_tx, reply_rx) = mpsc::channel();
    if events.send(Event::Command(verb, reply_tx)).is_err() {
        let _ = writeln!(writer, "error daemon is shutting down");
        return;
    }
    match reply_rx.recv_timeout(Duration::from_secs(10)) {
        Ok(Ok(state)) => {
            let _ = writeln!(writer, "ok {state}");
        }
        Ok(Err(err)) => {
            let _ = writeln!(writer, "error {err}");
        }
        Err(_) => {
            let _ = writeln!(writer, "error daemon timeout");
        }
    }
}

pub fn transcribe_file(model_dir: PathBuf, file: &str) {
    let models = match load_models(&model_dir) {
        Ok(m) => m,
        Err(e) => {
            eprintln!("voice-input: {e}");
            std::process::exit(1);
        }
    };
    let wav = match crate::wav::read_wav(file) {
        Ok(w) => w,
        Err(e) => {
            eprintln!("voice-input: {e}");
            std::process::exit(1);
        }
    };
    let langs: Vec<String> = env::var("VOICE_INPUT_LANGS")
        .unwrap_or_else(|_| "en,ru".to_string())
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect();
    let lang_refs: Vec<&str> = langs.iter().map(String::as_str).collect();
    let beam = env::var("VOICE_INPUT_BEAM")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(4)
        .clamp(1, 16);

    let started = Instant::now();
    let mut out = String::new();
    let mut transcription = Transcription::new(&models, &wav.samples, &lang_refs, beam);
    for piece in &mut transcription {
        append_words(&piece, &mut out);
    }
    let text = sanitize(&out);
    println!("{text}");
    eprintln!(
        "voice-input: {:.1}s audio, language {}, {:.2}s inference",
        wav.samples.len() as f32 / SAMPLE_RATE as f32,
        transcription.lang(),
        started.elapsed().as_secs_f32()
    );
    eprintln!(
        "voice-input: {} channels at {} Hz",
        wav.channels, wav.sample_rate
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn word(text: &str, join: bool) -> Word {
        Word {
            text: text.to_string(),
            start: 0.0,
            end: 0.0,
            join,
        }
    }

    #[test]
    fn sanitize_removes_controls_and_trailing_newlines() {
        assert_eq!(sanitize("hello\r\n"), "hello");
        assert_eq!(sanitize("a\x07b\x00c\n"), "abc");
        assert_eq!(sanitize("one\ntwo\n\n"), "one\ntwo");
        assert_eq!(sanitize("  \n"), "");
    }

    #[test]
    fn paragraphs_are_preserved_and_spaces_respected() {
        let mut out = String::new();
        append_words(
            &[
                word("Hello,", false),
                word("world.", false),
                word("\n", true),
                word("Привет", true),
            ],
            &mut out,
        );
        assert_eq!(out, "Hello, world.\nПривет");
    }

    #[test]
    fn render_does_not_add_space_before_joined_words() {
        let mut out = String::new();
        append_words(&[word("don", false), word("'t", true)], &mut out);
        assert_eq!(out, "don't");
    }

    #[test]
    fn command_parser_accepts_exact_verbs_only() {
        assert!(matches!(
            CommandVerb::parse("toggle\n"),
            Some(CommandVerb::Toggle)
        ));
        assert!(matches!(
            CommandVerb::parse("cancel"),
            Some(CommandVerb::Cancel)
        ));
        assert!(CommandVerb::parse("toggle now").is_none());
        assert!(CommandVerb::parse("nope").is_none());
    }

    #[test]
    fn pcm_conversion_and_zeroing() {
        let mut bytes = vec![0u8, 1, 0xFF, 0x7F];
        let pcm = pcm_from_bytes(&mut bytes, AudioFormat::S16);
        assert_eq!(pcm.len(), 2);
        assert!(pcm[1] > 0.999);
        assert!(bytes.is_empty());
    }

    #[test]
    fn live_state_renders_commits_and_partials() {
        let mut state = LiveState::default();
        let events = vec![
            AsrEvent::Commit(vec![word("Hello", false)]),
            AsrEvent::Partial {
                open: vec![word("world", false)],
                tail: Vec::new(),
            },
        ];
        assert_eq!(state.apply(events).as_deref(), Some("Hello world"));
        assert_eq!(state.apply(Vec::new()), None);
        let events = vec![AsrEvent::Partial {
            open: vec![word("there", false)],
            tail: Vec::new(),
        }];
        assert_eq!(state.apply(events).as_deref(), Some("Hello there"));
    }

    #[test]
    fn typing_flattens_paragraph_breaks() {
        assert_eq!(
            flatten_for_typing("one\ntwo\n\nthree".to_string(), Inject::Wtype),
            "one two three"
        );
        assert_eq!(
            flatten_for_typing("one\ntwo".to_string(), Inject::Clipboard),
            "one\ntwo"
        );
    }

    #[test]
    fn wav_header_is_stripped() {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(b"RIFF");
        bytes.extend_from_slice(&36u32.to_le_bytes());
        bytes.extend_from_slice(b"WAVE");
        bytes.extend_from_slice(b"data");
        bytes.extend_from_slice(&4u32.to_le_bytes());
        bytes.extend_from_slice(&[0u8, 0, 0xFF, 0x7F]);
        let pcm = pcm_from_bytes(&mut bytes, AudioFormat::S16);
        assert_eq!(pcm.len(), 2);
        assert!(pcm[1] > 0.999);
    }

    #[test]
    fn au_header_and_big_endian_samples_are_decoded() {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(b".snd");
        bytes.extend_from_slice(&24u32.to_be_bytes()); // data offset
        bytes.extend_from_slice(&4u32.to_be_bytes()); // data size
        bytes.extend_from_slice(&3u32.to_be_bytes()); // 16-bit linear
        bytes.extend_from_slice(&16_000u32.to_be_bytes());
        bytes.extend_from_slice(&1u32.to_be_bytes());
        bytes.extend_from_slice(&[0x7F, 0xFF, 0x80, 0x00]);
        let pcm = pcm_from_bytes(&mut bytes, AudioFormat::S16);
        assert_eq!(pcm.len(), 2);
        assert!(pcm[0] > 0.999);
        assert!(pcm[1] < -0.999);
    }
}
