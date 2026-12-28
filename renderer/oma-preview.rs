//! Render native Omadesign documents for file manager thumbnails and previews.

#[path = "oma_preview/cache.rs"]
mod cache;

use image::{DynamicImage, ImageFormat, RgbaImage, imageops::FilterType};
use omadesign::{compositor, document::Document, project};
use serde_json::json;
use std::collections::hash_map::RandomState;
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions, TryLockError};
use std::hash::BuildHasher;
use std::io::{self, BufWriter, Cursor, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

const MIN_EDGE: u32 = 16;
const MAX_EDGE: u32 = 2048;
const DEFAULT_THUMBNAIL_EDGE: u32 = 256;
const DEFAULT_PREVIEW_EDGE: u32 = 1280;
const MAX_CANVAS_SIDE: f32 = 32768.0;
const MIN_FPS: f32 = 1.0;
const MAX_FPS: f32 = 30.0;
const DEFAULT_FPS: f32 = 30.0;
const MAX_MOTION_DURATION_SECS: f32 = 600.0;
const CHECKER_DARK: u32 = 112;
const CHECKER_LIGHT: u32 = 168;

static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CachedMode {
    Thumbnail,
    Preview,
}

impl CachedMode {
    fn as_str(self) -> &'static str {
        match self {
            CachedMode::Thumbnail => "thumbnail-cached",
            CachedMode::Preview => "preview",
        }
    }

    fn tag(self) -> &'static str {
        match self {
            CachedMode::Thumbnail => "thumb",
            CachedMode::Preview => "preview",
        }
    }

    fn lock_name(self) -> &'static str {
        match self {
            CachedMode::Thumbnail => "thumbnail.lock",
            CachedMode::Preview => "preview.lock",
        }
    }

    fn default_edge(self) -> u32 {
        match self {
            CachedMode::Thumbnail => DEFAULT_THUMBNAIL_EDGE,
            CachedMode::Preview => DEFAULT_PREVIEW_EDGE,
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum CliCommand {
    Help,
    Version,
    Thumbnail {
        input: PathBuf,
        output: PathBuf,
        edge: u32,
    },
    Cached {
        mode: CachedMode,
        input: PathBuf,
        edge: u32,
    },
}

struct TempFile {
    path: PathBuf,
    persisted: bool,
}

impl TempFile {
    fn create_new(dir: &Path, prefix: &str, ext: &str) -> io::Result<(Self, File)> {
        let pid = std::process::id();
        for _ in 0..64 {
            let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
            let nonce = RandomState::new().hash_one((pid, seq));
            let path = dir.join(format!("{prefix}.{pid}.{seq}.{nonce:016x}.{ext}"));
            match OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
            {
                Ok(file) => {
                    return Ok((
                        Self {
                            path,
                            persisted: false,
                        },
                        file,
                    ));
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "could not allocate unique temporary file",
        ))
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn persist(&mut self) {
        self.persisted = true;
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        if !self.persisted {
            let _ = fs::remove_file(&self.path);
        }
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("oma-preview: {error}");
        println!("{}", json!({"error": error}));
        std::process::exit(1);
    }
}

fn usage() -> &'static str {
    "Usage:\n  oma-preview thumbnail --input FILE --output PNG [--size 256]\n  oma-preview thumbnail-cached --input FILE [--size 256]\n  oma-preview preview --input FILE [--size 1280]\n  oma-preview --version | -V\n  oma-preview --help | -h"
}

fn parse_args<I>(args: I) -> Result<CliCommand, String>
where
    I: IntoIterator<Item = OsString>,
{
    let mut iter = args.into_iter();
    let Some(first) = iter.next() else {
        return Err(
            "Use thumbnail --input FILE --output PNG --size 256, thumbnail-cached --input FILE, or preview --input FILE"
                .into(),
        );
    };
    let mode_str = first
        .to_str()
        .ok_or("Unknown mode. Run oma-preview --help for usage.")?;
    match mode_str {
        "--help" | "-h" => {
            if let Some(extra) = iter.next() {
                return Err(format!(
                    "Unknown option '{}'. Run oma-preview --help for usage.",
                    extra.to_string_lossy()
                ));
            }
            return Ok(CliCommand::Help);
        }
        "--version" | "-V" => {
            if let Some(extra) = iter.next() {
                return Err(format!(
                    "Unknown option '{}'. Run oma-preview --help for usage.",
                    extra.to_string_lossy()
                ));
            }
            return Ok(CliCommand::Version);
        }
        "thumbnail" | "thumbnail-cached" | "preview" => {}
        other => {
            return Err(format!(
                "Unknown option '{other}'. Run oma-preview --help for usage."
            ));
        }
    }

    let mut input: Option<PathBuf> = None;
    let mut output: Option<PathBuf> = None;
    let mut size: Option<u32> = None;

    while let Some(flag_os) = iter.next() {
        let flag = flag_os
            .to_str()
            .ok_or("Unknown option. Run oma-preview --help for usage.")?;
        match flag {
            "--input" => {
                if input.is_some() {
                    return Err("Duplicate --input option".into());
                }
                let val = iter.next().ok_or("Missing value for --input")?;
                if val.is_empty() {
                    return Err("Missing value for --input".into());
                }
                input = Some(PathBuf::from(val));
            }
            "--output" if mode_str == "thumbnail" => {
                if output.is_some() {
                    return Err("Duplicate --output option".into());
                }
                let val = iter.next().ok_or("Missing value for --output")?;
                if val.is_empty() {
                    return Err("Missing value for --output".into());
                }
                output = Some(PathBuf::from(val));
            }
            "--size" => {
                if size.is_some() {
                    return Err("Duplicate --size option".into());
                }
                let val = iter.next().ok_or("Missing value for --size")?;
                let parsed = val
                    .to_str()
                    .and_then(|s| s.parse::<u32>().ok())
                    .ok_or("Size must be an integer between 16 and 2048 pixels")?;
                size = Some(parsed);
            }
            other => {
                return Err(format!(
                    "Unknown option '{other}'. Run oma-preview --help for usage."
                ));
            }
        }
    }

    let input = input.ok_or("Missing --input")?;
    let edge = match mode_str {
        "thumbnail" => size.unwrap_or(DEFAULT_THUMBNAIL_EDGE),
        "thumbnail-cached" => size.unwrap_or(CachedMode::Thumbnail.default_edge()),
        "preview" => size.unwrap_or(CachedMode::Preview.default_edge()),
        _ => unreachable!(),
    };
    if !(MIN_EDGE..=MAX_EDGE).contains(&edge) {
        return Err("Size must be an integer between 16 and 2048 pixels".into());
    }

    match mode_str {
        "thumbnail" => Ok(CliCommand::Thumbnail {
            input,
            output: output.ok_or("Missing --output")?,
            edge,
        }),
        "thumbnail-cached" => Ok(CliCommand::Cached {
            mode: CachedMode::Thumbnail,
            input,
            edge,
        }),
        "preview" => Ok(CliCommand::Cached {
            mode: CachedMode::Preview,
            input,
            edge,
        }),
        _ => unreachable!(),
    }
}

fn run() -> Result<(), String> {
    let command = parse_args(std::env::args_os().skip(1))?;
    match command {
        CliCommand::Help => {
            println!("{}", usage());
            Ok(())
        }
        CliCommand::Version => {
            println!(
                "oma-preview {} (Omadesign {})",
                cache::RENDERER_VERSION,
                cache::OMADESIGN_VERSION
            );
            Ok(())
        }
        CliCommand::Thumbnail {
            input,
            output,
            edge,
        } => run_thumbnail(&input, &output, edge),
        CliCommand::Cached { mode, input, edge } => run_cached(mode, &input, edge),
    }
}

fn canonicalize_input(input: &Path) -> Result<(PathBuf, (u64, u64)), String> {
    let canonical = fs::canonicalize(input)
        .map_err(|e| format!("Could not read document {}: {e}", input.display()))?;
    let meta = fs::metadata(&canonical)
        .map_err(|e| format!("Could not inspect document {}: {e}", canonical.display()))?;
    if !meta.is_file() || meta.len() > cache::MAX_DOC_BYTES {
        return Err("Choose a regular .oma file up to 128 MiB".into());
    }
    Ok((canonical, (meta.dev(), meta.ino())))
}

/// Verify `output` cannot overwrite or alias `canonical_input` (via path, symlink,
/// or hard link) and is not a non-regular file. Returns `Ok(true)` if `output`
/// currently exists as a regular non-symlink file, or `Ok(false)` if absent.
fn ensure_distinct_output(
    canonical_input: &Path,
    input_id: (u64, u64),
    output: &Path,
) -> Result<bool, String> {
    if output.as_os_str().as_encoded_bytes().ends_with(b"/") {
        return Err("The output path must be a regular file".into());
    }
    let file_name = output
        .file_name()
        .ok_or("The output path must include a file name")?;
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    if let Ok(canon_parent) = fs::canonicalize(parent)
        && canon_parent.join(file_name) == canonical_input
    {
        return Err("The output must differ from the original document".into());
    }
    match fs::symlink_metadata(output) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err("The output path must not be a symbolic link".into());
            }
            if !meta.file_type().is_file() {
                return Err("The output path must be a regular file".into());
            }
            if (meta.dev(), meta.ino()) == input_id {
                return Err("The output must differ from the original document".into());
            }
            Ok(true)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(format!(
            "Could not inspect output {}: {e}",
            output.display()
        )),
    }
}

fn should_fallback_in_place(err: &io::Error) -> bool {
    matches!(
        err.kind(),
        io::ErrorKind::PermissionDenied | io::ErrorKind::ReadOnlyFilesystem
    ) || matches!(err.raw_os_error(), Some(16 | 18)) // EBUSY | EXDEV
}

fn write_thumbnail_output(
    canonical_input: &Path,
    input_id: (u64, u64),
    output: &Path,
    bytes: &[u8],
) -> Result<(), String> {
    let existed_regular = ensure_distinct_output(canonical_input, input_id, output)?;
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));

    let atomic_attempt: io::Result<()> = (|| {
        let (mut temp, mut file) = TempFile::create_new(parent, ".oma-thumb", "part")?;
        file.write_all(bytes)?;
        file.flush()?;
        drop(file);
        ensure_distinct_output(canonical_input, input_id, output)
            .map_err(|msg| io::Error::new(io::ErrorKind::InvalidInput, msg))?;
        fs::rename(temp.path(), output)?;
        temp.persist();
        Ok(())
    })();

    match atomic_attempt {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::InvalidInput => Err(e.to_string()),
        Err(e) if existed_regular && should_fallback_in_place(&e) => {
            write_in_place_verified(canonical_input, input_id, output, bytes)
        }
        Err(e) => Err(format!(
            "Could not write thumbnail {}: {e}",
            output.display()
        )),
    }
}

