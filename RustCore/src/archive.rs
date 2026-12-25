//! Parallel zip extraction and creation for IPAs. Entries are inflated /
//! deflated across threads; the old Swift Zip backend was single-threaded
//! minizip.

use std::fs::{self, File};
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

type Progress = Option<Arc<dyn Fn(f64) + Send + Sync>>;

/// Fixed buffer for streaming a file through a reader/writer.
const COPY_BUFFER: usize = 64 * 1024;
/// Fixed buffer for the archive writer and the deflate temp shards.
const WRITE_BUFFER: usize = 256 * 1024;
/// Chunk read from a file while hashing / deflating it.
const CHUNK: usize = 256 * 1024;

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

fn threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(8)
}

/// Report progress in whole permille steps so parallel workers don't flood the
/// callback with every chunk they read.
fn report(finished: u64, total: u64, last_permille: &AtomicU64, progress: &Progress) {
    if total == 0 {
        return;
    }
    let finished = finished.min(total);
    let permille = ((finished as u128 * 1000) / total as u128) as u64;
    if permille > last_permille.fetch_max(permille, Ordering::Relaxed) {
        if let Some(cb) = progress {
            cb(finished as f64 / total as f64);
        }
    }
}

/// Rejects archives whose entry names or links could write outside the folder
/// they are extracted into. `enclosed_name` drops `..` names on its own, but a
/// link inside the archive pointing out and an entry written through it would
/// still land anywhere on disk.
fn validate_entries(archive: &mut zip::ZipArchive<File>) -> Result<(), String> {
    use std::collections::HashMap;

    // rel path -> is it a symbolic link
    let mut kinds: HashMap<String, bool> = HashMap::new();
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).map_err(|e| e.to_string())?;
        let Some(rel) = entry
            .enclosed_name()
            .and_then(|p| normalize_rel(&p.to_string_lossy().replace('\\', "/")))
        else {
            return Err("the archive tries to write outside its folder".into());
        };
        if let Some(&was_symlink) = kinds.get(&rel) {
            // Listing a folder twice is harmless; two different things under one
            // name is how a link gets overwritten by a file following it.
            if !entry.is_dir() || was_symlink {
                return Err("the archive has two entries with the same name".into());
            }
        }
        kinds.insert(rel.clone(), entry.is_symlink());

        if entry.is_symlink() {
            let mut target = String::new();
            entry.read_to_string(&mut target).map_err(|e| e.to_string())?;
            if link_escapes(&rel, &target) {
                return Err("the archive has a link that leads outside its folder".into());
            }
        }
    }

    // An entry below a link would be written wherever the link points.
    for rel in kinds.keys() {
        let mut cursor = rel.as_str();
        while let Some((parent, _)) = cursor.rsplit_once('/') {
            if kinds.get(parent) == Some(&true) {
                return Err("the archive tries to write through a link".into());
            }
            cursor = parent;
        }
    }
    Ok(())
}

/// `rel` without `.` or `..` parts; None when it climbs out of the root.
fn normalize_rel(rel: &str) -> Option<String> {
    let mut parts: Vec<&str> = Vec::new();
    for part in rel.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop()?;
            }
            _ => parts.push(part),
        }
    }
    if parts.is_empty() {
        return None;
    }
    Some(parts.join("/"))
}

/// True when the link at `rel` with `target` points outside the archive root.
fn link_escapes(rel: &str, target: &str) -> bool {
    let target = target.replace('\\', "/");
    if target.is_empty() || target.starts_with('/') || target.contains(':') {
        return true;
    }
    // A link in the top-level folder is followed from the root itself.
    let mut depth = rel.rsplit_once('/').map_or(0, |(parent, _)| {
        parent.split('/').filter(|part| !part.is_empty() && *part != ".").count() as isize
    });
    for part in target.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                depth -= 1;
                if depth < 0 {
                    return true;
                }
            }
            _ => depth += 1,
        }
    }
    false
}

