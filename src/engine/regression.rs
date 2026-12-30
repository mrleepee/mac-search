//! Real files and production listing, indexing, publication and query code.
//! No whole-disk scan, system event stream or user index is required.
use super::*;
use std::fs;
use std::time::UNIX_EPOCH;

struct Fixture {
    root: PathBuf,
    shared: Arc<Shared>,
}

impl Fixture {
    fn new(name: &str) -> Self {
        let root = std::env::temp_dir().canonicalize().unwrap().join(format!("fsearch-phase0-{}-{name}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let home = root.join("home");
        fs::create_dir(&home).unwrap();
        fs::create_dir(root.join("content")).unwrap();
        fs::write(root.join(SKIPPED), b"").unwrap();
        let idx = Index::build(tests::above(&home), 100, 0, home.as_os_str().as_bytes());
        let (mut shared, _) = tests::owner(&root, idx);
        Arc::get_mut(&mut shared).unwrap().home = home.to_str().unwrap().into();
        Self { root, shared }
    }

    fn write(&self, name: &str, text: &str, millis: u64) {
        use std::io::Write;
        let mut file = fs::File::create(self.root.join("home").join(name)).unwrap();
        file.write_all(text.as_bytes()).unwrap();
        file.set_modified(UNIX_EPOCH + Duration::from_millis(1_700_000_000_000 + millis)).unwrap();
        drop(file);
        self.relist();
    }

    fn relist(&self) {
        self.shared.live.write().unwrap().as_mut().unwrap().apply_dir(self.shared.home.as_bytes(), false);
    }

    fn sync(&self) -> std::io::Result<()> {
        let h = self.shared.home.as_bytes();
        sync(&self.shared, pool(), h, &[], &[h.to_vec()])
    }

    fn reopened(&self) -> Content {
        Content::open_shared(self.root.join("content"))
    }

    fn checkpoint(&self) {
        let mut g = self.shared.live.write().unwrap();
        let base = Index::build(g.as_ref().unwrap().to_listings(), 101, 1, self.shared.home.as_bytes());
        let path = self.root.join("index.bin");
        base.save(&path).unwrap();
        *g = Some(Live::new(Index::load(&path).unwrap()));
    }

    fn wait(&self, done: impl Fn() -> bool) {
        let end = Instant::now() + Duration::from_secs(10);
        while !done() {
            assert!(Instant::now() < end, "worker timed out");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn grep(term: &str) -> Grep {
    let mut g = Grep::new(term, crate::GrepMode::Literal).unwrap();
    g.budget = None;
    g
}

#[test]
fn same_size_edits_survive_dirty_search_compaction_and_restart() {
    let f = Fixture::new("edits");
    f.write("a.txt", "original\n", 100);
    f.checkpoint();
    f.sync().unwrap();
    let s = &f.shared;
    let h = s.home.as_bytes();
    let q = Query::parse("", &s.home).unwrap();
    let path = f.root.join("home/a.txt");
    assert_eq!(f.reopened().search(&grep("original"), &q).files.len(), 1);
    // Exercise both transitions, from the mapped base and from the overlay.
    for (text, ms) in [("modified", 400), ("replaced", 700)] {
        f.write("a.txt", &format!("{text}\n"), ms);
        let g = grep(text);
        assert_eq!(content::grep_file(&g, path.as_os_str().as_bytes()).files.len(), 1);
        let wants = content::wanted_now(s.live.read().unwrap().as_ref().unwrap(), h, &[(h.to_vec(), false)]);
        s.dirty.mark(&s.content.read().unwrap(), wants);
        let fresh = s.dirty.files(&q);
        assert_eq!(fresh.len(), 1);
        assert_eq!(s.content.read().unwrap().search_with(&g, &q, &fresh).files.len(), 1);
        f.sync().unwrap();
        let saved = f.reopened();
        assert_eq!(saved.docs(), 1);
        assert_eq!(saved.search(&g, &q).files.len(), 1);
    }
    f.checkpoint();
    let live = s.live.read().unwrap();
    let wants = content::wants(live.as_ref().unwrap(), h, &[], &[h.to_vec()]);
    assert!(f.reopened().prepare(wants).is_empty());
}

#[test]
fn failed_merge_keeps_the_previous_generation() {
    let f = Fixture::new("merge");
    f.write("a.txt", "needle\n", 100);
    f.sync().unwrap();
    let mut c = f.shared.content.write().unwrap();
    let old = c.segs[0].id;
    let id = c.alloc_id();
    let merged = content::merge(&c.dir, id, &c.segments(&[old])).unwrap();
    // Simulate interruption between writing the replacement and publishing it.
    assert_eq!(f.reopened().segs[0].id, old);
    fs::create_dir(c.dir.join("manifest.tmp")).unwrap();
    assert!(c.replace(&[old], merged).is_err());
    assert_eq!(c.segs[0].id, old);
    assert_eq!(f.reopened().segs[0].id, old);
    assert!(content::seg_path(&c.dir, old).is_file());
    fs::remove_dir(c.dir.join("manifest.tmp")).unwrap();
    let id = c.alloc_id();
    let merged = content::merge(&c.dir, id, &c.segments(&[old])).unwrap();
    c.replace(&[old], merged).unwrap();
    assert_eq!(f.reopened().segs[0].id, id);
    assert!(!content::seg_path(&c.dir, old).exists());
}

#[test]
fn failed_publication_rolls_back_replacements_and_deletions() {
    let f = Fixture::new("rollback");
    f.write("a.txt", "original\n", 100);
    f.write("b.txt", "retained\n", 100);
    f.sync().unwrap();
    f.write("a.txt", "modified\n", 200);
    let blocked = f.root.join("content/manifest.tmp");
    fs::create_dir(&blocked).unwrap();
    assert!(f.sync().is_err());
    assert_eq!(f.shared.content.read().unwrap().docs(), 2);
    assert_eq!(f.reopened().docs(), 2);
    assert_eq!(f.reopened().segs.len(), 1);
    fs::remove_dir(&blocked).unwrap();
    f.sync().unwrap();
    assert_eq!(f.reopened().docs(), 2);
    fs::remove_file(f.root.join("home/a.txt")).unwrap();
    f.relist();
    fs::create_dir(&blocked).unwrap();
    assert!(f.sync().is_err());
    assert_eq!(f.reopened().docs(), 2);
    fs::remove_dir(blocked).unwrap();
    f.sync().unwrap();
    assert_eq!(f.reopened().docs(), 1);
}

#[test]
fn failed_build_reports_pending_and_retries_without_an_event() {
    let f = Fixture::new("retry");
    f.write("a.txt", "original\n", 100);
    f.sync().unwrap();
    f.write("a.txt", "modified\n", 200);
    let blocked = f.root.join("content/seg-000002.tmp");
    fs::create_dir(&blocked).unwrap();
    let s = f.shared.clone();
    let (tx, rx) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || content_loop(&s, rx));
    let engine = Engine { s: f.shared.clone() };
    f.wait(|| engine.status().content_error.is_some());
    assert_eq!(engine.status().content_pending, 1);
    assert_eq!(f.reopened().docs(), 1);
    let q = Query::parse("", engine.home()).unwrap();
    let (found, indexed) = engine.grep(&q, &grep("modified")).unwrap();
    assert!(!indexed);
    assert_eq!(found.files.len(), 1);
    fs::remove_dir(blocked).unwrap();
    f.wait(|| engine.status().content_error.is_none());
    assert_eq!(engine.status().content_pending, 0);
    assert_eq!(f.reopened().search(&grep("modified"), &q).files.len(), 1);
    drop(tx);
    worker.join().unwrap();
}

#[test]
fn follower_skips_backlog_and_reconciles_on_takeover() {
    let f = Fixture::new("follow");
    let s = &f.shared;
    s.owner.store(false, Ordering::Relaxed);
    f.write("a.txt", "awaiting takeover\n", 100);
    for i in 0..10_000 {
        s.queue_content((vec![format!("/h/{i}").into_bytes()], vec![]));
    }
    assert_eq!(s.content_rx.lock().unwrap().as_ref().unwrap().try_iter().count(), 0);
    assert!(try_upgrade(s));
    f.wait(|| s.content_ready.load(Ordering::Acquire));
    assert_eq!(f.reopened().docs(), 1);
}

#[test]
fn damaged_snapshots_are_rejected() {
    let f = Fixture::new("damage");
    f.write("a.txt", "original\n", 100);
    f.checkpoint();
    f.sync().unwrap();
    let name = f.root.join("index.bin");
    let segment = content::seg_path(&f.root.join("content"), 1);
    for path in [&name, &segment] {
        let original = fs::read(path).unwrap();
        for offset in [8, crate::index::HDR] {
            let mut bytes = original.clone();
            bytes[offset] ^= 0xff;
            // Never mutate an inode with a live mapping.
            let tmp = f.root.join("corrupt");
            fs::write(&tmp, bytes).unwrap();
            fs::rename(tmp, path).unwrap();
            if path == &name {
                assert!(Index::load(path).is_none());
            } else {
                assert_eq!(f.reopened().docs(), 0);
            }
        }
    }
}

#[test]
fn damaged_manifest_preserves_the_last_good_follower_view() {
    let f = Fixture::new("manifest");
    f.write("a.txt", "survives\n", 100);
    f.sync().unwrap();
    let s = &f.shared;
    s.owner.store(false, Ordering::Relaxed);
    s.follow();
    let path = f.root.join("content/manifest");
    let original = fs::read(&path).unwrap();
    let mut damaged = original.clone();
    damaged[0] ^= 1;
    let tmp = f.root.join("changed");
    fs::write(&tmp, damaged).unwrap();
    fs::rename(&tmp, &path).unwrap();
    assert!(Content::try_open_shared(path.parent().unwrap()).is_none());
    s.follow();
    assert_eq!(s.content.read().unwrap().docs(), 1);
    let reloaded = Content::open(path.parent().unwrap().to_path_buf());
    assert_eq!(reloaded.docs(), 0);
    fs::write(&path, original).unwrap();
    assert_eq!(f.reopened().docs(), 1);
}

#[test]
fn removing_the_original_keeps_content_referenced_by_a_copy() {
    let f = Fixture::new("dedup");
    let text = "identical searchable lines\n".repeat(25);
    f.write("a.txt", &text, 100);
    f.sync().unwrap();
    f.write("copy.txt", &text, 200);
    fs::remove_file(f.root.join("home/a.txt")).unwrap();
    f.relist();
    f.sync().unwrap();
    let c = f.reopened();
    let q = Query::parse("", &f.shared.home).unwrap();
    let files = c.search(&grep("searchable"), &q).files;
    assert_eq!(files.len(), 1);
    assert!(files[0].path.ends_with(b"/copy.txt"));
    fs::remove_file(f.root.join("home/copy.txt")).unwrap();
    f.relist();
    f.sync().unwrap();
    assert_eq!(f.reopened().docs(), 0);
    assert!(f.reopened().segs.is_empty());
}
