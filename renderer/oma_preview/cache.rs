//! Content-addressed preview storage, document validation, and font dependency hashing.

use serde::de::{self, DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeSet, HashMap};
use std::ffi::OsString;
use std::fmt;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, BufReader, Read};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, SystemTime};

pub const RENDERER_VERSION: &str = "0.2.0";
pub const OMADESIGN_VERSION: &str = match option_env!("CARGO_PKG_VERSION") {
    Some(v) => v,
    None => "0.6.3",
};
pub const MAX_DOC_BYTES: u64 = 128 * 1024 * 1024;
pub const MAX_CACHE_BYTES: u64 = 512 * 1024 * 1024;
pub const MAX_ARCHIVED_FONT_BYTES: u64 = 16 * 1024 * 1024;
pub const MAX_ARCHIVED_TOTAL_BYTES: u64 = 64 * 1024 * 1024;
pub const MAX_ARCHIVED_FONTS: usize = 256;
pub const MAX_ARCHIVED_ENTRIES: usize = 512;
pub const MAX_FONT_DEPTH: u32 = 8;
pub const MAX_SYSTEM_FONT_BYTES: u64 = 64 * 1024 * 1024;
pub const MAX_SYSTEM_TOTAL_BYTES: u64 = 256 * 1024 * 1024;

const MAX_MANIFEST_BYTES: u64 = 64 * 1024;
const MAX_UNIQUE_FONTS: usize = 4096;
const MAX_MANIFEST_CANVAS_SIDE: f64 = 32768.0;
const MAX_MANIFEST_DURATION_SECS: f64 = 600.0;
const LRU_TOUCH_INTERVAL_SECS: u64 = 60;
const TRIM_GRACE_SECS: u64 = 5;
const STREAM_BUF_BYTES: usize = 64 * 1024;

const PREFERRED_FALLBACK_FONTS: &[&str] = &[
    "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/dejavu/DejaVuSans.ttf",
];

#[derive(Clone, Copy)]
struct Limits {
    max_doc_bytes: u64,
    max_archived_font_bytes: u64,
    max_archived_total_bytes: u64,
    max_archived_fonts: usize,
    max_archived_entries: usize,
    max_font_depth: u32,
    max_system_font_bytes: u64,
    max_system_total_bytes: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_doc_bytes: MAX_DOC_BYTES,
            max_archived_font_bytes: MAX_ARCHIVED_FONT_BYTES,
            max_archived_total_bytes: MAX_ARCHIVED_TOTAL_BYTES,
            max_archived_fonts: MAX_ARCHIVED_FONTS,
            max_archived_entries: MAX_ARCHIVED_ENTRIES,
            max_font_depth: MAX_FONT_DEPTH,
            max_system_font_bytes: MAX_SYSTEM_FONT_BYTES,
            max_system_total_bytes: MAX_SYSTEM_TOTAL_BYTES,
        }
    }
}

pub fn current_uid() -> Result<u32, String> {
    fs::metadata("/proc/self")
        .map(|meta| meta.uid())
        .map_err(|e| format!("Could not determine current user ID: {e}"))
}

/// Create and verify the private preview cache directory.
pub fn root() -> Result<PathBuf, String> {
    root_from(
        std::env::var_os("XDG_CACHE_HOME"),
        std::env::var_os("HOME"),
        current_uid()?,
    )
}

fn root_from(
    xdg_cache: Option<OsString>,
    home: Option<OsString>,
    uid: u32,
) -> Result<PathBuf, String> {
    let base = valid_abs_dir(xdg_cache)
        .or_else(|| valid_abs_dir(home).map(|h| h.join(".cache")))
        .ok_or("No valid user cache directory is available")?;
    let root = base.join("flea-omadesign");
    match fs::symlink_metadata(&root) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err("Cache path is not a regular directory".into());
            }
            if meta.uid() != uid {
                return Err("Cache directory is not owned by the current user".into());
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&root)
                .map_err(|e| format!("Could not create cache directory {}: {e}", root.display()))?;
            let meta = fs::symlink_metadata(&root)
                .map_err(|e| format!("Could not verify cache directory {}: {e}", root.display()))?;
            if meta.file_type().is_symlink() || !meta.is_dir() || meta.uid() != uid {
                return Err("Cache directory verification failed".into());
            }
        }
        Err(e) => {
            return Err(format!(
                "Could not inspect cache directory {}: {e}",
                root.display()
            ));
        }
    }
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("Could not secure cache directory {}: {e}", root.display()))?;
    Ok(root)
}

fn valid_abs_dir(value: Option<OsString>) -> Option<PathBuf> {
    let raw = value?;
    let bytes = raw.as_encoded_bytes();
    if bytes.is_empty() || bytes.contains(&0) || bytes.contains(&b'\n') || bytes.contains(&b'\r') {
        return None;
    }
    let path = PathBuf::from(raw);
    if !path.is_absolute() {
        return None;
    }
    let mut has_normal = false;
    for comp in path.components() {
        match comp {
            Component::ParentDir => return None,
            Component::Normal(_) => has_normal = true,
            _ => {}
        }
    }
    has_normal.then_some(path)
}

