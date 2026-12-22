//! RS256 (RSASSA-PKCS1-v1_5 with SHA-256) signing with ring, for the runner's JWTs: the JIT runner's
//! client assertion and a GitHub App's JWT (docs/rust-net.md, "RS256"). The key comes as its parts,
//! as `.credentials_rsaparams` and a PEM's RSAPrivateKey both hold them; Zig reads those formats.
use ring::rand::SystemRandom;
use ring::rsa::{KeyPair, KeyPairComponents, PublicKeyComponents};
use ring::signature::RSA_PKCS1_SHA256;

/// An RSA private key's parts, big-endian. Leading zero bytes are allowed (.NET pads `d` to the
/// modulus's length and the CRT values to half of it).
#[repr(C)]
pub struct Key {
    pub n: *const u8,
    pub n_len: usize,
    pub e: *const u8,
    pub e_len: usize,
    pub d: *const u8,
    pub d_len: usize,
    pub p: *const u8,
    pub p_len: usize,
    pub q: *const u8,
    pub q_len: usize,
    pub dp: *const u8,
    pub dp_len: usize,
    pub dq: *const u8,
    pub dq_len: usize,
    pub qinv: *const u8,
    pub qinv_len: usize,
}

/// Why a signature was not made. The values are what `zr_net_rs256_sign` returns.
#[repr(isize)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// ring refused the key: its parts do not agree, it is not two-prime, its primes are not a
    /// multiple of 512 bits, its modulus is over 4096 bits or its public exponent under 65537.
    InvalidKey = -1,
    /// The modulus is under 2048 bits (rounded up to whole bytes, as ring counts).
    ModulusTooSmall = -2,
    /// `out` is shorter than the modulus.
    BufferTooSmall = -3,
}

/// The parts as ring takes them, leading zeros removed.
pub struct Parts<'a> {
    pub n: &'a [u8],
    pub e: &'a [u8],
    pub d: &'a [u8],
    pub p: &'a [u8],
    pub q: &'a [u8],
    pub dp: &'a [u8],
    pub dq: &'a [u8],
    pub qinv: &'a [u8],
}

unsafe fn bytes<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if n == 0 || p.is_null() {
        &[]
    } else {
        std::slice::from_raw_parts(p, n)
    }
}

fn trim(b: &[u8]) -> &[u8] {
    let zeros = b.iter().take_while(|&&x| x == 0).count();
    b.get(zeros..).unwrap_or(&[])
}

impl Key {
    /// # Safety
    /// Each pointer is valid for its length, or the length is 0.
    pub unsafe fn parts(&self) -> Parts<'_> {
        Parts {
            n: trim(bytes(self.n, self.n_len)),
            e: trim(bytes(self.e, self.e_len)),
            d: trim(bytes(self.d, self.d_len)),
            p: trim(bytes(self.p, self.p_len)),
            q: trim(bytes(self.q, self.q_len)),
            dp: trim(bytes(self.dp, self.dp_len)),
            dq: trim(bytes(self.dq, self.dq_len)),
            qinv: trim(bytes(self.qinv, self.qinv_len)),
        }
    }
}

