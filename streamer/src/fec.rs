//! Reed-Solomon erasure code over GF(256) (polynomial 0x11d) with a Cauchy matrix: `m` parity
//! shards let any `m` lost shards out of `k + m` be rebuilt. The Swift player has the same
//! matrix: parity row i, data column j is 1 / ((k + i) ^ j).
use std::sync::OnceLock;

struct Tables {
    exp: [u8; 512],
    log: [u8; 256],
}

fn tables() -> &'static Tables {
    static T: OnceLock<Tables> = OnceLock::new();
    T.get_or_init(|| {
        let mut exp = [0u8; 512];
        let mut log = [0u8; 256];
        let mut x = 1u16;
        for i in 0..255 {
            exp[i] = x as u8;
            log[x as usize] = i as u8;
            x <<= 1;
            if x & 0x100 != 0 {
                x ^= 0x11d;
            }
        }
        for i in 255..512 {
            exp[i] = exp[i - 255];
        }
        Tables { exp, log }
    })
}

pub fn mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 {
        return 0;
    }
    let t = tables();
    t.exp[t.log[a as usize] as usize + t.log[b as usize] as usize]
}

fn inv(a: u8) -> u8 {
    let t = tables();
    t.exp[255 - t.log[a as usize] as usize]
}

fn mul_add(out: &mut [u8], input: &[u8], c: u8) {
    if c == 0 {
        return;
    }
    let mut row = [0u8; 256];
    for (i, r) in row.iter_mut().enumerate() {
        *r = mul(i as u8, c);
    }
    for (o, i) in out.iter_mut().zip(input) {
        *o ^= row[*i as usize];
    }
}

fn coefficient(k: usize, parity: usize, data: usize) -> u8 {
    inv(((k + parity) as u8) ^ (data as u8))
}

/// The parity shards for `data`, whose shards all have the same length.
pub fn encode(data: &[&[u8]], m: usize) -> Vec<Vec<u8>> {
    let k = data.len();
    assert!(k > 0 && k + m <= 255);
    (0..m)
        .map(|i| {
            let mut p = vec![0u8; data[0].len()];
            for (j, d) in data.iter().enumerate() {
                mul_add(&mut p, d, coefficient(k, i, j));
            }
            p
        })
        .collect()
}

/// Rebuilds the missing data shards in place (`shards` is data then parity). False when there
/// are too few.
pub fn rebuild(shards: &mut [Option<Vec<u8>>], k: usize) -> bool {
    let missing: Vec<usize> = (0..k).filter(|&j| shards[j].is_none()).collect();
    if missing.is_empty() {
        return true;
    }
    let rows: Vec<usize> = (k..shards.len()).filter(|&i| shards[i].is_some()).take(missing.len()).collect();
    if rows.len() < missing.len() {
        return false;
    }
    let n = missing.len();
    // What each parity row says of the missing shards alone.
    let mut values: Vec<Vec<u8>> = rows
        .iter()
        .map(|&r| {
            let mut v = shards[r].clone().unwrap();
            for j in 0..k {
                if let Some(d) = &shards[j] {
                    mul_add(&mut v, d, coefficient(k, r - k, j));
                }
            }
            v
        })
        .collect();
    let mut a: Vec<Vec<u8>> =
        rows.iter().map(|&r| missing.iter().map(|&j| coefficient(k, r - k, j)).collect()).collect();
    for c in 0..n {
        let Some(p) = (c..n).find(|&r| a[r][c] != 0) else { return false };
        a.swap(c, p);
        values.swap(c, p);
        let f = inv(a[c][c]);
        for x in a[c].iter_mut() {
            *x = mul(*x, f);
        }
        for x in values[c].iter_mut() {
            *x = mul(*x, f);
        }
        for r in 0..n {
            if r != c && a[r][c] != 0 {
                let f = a[r][c];
                let (row, value) = (a[c].clone(), values[c].clone());
                mul_add(&mut a[r], &row, f);
                mul_add(&mut values[r], &value, f);
            }
        }
    }
    for (j, v) in missing.into_iter().zip(values) {
        shards[j] = Some(v);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn any_m_losses_are_rebuilt() {
        for (k, m) in [(1, 1), (5, 2), (20, 6), (128, 40)] {
            let data: Vec<Vec<u8>> = (0..k).map(|_| crate::random::<64>().to_vec()).collect();
            let parity = encode(&data.iter().map(|d| d.as_slice()).collect::<Vec<_>>(), m);
            for _ in 0..40 {
                let mut shards: Vec<Option<Vec<u8>>> = data.iter().chain(&parity).cloned().map(Some).collect();
                let mut lost = 0;
                while lost < m {
                    let i = u32::from_le_bytes(crate::random()) as usize % (k + m);
                    if shards[i].take().is_some() {
                        lost += 1;
                    }
                }
                assert!(rebuild(&mut shards, k));
                for j in 0..k {
                    assert_eq!(shards[j].as_ref().unwrap(), &data[j]);
                }
            }
        }
    }

    #[test]
    fn too_many_losses_are_refused() {
        let data = [vec![1u8; 8], vec![2; 8], vec![3; 8]];
        let parity = encode(&data.iter().map(|d| d.as_slice()).collect::<Vec<_>>(), 1);
        let mut shards = vec![None, None, Some(data[2].clone()), Some(parity[0].clone())];
        assert!(!rebuild(&mut shards, 3));
    }
}
#[cfg(test)]
#[test]
fn the_same_as_the_player() {
    // `FECTests.swift` has the same numbers.
    let data: Vec<Vec<u8>> = (0..5u8).map(|i| (0..8u8).map(|j| i * 40 + j * 3).collect()).collect();
    let p = encode(&data.iter().map(|d| d.as_slice()).collect::<Vec<_>>(), 3);
    assert_eq!(p, [[112, 19, 182, 104, 205, 174, 29, 250], [59, 212, 248, 211, 255, 16, 210, 191], [98, 3, 160, 151, 52, 85, 119, 97]]);
}
