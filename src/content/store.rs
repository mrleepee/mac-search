//! Publish segment membership and tombstones as one generation. Readers
//! either load the entire generation or retry after a concurrent rename.
use super::{Content, Docs, Segment, seg_path};
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::Path;

pub(super) fn load(dir: &Path) -> Option<Vec<Segment>> {
    let bytes = fs::read(dir.join("manifest")).ok()?;
    let (tag, rows) = bytes.split_at_checked(8)?;
    if tag != crate::snapshot::content_hash(rows).to_le_bytes() {
        return None;
    }
    let rows: Vec<(u64, Vec<u64>)> = serde_json::from_slice(rows).ok()?;
    let mut seen = std::collections::HashSet::new();
    rows.into_iter()
        .map(|(id, dead)| {
            if id == u64::MAX || !seen.insert(id) {
                return None;
            }
            Segment::load(dir, id, dead)
        })
        .collect()
}

// Once rename succeeds we must use the new generation even if the final
// directory flush fails. In that case retain both sets of files for recovery.
fn publish<'a>(dir: &Path, segments: impl Iterator<Item = &'a Segment>) -> io::Result<bool> {
    let rows: Vec<_> = segments
        .map(|s| {
            let dead: &[u64] = if s.live_docs == s.ndocs { &[] } else { &s.dead };
            (s.id, dead)
        })
        .collect();
    let tmp = dir.join("manifest.tmp");
    let mut file = File::create(&tmp)?;
    let bytes = serde_json::to_vec(&rows)?;
    file.write_all(&crate::snapshot::content_hash(&bytes).to_le_bytes())?;
    file.write_all(&bytes)?;
    file.sync_all()?;
    let directory = File::open(dir)?;
    // Persist the segment renames before exposing their IDs.
    directory.sync_all()?;
    fs::rename(tmp, dir.join("manifest"))?;
    if let Err(e) = directory.sync_all() {
        eprintln!("content: retaining previous segments after directory sync failure: {e}");
        return Ok(false);
    }
    Ok(true)
}

impl Content {
    fn retire(&mut self, ids: &[u64], durable: bool) {
        if ids.is_empty() {
            return;
        }
        self.segs.retain(|s| !ids.contains(&s.id));
        if durable {
            for &id in ids {
                let _ = fs::remove_file(seg_path(&self.dir, id));
            }
        }
    }

    pub fn push(&mut self, seg: Segment) -> io::Result<()> {
        self.publish_update(&[], vec![seg])
    }

    /// Publish all replacements or none, including deletion-only diffs.
    pub fn commit(&mut self, todo: &Docs, built: Vec<Segment>) -> io::Result<()> {
        if built.iter().map(|s| s.ndocs).sum::<usize>() != todo.len() {
            return Err(io::Error::other("incomplete content batch"));
        }
        if todo.removals.is_empty() && built.is_empty() {
            return Ok(());
        }
        self.publish_update(&todo.removals, built)
    }

    fn publish_update(&mut self, removals: &[(usize, u32)], built: Vec<Segment>) -> io::Result<()> {
        // The caller holds the writer lock. Keep an undo list to avoid
        // cloning every posting list or relinking the full corpus per edit.
        let from = self.segs.len();
        let mut undo = Vec::new();
        for &(si, d) in removals {
            if self.segs[si].kill(d) {
                undo.push((si, d));
                if let Some((a, c)) = self.content_of(self.segs[si].doc_gid()[d as usize]) {
                    self.segs[a].refs.sub(c as usize);
                }
            }
        }
        for seg in built {
            let si = self.segs.len() as u32;
            self.gids.extend(seg.runs.iter().map(|&(c, g, n)| (g, n, si, c)));
            self.segs.push(seg);
            self.copies.push(Default::default());
            self.users.push(Vec::new());
            self.sources.push(Vec::new());
        }
        if self.segs.len() > from {
            self.gids.sort_unstable();
            self.link_docs(from);
        }
        // New docs may still refer to contents owned by a deleted doc.
        let empty: Vec<_> = self.segs.iter().filter(|s| s.live_docs == 0 && s.live_own() == 0).map(|s| s.id).collect();
        let active = self.segs.iter().filter(|s| !empty.contains(&s.id));
        match publish(&self.dir, active) {
            Ok(durable) => {
                if !empty.is_empty() {
                    self.retire(&empty, durable);
                    self.link();
                }
                Ok(())
            }
            Err(e) => {
                for seg in self.segs.drain(from..) {
                    let _ = fs::remove_file(seg_path(&self.dir, seg.id));
                }
                for (si, d) in undo {
                    let s = &mut self.segs[si];
                    s.dead[d as usize / 64] &= !(1 << (d % 64));
                    s.live_docs += 1;
                }
                self.link();
                Err(e)
            }
        }
    }

    /// Preserve the first input's ranking position. No old files can be
    /// removed while the committed manifest still references them.
    pub fn replace(&mut self, ids: &[u64], seg: Segment) -> io::Result<()> {
        let at = self.segs.iter().position(|s| ids.contains(&s.id)).ok_or_else(|| io::Error::other("missing merge inputs"))?;
        let next = self.segs[..at].iter().chain([&seg]).chain(self.segs[at..].iter().filter(|s| !ids.contains(&s.id)));
        let durable = publish(&self.dir, next).inspect_err(|_| {
            let _ = fs::remove_file(seg_path(&self.dir, seg.id));
        })?;
        self.retire(ids, durable);
        self.segs.insert(at, seg);
        self.link();
        Ok(())
    }
}
