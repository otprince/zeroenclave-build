//! Multi-device tests for Enclave Link against the in-memory remote (sync.md §11).

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::journal::{ItemKind, ItemMeta};
use crate::kdf::KdfParams;
use crate::link::engine::{Engine, LinkNotice};
use crate::link::remote::{MemoryRemote, Remote};
use crate::link::state::{Pause, Status};
use crate::store::Store;
use crate::vault::{ObjectRole, UnlockResult, Vault};

const PW: &str = "correct horse battery staple";
const HOUR: u64 = 60 * 60 * 1000;

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

/// One keychain key for every simulated device; the MAC binds it to each device id.
const TEST_DEVICE_KEY: [u8; 32] = [0x42; 32];

struct Device {
    dir: tempfile::TempDir,
    engine: Engine,
    vault: Option<Vault>,
}

impl Device {
    fn new(remote: &Arc<MemoryRemote>) -> Self {
        crate::link::state::set_device_key(TEST_DEVICE_KEY);
        let dir = tempfile::tempdir().unwrap();
        let r: Arc<dyn Remote> = remote.clone();
        Self {
            engine: Engine::new(dir.path(), r, "iPhone", None),
            dir,
            vault: None,
        }
    }

    fn root(&self) -> &Path {
        self.dir.path()
    }

    fn create(remote: &Arc<MemoryRemote>) -> Self {
        let mut d = Self::new(remote);
        let (v, _) = Vault::create(d.root(), PW, KdfParams::DEFAULT).unwrap();
        d.vault = Some(v);
        d
    }

    fn unlock(&mut self, pw: &str) -> bool {
        self.lock();
        match Vault::unlock(self.root(), pw, 1, 1).unwrap() {
            UnlockResult::Open(v) => {
                self.vault = Some(v);
                true
            }
            _ => false,
        }
    }

    fn lock(&mut self) {
        if let Some(v) = self.vault.take() {
            v.lock();
        }
    }

    fn v(&self) -> &Vault {
        self.vault.as_ref().expect("vault open")
    }

    fn sync_at(&self, at: u64) -> crate::link::engine::Report {
        self.engine.sync(self.vault.as_ref(), at).unwrap()
    }

    fn sync(&self) -> crate::link::engine::Report {
        self.sync_at(now())
    }

    fn import(&self, data: &[u8]) -> crate::journal::ItemId {
        let meta = ItemMeta {
            imported: 1,
            ..ItemMeta::default()
        };
        let mut s = self.v().begin_import(ItemKind::Photo, meta).unwrap();
        for (role, bytes) in [
            (ObjectRole::Original, data),
            (ObjectRole::ThumbSmall, &data[..1]),
        ] {
            let mut w = s.add_object(role).unwrap();
            w.write(bytes).unwrap();
            w.finish().unwrap();
        }
        s.commit().unwrap()
    }

    /// Items with their objects, as the open vault folds them.
    fn items(&self) -> BTreeMap<[u8; 16], BTreeSet<[u8; 16]>> {
        self.v()
            .items()
            .unwrap()
            .into_iter()
            .map(|it| (it.id.0, it.objects.values().copied().collect()))
            .collect()
    }

    fn has_all_objects(&self) -> bool {
        let store = Store::new(self.root());
        self.items()
            .values()
            .flatten()
            .all(|o| store.object_path(o).exists())
    }

    fn header(&self) -> Vec<u8> {
        std::fs::read(Store::new(self.root()).header_path()).unwrap()
    }
}

fn pair() -> (Arc<MemoryRemote>, Device, Device) {
    let remote = Arc::new(MemoryRemote::default());
    let a = Device::create(&remote);
    a.import(b"first photo");
    a.import(b"second photo");
    a.engine.enable(a.v(), false).unwrap();
    assert_eq!(a.sync().status, Status::Active);
    let mut b = Device::new(&remote);
    assert!(b.engine.remote_has_vault().unwrap());
    b.engine.join().unwrap();
    assert_eq!(b.engine.status(), Status::Joining);
    assert!(b.unlock(PW));
    let r = b.sync();
    assert_eq!(r.status, Status::Active);
    (remote, a, b)
}