fn write_in_place_verified(
    canonical_input: &Path,
    input_id: (u64, u64),
    output: &Path,
    bytes: &[u8],
) -> Result<(), String> {
    let _ = ensure_distinct_output(canonical_input, input_id, output)?;
    let pre = fs::symlink_metadata(output)
        .map_err(|e| format!("Could not inspect output {}: {e}", output.display()))?;
    if pre.file_type().is_symlink() || !pre.file_type().is_file() {
        return Err("The output path must be a regular file".into());
    }
    let pre_id = (pre.dev(), pre.ino());
    if pre_id == input_id {
        return Err("The output must differ from the original document".into());
    }
    let mut file = OpenOptions::new()
        .write(true)
        .open(output)
        .map_err(|e| format!("Could not open output {}: {e}", output.display()))?;
    let post = file
        .metadata()
        .map_err(|e| format!("Could not verify output {}: {e}", output.display()))?;
    let post_id = (post.dev(), post.ino());
    if !post.is_file() || post_id != pre_id || post_id == input_id {
        return Err("The output changed while writing the thumbnail".into());
    }
    file.set_len(0)
        .and_then(|()| file.write_all(bytes))
        .and_then(|()| file.flush())
        .map_err(|e| format!("Could not write thumbnail {}: {e}", output.display()))
}