/// Remove orphaned `.part` files belonging strictly to `mode_tag`.
///
/// Must be called only while holding the exclusive lock for `mode_tag`.
pub fn sweep_stale_parts(root: &Path, mode_tag: &str) {
    let Ok(entries) = fs::read_dir(root) else {
        return;
    };
    let needle = format!(".{mode_tag}.");
    for entry in entries.filter_map(Result::ok) {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("part") {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.contains(&needle) {
            continue;
        }
        if fs::symlink_metadata(&path)
            .is_ok_and(|meta| !meta.file_type().is_symlink() && meta.file_type().is_file())
        {
            let _ = fs::remove_file(&path);
        }
    }
}

/// Validate a canonical `.oma` document and its font dependencies before loading.
pub fn validate_document(canonical_input: &Path) -> Result<(), String> {
    let allowed = allowed_font_roots(std::env::var_os("XDG_DATA_HOME"), std::env::var_os("HOME"));
    let uid = current_uid()?;
    let _ = inspect_and_hash(
        canonical_input,
        "validate",
        0,
        &allowed,
        uid,
        Limits::default(),
    )?;
    Ok(())
}

/// Identify a preview by its canonical document, renderer, Omadesign version,
/// settings, and validated font dependencies.
pub fn key(canonical_input: &Path, mode: &str, edge: u32) -> Result<String, String> {
    let allowed = allowed_font_roots(std::env::var_os("XDG_DATA_HOME"), std::env::var_os("HOME"));
    let uid = current_uid()?;
    inspect_and_hash(
        canonical_input,
        mode,
        edge,
        &allowed,
        uid,
        Limits::default(),
    )
}

fn allowed_font_roots(xdg_data: Option<OsString>, home: Option<OsString>) -> Vec<PathBuf> {
    let mut candidates = vec![
        PathBuf::from("/usr/share/fonts"),
        PathBuf::from("/usr/local/share/fonts"),
    ];
    let home_dir = valid_abs_dir(home);
    let data_dir =
        valid_abs_dir(xdg_data).or_else(|| home_dir.as_ref().map(|h| h.join(".local/share")));
    if let Some(data) = &data_dir {
        candidates.push(data.join("fonts"));
        candidates.push(data.join("omadesign/fonts"));
    }
    if let Some(home) = &home_dir {
        candidates.push(home.join(".local/share/fonts"));
        candidates.push(home.join(".fonts"));
        candidates.push(home.join(".local/share/omadesign/fonts"));
    }
    let mut roots = Vec::new();
    for dir in candidates {
        if let Ok(canon) = fs::canonicalize(&dir)
            && canon.is_dir()
            && !roots.contains(&canon)
        {
            roots.push(canon);
        }
    }
    roots
}

fn feed_bytes(digest: &mut Sha256, tag: &[u8], data: &[u8]) {
    digest.update(tag);
    digest.update(&(data.len() as u64).to_le_bytes());
    digest.update(data);
}

fn inspect_and_hash(
    canonical_input: &Path,
    mode: &str,
    edge: u32,
    allowed_roots: &[PathBuf],
    uid: u32,
    limits: Limits,
) -> Result<String, String> {
    let file = File::open(canonical_input)
        .map_err(|e| format!("Could not read document {}: {e}", canonical_input.display()))?;
    let metadata = file.metadata().map_err(|e| {
        format!(
            "Could not inspect document {}: {e}",
            canonical_input.display()
        )
    })?;
    if !metadata.is_file() || metadata.len() > limits.max_doc_bytes {
        return Err("Choose a regular .oma file up to 128 MiB".into());
    }

    let mut reader = BufReader::with_capacity(
        STREAM_BUF_BYTES,
        HashingReader::new(file, limits.max_doc_bytes),
    );
    let mut fonts = BTreeSet::new();
    let parse_result = {
        let mut de = serde_json::Deserializer::from_reader(&mut reader);
        let parsed = FontScanSeed { fonts: &mut fonts }.deserialize(&mut de);
        parsed.and_then(|()| de.end())
    };
    if let Err(err) = parse_result {
        if reader.get_ref().exceeded {
            return Err("Choose a regular .oma file up to 128 MiB".into());
        }
        if err.is_io() {
            return Err(format!(
                "Could not read document {}: {err}",
                canonical_input.display()
            ));
        }
        return Err("This file is not a valid .oma document.".into());
    }
    // Drain any unread bytes to EOF to guarantee exact length and size cap.
    let mut sink = [0u8; 64];
    loop {
        match reader.read(&mut sink) {
            Ok(0) => break,
            Ok(_) => {}
            Err(_) if reader.get_ref().exceeded => {
                return Err("Choose a regular .oma file up to 128 MiB".into());
            }
            Err(e) => {
                return Err(format!(
                    "Could not read document {}: {e}",
                    canonical_input.display()
                ));
            }
        }
    }
    let hashing = reader.into_inner();
    if hashing.exceeded {
        return Err("Choose a regular .oma file up to 128 MiB".into());
    }
    let doc_len = hashing.len;
    let doc_digest: [u8; 32] = hashing.digest.finalize().into();
    let uses_omatype = hashing.uses_omatype || fonts.iter().any(|f| f.starts_with("omatype:"));

    let mut digest = Sha256::new();
    let header =
        format!("oma-preview-{RENDERER_VERSION}:omadesign-{OMADESIGN_VERSION}:{mode}:{edge}");
    feed_bytes(&mut digest, b"hdr:", header.as_bytes());
    feed_bytes(
        &mut digest,
        b"path:",
        canonical_input.as_os_str().as_encoded_bytes(),
    );
    digest.update(b"doc:");
    digest.update(&doc_len.to_le_bytes());
    digest.update(&doc_digest);

    hash_system_fonts(&fonts, &mut digest, allowed_roots, limits)?;
    if uses_omatype {
        hash_archived_fonts(canonical_input, &mut digest, uid, limits)?;
    } else {
        digest.update(b"arch:unused");
    }

    Ok(format!("{:x}", digest.finalize()))
}

struct HashingReader {
    inner: File,
    digest: Sha256,
    len: u64,
    max_bytes: u64,
    exceeded: bool,
    uses_omatype: bool,
    tail: [u8; 7],
    tail_len: usize,
}

impl HashingReader {
    fn new(inner: File, max_bytes: u64) -> Self {
        Self {
            inner,
            digest: Sha256::new(),
            len: 0,
            max_bytes,
            exceeded: false,
            uses_omatype: false,
            tail: [0u8; 7],
            tail_len: 0,
        }
    }
}

impl Read for HashingReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        if n == 0 {
            return Ok(0);
        }
        self.len = self.len.saturating_add(n as u64);
        if self.len > self.max_bytes {
            self.exceeded = true;
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "document exceeds maximum size",
            ));
        }
        let chunk = &buf[..n];
        self.digest.update(chunk);
        if !self.uses_omatype {
            if self.tail_len > 0 {
                let take_head = n.min(7);
                let mut bridge = [0u8; 14];
                bridge[..self.tail_len].copy_from_slice(&self.tail[..self.tail_len]);
                bridge[self.tail_len..self.tail_len + take_head]
                    .copy_from_slice(&chunk[..take_head]);
                if bridge[..self.tail_len + take_head]
                    .windows(8)
                    .any(|w| w == b"omatype:")
                {
                    self.uses_omatype = true;
                }
            }
            if !self.uses_omatype && chunk.windows(8).any(|w| w == b"omatype:") {
                self.uses_omatype = true;
            }
            if !self.uses_omatype {
                if n >= 7 {
                    self.tail.copy_from_slice(&chunk[n - 7..]);
                    self.tail_len = 7;
                } else {
                    let combined = self.tail_len + n;
                    if combined <= 7 {
                        self.tail[self.tail_len..combined].copy_from_slice(chunk);
                        self.tail_len = combined;
                    } else {
                        let drop = combined - 7;
                        self.tail.copy_within(drop..self.tail_len, 0);
                        let keep = self.tail_len - drop;
                        self.tail[keep..7].copy_from_slice(chunk);
                        self.tail_len = 7;
                    }
                }
            }
        }
        Ok(n)
    }
}

enum FieldKey {
    Font,
    Data,
    Other,
}

impl<'de> de::Deserialize<'de> for FieldKey {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct KeyVisitor;
        impl Visitor<'_> for KeyVisitor {
            type Value = FieldKey;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object key")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(match v {
                    "font" => FieldKey::Font,
                    "data" => FieldKey::Data,
                    _ => FieldKey::Other,
                })
            }
        }
        deserializer.deserialize_str(KeyVisitor)
    }
}

struct FontScanSeed<'a> {
    fonts: &'a mut BTreeSet<String>,
}

impl<'de> DeserializeSeed<'de> for FontScanSeed<'_> {
    type Value = ();
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        deserializer.deserialize_any(FontScanVisitor { fonts: self.fonts })
    }
}