#[test]
fn join_loads_the_vault_and_changes_flow_both_ways() {
    let (remote, a, b) = pair();
    assert_eq!(b.items(), a.items());
    assert!(b.has_all_objects());
    assert_eq!(b.sync().percent, 100);

    let id = b.import(b"from b");
    b.sync();
    assert!(a.sync().changed);
    assert_eq!(a.items(), b.items());

    // Permanent delete on A reaches B and the remote.
    let objects = a.items()[&id.0].clone();
    a.v().delete_items(&[id]).unwrap();
    a.sync();
    b.sync();
    assert!(!b.items().contains_key(&id.0));
    let store_b = Store::new(b.root());
    for o in &objects {
        assert!(!store_b.object_path(o).exists(), "deleted blob left on B");
        assert!(!remote.object_ids().contains(&crate::store::hex_id(o)));
    }
}

#[test]
fn password_change_reaches_a_locked_device() {
    let (_remote, a, mut b) = pair();
    b.lock();
    a.v()
        .change_password(PW, "new password one", KdfParams::DEFAULT)
        .unwrap();
    a.sync();
    assert_eq!(b.sync().status, Status::Active);
    assert!(!b.unlock(PW));
    assert!(b.unlock("new password one"));
    assert_eq!(b.items(), a.items());
}

#[test]
fn concurrent_changes_of_one_slot_merge_field_by_field() {
    let (remote, a, b) = pair();
    // Offline at the same time: A changes the password, B sets a duress password.
    remote.set_available(false);
    a.v()
        .change_password(PW, "password of a", KdfParams::DEFAULT)
        .unwrap();
    b.v().set_duress(PW, "duress of b").unwrap();
    assert_eq!(
        a.engine.sync(a.vault.as_ref(), now()).unwrap().status,
        Status::Paused(Pause::Unavailable)
    );
    remote.set_available(true);
    a.sync();
    let rb = b.sync();
    assert!(rb.notices.contains(&LinkNotice::PasswordChangedElsewhere));
    a.sync();
    b.sync();
    assert_eq!(a.header(), b.header(), "both devices converge");
    assert_eq!(remote.header_bytes().unwrap(), a.header());
    // Both changes survived.
    let mut c = Device::new(&remote);
    c.engine.join().unwrap();
    assert!(!c.unlock(PW));
    assert!(c.unlock("password of a"));
    assert!(b.v().is_duress_enabled() || a.v().is_duress_enabled());
}

#[test]
fn locked_conflict_unlocks_through_the_candidate() {
    let (remote, a, mut b) = pair();
    remote.set_available(false);
    a.v()
        .change_password(PW, "password of a", KdfParams::DEFAULT)
        .unwrap();
    b.v().set_duress(PW, "duress of b").unwrap();
    b.lock();
    remote.set_available(true);
    a.sync();
    let r = b.sync();
    assert!(r.conflict, "keyless merge cannot resolve slot 0");
    // The new password from A opens B through the held-back remote header.
    assert!(b.unlock("password of a"));
    b.sync();
    a.sync();
    assert_eq!(a.header(), b.header());
    assert!(!b.sync().conflict);
}

#[test]
fn missing_remote_files_heal_and_deletions_do_not() {
    let (remote, a, b) = pair();
    // A holds every object, also B's first segment, so the dropped one is A's to heal.
    a.sync();
    let ids = remote.object_ids();
    remote.fault_drop(&ids[0]);
    let t = now();
    a.sync_at(t);
    assert!(
        !remote.object_ids().contains(&ids[0]),
        "no heal before an hour"
    );
    a.sync_at(t + HOUR + 1);
    assert!(
        remote.object_ids().contains(&ids[0]),
        "healed by the owning vault"
    );
    b.sync();
    assert_eq!(a.items(), b.items());
}