fn run_thumbnail(input: &Path, output: &Path, edge: u32) -> Result<(), String> {
    let (canonical_input, input_id) = canonicalize_input(input)?;
    let _ = ensure_distinct_output(&canonical_input, input_id, output)?;
    cache::validate_document(&canonical_input)?;
    let doc = load(&canonical_input)?;
    let bytes = still(&doc, edge, poster_time(&doc))?;
    write_thumbnail_output(&canonical_input, input_id, output, &bytes)
}

fn open_lock_file(path: &Path) -> Result<File, String> {
    let pre_id = match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(format!("Refusing unsafe lock path {}", path.display()));
            }
            Some((meta.dev(), meta.ino()))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(format!("Could not inspect lock {}: {e}", path.display())),
    };
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("Could not open lock {}: {e}", path.display()))?;
    let meta = file
        .metadata()
        .map_err(|e| format!("Could not inspect lock {}: {e}", path.display()))?;
    let post = fs::symlink_metadata(path)
        .map_err(|e| format!("Could not verify lock {}: {e}", path.display()))?;
    if !meta.is_file()
        || post.file_type().is_symlink()
        || !post.file_type().is_file()
        || (meta.dev(), meta.ino()) != (post.dev(), post.ino())
        || pre_id.is_some_and(|id| id != (meta.dev(), meta.ino()))
    {
        return Err(format!("Refusing unsafe lock path {}", path.display()));
    }
    Ok(file)
}

