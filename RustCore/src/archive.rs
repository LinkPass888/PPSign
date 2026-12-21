//! Parallel zip extraction and creation for IPAs. Entries are inflated /
//! deflated across threads; the old Swift Zip backend was single-threaded
//! minizip.

use std::fs::File;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

type Progress = Option<Arc<dyn Fn(f64) + Send + Sync>>;

fn threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .min(8)
}

/// Extract `zip_path` into `dest`, entries in parallel. `progress` gets
/// 0.0–1.0 by uncompressed bytes.
pub fn extract(zip_path: &Path, dest: &Path, progress: Progress) -> Result<(), String> {
    let file = File::open(zip_path).map_err(|e| format!("open {}: {e}", zip_path.display()))?;
    let mut archive =
        zip::ZipArchive::new(file).map_err(|e| format!("read {}: {e}", zip_path.display()))?;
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
                        let mut buf = Vec::with_capacity(entry.size() as usize);
                        entry.read_to_end(&mut buf).map_err(|e| e.to_string())?;
                        std::fs::write(&out, &buf).map_err(|e| e.to_string())?;
                        #[cfg(unix)]
                        if let Some(mode) = entry.unix_mode() {
                            use std::os::unix::fs::PermissionsExt;
                            let _ = std::fs::set_permissions(
                                &out,
                                std::fs::Permissions::from_mode(mode),
                            );
                        }
                    }
                    let finished = done.fetch_add(entry.size(), Ordering::Relaxed) + entry.size();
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

/// Zip `dir` (kept as the top-level folder, like the old backends) into
/// `dest`. Files are deflated in parallel into memory, then written out in
/// order. `store` skips compression.
pub fn zip_dir(
    dir: &Path,
    dest: &Path,
    store: bool,
    progress: Progress,
) -> Result<(), String> {
    let mut files: Vec<PathBuf> = Vec::new();
    collect(dir, &mut files)?;
    let total: u64 = files
        .iter()
        .filter_map(|f| f.metadata().ok().map(|m| m.len()))
        .sum();
    let done = Arc::new(AtomicU64::new(0));
    let parent = dir.parent().unwrap_or(Path::new("/")).to_path_buf();

    // Deflate each file in parallel to a raw stream; assemble after.
    let workers = threads().min(files.len().max(1));
    let chunk = files.len().div_ceil(workers);
    let compressed: Vec<(String, Vec<u8>, u32, u64)> = std::thread::scope(|scope| {
        let mut handles = Vec::new();
        for slice in files.chunks(chunk.max(1)) {
            let parent = &parent;
            let done = &done;
            let progress = &progress;
            handles.push(scope.spawn(move || -> Result<Vec<(String, Vec<u8>, u32, u64)>, String> {
                let mut out = Vec::new();
                for file in slice {
                    let rel = file
                        .strip_prefix(parent)
                        .map_err(|e| e.to_string())?
                        .to_string_lossy()
                        .to_string();
                    let data = std::fs::read(file).map_err(|e| e.to_string())?;
                    let crc = crc32(&data);
                    let size = data.len() as u64;
                    let body = if store {
                        data
                    } else {
                        deflate(&data)?
                    };
                    let finished = done.fetch_add(size, Ordering::Relaxed) + size;
                    if let (Some(cb), true) = (progress, total > 0) {
                        cb(finished as f64 / total as f64);
                    }
                    out.push((rel, body, crc, size));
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

    // Assemble the archive by hand: bodies are already deflated in
    // parallel above, so only headers are written here.
    let mut out = std::io::BufWriter::new(
        File::create(dest).map_err(|e| format!("create {}: {e}", dest.display()))?,
    );
    let method: u16 = if store { 0 } else { 8 };
    let mut central: Vec<u8> = Vec::new();
    let mut offset: u64 = 0;
    for (rel, body, crc, size) in &compressed {
        let name = rel.as_bytes();
        let mut header = Vec::with_capacity(30 + name.len());
        header.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        header.extend_from_slice(&20u16.to_le_bytes());
        header.extend_from_slice(&0x0800u16.to_le_bytes());
        header.extend_from_slice(&method.to_le_bytes());
        header.extend_from_slice(&0u16.to_le_bytes());
        header.extend_from_slice(&0x21u16.to_le_bytes());
        header.extend_from_slice(&crc.to_le_bytes());
        header.extend_from_slice(&(body.len() as u32).to_le_bytes());
        header.extend_from_slice(&(*size as u32).to_le_bytes());
        header.extend_from_slice(&(name.len() as u16).to_le_bytes());
        header.extend_from_slice(&0u16.to_le_bytes());
        header.extend_from_slice(name);
        out.write_all(&header).map_err(|e| e.to_string())?;
        out.write_all(body).map_err(|e| e.to_string())?;

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&0x0800u16.to_le_bytes());
        central.extend_from_slice(&method.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0x21u16.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&(body.len() as u32).to_le_bytes());
        central.extend_from_slice(&(*size as u32).to_le_bytes());
        central.extend_from_slice(&(name.len() as u16).to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u32.to_le_bytes());
        central.extend_from_slice(&(offset as u32).to_le_bytes());
        central.extend_from_slice(name);
        offset += (header.len() + body.len()) as u64;
    }
    out.write_all(&central).map_err(|e| e.to_string())?;
    let mut end = Vec::with_capacity(22);
    end.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    end.extend_from_slice(&0u16.to_le_bytes());
    end.extend_from_slice(&0u16.to_le_bytes());
    end.extend_from_slice(&(compressed.len() as u16).to_le_bytes());
    end.extend_from_slice(&(compressed.len() as u16).to_le_bytes());
    end.extend_from_slice(&(central.len() as u32).to_le_bytes());
    end.extend_from_slice(&(offset as u32).to_le_bytes());
    end.extend_from_slice(&0u16.to_le_bytes());
    out.write_all(&end).map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;
    Ok(())
}

fn collect(dir: &Path, out: &mut Vec<PathBuf>) -> Result<(), String> {
    for entry in std::fs::read_dir(dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let path = entry.path();
        if path.is_dir() && !path.is_symlink() {
            collect(&path, out)?;
        } else if path.is_file() {
            out.push(path);
        }
    }
    Ok(())
}

fn deflate(data: &[u8]) -> Result<Vec<u8>, String> {
    use flate2::write::DeflateEncoder;
    let mut encoder = DeflateEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(data).map_err(|e| e.to_string())?;
    encoder.finish().map_err(|e| e.to_string())
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xEDB8_8320 & (0u32.wrapping_sub(crc & 1)));
        }
    }
    !crc
}
