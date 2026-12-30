//! Opt-in, isolated pilot. Only a trusted owner creates assignments and
//! hands the resulting connected socket to a client. No public listener.
mod catalog;
#[cfg(test)]
mod tests;

use catalog::Catalog;
use serde::Deserialize;
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock, Weak};
use std::time::Duration;

#[derive(Default)]
pub struct Owner {
    roots: HashMap<PathBuf, Arc<RwLock<Catalog>>>,
    assignments: HashMap<String, Arc<Assignment>>,
}

struct Assignment {
    catalog: Arc<RwLock<Catalog>>,
    active: RwLock<bool>,
}

impl Owner {
    /// Use a canonical, explicitly chosen workspace. Nested roots are
    /// rejected so a new workspace cannot implicitly inherit another.
    pub fn enrol(&mut self, root: &Path) -> io::Result<()> {
        if self.roots.keys().any(|p| root.starts_with(p) || p.starts_with(root)) {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        let catalog = Catalog::build(root, None)?;
        self.roots.insert(root.into(), Arc::new(RwLock::new(catalog)));
        Ok(())
    }

    pub fn unenrol(&mut self, root: &Path) {
        if let Some(catalog) = self.roots.remove(root) {
            self.assignments.retain(|_, grant| {
                if !Arc::ptr_eq(&grant.catalog, &catalog) {
                    return true;
                }
                *grant.active.write().unwrap() = false;
                false
            });
        }
    }

    pub fn refresh(&mut self, root: &Path) -> io::Result<()> {
        let slot = self.roots.get(root).ok_or(io::ErrorKind::PermissionDenied)?;
        let next = Catalog::build(root, Some(&slot.read().unwrap()))?;
        *slot.write().unwrap() = next;
        Ok(())
    }

    pub fn assign(&mut self, client: &str, root: &Path) -> io::Result<()> {
        self.revoke(client);
        let catalog = self.roots.get(root).ok_or(io::ErrorKind::PermissionDenied)?;
        if client.trim().is_empty() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        self.assignments.insert(client.into(), Arc::new(Assignment { catalog: catalog.clone(), active: RwLock::new(true) }));
        Ok(())
    }

    pub fn revoke(&mut self, client: &str) {
        if let Some(grant) = self.assignments.remove(client) {
            *grant.active.write().unwrap() = false;
        }
    }

    pub fn connect(&self, client: &str) -> io::Result<UnixStream> {
        let grant = Arc::downgrade(self.assignments.get(client).ok_or(io::ErrorKind::PermissionDenied)?);
        let (owner, agent) = UnixStream::pair()?;
        owner.set_write_timeout(Some(Duration::from_secs(1)))?;
        std::thread::Builder::new().spawn(move || {
            let _ = serve(owner, grant);
        })?;
        Ok(agent)
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        for grant in self.assignments.values() {
            *grant.active.write().unwrap() = false;
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Find {
    find: String,
    #[serde(default)]
    scope: PathBuf,
}

fn serve(socket: UnixStream, assignment: Weak<Assignment>) -> io::Result<()> {
    let mut input = BufReader::new(socket);
    loop {
        let mut line = Vec::new();
        std::io::Read::take(&mut input, 4097).read_until(b'\n', &mut line)?;
        if line.len() > 4096 || !line.ends_with(b"\n") {
            return Ok(());
        }
        let Some(grant) = assignment.upgrade() else {
            input.get_mut().write_all(b"[]\n")?;
            return Ok(());
        };
        let files = match serde_json::from_slice::<Find>(&line) {
            Ok(q) if !q.find.trim().is_empty() => grant.catalog.read().unwrap().find(&q.scope, &q.find),
            _ => Vec::new(),
        };
        let active = grant.active.read().unwrap();
        let mut reply = if *active { serde_json::to_vec(&files)? } else { b"[]".to_vec() };
        reply.push(b'\n');
        input.get_mut().write_all(&reply)?;
    }
}
