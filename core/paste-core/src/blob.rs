use crate::{PasteError, Result};
use std::{
    collections::HashSet,
    fs,
    io::Write,
    path::{Path, PathBuf},
};

#[derive(Clone)]
pub(crate) struct Blobs(PathBuf);

/// A reader or publisher holds this through the last read or reference commit.
/// Always acquire it before the database mutex, never inside a transaction.
pub(crate) struct BlobAccess<'a> {
    store: &'a Blobs,
    _lock: fs::File,
}

impl Blobs {
    pub fn open(dir: &Path) -> Result<Self> {
        let root = dir.join("blobs");
        fs::create_dir_all(&root)?;
        Ok(Self(root))
    }
    pub fn path(&self, hash: &str) -> Result<PathBuf> {
        if !valid_hash(hash) {
            return Err(PasteError::InvalidInput("invalid blob hash".into()));
        }
        Ok(self.0.join(&hash[..2]).join(hash))
    }
    // A separate open file description per operation also coordinates concurrent
    // engines and processes. The lock file is never part of a CAS sweep.
    fn lock_file(&self) -> Result<fs::File> {
        Ok(fs::File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.0.with_file_name("blobs.lock"))?)
    }
    pub fn access(&self) -> Result<BlobAccess<'_>> {
        let file = self.lock_file()?;
        file.lock_shared()?;
        Ok(BlobAccess {
            store: self,
            _lock: file,
        })
    }

    pub fn sweep(&self, live: impl FnOnce() -> Result<HashSet<String>>) -> Result<()> {
        let file = self.lock_file()?;
        file.lock()?;
        // No publisher can create a reference between this snapshot and unlink.
        // The caller drops its database guard before returning the set.
        let live = live()?;
        visit_entries(&self.0, |shard| {
            let name = shard.file_name();
            let name = name.to_string_lossy();
            if name.len() == 2
                && name.bytes().all(|b| b.is_ascii_hexdigit())
                && shard.file_type()?.is_dir()
            {
                sweep_shard(&shard.path(), &live)?;
            }
            Ok(())
        })?;
        Ok(())
    }

    pub fn total_bytes(&self) -> Result<u64> {
        let mut total = 0u64;
        let entries = match fs::read_dir(&self.0) {
            Ok(entries) => entries,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(0),
            Err(error) => return Err(error.into()),
        };
        for entry in entries {
            let entry = match entry {
                Ok(entry) => entry,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error.into()),
            };
            let name = entry.file_name();
            let name = name.to_string_lossy();
            let file_type = match entry.file_type() {
                Ok(file_type) => file_type,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error.into()),
            };
            if name.len() == 2 && name.bytes().all(|b| b.is_ascii_hexdigit()) && file_type.is_dir()
            {
                total = total.saturating_add(shard_bytes(&entry.path())?);
            }
        }
        Ok(total)
    }
}

impl BlobAccess<'_> {
    pub fn put(&self, data: &[u8]) -> Result<String> {
        let hash = blake3::hash(data).to_hex().to_string();
        let path = self.store.path(&hash)?;
        if path.try_exists()? {
            return Ok(hash);
        }
        fs::create_dir_all(path.parent().expect("CAS shard"))?;
        #[cfg(unix)]
        fs::File::open(&self.store.0)?.sync_all()?;
        write_atomic(&path, data)?;
        Ok(hash)
    }

    pub fn put_optional(&self, data: Option<&[u8]>) -> Result<Option<String>> {
        data.map(|bytes| self.put(bytes)).transpose()
    }

    pub fn require_file(&self, hash: &str) -> Result<()> {
        if !self.store.path(hash)?.is_file() {
            return Err(PasteError::InvalidInput("favicon blob is missing".into()));
        }
        Ok(())
    }
}