fn run_cached(mode: CachedMode, input: &Path, edge: u32) -> Result<(), String> {
    let (canonical_input, _) = canonicalize_input(input)?;
    let root = cache::root()?;
    let mut key = cache::key(&canonical_input, mode.as_str(), edge)?;
    let mut manifest = root.join(format!("{key}.json"));
    if let Some(answer) = cache::answer(&root, &key, &manifest) {
        println!("{answer}");
        return Ok(());
    }

    let gate = open_lock_file(&root.join(mode.lock_name()))?;
    match gate.try_lock() {
        Ok(()) => {}
        Err(TryLockError::WouldBlock) => {
            gate.lock()
                .map_err(|e| format!("Could not acquire render lock: {e}"))?;
            // Another process held the lock; re-check key and cache hit.
            key = cache::key(&canonical_input, mode.as_str(), edge)?;
            manifest = root.join(format!("{key}.json"));
            if let Some(answer) = cache::answer(&root, &key, &manifest) {
                println!("{answer}");
                return Ok(());
            }
        }
        Err(TryLockError::Error(e)) => {
            return Err(format!("Could not acquire render lock: {e}"));
        }
    }

    cache::sweep_stale_parts(&root, mode.tag());

    let doc = load(&canonical_input)?;
    let motion = mode == CachedMode::Preview && !doc.motion.is_empty() && doc.motion.duration > 0.0;
    let output = root.join(format!("{key}.{}", if motion { "mp4" } else { "png" }));
    let output_str = output
        .to_str()
        .ok_or("The cache path contains invalid UTF-8")?
        .to_owned();

    let (mut media_tmp, media_file) =
        TempFile::create_new(&root, &format!("{key}.{}", mode.tag()), "part")
            .map_err(|e| format!("Could not create temporary preview file: {e}"))?;

    if motion {
        drop(media_file);
        movie(&doc, edge, media_tmp.path())?;
    } else {
        let bytes = still(&doc, edge, poster_time(&doc))?;
        let mut writer = BufWriter::new(media_file);
        writer
            .write_all(&bytes)
            .and_then(|()| writer.flush())
            .map_err(|e| format!("Could not write temporary preview: {e}"))?;
    }

    let width = doc.width;
    let height = doc.height;
    let duration = if motion { doc.motion.duration } else { 0.0 };
    let looped = doc.motion.looped;
    let fps = normalized_fps(doc.motion.fps);
    drop(doc);

    if cache::key(&canonical_input, mode.as_str(), edge)? != key {
        return Err("The document changed while it was rendering. Open the preview again.".into());
    }
    let rendered_len = fs::metadata(media_tmp.path())
        .map_err(|e| format!("Could not inspect rendered preview: {e}"))?
        .len();
    if rendered_len > cache::MAX_CACHE_BYTES {
        return Err("This preview exceeds the 512 MiB cache limit".into());
    }

    let answer = json!({
        "file": output_str,
        "kind": if motion { "motion" } else { "static" },
        "width": width,
        "height": height,
        "duration": duration,
        "looped": looped,
        "fps": fps,
    })
    .to_string();

    let cache_gate = open_lock_file(&root.join("cache.lock"))?;
    cache_gate
        .lock()
        .map_err(|e| format!("Could not acquire cache lock: {e}"))?;

    fs::rename(media_tmp.path(), &output)
        .map_err(|e| format!("Could not store rendered preview: {e}"))?;
    media_tmp.persist();

    let (mut manifest_tmp, mut manifest_file) =
        TempFile::create_new(&root, &format!("{key}.{}", mode.tag()), "json.part")
            .map_err(|e| format!("Could not create temporary manifest: {e}"))?;
    manifest_file
        .write_all(answer.as_bytes())
        .and_then(|()| manifest_file.flush())
        .map_err(|e| format!("Could not write preview manifest: {e}"))?;
    drop(manifest_file);
    fs::rename(manifest_tmp.path(), &manifest)
        .map_err(|e| format!("Could not commit preview manifest: {e}"))?;
    manifest_tmp.persist();

    cache::trim(&root, &output);
    drop(cache_gate);

    println!("{answer}");
    Ok(())
}

