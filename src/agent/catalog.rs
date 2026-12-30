//! The pilot stores relative names and identities only. It cannot open the
//! personal index, reuse history, or broaden a request to an arbitrary path.
use std::collections::BTreeMap;
use std::ffi::{CStr, OsStr};
use std::fs::{File, Metadata, OpenOptions};
use std::io::{self, Read};
use std::os::fd::IntoRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};

const MAX_BYTES: u64 = 1 << 20;
type Identity = (u64, u64);
type Version = (Identity, u64, i64, i64, i64, i64);

fn identity(m: &Metadata) -> Identity {
    (m.dev(), m.ino())
}

fn version(m: &Metadata) -> Version {
    (identity(m), m.len(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec())
}

fn open(path: &Path, directory: bool) -> io::Result<File> {
    let flags = libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK | if directory { libc::O_DIRECTORY } else { 0 };
    OpenOptions::new().read(true).custom_flags(flags).open(path)
}

pub(super) fn allowed(path: &Path) -> bool {
    path.components().all(|c| {
        let Component::Normal(name) = c else { return false };
        let Some(s) = name.to_str() else { return false };
        let s = s.to_lowercase();
        s.is_ascii()
            && !s.starts_with('.')
            && !s.chars().any(char::is_control)
            && !matches!(s.as_str(), "target" | "node_modules" | "vendor" | "keychains" | "mail" | "library" | "private_keys")
            && !["credential", "secret", "password", "id_rsa", "id_ed25519", "token", ".env", ".pem", ".key", ".p12", ".pfx", ".kdbx"]
                .iter()
                .any(|needle| s.contains(needle))
    })
}

fn source(path: &Path) -> bool {
    matches!(path.extension().and_then(OsStr::to_str), Some("rs" | "swift" | "py" | "js" | "ts" | "go" | "java" | "c" | "h" | "cpp" | "md" | "txt"))
}

fn eligible(path: &Path, device: u64) -> Option<Version> {
    let m = path.symlink_metadata().ok()?;
    if !m.is_file() || m.dev() != device || m.nlink() != 1 || m.len() > MAX_BYTES {
        return None;
    }
    let file = open(path, false).ok()?;
    let stamp = version(&m);
    let current = || {
        let meta = file.metadata().ok()?;
        (meta.nlink() == 1 && version(&meta) == stamp).then_some(())
    };
    current()?;
    let mut text = String::new();
    (&file).take(MAX_BYTES + 1).read_to_string(&mut text).ok()?;
    if text.len() as u64 != m.len() || text.contains('\0') {
        return None;
    }
    text.make_ascii_lowercase();
    if ["private key-----", "password", "secret", "api_key", "api-key", "apikey", "access_token", "bearer ", "ghp_", "github_pat_", "akia", "sk-"]
        .iter()
        .any(|s| text.contains(s))
    {
        return None;
    }
    current()?;
    (version(&path.symlink_metadata().ok()?) == stamp).then_some(stamp)
}

// fdopendir consumes the descriptor on success. Keep traversal on the
// directory we checked even if a symlink is swapped in while enumerating.
fn entries(dir: File) -> io::Result<Vec<PathBuf>> {
    let fd = dir.into_raw_fd();
    // SAFETY: fd is exclusively owned here and is closed exactly once.
    unsafe {
        let stream = libc::fdopendir(fd);
        if stream.is_null() {
            let err = io::Error::last_os_error();
            libc::close(fd);
            return Err(err);
        }
        let mut names = Vec::new();
        loop {
            let item = libc::readdir(stream);
            if item.is_null() {
                break;
            }
            let bytes = CStr::from_ptr((*item).d_name.as_ptr()).to_bytes();
            let name = Path::new(OsStr::from_bytes(bytes));
            if allowed(name) {
                names.push(name.to_owned());
            }
        }
        libc::closedir(stream);
        Ok(names)
    }
}

pub(super) struct Catalog {
    root: PathBuf,
    id: Identity,
    files: BTreeMap<PathBuf, Version>,
}

impl Catalog {
    pub(super) fn build(root: &Path, previous: Option<&Self>) -> io::Result<Self> {
        if !root.is_absolute()
            || root.parent().is_none()
            || root.canonicalize()?.as_os_str() != root.as_os_str()
            || root.components().skip(1).any(|c| !allowed(Path::new(c.as_os_str())))
        {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let file = open(root, true)?;
        let id = identity(&file.metadata()?);
        if previous.is_some_and(|old| old.id != id) {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let mut catalog = Self { root: root.into(), id, files: BTreeMap::new() };
        catalog.walk(file, Path::new(""), 0)?;
        Ok(catalog)
    }

    fn walk(&mut self, dir: File, scope: &Path, depth: usize) -> io::Result<()> {
        for name in entries(dir)? {
            let relative = scope.join(name);
            let path = self.root.join(&relative);
            let Ok(m) = path.symlink_metadata() else { continue };
            if m.dev() != self.id.0 || m.is_symlink() {
                continue;
            }
            if m.is_dir() && depth < 64 {
                if let Ok(child) = open(&path, true)
                    && identity(&child.metadata()?) == identity(&m)
                {
                    self.walk(child, &relative, depth + 1)?;
                }
            } else if source(&relative)
                && let Some(stamp) = eligible(&path, self.id.0)
            {
                self.files.insert(relative, stamp);
            }
        }
        Ok(())
    }

    pub(super) fn find(&self, scope: &Path, needle: &str) -> Vec<String> {
        if !allowed(scope) || !self.current() {
            return vec![];
        }
        let needle = needle.to_lowercase();
        let matches = self
            .files
            .iter()
            .filter(|(path, _)| path.starts_with(scope) && path.to_string_lossy().to_lowercase().contains(&needle))
            .filter(|(path, stamp)| eligible(&self.root.join(path), self.id.0) == Some(**stamp))
            .take(50)
            .map(|(path, _)| path.to_string_lossy().into_owned())
            .collect();
        if self.current() { matches } else { vec![] }
    }

    fn current(&self) -> bool {
        open(&self.root, true).and_then(|f| f.metadata()).is_ok_and(|m| identity(&m) == self.id)
    }
}