#[test]
fn empty_remote_pauses_until_uploaded_again() {
    let (remote, a, b) = pair();
    remote.clear().unwrap();
    assert_eq!(a.sync().status, Status::Paused(Pause::DataMissing));
    assert_eq!(b.sync().status, Status::Paused(Pause::DataMissing));
    assert!(
        a.has_all_objects() && b.has_all_objects(),
        "nothing local is lost"
    );
    a.engine.upload_again().unwrap();
    assert_eq!(a.sync().status, Status::Active);
    b.engine.upload_again().unwrap();
    assert_eq!(b.sync().status, Status::Active);
    assert_eq!(a.items(), b.items());
    assert!(remote.header_bytes().is_some());
}

#[test]
fn replayed_header_is_undone_by_the_owner() {
    let (remote, a, mut b) = pair();
    let old = remote.header_bytes().unwrap();
    a.v()
        .change_password(PW, "newer password", KdfParams::DEFAULT)
        .unwrap();
    a.sync();
    b.sync();
    let current = a.header();
    // The remote plays back the old header.
    remote.fault_set_header(old.clone());
    a.sync();
    assert_eq!(
        remote.header_bytes().unwrap(),
        current,
        "the owner rejects the replay"
    );
    // A locked device that took the replay restores the current unit once the vault opens.
    remote.fault_set_header(old);
    b.lock();
    b.sync();
    assert!(
        b.unlock(PW),
        "keyless replay is accepted until the vault opens"
    );
    b.sync();
    assert_eq!(b.header(), current);
    assert!(!b.unlock(PW));
}

#[test]
fn inner_enclave_syncs_whole_pool_and_cleans_up_after_deletion() {
    let (_remote, a, mut b) = pair();
    let (slot, _) = a.v().create_inner(PW, "inner password").unwrap();
    assert_eq!(slot, 1);
    a.sync();
    b.sync();
    // B opens the Inner Enclave it never saw before (trust on first use).
    assert!(b.unlock("inner password"));
    assert!(!b.v().is_read_only());
    let secret = b.import(b"inner photo");
    b.sync();
    b.lock();
    assert!(b.unlock(PW));
    b.sync();
    a.sync();
    let pool_a = Store::new(a.root()).list_objects().unwrap().len();
    let pool_b = Store::new(b.root()).list_objects().unwrap().len();
    assert_eq!(
        pool_a, pool_b,
        "the whole pool syncs, whichever vault is open"
    );
    assert!(!a.items().contains_key(&secret.0));

    // The Inner Enclave deletes itself on B; A's main vault removes the leftovers.
    b.lock();
    assert!(b.unlock("inner password"));
    b.v().erase("inner password").unwrap();
    b.vault = None;
    b.sync();
    let t = now();
    a.sync_at(t);
    a.sync_at(t + 2 * 24 * HOUR);
    let view = a.v().link_view().unwrap();
    assert!(view.main_all_free);
    assert!(view
        .foreign
        .iter()
        .all(|x| !Store::new(a.root()).object_path(x).exists()));
    assert!(b.unlock(PW));
    b.sync();
    assert_eq!(a.items(), b.items());
}

#[test]
fn turning_off_everywhere_reaches_other_devices() {
    let (remote, a, mut b) = pair();
    b.lock();
    a.engine.disable(a.vault.as_ref(), true, now()).unwrap();
    assert_eq!(a.engine.status(), Status::Off);
    assert!(remote.object_ids().is_empty());
    assert_eq!(b.sync().status, Status::Paused(Pause::EndedElsewhere));
    assert!(b.unlock(PW));
    let r = b.sync();
    assert_eq!(r.status, Status::Off);
    assert!(r.notices.contains(&LinkNotice::EndedElsewhere));
    assert_eq!(b.items(), a.items(), "nothing local is deleted");
}

#[test]
fn turning_off_everywhere_skips_names_that_are_no_object_id() {
    let (remote, a, _b) = pair();
    remote.fault_put_object("ZZ-not-an-object-id", b"junk".to_vec());
    a.engine.disable(a.vault.as_ref(), true, now()).unwrap();
    assert_eq!(a.engine.status(), Status::Off);
    assert_eq!(remote.object_ids(), vec!["ZZ-not-an-object-id".to_owned()]);
    assert!(remote.header_bytes().is_none());
}