/// Load a validated canonical native document without changing it.
fn load(canonical_path: &Path) -> Result<Document, String> {
    let metadata = fs::metadata(canonical_path).map_err(|e| {
        format!(
            "Could not inspect document {}: {e}",
            canonical_path.display()
        )
    })?;
    if !metadata.is_file() || metadata.len() > cache::MAX_DOC_BYTES {
        return Err("Choose a regular .oma file up to 128 MiB".into());
    }
    let doc = project::load_from(canonical_path)?;
    if !doc.width.is_finite()
        || !doc.height.is_finite()
        || doc.width <= 0.0
        || doc.height <= 0.0
        || doc.width > MAX_CANVAS_SIDE
        || doc.height > MAX_CANVAS_SIDE
    {
        return Err("The document dimensions are outside the preview limit".into());
    }
    Ok(doc)
}

fn normalized_fps(fps: f32) -> f32 {
    if fps.is_finite() {
        fps.clamp(MIN_FPS, MAX_FPS)
    } else {
        DEFAULT_FPS
    }
}

fn validate_motion_duration(duration: f32) -> Result<f32, String> {
    if !duration.is_finite() || duration <= 0.0 || duration > MAX_MOTION_DURATION_SECS {
        return Err("Motion previews support timelines up to ten minutes".into());
    }
    Ok(duration)
}

fn frame_count(duration: f32, fps: f32) -> u32 {
    (f64::from(duration) * f64::from(fps)).round().max(1.0) as u32
}

fn poster_time_for(has_motion: bool, duration: f32) -> f32 {
    if !has_motion || !duration.is_finite() {
        0.0
    } else {
        duration.clamp(0.0, MAX_MOTION_DURATION_SECS) / 3.0
    }
}

fn poster_time(doc: &Document) -> f32 {
    poster_time_for(!doc.motion.is_empty(), doc.motion.duration)
}

fn render_scale(doc: &Document, edge: u32) -> f32 {
    (edge as f32 / doc.width.max(doc.height)).min(1.0)
}

/// Render one fitted frame with the native compositor without PNG round-trips.
fn frame(doc: &Document, edge: u32, time: f32) -> Result<RgbaImage, String> {
    let scale = render_scale(doc, edge);
    let pixmap = compositor::render_export_at(doc, scale, time, doc.transparent)?;
    let w = pixmap.width();
    let h = pixmap.height();
    if w == 0 || h == 0 {
        return Err("Rendered frame has invalid zero dimensions".into());
    }
    let raw_len = (w as usize)
        .checked_mul(h as usize)
        .and_then(|px| px.checked_mul(4))
        .ok_or("Rendered frame dimensions overflow memory bounds")?;
    let mut raw = Vec::with_capacity(raw_len);
    for px in pixmap.pixels() {
        let color = px.demultiply();
        raw.push(color.red());
        raw.push(color.green());
        raw.push(color.blue());
        raw.push(color.alpha());
    }
    let image = RgbaImage::from_raw(w, h, raw).ok_or("Could not assemble rendered frame pixels")?;
    if w.max(h) > edge {
        Ok(DynamicImage::ImageRgba8(image)
            .resize(edge, edge, FilterType::Lanczos3)
            .into_rgba8())
    } else {
        Ok(image)
    }
}