/// Extract `zip_path` into `dest`, entries in parallel. `progress` gets
/// 0.0–1.0 by uncompressed bytes.
pub fn extract(zip_path: &Path, dest: &Path, progress: Progress) -> Result<(), String> {
    let file = File::open(zip_path).map_err(|e| format!("open {}: {e}", zip_path.display()))?;
    let mut archive =
        zip::ZipArchive::new(file).map_err(|e| format!("read {}: {e}", zip_path.display()))?;
    validate_entries(&mut archive)?;
    let count = archive.len();
    let total: u64 = (0..count)
        .filter_map(|i| archive.by_index_raw(i).ok().map(|f| f.size()))
        .sum();
    let done = Arc::new(AtomicU64::new(0));
    let dest = dest.to_path_buf();
    std::fs::create_dir_all(&dest).map_err(|e| format!("create {}: {e}", dest.display()))?;

    // Split entry indices across workers; each opens its own handle.
    let workers = threads().min(count.max(1));
    let chunk = count.div_ceil(workers);
    let zip_path = zip_path.to_path_buf();
    std::thread::scope(|scope| {
        let mut handles = Vec::new();
        for start in (0..count).step_by(chunk.max(1)) {
            let end = (start + chunk).min(count);
            let zip_path = &zip_path;
            let dest = &dest;
            let done = &done;
            let progress = &progress;
            handles.push(scope.spawn(move || -> Result<(), String> {
                let file = File::open(zip_path).map_err(|e| e.to_string())?;
                let mut archive = zip::ZipArchive::new(file).map_err(|e| e.to_string())?;
                for i in start..end {
                    let mut entry = archive.by_index(i).map_err(|e| e.to_string())?;
                    let entry_size = entry.size();
                    let Some(rel) = entry.enclosed_name().map(|p| p.to_path_buf()) else {
                        continue;
                    };
                    let out = dest.join(&rel);
                    if entry.is_dir() {
                        std::fs::create_dir_all(&out).map_err(|e| e.to_string())?;
                        continue;
                    }
                    if let Some(parent) = out.parent() {
                        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                    }
                    if entry.is_symlink() {
                        let mut target = String::new();
                        entry
                            .read_to_string(&mut target)
                            .map_err(|e| e.to_string())?;
                        let _ = std::fs::remove_file(&out);
                        #[cfg(unix)]
                        std::os::unix::fs::symlink(&target, &out).map_err(|e| e.to_string())?;
                    } else {
                        // Fixed-size buffering instead of holding the whole file in memory, and
                        // never follow a link that happens to sit at the destination.
                        let mut writer = BufWriter::with_capacity(COPY_BUFFER, create_new_file(&out)?);
                        io::copy(&mut entry, &mut writer).map_err(|e| e.to_string())?;
                        writer.flush().map_err(|e| e.to_string())?;
                        #[cfg(unix)]
                        if let Some(mode) = entry.unix_mode() {
                            use std::os::unix::fs::PermissionsExt;
                            // Keep only rwx bits (no setuid/setgid/sticky: iOS
                            // refuses them in an app container) and always let
                            // the owner read and write, since signing rewrites
                            // the files it seals.
                            let _ = std::fs::set_permissions(
                                &out,
                                std::fs::Permissions::from_mode(mode & 0o777 | 0o600),
                            );
                        }
                    }
                    let finished = done.fetch_add(entry_size, Ordering::Relaxed) + entry_size;
                    if let (Some(cb), true) = (progress, total > 0) {
                        cb(finished as f64 / total as f64);
                    }
                }
                Ok(())
            }));
        }
        for handle in handles {
            handle
                .join()
                .map_err(|_| "extract worker panicked".to_string())??;
        }
        Ok(())
    })
}

/// Creates `path` for writing without following a symbolic link at its name.
fn create_new_file(path: &Path) -> Result<File, String> {
    let mut options = fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    options.open(path).map_err(|e| e.to_string())
}

/// One entry to write into the archive: a regular file or a symbolic link.
enum EntryKind {
    File,
    Symlink(PathBuf),
}

