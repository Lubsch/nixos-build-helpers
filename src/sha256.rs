//! SHA-256 (FIPS 180-4), for the few KiB of boot entries.

/// The first 32 bits of the fractional parts of the first `N` primes' roots
const fn constants<const N: usize>(cube: bool) -> [u32; N] {
    let mut out = [0; N];
    let (mut n, mut prime) = (0, 2u128);
    while n < N {
        let mut divisor = 2;
        while divisor < prime && !prime.is_multiple_of(divisor) {
            divisor += 1;
        }
        if divisor == prime {
            // The largest root with root^2 <= prime * 2^64 (or root^3 <= prime * 2^96)
            let (mut root, mut bit) = (0u128, 1u128 << 36);
            while bit > 0 {
                let r = root | bit;
                let fits = if cube { r * r * r <= prime << 96 } else { r * r <= prime << 64 };
                if fits {
                    root = r;
                }
                bit >>= 1;
            }
            out[n] = root as u32;
            n += 1;
        }
        prime += 1;
    }
    out
}

const K: [u32; 64] = constants(true);
const START: [u32; 8] = constants(false);

/// As lowercase hexadecimal
pub fn hex(data: &[u8]) -> String {
    let mut padded = data.to_vec();
    padded.push(0x80);
    padded.resize(padded.len().next_multiple_of(64), 0);
    if data.len() % 64 >= 56 {
        padded.resize(padded.len() + 64, 0);
    }
    let end = padded.len() - 8;
    padded[end..].copy_from_slice(&(data.len() as u64 * 8).to_be_bytes());

    let mut state = START;
    for block in padded.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (w, bytes) in w.iter_mut().zip(block.as_chunks::<4>().0) {
            *w = u32::from_be_bytes(*bytes);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = (w[i - 16].wrapping_add(s0)).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let t1 = (h.wrapping_add(s1).wrapping_add((e & f) ^ (!e & g)))
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let t2 = s0.wrapping_add((a & b) ^ (a & c) ^ (b & c));
            (h, g, f, e) = (g, f, e, d.wrapping_add(t1));
            (d, c, b, a) = (c, b, a, t1.wrapping_add(t2));
        }
        for (s, x) in state.iter_mut().zip([a, b, c, d, e, f, g, h]) {
            *s = s.wrapping_add(x);
        }
    }
    state.iter().map(|x| format!("{x:08x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::hex;

    #[test]
    fn matches_sha256sum() {
        assert_eq!(hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(hex(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        // Every way the padding can end
        let all: String = (0..=200).map(|n| hex(&vec![b'x'; n])).collect();
        assert_eq!(hex(all.as_bytes()), ALL);
    }
    const ALL: &str = "75013a3fd49991ead9d8a57ea80485c088443c3406a0e8fa003ed57144041eb4";
}