fn still(doc: &Document, edge: u32, time: f32) -> Result<Vec<u8>, String> {
    let scale = render_scale(doc, edge);
    let pixmap = compositor::render_export_at(doc, scale, time, doc.transparent)?;
    if pixmap.width().max(pixmap.height()) <= edge {
        return pixmap
            .encode_png()
            .map_err(|e| format!("Could not encode preview PNG: {e}"));
    }
    let w = pixmap.width();
    let h = pixmap.height();
    if w == 0 || h == 0 {
        return Err("Rendered frame has invalid zero dimensions".into());
    }
    let raw_len = (w as usize)
        .checked_mul(h as usize)
        .and_then(|px| px.checked_mul(4))
        .ok_or("Rendered frame dimensions overflow memory bounds")?;
    let mut raw = Vec::with_capacity(raw_len);
    for px in pixmap.pixels() {
        let color = px.demultiply();
        raw.push(color.red());
        raw.push(color.green());
        raw.push(color.blue());
        raw.push(color.alpha());
    }
    let image = RgbaImage::from_raw(w, h, raw).ok_or("Could not assemble rendered frame pixels")?;
    let resized = DynamicImage::ImageRgba8(image).resize(edge, edge, FilterType::Lanczos3);
    let mut output = Cursor::new(Vec::new());
    resized
        .write_to(&mut output, ImageFormat::Png)
        .map_err(|e| format!("Could not encode preview PNG: {e}"))?;
    Ok(output.into_inner())
}

fn composite_checkerboard_rgb24(pixels: &RgbaImage, rgb: &mut [u8]) {
    let mut out_idx = 0usize;
    for (x, y, pixel) in pixels.enumerate_pixels() {
        let alpha = u32::from(pixel[3]);
        if alpha == 255 {
            rgb[out_idx] = pixel[0];
            rgb[out_idx + 1] = pixel[1];
            rgb[out_idx + 2] = pixel[2];
        } else {
            let bg = if (x / 12 + y / 12) % 2 == 0 {
                CHECKER_DARK
            } else {
                CHECKER_LIGHT
            };
            let inv = 255 - alpha;
            rgb[out_idx] = ((u32::from(pixel[0]) * alpha + bg * inv + 127) / 255) as u8;
            rgb[out_idx + 1] = ((u32::from(pixel[1]) * alpha + bg * inv + 127) / 255) as u8;
            rgb[out_idx + 2] = ((u32::from(pixel[2]) * alpha + bg * inv + 127) / 255) as u8;
        }
        out_idx += 3;
    }
}

