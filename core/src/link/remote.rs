//! The remote store behind Enclave Link (sync.md §3). Implemented by the platform (iCloud
//! Drive on iOS); dumb file operations without keys and without logic.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Mutex, MutexGuard, PoisonError};

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum RemoteError {
    #[error("remote storage is not available")]
    Unavailable,
    #[error("remote storage is full")]
    QuotaExceeded,
    #[error("not found on the remote storage")]
    NotFound,
    #[error("remote storage operation failed")]
    Failed,
}

pub type RemoteResult<T> = Result<T, RemoteError>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteHeader {
    pub bytes: Vec<u8>,
    /// Opaque version token for `put_header`.
    pub version: String,
    /// Unresolved conflict versions (iCloud), merged by the engine.
    pub conflicts: Vec<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PutHeader {
    Done {
        version: String,
    },
    /// The remote changed since `expected`; nothing was written.
    Stale,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteObject {
    /// 32 lowercase hex characters.
    pub id: String,
    pub size: u64,
    /// Last modification on the remote, Unix ms; 0 if unknown.
    pub modified_ms: u64,
}

pub trait Remote: Send + Sync {
    /// Stable opaque identity of the signed-in account for this store.
    fn account(&self) -> RemoteResult<Vec<u8>>;
    fn header(&self) -> RemoteResult<Option<RemoteHeader>>;
    fn put_header(&self, bytes: &[u8], expected: Option<&str>) -> RemoteResult<PutHeader>;
    fn delete_header(&self) -> RemoteResult<()>;
    fn list(&self) -> RemoteResult<Vec<RemoteObject>>;
    /// Asks for all these objects at once, before `download` takes them one by one, so the
    /// store can fetch in parallel (iCloud). Best effort.
    fn prefetch(&self, _ids: &[String]) -> RemoteResult<()> {
        Ok(())
    }
    /// Writes the complete object to `dest`.
    fn download(&self, id: &str, dest: &Path) -> RemoteResult<()>;
    /// Creates the object from `src`; never overwrites an existing one.
    fn upload(&self, id: &str, src: &Path) -> RemoteResult<()>;
    /// `NotFound` counts as success for the engine.
    fn delete(&self, id: &str) -> RemoteResult<()>;
    fn marker(&self) -> RemoteResult<Option<Vec<u8>>>;
    fn put_marker(&self, bytes: &[u8]) -> RemoteResult<()>;
    fn clear(&self) -> RemoteResult<()>;
}

#[derive(Debug, Default, Clone)]
struct Mem {
    account: Vec<u8>,
    available: bool,
    header: Option<(Vec<u8>, u64)>,
    conflicts: Vec<Vec<u8>>,
    objects: BTreeMap<String, (Vec<u8>, u64)>,
    marker: Option<Vec<u8>>,
    clock: u64,
    quota: Option<u64>,
}

/// In-memory remote for tests, previews and the simulation (sync.md §11). Every call is
/// immediately consistent; tests inject faults through the `fault_*` methods.
pub struct MemoryRemote {
    m: Mutex<Mem>,
}

impl Default for MemoryRemote {
    fn default() -> Self {
        Self::new(b"account".to_vec())
    }
}

impl MemoryRemote {
    pub fn new(account: Vec<u8>) -> Self {
        Self {
            m: Mutex::new(Mem {
                account,
                available: true,
                ..Mem::default()
            }),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Mem> {
        self.m.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn tick(m: &mut Mem) -> u64 {
        m.clock += 1;
        m.clock
    }

    pub fn set_available(&self, on: bool) {
        self.lock().available = on;
    }

    pub fn set_account(&self, account: Vec<u8>) {
        self.lock().account = account;
    }

    /// Total object bytes allowed; `None` = unlimited.
    pub fn set_quota(&self, bytes: Option<u64>) {
        self.lock().quota = bytes;
    }

    pub fn object_ids(&self) -> Vec<String> {
        self.lock().objects.keys().cloned().collect()
    }

    pub fn header_bytes(&self) -> Option<Vec<u8>> {
        self.lock().header.as_ref().map(|(b, _)| b.clone())
    }

    /// Removes an object behind the engine's back (lost file or attack).
    pub fn fault_drop(&self, id: &str) {
        self.lock().objects.remove(id);
    }

    /// Replaces the header without a version check (replay or foreign writer).
    pub fn fault_set_header(&self, bytes: Vec<u8>) {
        let mut m = self.lock();
        let v = Self::tick(&mut m);
        m.header = Some((bytes, v));
    }

    /// Adds an unresolved conflict version, as iCloud does after concurrent writes.
    pub fn fault_conflict(&self, bytes: Vec<u8>) {
        self.lock().conflicts.push(bytes);
    }

    /// Puts arbitrary bytes under an object name.
    pub fn fault_put_object(&self, id: &str, bytes: Vec<u8>) {
        let mut m = self.lock();
        let v = Self::tick(&mut m);
        m.objects.insert(id.to_owned(), (bytes, v));
    }

    /// Overrides the modification time of an object (Unix ms).
    pub fn fault_age(&self, id: &str, modified_ms: u64) {
        if let Some(o) = self.lock().objects.get_mut(id) {
            o.1 = modified_ms;
        }
    }

    fn up(&self) -> RemoteResult<MutexGuard<'_, Mem>> {
        let m = self.lock();
        if m.available {
            Ok(m)
        } else {
            Err(RemoteError::Unavailable)
        }
    }
}

impl Remote for MemoryRemote {
    fn account(&self) -> RemoteResult<Vec<u8>> {
        Ok(self.up()?.account.clone())
    }

    fn header(&self) -> RemoteResult<Option<RemoteHeader>> {
        let m = self.up()?;
        Ok(m.header.as_ref().map(|(b, v)| RemoteHeader {
            bytes: b.clone(),
            version: v.to_string(),
            conflicts: m.conflicts.clone(),
        }))
    }

    fn put_header(&self, bytes: &[u8], expected: Option<&str>) -> RemoteResult<PutHeader> {
        let mut m = self.up()?;
        let current = m.header.as_ref().map(|(_, v)| v.to_string());
        if current.as_deref() != expected {
            return Ok(PutHeader::Stale);
        }
        let v = Self::tick(&mut m);
        m.header = Some((bytes.to_vec(), v));
        m.conflicts.clear();
        Ok(PutHeader::Done {
            version: v.to_string(),
        })
    }

    fn delete_header(&self) -> RemoteResult<()> {
        let mut m = self.up()?;
        m.header = None;
        m.conflicts.clear();
        Ok(())
    }

    fn list(&self) -> RemoteResult<Vec<RemoteObject>> {
        let m = self.up()?;
        Ok(m.objects
            .iter()
            .map(|(id, (b, at))| RemoteObject {
                id: id.clone(),
                size: b.len() as u64,
                modified_ms: *at,
            })
            .collect())
    }

    fn download(&self, id: &str, dest: &Path) -> RemoteResult<()> {
        let data = self
            .up()?
            .objects
            .get(id)
            .map(|(b, _)| b.clone())
            .ok_or(RemoteError::NotFound)?;
        std::fs::write(dest, data).map_err(|_| RemoteError::Failed)
    }

    fn upload(&self, id: &str, src: &Path) -> RemoteResult<()> {
        let data = std::fs::read(src).map_err(|_| RemoteError::Failed)?;
        let mut m = self.up()?;
        if m.objects.contains_key(id) {
            return Ok(());
        }
        if let Some(q) = m.quota {
            let used: u64 = m.objects.values().map(|(b, _)| b.len() as u64).sum();
            if used + data.len() as u64 > q {
                return Err(RemoteError::QuotaExceeded);
            }
        }
        let v = Self::tick(&mut m);
        m.objects.insert(id.to_owned(), (data, v));
        Ok(())
    }

    fn delete(&self, id: &str) -> RemoteResult<()> {
        // Like the iCloud store: a name that is no object id cannot be addressed.
        if id.len() != 32
            || !id
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(RemoteError::Failed);
        }
        self.up()?
            .objects
            .remove(id)
            .map(|_| ())
            .ok_or(RemoteError::NotFound)
    }

    fn marker(&self) -> RemoteResult<Option<Vec<u8>>> {
        Ok(self.up()?.marker.clone())
    }

    fn put_marker(&self, bytes: &[u8]) -> RemoteResult<()> {
        self.up()?.marker = Some(bytes.to_vec());
        Ok(())
    }

    fn clear(&self) -> RemoteResult<()> {
        let mut m = self.up()?;
        m.header = None;
        m.conflicts.clear();
        m.objects.clear();
        m.marker = None;
        Ok(())
    }
}