struct FontScanVisitor<'a> {
    fonts: &'a mut BTreeSet<String>,
}

impl<'de> Visitor<'de> for FontScanVisitor<'_> {
    type Value = ();
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<(), E> {
        Ok(())
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<(), E> {
        Ok(())
    }
    fn visit_u64<E: de::Error>(self, _: u64) -> Result<(), E> {
        Ok(())
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<(), E> {
        Ok(())
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<(), E> {
        Ok(())
    }
    fn visit_bytes<E: de::Error>(self, _: &[u8]) -> Result<(), E> {
        Ok(())
    }
    fn visit_none<E: de::Error>(self) -> Result<(), E> {
        Ok(())
    }
    fn visit_unit<E: de::Error>(self) -> Result<(), E> {
        Ok(())
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        while seq
            .next_element_seed(FontScanSeed { fonts: self.fonts })?
            .is_some()
        {}
        Ok(())
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        while let Some(key) = map.next_key::<FieldKey>()? {
            match key {
                FieldKey::Data => {
                    let _ = map.next_value::<IgnoredAny>()?;
                }
                FieldKey::Font => {
                    map.next_value_seed(FontValueSeed { fonts: self.fonts })?;
                }
                FieldKey::Other => {
                    map.next_value_seed(FontScanSeed { fonts: self.fonts })?;
                }
            }
        }
        Ok(())
    }
}

struct FontValueSeed<'a> {
    fonts: &'a mut BTreeSet<String>,
}

impl<'de> DeserializeSeed<'de> for FontValueSeed<'_> {
    type Value = ();
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        deserializer.deserialize_any(FontValueVisitor { fonts: self.fonts })
    }
}

struct FontValueVisitor<'a> {
    fonts: &'a mut BTreeSet<String>,
}

impl<'de> Visitor<'de> for FontValueVisitor<'_> {
    type Value = ();
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a font value or nested JSON")
    }
    fn visit_str<E: de::Error>(self, v: &str) -> Result<(), E> {
        if !self.fonts.contains(v) {
            if self.fonts.len() >= MAX_UNIQUE_FONTS {
                return Err(E::custom("document references too many unique fonts"));
            }
            self.fonts.insert(v.to_owned());
        }
        Ok(())
    }
    fn visit_string<E: de::Error>(self, v: String) -> Result<(), E> {
        if !self.fonts.contains(&v) {
            if self.fonts.len() >= MAX_UNIQUE_FONTS {
                return Err(E::custom("document references too many unique fonts"));
            }
            self.fonts.insert(v);
        }
        Ok(())
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<(), E> {
        Ok(())
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<(), E> {
        Ok(())
    }
    fn visit_u64<E: de::Error>(self, _: u64) -> Result<(), E> {
        Ok(())
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<(), E> {
        Ok(())
    }
    fn visit_bytes<E: de::Error>(self, _: &[u8]) -> Result<(), E> {
        Ok(())
    }
    fn visit_none<E: de::Error>(self) -> Result<(), E> {
        Ok(())
    }
    fn visit_unit<E: de::Error>(self) -> Result<(), E> {
        Ok(())
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        while seq
            .next_element_seed(FontScanSeed { fonts: self.fonts })?
            .is_some()
        {}
        Ok(())
    }
    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<(), A::Error> {
        FontScanVisitor { fonts: self.fonts }.visit_map(map)
    }
}

fn has_system_font_ext(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| {
            matches!(
                ext.to_ascii_lowercase().as_str(),
                "ttf" | "otf" | "ttc" | "otc" | "woff" | "woff2"
            )
        })
}

fn has_archived_font_ext(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| matches!(ext.to_ascii_lowercase().as_str(), "ttf" | "otf"))
}

fn stream_hash_file(
    mut file: File,
    max_file_bytes: u64,
    total_bytes: &mut u64,
    max_total_bytes: u64,
    label: &str,
) -> Result<([u8; 32], u64), String> {
    let mut sub = Sha256::new();
    let mut buf = [0u8; STREAM_BUF_BYTES];
    let mut file_len: u64 = 0;
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("Could not read font file: {e}"))?;
        if n == 0 {
            break;
        }
        file_len = file_len.saturating_add(n as u64);
        if file_len > max_file_bytes {
            return Err(format!("{label} exceeds the per-font size limit"));
        }
        *total_bytes = total_bytes.saturating_add(n as u64);
        if *total_bytes > max_total_bytes {
            return Err(format!("{label} exceeds the total font size limit"));
        }
        sub.update(&buf[..n]);
    }
    Ok((sub.finalize().into(), file_len))
}

fn hash_system_fonts(
    fonts: &BTreeSet<String>,
    digest: &mut Sha256,
    allowed_roots: &[PathBuf],
    limits: Limits,
) -> Result<(), String> {
    let mut seen_inodes: HashMap<(u64, u64), ([u8; 32], u64)> = HashMap::new();
    let mut total_bytes: u64 = 0;
    let mut needs_fallback = false;

    for font in fonts {
        if font.starts_with("omatype:") {
            continue;
        }
        if font.is_empty() {
            feed_bytes(digest, b"font-empty:", b"");
            needs_fallback = true;
            continue;
        }
        let path = Path::new(font);
        match fs::metadata(path) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                feed_bytes(digest, b"font-missing:", font.as_bytes());
                needs_fallback = true;
                continue;
            }
            Err(e) => {
                return Err(format!("Could not inspect font {font}: {e}"));
            }
            Ok(_) => {}
        }
        if !path.is_absolute() || !has_system_font_ext(path) {
            return Err("Document references a disallowed font path".into());
        }
        let canonical = fs::canonicalize(path)
            .map_err(|e| format!("Could not resolve font path {font}: {e}"))?;
        if !has_system_font_ext(&canonical)
            || !allowed_roots.iter().any(|root| canonical.starts_with(root))
        {
            return Err("Document references a font outside installed font directories".into());
        }
        let lmeta = fs::symlink_metadata(&canonical)
            .map_err(|e| format!("Could not inspect font {}: {e}", canonical.display()))?;
        if lmeta.file_type().is_symlink() || !lmeta.file_type().is_file() {
            return Err("Document references a non-regular font file".into());
        }
        let file_id = (lmeta.dev(), lmeta.ino());
        let (sub_digest, len) = if let Some(&cached) = seen_inodes.get(&file_id) {
            cached
        } else {
            let file = File::open(&canonical)
                .map_err(|e| format!("Could not open font {}: {e}", canonical.display()))?;
            let fmeta = file.metadata().map_err(|e| {
                format!("Could not inspect opened font {}: {e}", canonical.display())
            })?;
            if !fmeta.is_file() || (fmeta.dev(), fmeta.ino()) != file_id {
                return Err("Font file changed while validating".into());
            }
            let hashed = stream_hash_file(
                file,
                limits.max_system_font_bytes,
                &mut total_bytes,
                limits.max_system_total_bytes,
                "Installed system font",
            )?;
            seen_inodes.insert(file_id, hashed);
            hashed
        };
        feed_bytes(digest, b"font-present:", font.as_bytes());
        digest.update(&len.to_le_bytes());
        digest.update(&sub_digest);
    }

    if needs_fallback {
        hash_fallback_stamp(digest, allowed_roots, limits)?;
    }
    Ok(())
}