struct Entry {
    path: PathBuf,
    rel: String,
    kind: EntryKind,
}

/// Where a part's body bytes come from when the archive is assembled.
enum Body {
    /// Small in-memory body (a symlink target).
    Memory(Vec<u8>),
    /// A file streamed straight from disk (store mode, or a deflate shard).
    File(PathBuf),
}

struct Part {
    rel: String,
    method: u16,
    crc: u32,
    size: u64,
    compressed_size: u64,
    external_attr: u32,
    body: Body,
}

/// Removes the deflate shard directory on drop, even when zipping fails.
struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn temp_dir() -> Result<TempDir, String> {
    let n = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("ppsign-zip-{}-{n}", std::process::id()));
    fs::create_dir_all(&dir).map_err(|e| format!("create {}: {e}", dir.display()))?;
    Ok(TempDir(dir))
}

fn zip64_error(what: &str) -> String {
    format!("archive is too large for a standard ZIP file ({what}); ZIP64 is not supported")
}

fn validate_entry_count(count: usize) -> Result<(), String> {
    if count > u16::MAX as usize {
        return Err(format!(
            "too many entries for a standard ZIP file ({count}; the limit is {})",
            u16::MAX
        ));
    }
    Ok(())
}

/// Zip `dir` (kept as the top-level folder, like the old backends) into
/// `dest`. In `store` mode files are hashed and then streamed straight into
/// the archive; otherwise each file is deflated in parallel into a bounded
/// temporary shard and the shards are streamed into place in order.
pub fn zip_dir(dir: &Path, dest: &Path, store: bool, progress: Progress) -> Result<(), String> {
    let mut entries = Vec::new();
    let parent = dir.parent().unwrap_or(Path::new("/")).to_path_buf();
    collect(dir, &parent, &mut entries)?;
    let count = entries.len();
    validate_entry_count(count)?;

    let total: u64 = entries
        .iter()
        .map(|entry| match &entry.kind {
            EntryKind::File => fs::symlink_metadata(&entry.path)
                .map(|m| m.len())
                .unwrap_or(0),
            EntryKind::Symlink(target) => target.as_os_str().len() as u64,
        })
        .sum();
    let done = Arc::new(AtomicU64::new(0));
    let last_permille = Arc::new(AtomicU64::new(0));

    let shards = if store { None } else { Some(temp_dir()?) };

    let workers = threads().min(count.max(1));
    let chunk = count.div_ceil(workers);
    let parts: Vec<Part> = std::thread::scope(|scope| {
        let mut handles = Vec::new();
        for (chunk_index, slice) in entries.chunks(chunk.max(1)).enumerate() {
            let offset = chunk_index * chunk;
            let done = &done;
            let last_permille = &last_permille;
            let progress = &progress;
            let shard_dir = shards.as_ref().map(|d| d.0.as_path());
            handles.push(scope.spawn(move || -> Result<Vec<Part>, String> {
                let mut out = Vec::with_capacity(slice.len());
                for (i, entry) in slice.iter().enumerate() {
                    let index = offset + i;
                    match &entry.kind {
                        EntryKind::Symlink(target) => {
                            let bytes = target.as_os_str().to_string_lossy().into_owned().into_bytes();
                            let size = bytes.len() as u64;
                            let crc = crc32fast::hash(&bytes);
                            let finished = done.fetch_add(size, Ordering::Relaxed) + size;
                            report(finished, total, last_permille, progress);
                            out.push(Part {
                                rel: entry.rel.clone(),
                                method: 0,
                                crc,
                                size,
                                compressed_size: size,
                                // Unix symlink mode in the upper 16 bits.
                                external_attr: 0o120777u32 << 16,
                                body: Body::Memory(bytes),
                            });
                        }
                        EntryKind::File => {
                            if store {
                                let (crc, size) = hash_file_streaming(
                                    &entry.path,
                                    done,
                                    total,
                                    last_permille,
                                    progress,
                                )?;
                                out.push(Part {
                                    rel: entry.rel.clone(),
                                    method: 0,
                                    crc,
                                    size,
                                    compressed_size: size,
                                    external_attr: file_external_attr(&entry.path),
                                    body: Body::File(entry.path.clone()),
                                });
                            } else {
                                let shard = shard_dir
                                    .ok_or_else(|| "missing deflate shard directory".to_string())?
                                    .join(format!("{index}.part"));
                                let (crc, size, compressed_size) = deflate_file_to_shard(
                                    &entry.path,
                                    &shard,
                                    done,
                                    total,
                                    last_permille,
                                    progress,
                                )?;
                                out.push(Part {
                                    rel: entry.rel.clone(),
                                    method: 8,
                                    crc,
                                    size,
                                    compressed_size,
                                    external_attr: file_external_attr(&entry.path),
                                    body: Body::File(shard),
                                });
                            }
                        }
                    }
                }
                Ok(out)
            }));
        }
        let mut all = Vec::new();
        for handle in handles {
            all.extend(
                handle
                    .join()
                    .map_err(|_| "zip worker panicked".to_string())??,
            );
        }
        Ok::<_, String>(all)
    })?;

    // Assemble the archive by hand: bodies are already hashed / deflated above,
    // so only headers and streamed bodies are written here.
    let mut out = BufWriter::with_capacity(
        WRITE_BUFFER,
        File::create(dest).map_err(|e| format!("create {}: {e}", dest.display()))?,
    );
    let mut central: Vec<u8> = Vec::new();
    let mut offset: u64 = 0;
    for part in &parts {
        let name = part.rel.as_bytes();
        if name.len() > u16::MAX as usize {
            return Err(format!("file name too long for ZIP: {}", part.rel));
        }
        let compressed_size = u32::try_from(part.compressed_size)
            .map_err(|_| zip64_error(&format!("{} is larger than 4 GB", part.rel)))?;
        let size =
            u32::try_from(part.size).map_err(|_| zip64_error(&format!("{} is larger than 4 GB", part.rel)))?;
        let local_offset = u32::try_from(offset).map_err(|_| zip64_error("archive offset"))?;

        let mut header = Vec::with_capacity(30 + name.len());
        header.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        header.extend_from_slice(&20u16.to_le_bytes());
        header.extend_from_slice(&0x0800u16.to_le_bytes());
        header.extend_from_slice(&part.method.to_le_bytes());
        header.extend_from_slice(&0u16.to_le_bytes());
        header.extend_from_slice(&0x21u16.to_le_bytes());
        header.extend_from_slice(&part.crc.to_le_bytes());
        header.extend_from_slice(&compressed_size.to_le_bytes());
        header.extend_from_slice(&size.to_le_bytes());
        header.extend_from_slice(&(name.len() as u16).to_le_bytes());
        header.extend_from_slice(&0u16.to_le_bytes());
        header.extend_from_slice(name);
        out.write_all(&header).map_err(|e| e.to_string())?;

        match &part.body {
            Body::Memory(bytes) => out.write_all(bytes).map_err(|e| e.to_string())?,
            Body::File(path) => {
                let mut source = BufReader::with_capacity(
                    COPY_BUFFER,
                    File::open(path).map_err(|e| format!("reopen {}: {e}", path.display()))?,
                );
                io::copy(&mut source, &mut out).map_err(|e| e.to_string())?;
            }
        }

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        // Version made by: Unix (3) in the upper byte so external_attr's mode
        // (including the symlink bit) is honoured.
        central.extend_from_slice(&0x0314u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0x0800u16.to_le_bytes());
        central.extend_from_slice(&part.method.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0x21u16.to_le_bytes());
        central.extend_from_slice(&part.crc.to_le_bytes());
        central.extend_from_slice(&compressed_size.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&(name.len() as u16).to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&part.external_attr.to_le_bytes());
        central.extend_from_slice(&local_offset.to_le_bytes());
        central.extend_from_slice(name);

        offset = offset
            .checked_add(header.len() as u64 + part.compressed_size)
            .ok_or_else(|| zip64_error("archive offset"))?;
    }

    let central_size = u32::try_from(central.len()).map_err(|_| zip64_error("central directory"))?;
    let central_offset = u32::try_from(offset).map_err(|_| zip64_error("central directory offset"))?;
    out.write_all(&central).map_err(|e| e.to_string())?;
    let count16 = u16::try_from(parts.len()).map_err(|_| zip64_error("entry count"))?;
    let mut end = Vec::with_capacity(22);
    end.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    end.extend_from_slice(&0u16.to_le_bytes());
    end.extend_from_slice(&0u16.to_le_bytes());
    end.extend_from_slice(&count16.to_le_bytes());
    end.extend_from_slice(&count16.to_le_bytes());
    end.extend_from_slice(&central_size.to_le_bytes());
    end.extend_from_slice(&central_offset.to_le_bytes());
    end.extend_from_slice(&0u16.to_le_bytes());
    out.write_all(&end).map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;
    Ok(())
}