fn write_atomic(path: &Path, data: &[u8]) -> Result<()> {
    let shard = path.parent().expect("CAS shard");
    let mut tmp = tempfile::Builder::new()
        .prefix(".paste-")
        .tempfile_in(shard)?;
    tmp.write_all(data)?;
    tmp.as_file().sync_all()?;
    // Concurrent publishers of a hash have identical data. On Windows replacing
    // the winner while its file handle is open can fail with ACCESS_DENIED.
    #[cfg(windows)]
    match tmp.persist_noclobber(path) {
        Ok(_) => {}
        Err(e) if e.error.kind() == std::io::ErrorKind::AlreadyExists && path.is_file() => {}
        Err(e) => return Err(e.error.into()),
    }
    #[cfg(not(windows))]
    tmp.persist(path).map_err(|e| e.error)?;
    #[cfg(unix)]
    fs::File::open(shard)?.sync_all()?;
    Ok(())
}

fn valid_hash(name: &str) -> bool {
    name.len() == 64
        && name
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[cfg(all(test, windows))]
#[test]
fn concurrent_publication_keeps_the_first_open_blob() {
    use std::os::windows::fs::OpenOptionsExt;

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("same-hash");
    write_atomic(&path, b"same bytes").unwrap();
    // Simulate the winning writer still holding the destination without
    // FILE_SHARE_DELETE as the second writer tries to publish its temp file.
    let first = fs::File::options()
        .read(true)
        .share_mode(1)
        .open(&path)
        .unwrap();
    write_atomic(&path, b"same bytes").unwrap();
    drop(first);
    assert_eq!(fs::read(&path).unwrap(), b"same bytes");
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
}

fn visit_entries(
    path: &Path,
    mut visit: impl FnMut(fs::DirEntry) -> std::io::Result<()>,
) -> std::io::Result<()> {
    let mut first_error = None;
    for entry in fs::read_dir(path)? {
        if let Err(error) = entry.and_then(&mut visit) {
            first_error.get_or_insert(error);
        }
    }
    first_error.map_or(Ok(()), Err)
}

fn sweep_shard(path: &Path, live: &HashSet<String>) -> std::io::Result<()> {
    visit_entries(path, |file| {
        let name = file.file_name();
        let name = name.to_string_lossy();
        let orphan = reclaimable(&name, live);
        if file.file_type()?.is_file() && orphan {
            fs::remove_file(file.path())?;
        }
        Ok(())
    })
}

fn reclaimable(name: &str, live: &HashSet<String>) -> bool {
    name.starts_with(".paste-") || (valid_hash(name) && !live.contains(name))
}

fn shard_bytes(path: &Path) -> std::io::Result<u64> {
    let mut total = 0u64;
    let entries = match fs::read_dir(path) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(error) => return Err(error),
    };
    for entry in entries {
        let entry = match entry {
            Ok(entry) => entry,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        let metadata = match entry.metadata() {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        if metadata.is_file() {
            total = total.saturating_add(metadata.len());
        }
    }
    Ok(total)
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::process::Command;

    #[test]
    fn immutable_orphan_does_not_block_other_deletions() {
        let dir = tempfile::tempdir().unwrap();
        let blobs = Blobs::open(dir.path()).unwrap();
        let shard = blobs.0.join("ab");
        fs::create_dir(&shard).unwrap();
        let paths: Vec<_> = (0..4).map(|i| shard.join(format!(".paste-{i}"))).collect();
        for path in &paths {
            fs::write(path, b"orphan").unwrap();
        }
        // Lock the first directory entry so early exit would leave the rest behind.
        let locked = fs::read_dir(&shard)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        let flags = |flag| {
            Command::new("/usr/bin/chflags")
                .arg(flag)
                .arg(&locked)
                .status()
                .unwrap()
                .success()
        };
        assert!(flags("uchg"));
        let result = blobs.sweep(|| Ok(HashSet::new()));
        assert!(flags("nouchg"));
        assert!(matches!(result, Err(PasteError::Io(_))));
        assert_eq!(
            paths.into_iter().filter(|p| p.exists()).collect::<Vec<_>>(),
            [locked]
        );
    }
}