fn hash_fallback_stamp(
    digest: &mut Sha256,
    allowed_roots: &[PathBuf],
    limits: Limits,
) -> Result<(), String> {
    digest.update(b"fallback:");
    for root in allowed_roots {
        feed_bytes(digest, b"froot:", root.as_os_str().as_encoded_bytes());
        if let Ok(meta) = fs::metadata(root)
            && let Ok(mtime) = meta.modified()
            && let Ok(dur) = mtime.duration_since(SystemTime::UNIX_EPOCH)
        {
            digest.update(&dur.as_secs().to_le_bytes());
            digest.update(&dur.subsec_nanos().to_le_bytes());
        }
    }
    for candidate in PREFERRED_FALLBACK_FONTS {
        let p = Path::new(candidate);
        let Ok(canonical) = fs::canonicalize(p) else {
            continue;
        };
        if !allowed_roots.iter().any(|r| canonical.starts_with(r)) {
            continue;
        }
        let Ok(lmeta) = fs::symlink_metadata(&canonical) else {
            continue;
        };
        if lmeta.file_type().is_symlink() || !lmeta.file_type().is_file() {
            continue;
        }
        if let Ok(file) = File::open(&canonical)
            && let Ok(fmeta) = file.metadata()
            && fmeta.is_file()
            && (fmeta.dev(), fmeta.ino()) == (lmeta.dev(), lmeta.ino())
        {
            let mut total = 0u64;
            if let Ok((sub, len)) = stream_hash_file(
                file,
                limits.max_system_font_bytes,
                &mut total,
                limits.max_system_font_bytes,
                "Fallback font",
            ) {
                feed_bytes(digest, b"fpref:", canonical.as_os_str().as_encoded_bytes());
                digest.update(&len.to_le_bytes());
                digest.update(&sub);
                break;
            }
        }
    }
    Ok(())
}