/// Signs `msg` into the front of `out`: the signature's length, the modulus's in bytes. The key is
/// checked anew on each call (a JWT is signed about once an hour); nothing is kept.
pub fn sign(key: &Parts, msg: &[u8], out: &mut [u8]) -> Result<usize, Error> {
    if key.n.len() < 256 {
        return Err(Error::ModulusTooSmall);
    }
    let pair = KeyPair::from_components(&KeyPairComponents {
        public_key: PublicKeyComponents { n: key.n, e: key.e },
        d: key.d,
        p: key.p,
        q: key.q,
        dP: key.dp,
        dQ: key.dq,
        qInv: key.qinv,
    })
    .map_err(|_| Error::InvalidKey)?;
    let len = pair.public().modulus_len();
    let sig = out.get_mut(..len).ok_or(Error::BufferTooSmall)?;
    // PKCS#1 v1.5 takes no randomness; ring asks for a source all the same. A failure here is the
    // CRT result not checking out against `n` and `e`: `dP`, `dQ` or `qInv` do not belong to the key.
    pair.sign(&RSA_PKCS1_SHA256, &SystemRandom::new(), msg, sig).map_err(|_| Error::InvalidKey)?;
    Ok(len)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    // The throwaway 2048-bit key of runner/src/github/app.zig's tests (`test_pkcs1`).
    const N: &str = "a8a49b50ff01154c6c2aa54876e5b1b543f1981ac1e779d62855d95deca862da6d7fdc467a9b90025b4eca94f159bab9d2efbfc9d017467f5a0ad6ae9282199aa30f0280283215c22f5ce3e539dd9e51a3480105d645ba1d973b5079035e464fc8b673ccbbf8a64768ac26625c13250528979751be36453b56bc29c904471b3b9dcc80554c2ef6721ffbc63db573c55c78c318f4155b13e4f9e1c807cc6e7802f04c0ad09a8b83298fa03c040163ebdd6ee30f0af856b2d278e399b6cbb41484e90dfd614939168bc0a7333a03a5f9b714477ad15fdba4de25d91d53028e383d8a38021c468fbd3a75768222d0df232534ba9c3fd133c2830fca90a16e2fa423";
    const E: &str = "010001";
    const D: &str = "2830621b214a1ecb4193c023cec1da61ba395ee831817a5580f34483cf9c2942a889a9f2d9d12cb6830ff9d318d92b58915e353460f4cb061a6d2ed017760da7fe67db4eb3458c4de47f9c87ca0c7868382336ab2f6f1a7566cee9d48ceaf0929ee06c24443f7350dd2ef94ec36684920024701938dd320e7c13075a323cc7ce40386456e3ebca2a80c578a52c0a06bfb1b65be0c9f4b9e132f7ffddabcc92e0f4cbbaf743f81e78b28112a0cdbf71ce87e1348b0bb7f0a7c6787134dae1656d343e31332a42f73b8bdd7faddd23cceb11818e879b0dda663490e465cae3adb360daa0d5b9a822c68b2805935b016cd2079ee6abbd6c7370dea970482de3dfe1";
    const P: &str = "d2551448fb0871f0b0755582f2913210c6c352b1cdaedf51e2a11a3010ab0f19656f9d18cfbd0af9b72c530ec54b25885432347eb293a22020b31d6f0a78f62599226cd006036b46557582eec8c9e58b7ad7922043414edd4132d6cf8778ac021009dddf27f2a5d103dbf517a55e62ae24cf8ea6a71a2715f5f5e5cebb3fe2d9";
    const Q: &str = "cd424e104fed257f20203bc6634dcb6c9a0056a5d7fd718d357569a8fda70aab751503f1d5c41a5976aa711b41aa6f7dd353c6d767f88f78d3408580f58c489629bcfd59d5f9c025354840279d4fc497ad4b0f8530938f13c29a646ed6e265a99e35537909cc855a98259a657a0996f0384226e561f5669fd8c8ea651a87695b";
    const DP: &str = "c0d830d919110d26d9233b5bec7b23a42e1937e0bdecefe46c1db99d082b4e94c2642b6d6c4aaf9d754cb67a7c7a01d7951ad2f6b75494f95001e9a2bdbf5a2feecf9964c19eb0e4b3c6225e3ccaa023da657c1d088d0079ec2568beae3efdb6866e05776d711487273aace5194208c812081b8ac0fb418ae910a3bb80037b41";
    const DQ: &str = "3329e3eb8d00bfe8004a089c5b04794088e2acb68a3052adb035a430cb8967cf754fd7bbe05d11745b7000e19a6cb17ddbbf76411b5989e9c43ec108742c93ab5a9c114ae35b6dd9d87e39ffa5e6cc4a429803365ff56824b4cd675b7994d562825d2881733fd7bdcd4f123d593e2ab1965466fda67d5527631231db21d1bf21";
    const QINV: &str = "8383f0171402118d72e07b38f650a983f9f70e7d3e4e84495c43df89fdbf65c224570b2a8df70c726f00e9236ff3baee0f8fac88462712c6efe9937b17cfc144e59963ff65e906fadf0d57787a0870f848f68c3426e6010da0664d4965f627de16bc01f4ed375d085fa5c5a42931e2d113df4f2d07d0245eaa4d12971bc47a3c";
    // `printf header.payload | openssl dgst -sha256 -sign key.pem`: the scheme is deterministic.
    const SIG: &str = "5ec2db006b1bb25f2f7afd66cbcb607553c288b1b6bce18ae2eeba55d6ff05bb17e81d2a6997f867af280e03c8b5142e2e86b028d3c542e9b6dce510c4f391090d0dcb0d10dc5dea15bc90ccbf779f3895a71f3eeaa66c7aa6d904781be08294c1ed8c31ce61088be4f3dbeeb820005f37c6b4f39905561a4c06a5e579a2f09b74ceb9b2343ff7f3a755223c7b0f64f475292557d10f4bf203c3e849cea23ee50527db337835a5d2fb8de73999a214235577e66e66da6c1f7aa86ab264a9cf62be8d081c4888c44940dba099952a2b6f3eff32f9b6190db965c49b471c99d41934c499f79bbb543ca46651830a84197fcd14ce7c8e822af4e89512edebf3b66c";

    /// The key's parts, owned, in `Key`'s order.
    fn parts() -> [Vec<u8>; 8] {
        [N, E, D, P, Q, DP, DQ, QINV].map(unhex)
    }

    /// A `Key` over `p`, as Zig builds one.
    fn key(p: &[Vec<u8>; 8]) -> Key {
        let [n, e, d, pp, q, dp, dq, qinv] = p;
        Key {
            n: n.as_ptr(),
            n_len: n.len(),
            e: e.as_ptr(),
            e_len: e.len(),
            d: d.as_ptr(),
            d_len: d.len(),
            p: pp.as_ptr(),
            p_len: pp.len(),
            q: q.as_ptr(),
            q_len: q.len(),
            dp: dp.as_ptr(),
            dp_len: dp.len(),
            dq: dq.as_ptr(),
            dq_len: dq.len(),
            qinv: qinv.as_ptr(),
            qinv_len: qinv.len(),
        }
    }

    /// Through the C ABI, as Zig calls it: the signature, or the error's code.
    fn sign_abi(k: &Key, msg: &[u8], cap: usize) -> Result<Vec<u8>, isize> {
        let mut out = vec![0u8; cap];
        let r = unsafe { crate::zr_net_rs256_sign(k, msg.as_ptr(), msg.len(), out.as_mut_ptr(), out.len()) };
        if r < 0 {
            return Err(r);
        }
        out.truncate(r as usize);
        Ok(out)
    }

    #[test]
    fn signs_as_openssl_does() {
        let p = parts();
        assert_eq!(sign_abi(&key(&p), b"header.payload", 512), Ok(unhex(SIG)));
        // Exactly the modulus's length is room enough.
        assert_eq!(sign_abi(&key(&p), b"header.payload", 256), Ok(unhex(SIG)));
        // An empty message, given as a null pointer, as an empty Zig slice may be.
        let mut out = [0u8; 256];
        let r = unsafe { crate::zr_net_rs256_sign(&key(&p), std::ptr::null(), 0, out.as_mut_ptr(), out.len()) };
        assert_eq!(r, 256);
    }

    #[test]
    fn leading_zeros_are_allowed() {
        // .NET's RSAParameters: d padded to the modulus's length, the CRT values to half of it;
        // and a modulus with a sign byte, as DER writes one.
        let mut p = parts();
        p[0].insert(0, 0);
        p[1] = vec![0, 0, 1, 0, 1];
        for part in p.iter_mut().skip(2) {
            part.splice(0..0, [0, 0]);
        }
        assert_eq!(sign_abi(&key(&p), b"header.payload", 512), Ok(unhex(SIG)));
    }

    #[test]
    fn a_wrong_key_is_refused() {
        let msg = b"header.payload";
        // Every part changed in turn: ring checks each against the others, or the result of the
        // signing against `n` and `e`. Not `d`, which ring never uses (it signs with the CRT
        // values) and checks only for its size.
        for i in [0, 1, 3, 4, 5, 6, 7] {
            let mut p = parts();
            let last = p[i].len() - 1;
            p[i][last] ^= 2;
            assert_eq!(sign_abi(&key(&p), msg, 512), Err(Error::InvalidKey as isize), "part {i}");
        }
        // A part missing.
        for i in 0..8 {
            let mut p = parts();
            p[i].clear();
            let want = if i == 0 { Error::ModulusTooSmall } else { Error::InvalidKey };
            assert_eq!(sign_abi(&key(&p), msg, 512), Err(want as isize), "part {i}");
        }
        // A public exponent of 3.
        let mut p = parts();
        p[1] = vec![3];
        assert_eq!(sign_abi(&key(&p), msg, 512), Err(Error::InvalidKey as isize));
        // All null.
        let none = key(&Default::default());
        assert_eq!(sign_abi(&none, msg, 512), Err(Error::ModulusTooSmall as isize));
    }

    #[test]
    fn a_small_modulus_and_a_small_buffer_are_said() {
        let mut p = parts();
        p[0].truncate(255);
        assert_eq!(sign_abi(&key(&p), b"m", 512), Err(Error::ModulusTooSmall as isize));
        assert_eq!(sign_abi(&key(&parts()), b"m", 255), Err(Error::BufferTooSmall as isize));
        assert_eq!(sign_abi(&key(&parts()), b"m", 0), Err(Error::BufferTooSmall as isize));
    }
}