fn collect(dir: &Path, base: &Path, out: &mut Vec<Entry>) -> Result<(), String> {
    let mut children = Vec::new();
    for entry in fs::read_dir(dir).map_err(|e| format!("read {}: {e}", dir.display()))? {
        children.push(entry.map_err(|e| e.to_string())?.path());
    }
    children.sort();
    for path in children {
        let meta = fs::symlink_metadata(&path).map_err(|e| e.to_string())?;
        let file_type = meta.file_type();
        if file_type.is_dir() {
            collect(&path, base, out)?;
        } else if file_type.is_symlink() {
            let target = fs::read_link(&path).map_err(|e| e.to_string())?;
            let rel = relative_path(base, &path)?;
            out.push(Entry {
                path,
                rel,
                kind: EntryKind::Symlink(target),
            });
        } else if file_type.is_file() {
            let rel = relative_path(base, &path)?;
            out.push(Entry {
                path,
                rel,
                kind: EntryKind::File,
            });
        }
    }
    Ok(())
}

fn relative_path(base: &Path, path: &Path) -> Result<String, String> {
    Ok(path
        .strip_prefix(base)
        .map_err(|e| e.to_string())?
        .to_string_lossy()
        .to_string())
}

fn file_external_attr(path: &Path) -> u32 {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(meta) = fs::symlink_metadata(path) {
            let mode = 0o100000 | (meta.permissions().mode() & 0o7777);
            return mode << 16;
        }
    }
    let _ = path;
    0o100644u32 << 16
}