fn hash_archived_fonts(
    canonical_input: &Path,
    digest: &mut Sha256,
    uid: u32,
    limits: Limits,
) -> Result<(), String> {
    let Some(parent) = canonical_input.parent() else {
        digest.update(b"arch:none");
        return Ok(());
    };
    for ancestor in parent.ancestors() {
        let omatype_path = ancestor.join(".omatype");
        let omabrand_path = ancestor.join(".omabrand");
        let fonts_path = omabrand_path.join("fonts");

        let omatype_meta = fs::symlink_metadata(&omatype_path);
        let omabrand_meta = fs::symlink_metadata(&omabrand_path);
        let fonts_meta = fs::symlink_metadata(&fonts_path);

        let has_omatype = match &omatype_meta {
            Ok(m) => m.file_type().is_symlink() || m.is_file(),
            Err(e) if e.kind() == io::ErrorKind::NotFound => false,
            Err(_) => true,
        };
        let omabrand_symlink = matches!(&omabrand_meta, Ok(m) if m.file_type().is_symlink());
        let has_fonts = match &fonts_meta {
            Ok(m) => m.file_type().is_symlink() || m.is_dir(),
            Err(e) if e.kind() == io::ErrorKind::NotFound => false,
            Err(_) => true,
        };

        let matched = has_omatype || has_fonts || (omabrand_symlink && fonts_path.exists());
        if !matched {
            continue;
        }

        let anc_meta = fs::metadata(ancestor)
            .map_err(|e| format!("Could not inspect project root {}: {e}", ancestor.display()))?;
        if anc_meta.mode() & 0o002 != 0 {
            return Err(
                "Project font folders inside world-writable directories are not supported".into(),
            );
        }

        if has_omatype {
            let meta = omatype_meta
                .map_err(|e| format!("Could not inspect {}: {e}", omatype_path.display()))?;
            if meta.file_type().is_symlink()
                || !meta.is_file()
                || meta.uid() != uid
                || meta.mode() & 0o002 != 0
            {
                return Err("Untrusted or symlinked .omatype marker is not supported".into());
            }
        }
        if omabrand_symlink {
            return Err("Symlinked .omabrand directories are not supported".into());
        }
        if !has_fonts {
            digest.update(b"arch:none");
            return Ok(());
        }

        let brand_meta = omabrand_meta
            .map_err(|e| format!("Could not inspect {}: {e}", omabrand_path.display()))?;
        if brand_meta.file_type().is_symlink()
            || !brand_meta.is_dir()
            || brand_meta.uid() != uid
            || brand_meta.mode() & 0o002 != 0
        {
            return Err("Untrusted or symlinked .omabrand directory is not supported".into());
        }
        let dir_meta =
            fonts_meta.map_err(|e| format!("Could not inspect {}: {e}", fonts_path.display()))?;
        if dir_meta.file_type().is_symlink()
            || !dir_meta.is_dir()
            || dir_meta.uid() != uid
            || dir_meta.mode() & 0o002 != 0
        {
            return Err("Untrusted or symlinked .omabrand/fonts directory is not supported".into());
        }

        digest.update(b"arch:present");
        let mut font_count: usize = 0;
        let mut entry_count: usize = 0;
        let mut total_bytes: u64 = 0;
        directory_hash(
            &fonts_path,
            &fonts_path,
            digest,
            0,
            uid,
            &mut font_count,
            &mut entry_count,
            &mut total_bytes,
            limits,
        )?;
        return Ok(());
    }
    digest.update(b"arch:none");
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn directory_hash(
    base: &Path,
    path: &Path,
    digest: &mut Sha256,
    depth: u32,
    uid: u32,
    font_count: &mut usize,
    entry_count: &mut usize,
    total_bytes: &mut u64,
    limits: Limits,
) -> Result<(), String> {
    if depth > limits.max_font_depth {
        return Err("Archived font folders are nested too deeply".into());
    }
    let mut entries: Vec<PathBuf> = Vec::new();
    for entry in fs::read_dir(path)
        .map_err(|e| format!("Could not read font folder {}: {e}", path.display()))?
    {
        let entry = entry.map_err(|e| {
            format!(
                "Could not read font folder entry in {}: {e}",
                path.display()
            )
        })?;
        *entry_count += 1;
        if *entry_count > limits.max_archived_entries {
            return Err("Archived .omabrand/fonts contains too many entries".into());
        }
        entries.push(entry.path());
    }
    entries.sort();

    for entry in entries {
        let lmeta = fs::symlink_metadata(&entry)
            .map_err(|e| format!("Could not inspect {}: {e}", entry.display()))?;
        if lmeta.file_type().is_symlink() {
            return Err("Symlinked font files or folders are not supported".into());
        }
        if lmeta.is_dir() {
            if lmeta.uid() != uid || lmeta.mode() & 0o002 != 0 {
                return Err(
                    "Untrusted or world-writable .omabrand/fonts folder is not supported".into(),
                );
            }
            let rel = entry.strip_prefix(base).unwrap_or(&entry);
            feed_bytes(digest, b"adir:", rel.as_os_str().as_encoded_bytes());
            directory_hash(
                base,
                &entry,
                digest,
                depth + 1,
                uid,
                font_count,
                entry_count,
                total_bytes,
                limits,
            )?;
            continue;
        }
        if !lmeta.file_type().is_file() {
            return Err("Non-regular files inside .omabrand/fonts are not supported".into());
        }
        if !has_archived_font_ext(&entry) {
            continue;
        }
        if lmeta.uid() != uid || lmeta.mode() & 0o002 != 0 {
            return Err("Untrusted or world-writable archived font is not supported".into());
        }
        *font_count += 1;
        if *font_count > limits.max_archived_fonts {
            return Err("Archived .omabrand/fonts exceeds the 256-font limit".into());
        }
        let file = File::open(&entry)
            .map_err(|e| format!("Could not open archived font {}: {e}", entry.display()))?;
        let fmeta = file
            .metadata()
            .map_err(|e| format!("Could not inspect archived font {}: {e}", entry.display()))?;
        if !fmeta.is_file() || (fmeta.dev(), fmeta.ino()) != (lmeta.dev(), lmeta.ino()) {
            return Err("Archived font changed while hashing".into());
        }
        let (sub_digest, len) = stream_hash_file(
            file,
            limits.max_archived_font_bytes,
            total_bytes,
            limits.max_archived_total_bytes,
            "Archived .omabrand/fonts",
        )?;
        let rel = entry.strip_prefix(base).unwrap_or(&entry);
        feed_bytes(digest, b"afont:", rel.as_os_str().as_encoded_bytes());
        digest.update(&len.to_le_bytes());
        digest.update(&sub_digest);
    }
    Ok(())
}

/// Reuse a complete, schema-valid cached render residing directly inside `root`.
pub fn answer(root: &Path, key: &str, manifest: &Path) -> Option<String> {
    let mmeta = fs::symlink_metadata(manifest).ok()?;
    if mmeta.file_type().is_symlink()
        || !mmeta.file_type().is_file()
        || mmeta.len() > MAX_MANIFEST_BYTES
    {
        return None;
    }
    let answer = fs::read_to_string(manifest).ok()?;
    let value: Value = serde_json::from_str(&answer).ok()?;
    let obj = value.as_object()?;

    let kind = obj.get("kind")?.as_str()?;
    let expected_ext = match kind {
        "static" => "png",
        "motion" => "mp4",
        _ => return None,
    };
    let width = obj.get("width")?.as_f64()?;
    let height = obj.get("height")?.as_f64()?;
    let duration = obj.get("duration")?.as_f64()?;
    let fps = obj.get("fps")?.as_f64()?;
    let _looped = obj.get("looped")?.as_bool()?;
    if !width.is_finite()
        || width <= 0.0
        || width > MAX_MANIFEST_CANVAS_SIDE
        || !height.is_finite()
        || height <= 0.0
        || height > MAX_MANIFEST_CANVAS_SIDE
        || !duration.is_finite()
        || duration < 0.0
        || duration > MAX_MANIFEST_DURATION_SECS
        || (kind == "static" && duration != 0.0)
        || (kind == "motion" && duration <= 0.0)
        || !fps.is_finite()
        || !(1.0..=30.0).contains(&fps)
    {
        return None;
    }

    let file_str = obj.get("file")?.as_str()?;
    let expected_file = root.join(format!("{key}.{expected_ext}"));
    if Path::new(file_str) != expected_file {
        return None;
    }
    let fmeta = fs::symlink_metadata(&expected_file).ok()?;
    if fmeta.file_type().is_symlink() || !fmeta.file_type().is_file() {
        return None;
    }

    // Throttled LRU mtime refresh (at most once per 60 seconds).
    let needs_touch = fmeta
        .modified()
        .ok()
        .and_then(|t| t.elapsed().ok())
        .is_none_or(|age| age >= Duration::from_secs(LRU_TOUCH_INTERVAL_SECS));
    if needs_touch && let Ok(f) = OpenOptions::new().write(true).open(&expected_file) {
        let _ = f.set_modified(SystemTime::now());
    }

    Some(answer)
}

/// Keep the preview cache within its disk allowance (call under `cache.lock`).
pub fn trim(root: &Path, keep: &Path) {
    trim_to(
        root,
        keep,
        MAX_CACHE_BYTES,
        Duration::from_secs(TRIM_GRACE_SECS),
    );
}

fn trim_to(root: &Path, keep: &Path, limit: u64, grace: Duration) {
    let Ok(read_dir) = fs::read_dir(root) else {
        return;
    };
    let mut entries: Vec<(PathBuf, u64, Option<SystemTime>)> = Vec::new();
    let mut size: u64 = 0;

    for entry in read_dir.filter_map(Result::ok) {
        let path = entry.path();
        if !matches!(
            path.extension().and_then(|e| e.to_str()),
            Some("png" | "mp4")
        ) {
            continue;
        }
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            continue;
        }
        let len = meta.len();
        size = size.saturating_add(len);
        entries.push((path, len, meta.modified().ok()));
    }

    if size <= limit {
        return;
    }

    entries.sort_unstable_by_key(|(_, _, modified)| *modified);
    let now = SystemTime::now();

    for (path, len, modified) in entries {
        if size <= limit {
            break;
        }
        if path == keep {
            continue;
        }
        if !grace.is_zero()
            && let Some(mtime) = modified
            && now.duration_since(mtime).is_ok_and(|age| age < grace)
        {
            continue;
        }
        // Delete manifest before media to avoid racing a concurrent rebuild.
        let _ = fs::remove_file(path.with_extension("json"));
        if fs::remove_file(&path).is_ok() {
            size = size.saturating_sub(len);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::process::Command;
    use std::sync::atomic::{AtomicU64, Ordering};

    static SEQ: AtomicU64 = AtomicU64::new(1);

    struct TestDir(PathBuf);
    impl TestDir {
        fn new(tag: &str) -> Self {
            let n = SEQ.fetch_add(1, Ordering::Relaxed);
            // Put test dirs under target/tmp or /tmp/<unique> with 0o700 (non-world-writable!).
            let base = std::env::temp_dir().join(format!(
                "flea-oma-cache-test-{tag}-{}-{n}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&base);
            DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&base)
                .unwrap();
            let canon = fs::canonicalize(&base).unwrap();
            Self(canon)
        }
    }
    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn root_validates_xdg_and_home_and_rejects_symlinks() {
        let dir = TestDir::new("root");
        let uid = current_uid().unwrap();

        // Relative XDG_CACHE_HOME falls back to absolute HOME/.cache.
        let r = root_from(
            Some(OsString::from("relative/cache")),
            Some(dir.0.as_os_str().to_os_string()),
            uid,
        )
        .unwrap();
        assert_eq!(r, dir.0.join(".cache/flea-omadesign"));
        assert_eq!(
            fs::metadata(&r).unwrap().permissions().mode() & 0o777,
            0o700
        );

        // Empty XDG_CACHE_HOME + relative HOME fails.
        assert!(root_from(Some(OsString::from("")), Some(OsString::from("rel")), uid).is_err());

        // Root, parent-traversal, and newline paths are rejected.
        assert!(root_from(Some(OsString::from("/")), Some(OsString::from("/")), uid).is_err());
        assert!(
            root_from(
                Some(OsString::from("/tmp/..")),
                Some(OsString::from("/tmp\nbad")),
                uid
            )
            .is_err()
        );

        // Absolute XDG_CACHE_HOME is honored.
        let custom = dir.0.join("xdg");
        let r2 = root_from(Some(custom.as_os_str().to_os_string()), None, uid).unwrap();
        assert_eq!(r2, custom.join("flea-omadesign"));

        // Symlinked cache root is refused.
        let sym_base = dir.0.join("symbase");
        fs::create_dir(&sym_base).unwrap();
        let target = dir.0.join("target");
        fs::create_dir(&target).unwrap();
        symlink(&target, sym_base.join("flea-omadesign")).unwrap();
        assert!(root_from(Some(sym_base.as_os_str().to_os_string()), None, uid).is_err());
    }

    #[test]
    fn hashing_reader_detects_omatype_across_64k_boundary_and_nested_fonts() {
        let dir = TestDir::new("boundary");
        let uid = current_uid().unwrap();

        // Build valid JSON with "omatype:" split exactly across byte 65536 (64 KiB boundary),
        // plus nested Text.font and TextSpan.font: null.
        let prefix = r#"{"version":12,"doc":{"name":""#;
        let pad_len = STREAM_BUF_BYTES - prefix.len() - 4; // "omat" before 64 KiB, "ype:" after
        let pad = "a".repeat(pad_len);
        let suffix = r#"omatype:deadbeef","layers":[{"kind":{"Shapes":[{"geom":{"Text":{"font":null,"spans":[{"font":"/nonexistent/a.ttf"},{"font":null}]}},"data":[1,2,3]}]}}]}}"#;
        let doc_path = dir.0.join("split.oma");
        fs::write(&doc_path, format!("{prefix}{pad}{suffix}")).unwrap();

        // Create an archived font in .omabrand/fonts to confirm uses_omatype triggered!
        let fonts_dir = dir.0.join(".omabrand/fonts");
        fs::create_dir_all(&fonts_dir).unwrap();
        fs::write(fonts_dir.join("test.ttf"), b"font-v1").unwrap();

        let k1 = inspect_and_hash(&doc_path, "preview", 1280, &[], uid, Limits::default()).unwrap();
        fs::write(fonts_dir.join("test.ttf"), b"font-v2").unwrap();
        let k2 = inspect_and_hash(&doc_path, "preview", 1280, &[], uid, Limits::default()).unwrap();
        assert_ne!(k1, k2, "chunk-spanning omatype: must hash .omabrand/fonts");
    }

    #[test]
    fn non_omatype_doc_skips_omabrand_and_non_font_files_ignored() {
        let dir = TestDir::new("no-omatype");
        let uid = current_uid().unwrap();
        let fonts_dir = dir.0.join(".omabrand/fonts");
        fs::create_dir_all(&fonts_dir).unwrap();
        // Even a symlink inside .omabrand/fonts does not break a doc without omatype:.
        symlink(dir.0.join("nowhere"), fonts_dir.join("bad.ttf")).unwrap();
        let doc = dir.0.join("plain.oma");
        fs::write(&doc, r#"{"version":5,"doc":{"name":"Plain","layers":[]}}"#).unwrap();
        assert!(
            inspect_and_hash(&doc, "thumbnail-cached", 256, &[], uid, Limits::default()).is_ok()
        );

        // Now with omatype: and clean .omabrand/fonts containing a non-font .txt file + .otf font.
        fs::remove_file(fonts_dir.join("bad.ttf")).unwrap();
        fs::write(fonts_dir.join("README.txt"), b"ignored-v1").unwrap();
        fs::write(fonts_dir.join("brand.OTF"), b"otf-v1").unwrap();
        let oma_doc = dir.0.join("brand.oma");
        fs::write(&oma_doc, r#"{"version":5,"doc":{"font":"omatype:1234"}}"#).unwrap();
        let k1 = inspect_and_hash(&oma_doc, "preview", 1280, &[], uid, Limits::default()).unwrap();
        fs::write(fonts_dir.join("README.txt"), b"ignored-v2").unwrap();
        let k2 = inspect_and_hash(&oma_doc, "preview", 1280, &[], uid, Limits::default()).unwrap();
        assert_eq!(k1, k2, "non-.ttf/.otf files must be ignored");
        fs::write(fonts_dir.join("brand.OTF"), b"otf-v2").unwrap();
        let k3 = inspect_and_hash(&oma_doc, "preview", 1280, &[], uid, Limits::default()).unwrap();
        assert_ne!(k1, k3, ".OTF archived font change must invalidate key");
    }

    #[test]
    fn archived_font_limits_symlinks_fifos_omatype_stop_and_world_writable_rejection() {
        let dir = TestDir::new("arch-limits");
        let uid = current_uid().unwrap();
        let doc = dir.0.join("art.oma");
        fs::write(&doc, r#"{"version":5,"doc":{"font":"omatype:abcd"}}"#).unwrap();
        let fonts_dir = dir.0.join(".omabrand/fonts");
        fs::create_dir_all(&fonts_dir).unwrap();

        // Explicit rejection when an archived font exceeds per-font cap (Codex P2 #2: never silently omit).
        fs::write(fonts_dir.join("big.ttf"), vec![b'x'; 2048]).unwrap();
        let tight = Limits {
            max_archived_font_bytes: 1024,
            max_archived_total_bytes: 3000,
            ..Limits::default()
        };
        assert!(inspect_and_hash(&doc, "preview", 1280, &[], uid, tight).is_err());

        // Real 33 MiB sparse file exceeds 16 MiB default cap -> explicit Err, never silently skipped.
        let huge = File::create(fonts_dir.join("big.ttf")).unwrap();
        huge.set_len(33 * 1024 * 1024).unwrap();
        assert!(inspect_and_hash(&doc, "preview", 1280, &[], uid, Limits::default()).is_err());

        // Total archive cap rejection across two fonts.
        fs::write(fonts_dir.join("big.ttf"), vec![b'a'; 800]).unwrap();
        fs::write(fonts_dir.join("two.ttf"), vec![b'b'; 800]).unwrap();
        let tight_total = Limits {
            max_archived_font_bytes: 1024,
            max_archived_total_bytes: 1200,
            ..Limits::default()
        };
        assert!(inspect_and_hash(&doc, "preview", 1280, &[], uid, tight_total).is_err());
        fs::remove_file(fonts_dir.join("two.ttf")).unwrap();

        // FIFO inside .omabrand/fonts is rejected without hanging.
        let fifo = fonts_dir.join("hang.ttf");
        let status = Command::new("mkfifo").arg(&fifo).status().unwrap();
        assert!(status.success());
        assert!(inspect_and_hash(&doc, "preview", 1280, &[], uid, Limits::default()).is_err());
        fs::remove_file(&fifo).unwrap();

        // Depth > 8 rejected.
        let mut deep = fonts_dir.clone();
        for i in 0..10 {
            deep = deep.join(format!("d{i}"));
        }
        fs::create_dir_all(&deep).unwrap();
        assert!(inspect_and_hash(&doc, "preview", 1280, &[], uid, Limits::default()).is_err());
        fs::remove_dir_all(fonts_dir.join("d0")).unwrap();

        // .omatype marker in child dir stops ancestor walk before parent's .omabrand/fonts.
        let child = dir.0.join("child");
        fs::create_dir(&child).unwrap();
        fs::write(child.join(".omatype"), r#"{"version":1}"#).unwrap();
        let child_doc = child.join("sub.oma");
        fs::write(&child_doc, r#"{"version":5,"doc":{"font":"omatype:abcd"}}"#).unwrap();
        let k1 =
            inspect_and_hash(&child_doc, "preview", 1280, &[], uid, Limits::default()).unwrap();
        fs::write(fonts_dir.join("big.ttf"), vec![b'z'; 800]).unwrap();
        let k2 =
            inspect_and_hash(&child_doc, "preview", 1280, &[], uid, Limits::default()).unwrap();
        assert_eq!(k1, k2, ".omatype boundary must stop upward walk");

        // World-writable ancestor containing .omabrand/fonts is rejected with Err.
        let ww = dir.0.join("worldwritable");
        fs::create_dir(&ww).unwrap();
        fs::set_permissions(&ww, fs::Permissions::from_mode(0o777)).unwrap();
        fs::create_dir_all(ww.join(".omabrand/fonts")).unwrap();
        let ww_doc = ww.join("w.oma");
        fs::write(&ww_doc, r#"{"version":5,"doc":{"font":"omatype:abcd"}}"#).unwrap();
        assert!(inspect_and_hash(&ww_doc, "preview", 1280, &[], uid, Limits::default()).is_err());
        fs::set_permissions(&ww, fs::Permissions::from_mode(0o700)).unwrap();

        // World-writable .omabrand, .omabrand/fonts, nested subdir, and font file rejected under 0o700 project root.
        let ww_inner = dir.0.join("ww-inner");
        fs::create_dir_all(ww_inner.join(".omabrand/fonts/sub")).unwrap();
        let ww_inner_doc = ww_inner.join("w.oma");
        fs::write(
            &ww_inner_doc,
            r#"{"version":5,"doc":{"font":"omatype:abcd"}}"#,
        )
        .unwrap();
        let ww_font = ww_inner.join(".omabrand/fonts/sub/a.ttf");
        fs::write(&ww_font, b"font").unwrap();
        fs::set_permissions(&ww_font, fs::Permissions::from_mode(0o666)).unwrap();
        assert!(
            inspect_and_hash(&ww_inner_doc, "preview", 1280, &[], uid, Limits::default()).is_err()
        );
        fs::set_permissions(&ww_font, fs::Permissions::from_mode(0o600)).unwrap();
        fs::set_permissions(
            ww_inner.join(".omabrand/fonts/sub"),
            fs::Permissions::from_mode(0o777),
        )
        .unwrap();
        assert!(
            inspect_and_hash(&ww_inner_doc, "preview", 1280, &[], uid, Limits::default()).is_err()
        );
        fs::set_permissions(
            ww_inner.join(".omabrand/fonts/sub"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::set_permissions(
            ww_inner.join(".omabrand/fonts"),
            fs::Permissions::from_mode(0o777),
        )
        .unwrap();
        assert!(
            inspect_and_hash(&ww_inner_doc, "preview", 1280, &[], uid, Limits::default()).is_err()
        );
        fs::set_permissions(
            ww_inner.join(".omabrand/fonts"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::set_permissions(
            ww_inner.join(".omabrand"),
            fs::Permissions::from_mode(0o777),
        )
        .unwrap();
        assert!(
            inspect_and_hash(&ww_inner_doc, "preview", 1280, &[], uid, Limits::default()).is_err()
        );
        fs::set_permissions(
            ww_inner.join(".omabrand"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();

        // Streaming max_archived_entries limit rejects directories with excess entries.
        let many_dir = dir.0.join("many-entries");
        fs::create_dir_all(many_dir.join(".omabrand/fonts")).unwrap();
        let many_doc = many_dir.join("m.oma");
        fs::write(&many_doc, r#"{"version":5,"doc":{"font":"omatype:abcd"}}"#).unwrap();
        for i in 0..4 {
            fs::write(many_dir.join(format!(".omabrand/fonts/f{i}.txt")), b"x").unwrap();
        }
        let tight_entries = Limits {
            max_archived_entries: 3,
            ..Limits::default()
        };
        assert!(inspect_and_hash(&many_doc, "preview", 1280, &[], uid, tight_entries).is_err());

        // Symlinked .omabrand/fonts is rejected.
        let sym_proj = dir.0.join("symproj");
        fs::create_dir_all(sym_proj.join(".omabrand")).unwrap();
        symlink(&fonts_dir, sym_proj.join(".omabrand/fonts")).unwrap();
        let sym_doc = sym_proj.join("s.oma");
        fs::write(&sym_doc, r#"{"version":5,"doc":{"font":"omatype:abcd"}}"#).unwrap();
        assert!(inspect_and_hash(&sym_doc, "preview", 1280, &[], uid, Limits::default()).is_err());
    }

    #[test]
    fn system_fonts_allowlist_dedup_caps_and_dangling_symlink() {
        let dir = TestDir::new("sysfonts");
        let uid = current_uid().unwrap();
        let allowed = dir.0.join("fonts");
        let outside = dir.0.join("outside");
        fs::create_dir_all(&allowed).unwrap();
        fs::create_dir_all(&outside).unwrap();

        let real_font = allowed.join("Sans.ttf");
        fs::write(&real_font, vec![b'F'; 600]).unwrap();
        let alias_font = allowed.join("Alias.ttf");
        symlink(&real_font, &alias_font).unwrap();
        let secret = outside.join("secret.ttf");
        fs::write(&secret, b"secret").unwrap();
        let bad_ext = allowed.join("notes.txt");
        fs::write(&bad_ext, b"notes").unwrap();
        let ext_bypass = allowed.join("trick.ttf");
        symlink(&bad_ext, &ext_bypass).unwrap();
        let dangling = allowed.join("dangling.ttf");
        symlink(allowed.join("missing.ttf"), &dangling).unwrap();

        // Dedup by (dev, ino): two paths to same 600-byte font fit under 800-byte total cap.
        let doc = dir.0.join("ok.oma");
        fs::write(
            &doc,
            serde_json::json!({
                "version": 5,
                "doc": { "runs": [
                    {"font": real_font.to_str().unwrap()},
                    {"font": alias_font.to_str().unwrap()},
                    {"font": dangling.to_str().unwrap()}
                ]}
            })
            .to_string(),
        )
        .unwrap();
        let tight = Limits {
            max_system_font_bytes: 700,
            max_system_total_bytes: 800,
            ..Limits::default()
        };
        let k1 = inspect_and_hash(&doc, "preview", 1280, &[allowed.clone()], uid, tight).unwrap();
        fs::write(&real_font, vec![b'G'; 600]).unwrap();
        let k2 = inspect_and_hash(&doc, "preview", 1280, &[allowed.clone()], uid, tight).unwrap();
        assert_ne!(k1, k2);

        // Existing font outside allowed roots -> Err.
        let bad1 = dir.0.join("bad1.oma");
        fs::write(
            &bad1,
            serde_json::json!({"doc": {"font": secret.to_str().unwrap()}}).to_string(),
        )
        .unwrap();
        assert!(inspect_and_hash(&bad1, "preview", 1280, &[allowed.clone()], uid, tight).is_err());

        // Symlink inside allowed root pointing to non-font extension -> Err.
        let bad2 = dir.0.join("bad2.oma");
        fs::write(
            &bad2,
            serde_json::json!({"doc": {"font": ext_bypass.to_str().unwrap()}}).to_string(),
        )
        .unwrap();
        assert!(inspect_and_hash(&bad2, "preview", 1280, &[allowed.clone()], uid, tight).is_err());

        // Font exceeding per-font system cap -> Err.
        fs::write(&real_font, vec![b'H'; 900]).unwrap();
        assert!(inspect_and_hash(&doc, "preview", 1280, &[allowed], uid, tight).is_err());

        // MAX_UNIQUE_FONTS (4096) cap rejects excessive unique fonts, while >4096 duplicates succeed.
        let dup_runs: Vec<_> = (0..4100)
            .map(|_| serde_json::json!({"font": "/nonexistent/dup.ttf"}))
            .collect();
        let dup_doc = dir.0.join("dup-fonts.oma");
        fs::write(
            &dup_doc,
            serde_json::json!({"doc": {"runs": dup_runs}}).to_string(),
        )
        .unwrap();
        assert!(inspect_and_hash(&dup_doc, "preview", 1280, &[], uid, Limits::default()).is_ok());

        let uniq_runs: Vec<_> = (0..4097)
            .map(|i| serde_json::json!({"font": format!("/nonexistent/f{i}.ttf")}))
            .collect();
        let uniq_doc = dir.0.join("uniq-fonts.oma");
        fs::write(
            &uniq_doc,
            serde_json::json!({"doc": {"runs": uniq_runs}}).to_string(),
        )
        .unwrap();
        assert!(inspect_and_hash(&uniq_doc, "preview", 1280, &[], uid, Limits::default()).is_err());
    }

    #[test]
    fn answer_validates_schema_literal_path_and_symlinks() {
        let dir = TestDir::new("answer");
        let root = &dir.0;
        let key = "abc123";
        let png = root.join(format!("{key}.png"));
        let manifest = root.join(format!("{key}.json"));
        fs::write(&png, b"png").unwrap();

        let valid = serde_json::json!({
            "file": png,
            "kind": "static",
            "width": 100.0,
            "height": 100.0,
            "duration": 0.0,
            "looped": false,
            "fps": 30.0
        })
        .to_string();
        fs::write(&manifest, &valid).unwrap();
        assert_eq!(answer(root, key, &manifest), Some(valid));

        // Null fps (legacy NaN bug) and out-of-range/inconsistent manifest fields rejected.
        let mp4 = root.join(format!("{key}.mp4"));
        fs::write(&mp4, b"mp4").unwrap();
        for bad_manifest in [
            serde_json::json!({
                "file": mp4, "kind": "motion", "width": 100.0, "height": 100.0,
                "duration": 2.0, "looped": true, "fps": null
            }),
            serde_json::json!({
                "file": png, "kind": "static", "width": 32769.0, "height": 100.0,
                "duration": 0.0, "looped": false, "fps": 30.0
            }),
            serde_json::json!({
                "file": png, "kind": "static", "width": 100.0, "height": 100.0,
                "duration": 1.0, "looped": false, "fps": 30.0
            }),
            serde_json::json!({
                "file": mp4, "kind": "motion", "width": 100.0, "height": 100.0,
                "duration": 0.0, "looped": false, "fps": 30.0
            }),
            serde_json::json!({
                "file": mp4, "kind": "motion", "width": 100.0, "height": 100.0,
                "duration": 601.0, "looped": false, "fps": 30.0
            }),
        ] {
            fs::write(&manifest, bad_manifest.to_string()).unwrap();
            assert!(answer(root, key, &manifest).is_none());
        }

        // Out-of-root path rejected.
        let outside = root.join("..").join("evil.png");
        let bad_path = serde_json::json!({
            "file": outside, "kind": "static", "width": 100.0, "height": 100.0,
            "duration": 0.0, "looped": false, "fps": 30.0
        })
        .to_string();
        fs::write(&manifest, &bad_path).unwrap();
        assert!(answer(root, key, &manifest).is_none());

        // Symlinked media file rejected.
        let target = root.join("real.png");
        fs::write(&target, b"png").unwrap();
        fs::remove_file(&png).unwrap();
        symlink(&target, &png).unwrap();
        let valid_again = serde_json::json!({
            "file": png, "kind": "static", "width": 100.0, "height": 100.0,
            "duration": 0.0, "looped": false, "fps": 30.0
        })
        .to_string();
        fs::write(&manifest, &valid_again).unwrap();
        assert!(answer(root, key, &manifest).is_none());
    }

    #[test]
    fn sweep_stale_parts_is_mode_isolated_and_trim_preserves_keep() {
        let dir = TestDir::new("sweep-trim");
        let root = &dir.0;
        let p_part = root.join("k1.preview.123.1.part");
        let t_part = root.join("k2.thumb.123.1.part");
        fs::write(&p_part, b"x").unwrap();
        fs::write(&t_part, b"y").unwrap();

        sweep_stale_parts(root, "thumb");
        assert!(!t_part.exists());
        assert!(p_part.exists(), "thumb sweep must not touch preview .part");

        let keep = root.join("keep.png");
        let old = root.join("old.png");
        let old_json = root.join("old.json");
        fs::write(&old, vec![0u8; 600]).unwrap();
        fs::write(&old_json, b"{}").unwrap();
        fs::write(&keep, vec![0u8; 600]).unwrap();
        // Force old's mtime well in the past so grace window does not protect it.
        let past = SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        OpenOptions::new()
            .write(true)
            .open(&old)
            .unwrap()
            .set_modified(past)
            .unwrap();

        trim_to(root, &keep, 700, Duration::from_secs(5));
        assert!(keep.exists());
        assert!(!old.exists());
        assert!(!old_json.exists());
    }
}