#[test]
fn local_only_count_names_changes_that_are_not_in_the_remote() {
    let (remote, _a, b) = pair();
    // The pass that joined wrote B's first segment after its upload step; the next one sends it.
    b.sync();
    assert_eq!(b.engine.local_only_count().unwrap(), 0);
    remote.set_available(false);
    b.import(b"only here");
    assert!(
        b.engine.local_only_count().is_err(),
        "unreachable remote is no answer"
    );
    remote.set_available(true);
    assert!(b.engine.local_only_count().unwrap() > 0);
    b.sync();
    assert_eq!(b.engine.local_only_count().unwrap(), 0);
}

#[test]
fn account_change_and_foreign_vault_pause() {
    let (remote, a, _b) = pair();
    remote.set_account(b"someone else".to_vec());
    assert_eq!(a.sync().status, Status::Paused(Pause::AccountChanged));
    remote.set_account(b"account".to_vec());
    assert_eq!(a.sync().status, Status::Active);

    let other = Arc::new(MemoryRemote::default());
    let x = Device::create(&other);
    x.engine.enable(x.v(), false).unwrap();
    x.sync();
    let y = Device::create(&other);
    assert_eq!(
        y.engine.enable(y.v(), false),
        Err(crate::error::Error::RemoteOccupied)
    );
    assert_eq!(x.sync().status, Status::Active);
    y.engine.enable(y.v(), true).unwrap();
    y.sync();
    assert_eq!(x.sync().status, Status::Paused(Pause::Replaced));
}

#[test]
fn garbage_objects_are_rejected() {
    let (remote, a, _b) = pair();
    remote.fault_put_object(&"ab".repeat(16), b"ZENO not really an object".to_vec());
    a.sync();
    assert!(!Store::new(a.root()).object_path(&[0xab; 16]).exists());
}

/// Small deterministic generator for the simulation.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

#[test]
fn simulation_converges_under_a_faulty_remote() {
    for seed in [0x5eed_u64, 0xc0ffee, 0xbad5eed] {
        let mut rng = Rng(seed);
        let (remote, a, b) = pair();
        let mut c = Device::new(&remote);
        c.engine.join().unwrap();
        assert!(c.unlock(PW));
        c.sync();
        let devices = [&a, &b, &c];
        let mut t = now();
        for step in 0..60 {
            let d = devices[rng.below(3) as usize];
            match rng.below(10) {
                0..=3 => {
                    d.import(format!("photo {seed} {step}").as_bytes());
                }
                4 => {
                    let items: Vec<_> = d.v().items().unwrap().into_iter().map(|i| i.id).collect();
                    if !items.is_empty() {
                        let pick = items[rng.below(items.len() as u64) as usize];
                        d.v().delete_items(&[pick]).unwrap();
                    }
                }
                5 => {
                    let items: Vec<_> = d.v().items().unwrap().into_iter().map(|i| i.id).collect();
                    if !items.is_empty() {
                        let pick = items[rng.below(items.len() as u64) as usize];
                        d.v().trash_items(&[pick], t).unwrap();
                    }
                }
                6 => {
                    // The remote loses a random file.
                    let ids = remote.object_ids();
                    if !ids.is_empty() {
                        remote.fault_drop(&ids[rng.below(ids.len() as u64) as usize]);
                    }
                }
                7 => remote.set_available(rng.below(2) == 0),
                _ => {}
            }
            t += rng.below(HOUR / 2);
            let _ = d.engine.sync(d.vault.as_ref(), t);
        }
        remote.set_available(true);
        for _ in 0..6 {
            t += 2 * HOUR;
            for d in devices {
                d.sync_at(t);
            }
        }
        assert_eq!(a.items(), b.items(), "seed {seed:x}");
        assert_eq!(a.items(), c.items(), "seed {seed:x}");
        for d in devices {
            assert!(d.has_all_objects(), "seed {seed:x}");
            assert_eq!(d.sync_at(t).percent, 100, "seed {seed:x}");
        }
    }
}

