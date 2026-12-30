//! Detect accidental damage before trusting a snapshot's offsets. This is
//! an integrity check for local cache files, not authentication.
use crate::index::HDR;

const CHECK: usize = HDR - 8;

pub fn seal(header: &mut [u8], sections: &[&[u8]]) {
    let value = checksum(header, sections);
    header[CHECK..HDR].copy_from_slice(&value.to_le_bytes());
}

pub fn valid(header: &[u8], sections: &[&[u8]]) -> bool {
    header.len() >= HDR && header[CHECK..HDR] == checksum(header, sections).to_le_bytes()
}

fn checksum(header: &[u8], sections: &[&[u8]]) -> u64 {
    sections.iter().fold(content_hash(&header[..CHECK]), |sum, bytes| sum.rotate_left(7) ^ content_hash(bytes))
}

/// A 64-bit hash of a file's bytes: files with the same hash are taken to
/// hold the same bytes (a million distinct files hold a collision about
/// once in 37 million indexes). Four multiply-fold lanes, 32 bytes a step.
pub fn content_hash(b: &[u8]) -> u64 {
    #[inline]
    fn mix(x: u64, y: u64) -> u64 {
        let m = x as u128 * y as u128;
        m as u64 ^ (m >> 64) as u64
    }
    const K: [u64; 4] = [0x9E37_79B9_7F4A_7C15, 0xC2B2_AE3D_27D4_EB4F, 0x1656_67B1_9E37_79F9, 0x85EB_CA77_C2B2_AE63];
    let word = |w: &[u8], i: usize| u64::from_le_bytes(w[i * 8..i * 8 + 8].try_into().unwrap());
    let mut s = [K[0] ^ b.len() as u64, K[1], K[2], K[3] ^ (b.len() as u64).rotate_left(32)];
    let mut step = |w: &[u8]| {
        let x = [word(w, 0), word(w, 1), word(w, 2), word(w, 3)];
        s = [mix(x[0] ^ K[0], x[1] ^ s[0]), mix(x[1] ^ K[1], x[0] ^ s[1]), mix(x[2] ^ K[2], x[3] ^ s[2]), mix(x[3] ^ K[3], x[2] ^ s[3])];
    };
    let (blocks, rem) = b.as_chunks::<32>();
    for w in blocks {
        step(w);
    }
    let mut last = [0u8; 32];
    last[..rem.len()].copy_from_slice(rem);
    step(&last);
    mix(mix(s[0] ^ K[1], s[2] ^ K[2]) ^ s[1], s[3] ^ K[0])
}
