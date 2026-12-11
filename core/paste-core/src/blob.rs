use crate::{PasteError, Result};
use std::{
    collections::HashSet,
    fs,
    io::Write,
    path::{Path, PathBuf},
};

#[derive(Clone)]
pub(crate) struct Blobs(PathBuf);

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
    /// The caller holds SQLite's IMMEDIATE write transaction through commit.
    pub fn put(&self, data: &[u8]) -> Result<String> {
        let hash = blake3::hash(data).to_hex().to_string();
        let path = self.path(&hash)?;
        if path.try_exists()? {
            return Ok(hash);
        }
        fs::create_dir_all(path.parent().expect("CAS shard"))?;
        #[cfg(unix)]
        fs::File::open(&self.0)?.sync_all()?;
        write_atomic(&path, data)?;
        Ok(hash)
    }
    pub fn put_optional(&self, data: Option<&[u8]>) -> Result<Option<String>> {
        data.map(|bytes| self.put(bytes)).transpose()
    }

    pub fn sweep(&self, live: &HashSet<String>) -> Result<()> {
        visit_entries(&self.0, |shard| {
            let name = shard.file_name();
            let name = name.to_string_lossy();
            if name.len() == 2
                && name.bytes().all(|b| b.is_ascii_hexdigit())
                && shard.file_type()?.is_dir()
            {
                sweep_shard(&shard.path(), live)?;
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

fn write_atomic(path: &Path, data: &[u8]) -> Result<()> {
    let shard = path.parent().expect("CAS shard");
    let mut tmp = tempfile::Builder::new()
        .prefix(".paste-")
        .tempfile_in(shard)?;
    tmp.write_all(data)?;
    tmp.as_file().sync_all()?;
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
        let result = blobs.sweep(&HashSet::new());
        assert!(flags("nouchg"));
        assert!(matches!(result, Err(PasteError::Io(_))));
        assert_eq!(
            paths.into_iter().filter(|p| p.exists()).collect::<Vec<_>>(),
            [locked]
        );
    }
}