/// Reads `path` once in fixed chunks, hashing it and reporting progress.
fn hash_file_streaming(
    path: &Path,
    done: &AtomicU64,
    total: u64,
    last_permille: &AtomicU64,
    progress: &Progress,
) -> Result<(u32, u64), String> {
    let mut reader = BufReader::with_capacity(COPY_BUFFER, File::open(path).map_err(|e| e.to_string())?);
    let mut hasher = crc32fast::Hasher::new();
    let mut buf = vec![0u8; CHUNK];
    let mut size = 0u64;
    loop {
        let read = reader.read(&mut buf).map_err(|e| e.to_string())?;
        if read == 0 {
            break;
        }
        hasher.update(&buf[..read]);
        size += read as u64;
        let finished = done.fetch_add(read as u64, Ordering::Relaxed) + read as u64;
        report(finished, total, last_permille, progress);
    }
    Ok((hasher.finalize(), size))
}

/// Deflates `path` into `shard` in bounded chunks, returning (crc, size, compressed size).
fn deflate_file_to_shard(
    path: &Path,
    shard: &Path,
    done: &AtomicU64,
    total: u64,
    last_permille: &AtomicU64,
    progress: &Progress,
) -> Result<(u32, u64, u64), String> {
    use flate2::write::DeflateEncoder;

    let mut reader = BufReader::with_capacity(COPY_BUFFER, File::open(path).map_err(|e| e.to_string())?);
    let shard_file = File::create(shard).map_err(|e| e.to_string())?;
    let writer = BufWriter::with_capacity(WRITE_BUFFER, shard_file);
    let mut encoder = DeflateEncoder::new(writer, flate2::Compression::fast());
    let mut hasher = crc32fast::Hasher::new();
    let mut buf = vec![0u8; CHUNK];
    let mut size = 0u64;
    loop {
        let read = reader.read(&mut buf).map_err(|e| e.to_string())?;
        if read == 0 {
            break;
        }
        hasher.update(&buf[..read]);
        encoder.write_all(&buf[..read]).map_err(|e| e.to_string())?;
        size += read as u64;
        let finished = done.fetch_add(read as u64, Ordering::Relaxed) + read as u64;
        report(finished, total, last_permille, progress);
    }
    let mut writer = encoder.finish().map_err(|e| e.to_string())?;
    writer.flush().map_err(|e| e.to_string())?;
    drop(writer);
    let compressed_size = fs::metadata(shard).map_err(|e| e.to_string())?.len();
    Ok((hasher.finalize(), size, compressed_size))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(name: &str) -> Self {
            let dir = std::env::temp_dir().join(format!(
                "ppsign-archive-{name}-{}-{}",
                std::process::id(),
                TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn sample_tree(root: &Path) -> PathBuf {
        let payload = root.join("Payload");
        let app = payload.join("Demo.app");
        fs::create_dir_all(app.join("Frameworks")).unwrap();
        fs::write(app.join("Info.plist"), b"<plist/>").unwrap();
        fs::write(app.join("Big.bin"), vec![7u8; 700_000]).unwrap();
        fs::write(app.join("Frameworks/Empty"), b"").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink("Info.plist", app.join("Link.plist")).unwrap();
        payload
    }

    fn check_roundtrip(store: bool) {
        let dir = TestDir::new(if store { "store" } else { "deflate" });
        let payload = sample_tree(&dir.0);
        let zip = dir.0.join("out.zip");
        let progress = Arc::new(AtomicU64::new(0));
        let seen = progress.clone();
        let report: Progress = Some(Arc::new(move |fraction| {
            seen.fetch_max((fraction * 1000.0) as u64, Ordering::Relaxed);
        }));
        zip_dir(&payload, &zip, store, report).unwrap();
        assert_eq!(progress.load(Ordering::Relaxed), 1000);

        // The archive is valid for the zip crate too.
        let file = File::open(&zip).unwrap();
        let mut archive = zip::ZipArchive::new(file).unwrap();
        let names: Vec<String> = (0..archive.len())
            .map(|i| archive.by_index(i).unwrap().name().to_string())
            .collect();
        assert!(names.contains(&"Payload/Demo.app/Info.plist".to_string()));
        assert!(names.contains(&"Payload/Demo.app/Frameworks/Empty".to_string()));
        assert!(names.contains(&"Payload/Demo.app/Link.plist".to_string()), "{names:?}");

        let out = dir.0.join("extracted");
        let extract_progress = Arc::new(AtomicU64::new(0));
        let seen = extract_progress.clone();
        extract(
            &zip,
            &out,
            Some(Arc::new(move |fraction| {
                seen.fetch_max((fraction * 1000.0) as u64, Ordering::Relaxed);
            })),
        )
        .unwrap();
        assert_eq!(extract_progress.load(Ordering::Relaxed), 1000);
        let app = out.join("Payload/Demo.app");
        assert_eq!(fs::read(app.join("Info.plist")).unwrap(), b"<plist/>");
        assert_eq!(fs::read(app.join("Big.bin")).unwrap().len(), 700_000);
        assert_eq!(fs::read(app.join("Frameworks/Empty")).unwrap().len(), 0);
        #[cfg(unix)]
        {
            let meta = fs::symlink_metadata(app.join("Link.plist")).unwrap();
            assert!(meta.file_type().is_symlink());
            assert_eq!(
                fs::read_link(app.join("Link.plist")).unwrap(),
                PathBuf::from("Info.plist")
            );
        }
    }

    #[test]
    fn roundtrips_store_and_deflate_with_symlinks() {
        check_roundtrip(true);
        check_roundtrip(false);
    }

    #[test]
    fn refuses_more_entries_than_a_standard_zip_holds() {
        assert!(validate_entry_count(u16::MAX as usize).is_ok());
        assert!(validate_entry_count(u16::MAX as usize + 1).is_err());
    }

    /// Writes a tiny archive of `(name, body, is_link)` entries, all stored.
    fn write_entries(dir: &Path, entries: &[(&str, &[u8], bool)]) -> PathBuf {
        let path = dir.join("evil.zip");
        let file = File::create(&path).unwrap();
        let mut zip = zip::ZipWriter::new(file);
        for (name, body, is_link) in entries {
            if *is_link {
                zip.add_symlink(
                    *name,
                    std::str::from_utf8(body).unwrap(),
                    zip::write::SimpleFileOptions::default(),
                )
                .unwrap();
            } else {
                zip.start_file(
                    *name,
                    zip::write::SimpleFileOptions::default().unix_permissions(0o644),
                )
                .unwrap();
                zip.write_all(body).unwrap();
            }
        }
        zip.finish().unwrap();
        path
    }

    #[test]
    fn refuses_traversal_names() {
        let dir = TestDir::new("traversal");
        let zip = write_entries(&dir.0, &[("../evil.txt", b"x", false)]);
        let dest = dir.0.join("out");
        let error = extract(&zip, &dest, None).unwrap_err();
        assert!(error.contains("outside its folder"), "{error}");
        assert!(!dir.0.join("evil.txt").exists());
    }

    #[test]
    fn refuses_escaping_symlink() {
        let dir = TestDir::new("symlink");
        let zip = write_entries(
            &dir.0,
            &[
                ("Payload/link", b"../../outside", true),
                ("Payload/link/evil.txt", b"x", false),
            ],
        );
        let dest = dir.0.join("out");
        let error = extract(&zip, &dest, None).unwrap_err();
        assert!(error.contains("link"), "{error}");
        assert!(!dir.0.join("outside").exists());
    }

    #[test]
    fn refuses_writing_through_an_inside_link() {
        let dir = TestDir::new("through-link");
        let zip = write_entries(
            &dir.0,
            &[
                ("Payload/a", b"b", true),
                ("Payload/a/evil.txt", b"x", false),
            ],
        );
        let dest = dir.0.join("out");
        let error = extract(&zip, &dest, None).unwrap_err();
        assert!(error.contains("through a link"), "{error}");
    }

    #[test]
    fn refuses_link_escaping_through_dot_parts() {
        let dir = TestDir::new("dot-escape");
        let zip = write_entries(
            &dir.0,
            &[("./link", b"../outside", true)],
        );
        let dest = dir.0.join("out");
        let error = extract(&zip, &dest, None).unwrap_err();
        assert!(error.contains("link"), "{error}");
    }

    #[test]
    fn allows_relative_links_inside_the_archive() {
        let dir = TestDir::new("inside-link");
        let zip = write_entries(
            &dir.0,
            &[
                ("Payload/App.app/Versions/A/App", b"bin", false),
                ("Payload/App.app/App", b"Versions/A/App", true),
            ],
        );
        let dest = dir.0.join("out");
        extract(&zip, &dest, None).unwrap();
        let meta = fs::symlink_metadata(dest.join("Payload/App.app/App")).unwrap();
        assert!(meta.file_type().is_symlink());
    }

    #[test]
    fn empty_store_archive_is_valid() {
        let dir = TestDir::new("empty");
        let payload = dir.0.join("Payload");
        fs::create_dir_all(&payload).unwrap();
        let zip = dir.0.join("empty.zip");
        zip_dir(&payload, &zip, true, None).unwrap();
        let file = File::open(&zip).unwrap();
        let archive = zip::ZipArchive::new(file).unwrap();
        assert_eq!(archive.len(), 0);
    }
}