#[test]
fn adopt_moves_contents_and_resumes_without_duplicates() {
    let remote = Arc::new(MemoryRemote::default());
    let src = Device::create(&remote);
    let kept = src.import(b"kept photo");
    let trashed = src.import(b"trashed photo");
    src.v().trash_items(&[trashed], 5).unwrap();
    let album = src.v().create_album("Private").unwrap();
    src.v().add_to_album(album, &[kept]).unwrap();
    src.v().set_album_pin(album, Some("1234")).unwrap();
    let dst = Device::create(&Arc::new(MemoryRemote::default()));
    dst.import(b"already there");

    let mut seen = Vec::new();
    src.v()
        .link_adopt_into(dst.v(), |d, t| seen.push((d, t)))
        .unwrap();
    assert_eq!(seen.last(), Some(&(2, 2)));
    // A second run (as after a crash) adds nothing.
    src.v().link_adopt_into(dst.v(), |_, _| {}).unwrap();
    let items = dst.v().items().unwrap();
    assert_eq!(items.len(), 3);
    assert_eq!(
        items.iter().filter(|i| i.meta.trashed == Some(5)).count(),
        1
    );
    let albums = dst.v().albums().unwrap();
    assert_eq!(albums.len(), 1);
    assert_eq!(albums[0].id, album);
    assert!(albums[0].locked);
    assert!(
        dst.v().verify_album_pin(album, "1234").unwrap(),
        "lock code still valid"
    );
    assert_eq!(dst.v().album_items(album).unwrap().len(), 1);
    // New object ids, readable content.
    let moved = items
        .iter()
        .find(|i| i.albums.contains(&album))
        .expect("member");
    assert!(moved
        .objects
        .values()
        .all(|o| !src.items()[&kept.0].contains(o)));
    let orig = moved.objects[&ObjectRole::Original];
    assert_eq!(
        dst.v().open_object(orig).unwrap().read_all().unwrap(),
        b"kept photo"
    );
}

#[test]
fn reconnect_takes_the_shared_header_and_merges_objects() {
    let (remote, a, b) = pair();
    b.engine.disable(None, false, now()).unwrap();
    assert_eq!(b.engine.status(), Status::Off);
    assert!(b.engine.remote_matches_local().unwrap());
    assert!(!Device::create(&remote)
        .engine
        .remote_matches_local()
        .unwrap());
    a.v()
        .change_password(PW, "changed while b was off", KdfParams::DEFAULT)
        .unwrap();
    a.sync();
    let only_b = b.import(b"made while off");
    b.engine.enable(b.v(), false).unwrap();
    let r = b.sync();
    assert!(r.notices.contains(&LinkNotice::PasswordChangedElsewhere));
    a.sync();
    assert_eq!(
        a.header(),
        b.header(),
        "the shared header wins without a base"
    );
    assert!(
        a.items().contains_key(&only_b.0),
        "objects are merged as a union"
    );
    assert_eq!(a.items(), b.items());
}

#[test]
fn progress_is_reported_and_fetch_loads_one_object() {
    let remote = Arc::new(MemoryRemote::default());
    let a = Device::create(&remote);
    for i in 0..5 {
        a.import(format!("photo number {i}").as_bytes());
    }
    a.engine.enable(a.v(), false).unwrap();
    let seen = std::sync::Mutex::new(Vec::new());
    a.engine
        .sync_with_progress(a.vault.as_ref(), now(), &|p| seen.lock().unwrap().push(p))
        .unwrap();
    let seen = seen.into_inner().unwrap();
    assert_eq!(seen.last(), Some(&100));
    assert!(seen.windows(2).all(|w| w[0] <= w[1]), "monotonic: {seen:?}");

    let b = Device::new(&remote);
    b.engine.join().unwrap();
    let id = remote.object_ids()[0].clone();
    assert!(b.engine.fetch(&id).unwrap());
    assert!(Store::new(b.root())
        .object_path(&crate::store::parse_id(&id).unwrap())
        .exists());
    assert!(
        !b.engine.fetch(&"00".repeat(16)).unwrap(),
        "not in the remote"
    );
}
