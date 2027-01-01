use super::*;
use std::fs;
use std::os::unix::fs::symlink;
use std::sync::atomic::{AtomicUsize, Ordering};

struct Fixture(PathBuf);

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path =
            std::env::temp_dir().canonicalize().unwrap().join(format!("pilot-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir(&path).unwrap();
        for project in ["one", "two"] {
            fs::create_dir_all(path.join(project).join("src")).unwrap();
            fs::write(path.join(project).join(format!("src/{project}.rs")), "fn hello() {}").unwrap();
        }
        Self(path)
    }

    fn owner(&self) -> Owner {
        let mut owner = Owner::default();
        for project in ["one", "two"] {
            let root = self.0.join(project);
            owner.enrol(&root).unwrap();
            owner.assign(project, &root).unwrap();
        }
        owner
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

fn query(mut socket: &UnixStream, line: &str) -> Vec<String> {
    socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    writeln!(socket, "{line}").unwrap();
    let mut reply = String::new();
    BufReader::new(socket).read_line(&mut reply).unwrap();
    serde_json::from_str(&reply).unwrap()
}

const ALL: &str = r#"{"find":".rs"}"#;

#[test]
fn concurrent_connections_are_bound_to_owner_grants() {
    let fixture = Fixture::new();
    let owner = fixture.owner();
    assert!(owner.connect("unknown").is_err());
    std::thread::scope(|s| {
        for project in ["one", "two"] {
            let conn = owner.connect(project).unwrap();
            s.spawn(move || {
                for _ in 0..10 {
                    assert_eq!(query(&conn, ALL), [format!("src/{project}.rs")]);
                }
            });
        }
    });
}

#[test]
fn fail_closed_and_never_dispatch_to_personal_search() {
    let fixture = Fixture::new();
    let mut owner = fixture.owner();
    assert!(owner.enrol(Path::new("/")).is_err());
    assert!(owner.enrol(&fixture.0.join("one/src")).is_err());
    assert!(owner.assign("third", &fixture.0).is_err());
    let conn = owner.connect("one").unwrap();
    for line in [
        r#"{"find":"rs","scope":"/"}"#,
        r#"{"find":"rs","scope":"../two"}"#,
        r#"{"find":"rs","scope":"src/../src"}"#,
        r#"{"find":"rs","client":"two"}"#,
        r#"{"find":"rs","root":"two"}"#,
        r#"{"op":"read_document"}"#,
        r#"{"find":""}"#,
        "bad",
    ] {
        assert!(query(&conn, line).is_empty());
    }
    assert_eq!(query(&conn, r#"{"find":"RS","scope":"src"}"#), ["src/one.rs"]);
}

#[test]
fn no_link_or_secret_names_reach_the_catalog() {
    let fixture = Fixture::new();
    let root = fixture.0.join("one");
    let other = fixture.0.join("two/src/two.rs");
    symlink(other.parent().unwrap(), root.join("linked")).unwrap();
    symlink(&other, root.join("alias.rs")).unwrap();
    fs::hard_link(&other, root.join("hard.rs")).unwrap();
    fs::create_dir(root.join(".aws")).unwrap();
    for path in ["credentials.rs", "backup.pem.rs", ".env.rs", ".aws/config.rs", "api-token.rs"] {
        fs::write(root.join(path), "fn hello() {}").unwrap();
    }
    fs::write(root.join("ordinary.rs"), "API_KEY = 'synthetic'").unwrap();
    let owner = fixture.owner();
    assert_eq!(query(&owner.connect("one").unwrap(), ALL), ["src/one.rs"]);
    assert!(query(&owner.connect("two").unwrap(), ALL).is_empty());
    assert_eq!(fs::read_to_string(&other).unwrap(), "fn hello() {}");
}

#[test]
fn changed_files_disappear_before_refresh_and_replaced_roots_stay_closed() {
    let fixture = Fixture::new();
    let mut owner = fixture.owner();
    let conn = owner.connect("one").unwrap();
    let root = fixture.0.join("one");
    let file = root.join("src/one.rs");
    fs::write(&file, "password = 'synthetic'").unwrap();
    assert!(query(&conn, ALL).is_empty());
    owner.refresh(&root).unwrap();
    assert!(query(&conn, ALL).is_empty());
    fs::write(&file, "fn again() {}").unwrap();
    owner.refresh(&root).unwrap();
    assert_eq!(query(&conn, ALL), ["src/one.rs"]);
    fs::rename(&root, fixture.0.join("old")).unwrap();
    symlink(fixture.0.join("two"), &root).unwrap();
    assert!(owner.refresh(&root).is_err());
    assert!(query(&conn, ALL).is_empty());
    fs::remove_file(&root).unwrap();
    fs::create_dir(&root).unwrap();
    assert!(owner.refresh(&root).is_err());
}

#[test]
fn reassignment_revocation_and_shutdown_invalidate_existing_handles() {
    let fixture = Fixture::new();
    let mut owner = fixture.owner();
    let old = owner.connect("one").unwrap();
    owner.assign("one", &fixture.0.join("two")).unwrap();
    assert!(query(&old, ALL).is_empty());
    let new = owner.connect("one").unwrap();
    assert_eq!(query(&new, ALL), ["src/two.rs"]);
    owner.revoke("one");
    assert!(query(&new, ALL).is_empty());
    assert!(owner.connect("one").is_err());
    let conn = owner.connect("two").unwrap();
    drop(owner);
    assert!(query(&conn, ALL).is_empty());
}

#[test]
fn unenrol_closes_all_assignments_for_that_root_only() {
    let fixture = Fixture::new();
    let mut owner = fixture.owner();
    let root = fixture.0.join("one");
    owner.assign("guest", &root).unwrap();
    let guest = owner.connect("guest").unwrap();
    let other = owner.connect("two").unwrap();
    owner.unenrol(&root);
    assert!(query(&guest, ALL).is_empty());
    assert!(owner.connect("one").is_err());
    assert_eq!(query(&other, ALL), ["src/two.rs"]);
}
