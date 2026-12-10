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
    pub fn sweep(&self, live: &HashSet<String>) -> Result<()> {
        for shard in fs::read_dir(&self.0)? {
            let shard = shard?;
            let name = shard.file_name();
            let name = name.to_string_lossy();
            if name.len() == 2
                && name.bytes().all(|b| b.is_ascii_hexdigit())
                && shard.file_type()?.is_dir()
            {
                sweep_shard(&shard.path(), live)?;
            }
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

fn sweep_shard(path: &Path, live: &HashSet<String>) -> Result<()> {
    for file in fs::read_dir(path)? {
        let file = file?;
        let name = file.file_name();
        let name = name.to_string_lossy();
        let orphan = reclaimable(&name, live);
        if file.file_type()?.is_file() && orphan {
            fs::remove_file(file.path())?;
        }
    }
    Ok(())
}

fn reclaimable(name: &str, live: &HashSet<String>) -> bool {
    name.starts_with(".paste-") || (valid_hash(name) && !live.contains(name))
}