/// Stream the entire motion timeline into a silent H.264 preview.
fn movie(doc: &Document, edge: u32, output: &Path) -> Result<(), String> {
    let duration = validate_motion_duration(doc.motion.duration)?;
    let fps = normalized_fps(doc.motion.fps);
    let count = frame_count(duration, fps);

    let first = frame(doc, edge, 0.0)?;
    let w = first.width();
    let h = first.height();
    if w == 0 || h == 0 {
        return Err("Motion frame has invalid zero dimensions".into());
    }
    let rgb_len = (w as usize)
        .checked_mul(h as usize)
        .and_then(|px| px.checked_mul(3))
        .ok_or("Motion frame dimensions overflow memory bounds")?;
    let video_size = format!("{w}x{h}");
    let fps_str = fps.to_string();

    let mut child = Command::new("ffmpeg")
        .args([
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-threads",
            "2",
            "-f",
            "rawvideo",
            "-pixel_format",
            "rgb24",
            "-video_size",
            &video_size,
            "-framerate",
            &fps_str,
            "-i",
            "pipe:0",
            "-an",
            "-filter_threads",
            "2",
            "-vf",
            "pad=ceil(iw/2)*2:ceil(ih/2)*2",
            "-c:v",
            "libx264",
            "-threads",
            "2",
            "-preset",
            "ultrafast",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-f",
            "mp4",
        ])
        .arg(output)
        .env("MALLOC_ARENA_MAX", "2")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|e| {
            if e.kind() == io::ErrorKind::NotFound {
                "Install ffmpeg for motion previews".to_owned()
            } else {
                format!("Could not start ffmpeg for motion previews: {e}")
            }
        })?;

    let pipe = child.stdin.take().ok_or("The video encoder has no input")?;
    let mut writer = BufWriter::with_capacity(256 * 1024, pipe);
    let mut rgb = vec![0u8; rgb_len];

    let render = (|| -> Result<(), String> {
        let mut first_opt = Some(first);
        for index in 0..count {
            let pixels = if let Some(img) = first_opt.take() {
                img
            } else {
                frame(doc, edge, index as f32 / fps)?
            };
            if pixels.width() != w || pixels.height() != h {
                return Err("Motion frame dimensions changed during rendering".into());
            }
            composite_checkerboard_rgb24(&pixels, &mut rgb);
            writer
                .write_all(&rgb)
                .map_err(|e| format!("Could not send video frame to ffmpeg: {e}"))?;
            if index > 0
                && index % 30 == 0
                && fs::metadata(output).is_ok_and(|m| m.len() > cache::MAX_CACHE_BYTES)
            {
                return Err("This preview exceeds the 512 MiB cache limit".into());
            }
        }
        writer
            .flush()
            .map_err(|e| format!("Could not finalize video stream: {e}"))
    })();

    drop(writer);
    if render.is_err() {
        let _ = child.kill();
    }
    let status = child
        .wait()
        .map_err(|e| format!("Could not wait for ffmpeg: {e}"))?;
    render?;
    if !status.success() {
        return Err("The video encoder could not finish the preview".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    struct TestDir(PathBuf);
    impl TestDir {
        fn new(tag: &str) -> Self {
            let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "flea-oma-preview-test-{tag}-{}-{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Self(fs::canonicalize(&dir).unwrap())
        }
    }
    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn os_args(items: &[&str]) -> Vec<OsString> {
        items.iter().map(OsString::from).collect()
    }

    #[test]
    fn fps_and_duration_normalization_and_rounding() {
        for bad in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
            let fps = normalized_fps(bad);
            assert_eq!(fps, 30.0);
            let encoded = json!({"fps": fps});
            assert!(encoded["fps"].is_f64());
        }
        assert_eq!(normalized_fps(-5.0), 1.0);
        assert_eq!(normalized_fps(0.0), 1.0);
        assert_eq!(normalized_fps(0.5), 1.0);
        assert_eq!(normalized_fps(24.0), 24.0);
        assert_eq!(normalized_fps(60.0), 30.0);

        assert!(validate_motion_duration(f32::NAN).is_err());
        assert!(validate_motion_duration(f32::INFINITY).is_err());
        assert!(validate_motion_duration(f32::NEG_INFINITY).is_err());
        assert!(validate_motion_duration(0.0).is_err());
        assert!(validate_motion_duration(-1.0).is_err());
        assert_eq!(validate_motion_duration(600.0).unwrap(), 600.0);
        assert!(validate_motion_duration(600.01).is_err());

        // Exact f64 round prevents f32(1.2) * f32(25.0) = 30.0000019 ceil overshoot.
        assert_eq!(frame_count(1.2, 25.0), 30);
        assert_eq!(frame_count(0.6, 25.0), 15);
        assert_eq!(frame_count(0.001, 1.0), 1);

        assert_eq!(poster_time_for(false, 9.0), 0.0);
        assert_eq!(poster_time_for(true, f32::INFINITY), 0.0);
        assert_eq!(poster_time_for(true, 1e38), MAX_MOTION_DURATION_SECS / 3.0);
        assert_eq!(poster_time_for(true, 9.0), 3.0);
    }

    #[test]
    fn sequential_cli_parser_handles_flag_names_as_paths_and_rejects_bad_flags() {
        assert_eq!(parse_args(os_args(&["--help"])).unwrap(), CliCommand::Help);
        assert_eq!(parse_args(os_args(&["-h"])).unwrap(), CliCommand::Help);
        assert_eq!(parse_args(os_args(&["-V"])).unwrap(), CliCommand::Version);
        assert_eq!(
            parse_args(os_args(&["--version"])).unwrap(),
            CliCommand::Version
        );

        // Filename literally named "--size" must be accepted as --input value!
        let cmd = parse_args(os_args(&[
            "thumbnail",
            "--input",
            "--size",
            "--output",
            "-out.png",
            "--size",
            "512",
        ]))
        .unwrap();
        assert_eq!(
            cmd,
            CliCommand::Thumbnail {
                input: PathBuf::from("--size"),
                output: PathBuf::from("-out.png"),
                edge: 512,
            }
        );

        assert!(parse_args(os_args(&["preview", "--input", "a.oma", "--size"])).is_err());
        assert!(parse_args(os_args(&["preview", "--input", "a.oma", "--sizes", "512"])).is_err());
        assert!(parse_args(os_args(&["preview", "--input", "a.oma", "--size", "8"])).is_err());
        assert!(parse_args(os_args(&["preview", "--input", "a.oma", "--size", "4096"])).is_err());
        assert!(parse_args(os_args(&["preview", "--input", "a.oma", "--size", "abc"])).is_err());
        assert!(parse_args(os_args(&["thumbnail", "--input", "a.oma"])).is_err());
        assert!(
            parse_args(os_args(&[
                "preview", "--input", "a.oma", "--output", "x.png"
            ]))
            .is_err()
        );
    }

    #[test]
    fn thumbnail_output_protects_source_hardlinks_symlinks_and_supports_in_place_fallback() {
        let dir = TestDir::new("thumb-out");
        let input = dir.0.join("source.oma");
        let original = b"{\"version\":5,\"doc\":{}}";
        fs::write(&input, original).unwrap();
        let (canon_in, in_id) = canonicalize_input(&input).unwrap();

        // Same path refused.
        assert!(write_thumbnail_output(&canon_in, in_id, &input, b"png").is_err());
        assert_eq!(fs::read(&input).unwrap(), original);

        // Hard link to source refused (Codex P2 #1).
        let hard = dir.0.join("hardlink.png");
        fs::hard_link(&input, &hard).unwrap();
        assert!(write_thumbnail_output(&canon_in, in_id, &hard, b"png").is_err());
        assert_eq!(fs::read(&input).unwrap(), original);

        // Symlink to source refused.
        let sym = dir.0.join("symlink.png");
        symlink(&input, &sym).unwrap();
        assert!(write_thumbnail_output(&canon_in, in_id, &sym, b"png").is_err());
        assert_eq!(fs::read(&input).unwrap(), original);

        // Directory output and trailing-slash output refused.
        let subdir = dir.0.join("subdir");
        fs::create_dir(&subdir).unwrap();
        assert!(write_thumbnail_output(&canon_in, in_id, &subdir, b"png").is_err());
        let trailing = PathBuf::from(format!("{}/", dir.0.join("trailing.png").display()));
        assert!(write_thumbnail_output(&canon_in, in_id, &trailing, b"png").is_err());

        // Lock-file helper enforces 0o600 regular file and refuses symlinks and directories.
        let lock_path = dir.0.join("preview.lock");
        let lock_file = open_lock_file(&lock_path).unwrap();
        assert_eq!(lock_file.metadata().unwrap().mode() & 0o777, 0o600);
        drop(lock_file);
        assert!(open_lock_file(&lock_path).is_ok());
        let sym_lock = dir.0.join("sym.lock");
        symlink(&lock_path, &sym_lock).unwrap();
        assert!(open_lock_file(&sym_lock).is_err());
        assert!(open_lock_file(&subdir).is_err());

        // Atomic write for new file + atomic overwrite for existing file.
        let out = dir.0.join("out.png");
        write_thumbnail_output(&canon_in, in_id, &out, b"png-v1").unwrap();
        assert_eq!(fs::read(&out).unwrap(), b"png-v1");
        write_thumbnail_output(&canon_in, in_id, &out, b"png-v2").unwrap();
        assert_eq!(fs::read(&out).unwrap(), b"png-v2");

        // Direct fd-verified in-place fallback succeeds on distinct regular file and preserves source.
        write_in_place_verified(&canon_in, in_id, &out, b"png-v3").unwrap();
        assert_eq!(fs::read(&out).unwrap(), b"png-v3");
        assert!(write_in_place_verified(&canon_in, in_id, &hard, b"bad").is_err());
        assert_eq!(fs::read(&input).unwrap(), original);

        // Verify no leftover .part files remain in dir.
        let parts: Vec<_> = fs::read_dir(&dir.0)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|e| e.path().extension().and_then(|s| s.to_str()) == Some("part"))
            .collect();
        assert!(parts.is_empty());
    }
}
