//! chomp-rt — hand-written runtime for the sol2rs-generated engine.
//!
//! Semantic ground rules (each verified against Solidity 0.8 / EVM):
//!
//! * Native Rust integers carry Solidity's checked arithmetic through the
//!   workspace-wide `overflow-checks = true`; a panic IS a revert.
//! * ruint's U256/I256 operators wrap silently in release builds even with
//!   overflow-checks on, so checked wide arithmetic is explicit ([`SolOps`])
//!   and unchecked wide arithmetic uses the `wrapping_*` intrinsics.
//! * Shifts follow EVM semantics: shift amounts >= bit-width yield 0 (or -1
//!   for arithmetic right shift of a negative value) instead of trapping.
//! * `abi_encode` reproduces Solidity `abi.encode` head/tail layout;
//!   `keccak256`/`sha256` return `B256`. Golden vectors in the tests below
//!   pin these against values computed by solc/viem.

use std::borrow::Cow;
use std::cell::Cell;
use std::collections::HashMap;
use std::hash::Hash;

pub use alloy_primitives::{Address, B256, I256, U256};

// ---------------------------------------------------------------------------
// Checked arithmetic for wide types (panic == revert)
// ---------------------------------------------------------------------------

pub trait SolOps: Sized {
    fn sol_add(self, rhs: Self) -> Self;
    fn sol_sub(self, rhs: Self) -> Self;
    fn sol_mul(self, rhs: Self) -> Self;
    fn sol_div(self, rhs: Self) -> Self;
    fn sol_rem(self, rhs: Self) -> Self;
}

/// `v` as a `u64`, if it fits.
#[inline(always)]
fn small(v: &U256) -> Option<u64> {
    let l = v.as_limbs();
    if l[1] | l[2] | l[3] == 0 { Some(l[0]) } else { None }
}

/// `v % m` for a nonzero one-limb divisor: rolls and percentages reduce a full hash by a small number.
#[inline]
fn rem_small(v: &U256, m: u64) -> u64 {
    let l = v.as_limbs();
    if let Some(v) = small(v) {
        return v % m;
    }
    if m <= u32::MAX as u64 {
        // Native 64-bit steps over 32-bit digits: no 128-by-64 division.
        return l.iter().rev().fold(0, |r, &d| {
            let hi = ((r << 32) | (d >> 32)) % m;
            ((hi << 32) | (d & 0xffff_ffff)) % m
        });
    }
    l.iter().rev().fold(0, |r, &d| ((((r as u128) << 64) | d as u128) % m as u128) as u64)
}

impl SolOps for U256 {
    #[inline(always)]
    fn sol_add(self, rhs: Self) -> Self {
        self.checked_add(rhs).expect("panic: arithmetic overflow (0x11)")
    }
    #[inline(always)]
    fn sol_sub(self, rhs: Self) -> Self {
        self.checked_sub(rhs).expect("panic: arithmetic underflow (0x11)")
    }
    #[inline(always)]
    fn sol_mul(self, rhs: Self) -> Self {
        // Most products are of small numbers; the wide multiply is several times slower.
        if let (Some(a), Some(b)) = (small(&self), small(&rhs)) {
            let product = a as u128 * b as u128;
            return U256::from_limbs([product as u64, (product >> 64) as u64, 0, 0]);
        }
        self.checked_mul(rhs).expect("panic: arithmetic overflow (0x11)")
    }
    #[inline(always)]
    fn sol_div(self, rhs: Self) -> Self {
        if let (Some(a), Some(b @ 1..)) = (small(&self), small(&rhs)) {
            return U256::from_limbs([a / b, 0, 0, 0]);
        }
        self.checked_div(rhs).expect("panic: division by zero (0x12)")
    }
    #[inline(always)]
    fn sol_rem(self, rhs: Self) -> Self {
        if let Some(b @ 1..) = small(&rhs) {
            return U256::from_limbs([rem_small(&self, b), 0, 0, 0]);
        }
        self.checked_rem(rhs).expect("panic: division by zero (0x12)")
    }
}

impl SolOps for I256 {
    #[inline(always)]
    fn sol_add(self, rhs: Self) -> Self {
        self.checked_add(rhs).expect("panic: arithmetic overflow (0x11)")
    }
    #[inline(always)]
    fn sol_sub(self, rhs: Self) -> Self {
        self.checked_sub(rhs).expect("panic: arithmetic overflow (0x11)")
    }
    #[inline(always)]
    fn sol_mul(self, rhs: Self) -> Self {
        self.checked_mul(rhs).expect("panic: arithmetic overflow (0x11)")
    }
    #[inline(always)]
    fn sol_div(self, rhs: Self) -> Self {
        self.checked_div(rhs).expect("panic: division overflow or by zero (0x11/0x12)")
    }
    #[inline(always)]
    fn sol_rem(self, rhs: Self) -> Self {
        // Solidity checked `%` only zero-checks the divisor: MIN % -1 is 0
        // (EVM SMOD), NOT a Panic 0x11 — only DIVISION overflows there.
        // alloy's checked_rem returns None for (MIN, -1), so wrap instead.
        if rhs.is_zero() {
            panic!("panic: division by zero (0x12)");
        }
        self.wrapping_rem(rhs)
    }
}

/// Checked native signed remainder with Solidity semantics: divisor 0 panics
/// (0x12), iN::MIN % -1 yields 0 (Rust's `%` would panic under overflow
/// checks; Solidity/EVM SMOD does not).
pub trait SolSignedRem: Copy {
    fn sol_srem(self, rhs: Self) -> Self;
}

macro_rules! impl_srem {
    ($($t:ty),*) => {$(
        impl SolSignedRem for $t {
            #[inline(always)]
            fn sol_srem(self, rhs: Self) -> Self {
                if rhs == 0 {
                    panic!("panic: division by zero (0x12)");
                }
                self.wrapping_rem(rhs)
            }
        }
    )*};
}
impl_srem!(i8, i16, i32, i64, i128);

#[inline(always)]
pub fn srem<T: SolSignedRem>(lhs: T, rhs: T) -> T {
    lhs.sol_srem(rhs)
}

// ---------------------------------------------------------------------------
// EVM shift semantics
// ---------------------------------------------------------------------------

pub trait SolShift: Sized {
    /// `self << amt` with EVM semantics: amt >= width yields 0.
    fn sol_shl(self, amt: u64) -> Self;
    /// `self >> amt`; logical for unsigned, arithmetic for signed
    /// (amt >= width yields 0, or -1 for negative signed values).
    fn sol_shr(self, amt: u64) -> Self;
}

macro_rules! impl_shift_unsigned {
    ($($t:ty),*) => {$(
        impl SolShift for $t {
            #[inline(always)]
            fn sol_shl(self, amt: u64) -> Self {
                if amt >= <$t>::BITS as u64 { 0 } else { self << amt }
            }
            #[inline(always)]
            fn sol_shr(self, amt: u64) -> Self {
                if amt >= <$t>::BITS as u64 { 0 } else { self >> amt }
            }
        }
    )*};
}
impl_shift_unsigned!(u8, u16, u32, u64, u128);

macro_rules! impl_shift_signed {
    ($($t:ty),*) => {$(
        impl SolShift for $t {
            #[inline(always)]
            fn sol_shl(self, amt: u64) -> Self {
                if amt >= <$t>::BITS as u64 { 0 } else { self << amt }
            }
            #[inline(always)]
            fn sol_shr(self, amt: u64) -> Self {
                if amt >= <$t>::BITS as u64 {
                    if self < 0 { -1 } else { 0 }
                } else {
                    self >> amt // Rust >> on signed ints is arithmetic
                }
            }
        }
    )*};
}
impl_shift_signed!(i8, i16, i32, i64, i128);

impl SolShift for U256 {
    #[inline(always)]
    fn sol_shl(self, amt: u64) -> Self {
        if amt >= 256 { U256::ZERO } else { self << (amt as usize) }
    }
    #[inline(always)]
    fn sol_shr(self, amt: u64) -> Self {
        if amt >= 256 { U256::ZERO } else { self >> (amt as usize) }
    }
}

impl SolShift for I256 {
    #[inline(always)]
    fn sol_shl(self, amt: u64) -> Self {
        if amt >= 256 {
            I256::ZERO
        } else {
            I256::from_raw(self.into_raw() << (amt as usize))
        }
    }
    #[inline(always)]
    fn sol_shr(self, amt: u64) -> Self {
        if amt >= 256 {
            if self.is_negative() { I256::MINUS_ONE } else { I256::ZERO }
        } else {
            self.asr(amt as usize)
        }
    }
}

/// Normalize a U256 shift amount: anything above u64::MAX is already >= any
/// width, so saturation preserves semantics.
#[inline(always)]
pub fn shift_amt(x: U256) -> u64 {
    if x > U256::from(u64::MAX) { u64::MAX } else { x.to::<u64>() }
}

// ---------------------------------------------------------------------------
// Exponentiation for native integers
// ---------------------------------------------------------------------------

pub trait SolPow: Copy {
    fn sol_pow_checked(self, exp: u64) -> Self;
    fn sol_pow_wrapping(self, exp: u64) -> Self;
}

macro_rules! impl_pow {
    ($($t:ty),*) => {$(
        impl SolPow for $t {
            fn sol_pow_checked(self, mut exp: u64) -> Self {
                // Exponentiation by squaring so degenerate bases (0/1) with
                // huge exponents terminate; checked_mul panics == revert.
                let mut base = self;
                let mut acc: $t = 1;
                while exp > 0 {
                    if exp & 1 == 1 {
                        acc = acc.checked_mul(base).expect("panic: exponentiation overflow (0x11)");
                    }
                    exp >>= 1;
                    if exp > 0 {
                        base = base.checked_mul(base).expect("panic: exponentiation overflow (0x11)");
                    }
                }
                acc
            }
            fn sol_pow_wrapping(self, mut exp: u64) -> Self {
                let mut base = self;
                let mut acc: $t = 1;
                while exp > 0 {
                    if exp & 1 == 1 {
                        acc = acc.wrapping_mul(base);
                    }
                    exp >>= 1;
                    if exp > 0 {
                        base = base.wrapping_mul(base);
                    }
                }
                acc
            }
        }
    )*};
}
impl_pow!(u8, u16, u32, u64, u128, i8, i16, i32, i64, i128);

#[inline(always)]
pub fn pow_checked<T: SolPow>(base: T, exp: u64) -> T {
    base.sol_pow_checked(exp)
}

#[inline(always)]
pub fn pow_wrapping<T: SolPow>(base: T, exp: u64) -> T {
    base.sol_pow_wrapping(exp)
}

// ---------------------------------------------------------------------------
// Conversions
// ---------------------------------------------------------------------------

/// Array/dynamic-index conversion; an impossible index panics (== the
/// out-of-bounds revert Solidity would produce).
#[inline(always)]
pub fn usize(x: U256) -> usize {
    x.to::<usize>()
}

/// Solidity `uintN(x)` for odd wide widths: truncate to the low `bits`.
#[inline(always)]
pub fn mask_bits(x: U256, bits: u32) -> U256 {
    debug_assert!(bits < 256);
    x & ((U256::from(1u8) << (bits as usize)) - U256::from(1u8))
}

/// Solidity `intN(x)` for odd wide widths: truncate then sign-extend.
#[inline(always)]
pub fn mask_bits_signed(x: I256, bits: u32) -> I256 {
    debug_assert!(bits < 256);
    let raw = mask_bits(x.into_raw(), bits);
    let sign_bit = U256::from(1u8) << ((bits - 1) as usize);
    if raw & sign_bit != U256::ZERO {
        // set all bits above `bits`
        let ext = U256::MAX << (bits as usize);
        I256::from_raw(raw | ext)
    } else {
        I256::from_raw(raw)
    }
}

/// Explicit Solidity conversion int -> uint256: two's complement mod 2^256.
#[inline(always)]
pub fn u256_from_i128(x: i128) -> U256 {
    I256::try_from(x).expect("i128 always fits I256").into_raw()
}

#[inline(always)]
pub fn i256_from_i128(x: i128) -> I256 {
    I256::try_from(x).expect("i128 always fits I256")
}

#[inline(always)]
pub fn address_to_u256(a: Address) -> U256 {
    U256::from_be_bytes(a.into_word().0)
}

#[inline(always)]
pub fn address_from_u256(x: U256) -> Address {
    Address::from_word(B256::from(mask_bits(x, 160)))
}

#[inline(always)]
pub fn b256_to_u256(b: B256) -> U256 {
    U256::from_be_bytes(b.0)
}

#[inline(always)]
pub fn u256_to_b256(x: U256) -> B256 {
    B256::from(x)
}

/// Typed diverging stub: gives not-yet-supported call sites (Phase-3
/// dispatch, on-chain-only paths) a concrete type so field access and
/// comparisons on the result still type-check. Panics if ever reached.
pub fn todo<T>(msg: &str) -> T {
    unimplemented!("{}", msg)
}

/// hex"..." literal support.
pub fn hex_bytes(s: &str) -> Vec<u8> {
    let s = s.strip_prefix("0x").unwrap_or(s);
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("bad hex literal"))
        .collect()
}

// ---------------------------------------------------------------------------
// Hashing
// ---------------------------------------------------------------------------

const KECCAK_MEMO_SLOTS: usize = 4096;
/// Longest memoized input, inclusive. 224 bytes covers the engine's tagged-roll encodings (7 words);
/// `len` is a `u8` with `u8::MAX` as the empty marker, so the cap must stay below 255.
const KECCAK_MEMO_MAX_INPUT: usize = 224;

/// Direct-mapped keccak cache: a slot hits only when its stored input equals the query byte for
/// byte, so results are exact. Search forks rehash the same inputs (salt-0 turn rng, constant keys).
struct KeccakMemo {
    len: Box<[u8]>,
    input: Box<[[u8; KECCAK_MEMO_MAX_INPUT]]>,
    output: Box<[B256]>,
}

thread_local! {
    static KECCAK_MEMO: std::cell::RefCell<KeccakMemo> = std::cell::RefCell::new(KeccakMemo {
        len: vec![u8::MAX; KECCAK_MEMO_SLOTS].into_boxed_slice(),
        input: vec![[0u8; KECCAK_MEMO_MAX_INPUT]; KECCAK_MEMO_SLOTS].into_boxed_slice(),
        output: vec![B256::ZERO; KECCAK_MEMO_SLOTS].into_boxed_slice(),
    });
}

#[inline]
fn keccak_memo_slot(bytes: &[u8]) -> usize {
    // Whole 8-byte words convert in place; only the zero-padded tail copies (a variable-length
    // copy per chunk compiles to a `memcpy` call per word).
    let mut h: u64 = 0xcbf2_9ce4_8422_2325 ^ bytes.len() as u64;
    let mut words = bytes.chunks_exact(8);
    for chunk in &mut words {
        let word: [u8; 8] = chunk.try_into().unwrap();
        h = (h.rotate_left(5) ^ u64::from_le_bytes(word)).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
    let tail = words.remainder();
    if !tail.is_empty() {
        let mut word = [0u8; 8];
        word[..tail.len()].copy_from_slice(tail);
        h = (h.rotate_left(5) ^ u64::from_le_bytes(word)).wrapping_mul(0x517c_c1b7_2722_0a95);
    }
    (h >> 52) as usize & (KECCAK_MEMO_SLOTS - 1)
}

pub fn keccak256(bytes: &[u8]) -> B256 {
    if bytes.len() > KECCAK_MEMO_MAX_INPUT {
        return alloy_primitives::keccak256(bytes);
    }
    let slot = keccak_memo_slot(bytes);
    KECCAK_MEMO.with(|memo| {
        let mut memo = memo.borrow_mut();
        if memo.len[slot] as usize == bytes.len() && memo.input[slot][..bytes.len()] == *bytes {
            return memo.output[slot];
        }
        let out = alloy_primitives::keccak256(bytes);
        memo.len[slot] = bytes.len() as u8;
        memo.input[slot][..bytes.len()].copy_from_slice(bytes);
        memo.output[slot] = out;
        out
    })
}

pub fn sha256(bytes: &[u8]) -> B256 {
    use sha2::{Digest, Sha256};
    B256::from_slice(&Sha256::digest(bytes))
}

// ---------------------------------------------------------------------------
// ABI encoding (the subset the engine uses)
// ---------------------------------------------------------------------------

/// One `abi.encode`/`abi.encodePacked` argument. Uint/Int carry the declared
/// Solidity bit width: `encode` ignores it (everything is a 32-byte word)
/// but `encodePacked` needs it (values pack at their declared width).
#[derive(Clone, Debug)]
pub enum Token {
    Uint(U256, u16),
    Int(I256, u16),
    Bool(bool),
    Address(Address),
    FixedBytes(B256),
    Str(Cow<'static, str>),
    Bytes(Vec<u8>),
}

impl Token {
    fn is_dynamic(&self) -> bool {
        matches!(self, Token::Str(_) | Token::Bytes(_))
    }

    fn head_word(&self) -> [u8; 32] {
        match self {
            Token::Uint(v, _) => v.to_be_bytes::<32>(),
            Token::Int(v, _) => v.to_be_bytes::<32>(),
            Token::Bool(b) => {
                let mut w = [0u8; 32];
                w[31] = *b as u8;
                w
            }
            Token::Address(a) => a.into_word().0,
            Token::FixedBytes(b) => b.0,
            Token::Str(_) | Token::Bytes(_) => unreachable!("dynamic token has no inline head"),
        }
    }

    fn tail_data(&self) -> &[u8] {
        match self {
            Token::Str(s) => s.as_bytes(),
            Token::Bytes(b) => b.as_slice(),
            _ => unreachable!("static token has no tail"),
        }
    }

    /// Encoded tail size: length word plus the 32-byte-padded payload (0 for static tokens).
    fn tail_len(&self) -> usize {
        if self.is_dynamic() { 32 + self.tail_data().len().div_ceil(32) * 32 } else { 0 }
    }

}

/// Solidity `abi.encode(...)`: 32-byte head slots; dynamic values put an
/// offset (relative to the start of the encoding) in the head and their
/// length-prefixed, 32-byte-padded payload in the tail.
pub fn abi_encode(tokens: &[Token]) -> Vec<u8> {
    let mut out = vec![0u8; encoded_len(tokens)];
    encode_into(tokens, &mut out);
    out
}

fn encoded_len(tokens: &[Token]) -> usize {
    tokens.iter().map(|t| 32 + t.tail_len()).sum()
}

/// Encode into a zeroed buffer of exactly [`encoded_len`] bytes.
#[inline]
fn encode_into(tokens: &[Token], out: &mut [u8]) {
    let mut tail = 32 * tokens.len();
    for (i, t) in tokens.iter().enumerate() {
        let head = &mut out[32 * i..32 * (i + 1)];
        if !t.is_dynamic() {
            head.copy_from_slice(&t.head_word());
            continue;
        }
        head[24..].copy_from_slice(&(tail as u64).to_be_bytes());
        let data = t.tail_data();
        out[tail + 24..tail + 32].copy_from_slice(&(data.len() as u64).to_be_bytes());
        out[tail + 32..tail + 32 + data.len()].copy_from_slice(data);
        tail += t.tail_len();
    }
}

/// `keccak256(abi.encode(...))`; encodings short enough to memoize skip the heap buffer.
pub fn keccak256_abi(tokens: &[Token]) -> B256 {
    let mut buf = [0u8; KECCAK_MEMO_MAX_INPUT];
    if tokens.len() <= KECCAK_MEMO_MAX_INPUT / 32 && !tokens.iter().any(Token::is_dynamic) {
        for (word, t) in buf.chunks_exact_mut(32).zip(tokens) {
            word.copy_from_slice(&t.head_word());
        }
        return keccak256(&buf[..32 * tokens.len()]);
    }
    let len = encoded_len(tokens);
    if len > KECCAK_MEMO_MAX_INPUT {
        return keccak256(&abi_encode(tokens));
    }
    encode_into(tokens, &mut buf[..len]);
    keccak256(&buf[..len])
}

/// Head word `i` of an ABI encoding, for `abi.decode` over static tuples
/// (every element one 32-byte head slot). Solidity reverts when the data is
/// shorter than the head — the panic mirrors that.
pub fn abi_word(data: &[u8], i: usize) -> U256 {
    let start = i * 32;
    let end = start + 32;
    assert!(data.len() >= end, "abi.decode: data too short");
    U256::from_be_slice(&data[start..end])
}

/// Solidity `abi.encodePacked(...)`: values at their declared widths, no
/// padding, no length prefixes.
pub fn abi_encode_packed(tokens: &[Token]) -> Vec<u8> {
    let mut out = Vec::new();
    for t in tokens {
        match t {
            Token::Uint(v, bits) => {
                let bytes = (*bits as usize) / 8;
                out.extend_from_slice(&v.to_be_bytes::<32>()[32 - bytes..]);
            }
            Token::Int(v, bits) => {
                let bytes = (*bits as usize) / 8;
                out.extend_from_slice(&v.to_be_bytes::<32>()[32 - bytes..]);
            }
            Token::Bool(b) => out.push(*b as u8),
            Token::Address(a) => out.extend_from_slice(a.as_slice()),
            Token::FixedBytes(b) => out.extend_from_slice(&b.0),
            Token::Str(s) => out.extend_from_slice(s.as_bytes()),
            Token::Bytes(b) => out.extend_from_slice(b),
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Storage mapping (zero-default reads, like unwritten EVM storage)
// ---------------------------------------------------------------------------

/// FxHash, vendored from the rustc-hash 1.x algorithm (kept inline to stay
/// dependency-free — any drift from upstream is a deliberate choice, not an
/// accident). A fast non-cryptographic word mixer: storage keys here are
/// keccak-derived words and small indices in an adversary-free simulator,
/// so SipHash's DoS resistance buys nothing and taxes every storage access.
/// Safe for `Mapping` because its API exposes no iteration — hash order
/// cannot leak into behavior.
#[derive(Default, Clone)]
pub struct FxHasher {
    hash: u64,
}

impl FxHasher {
    #[inline]
    fn add(&mut self, word: u64) {
        self.hash = (self.hash.rotate_left(5) ^ word).wrapping_mul(0x51_7c_c1_b7_27_22_0a_95);
    }
}

impl std::hash::Hasher for FxHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        for chunk in bytes.chunks(8) {
            let mut b = [0u8; 8];
            b[..chunk.len()].copy_from_slice(chunk);
            self.add(u64::from_le_bytes(b));
        }
    }
    #[inline]
    fn write_u8(&mut self, v: u8) {
        self.add(v as u64);
    }
    #[inline]
    fn write_u32(&mut self, v: u32) {
        self.add(v as u64);
    }
    #[inline]
    fn write_u64(&mut self, v: u64) {
        self.add(v);
    }
    #[inline]
    fn write_usize(&mut self, v: usize) {
        self.add(v as u64);
    }
    #[inline]
    fn finish(&self) -> u64 {
        self.hash
    }
}

type FxBuild = std::hash::BuildHasherDefault<FxHasher>;

const NO_CACHED_SLOT: u32 = u32::MAX;

/// Storage mapping: a key -> slot index plus a slab of values. Removed slots keep their stale
/// value for reuse, so forking a battle can `clone_from` into recycled storage and disposing one
/// moves nothing. The last two resolved slots are tried before hashing: engine code re-indexes the same
/// storage key statement after statement, and forks alternate parent and child.
#[derive(Debug)]
pub struct Mapping<K: Eq + Hash + Copy, V: Clone + Default> {
    index: HashMap<K, u32, FxBuild>,
    slots: Vec<V>,
    /// Key bound to each slot; a freed slot keeps its old one, so the cache must forget it.
    keys: Vec<K>,
    free: Vec<u32>,
    last: Cell<u32>,
    prev: Cell<u32>,
}

/// A resolved [`Mapping`] entry: see [`Mapping::slot`]. Debug builds carry the key to check the
/// handle on use.
#[derive(Clone, Copy)]
pub struct Slot<K: Copy> {
    i: u32,
    #[cfg(debug_assertions)]
    key: K,
    #[cfg(not(debug_assertions))]
    _key: std::marker::PhantomData<K>,
}

impl<K: Eq + Hash + Copy, V: Clone + Default> Clone for Mapping<K, V> {
    fn clone(&self) -> Self {
        Mapping { index: self.index.clone(), slots: self.slots.clone(), keys: self.keys.clone(), free: self.free.clone(), last: Cell::new(NO_CACHED_SLOT), prev: Cell::new(NO_CACHED_SLOT) }
    }

    fn clone_from(&mut self, src: &Self) {
        self.index.clone_from(&src.index);
        self.slots.clone_from(&src.slots);
        self.keys.clone_from(&src.keys);
        self.free.clone_from(&src.free);
        self.last.set(NO_CACHED_SLOT);
        self.prev.set(NO_CACHED_SLOT);
    }
}

impl<K: Eq + Hash + Copy, V: Clone + Default> Default for Mapping<K, V> {
    fn default() -> Self {
        Mapping { index: HashMap::default(), slots: Vec::new(), keys: Vec::new(), free: Vec::new(), last: Cell::new(NO_CACHED_SLOT), prev: Cell::new(NO_CACHED_SLOT) }
    }
}

impl<K: Eq + Hash + Copy, V: Clone + Default> Mapping<K, V> {
    pub fn new() -> Self {
        Self::default()
    }

    /// Slot holding `key`, if present.
    #[inline]
    fn slot_of(&self, key: &K) -> Option<usize> {
        let i = self.last.get();
        if self.keys.get(i as usize) == Some(key) {
            return Some(i as usize);
        }
        self.slot_of_uncached(key)
    }

    #[inline(never)]
    fn slot_of_uncached(&self, key: &K) -> Option<usize> {
        let prev = self.prev.get();
        let i = if self.keys.get(prev as usize) == Some(key) { prev } else { *self.index.get(key)? };
        self.prev.set(self.last.replace(i));
        Some(i as usize)
    }

    /// Bind `key` to a free slot (a recycled one keeps its stale value) and return it.
    #[cold]
    #[inline(never)]
    fn claim_slot(&mut self, key: K) -> usize {
        let i = match self.free.pop() {
            Some(i) => {
                self.keys[i as usize] = key;
                i
            }
            None => {
                self.slots.push(V::default());
                self.keys.push(key);
                (self.slots.len() - 1) as u32
            }
        };
        self.index.insert(key, i);
        self.prev.set(self.last.replace(i));
        i as usize
    }

    /// Read: missing keys are Solidity zero values.
    pub fn get(&self, key: &K) -> V {
        self.read(key, V::clone)
    }

    /// Read through a borrow: `f` sees the stored value (or the zero value) without cloning it.
    #[inline]
    pub fn read<R>(&self, key: &K, f: impl FnOnce(&V) -> R) -> R {
        match self.slot_of(key) {
            Some(i) => f(&self.slots[i]),
            None => f(&V::default()),
        }
    }

    /// Slot index of `key`, materializing the zero value on first touch.
    #[inline]
    fn entry_index(&mut self, key: &K) -> usize {
        match self.slot_of(key) {
            Some(i) => i,
            None => {
                let i = self.claim_slot(*key);
                self.slots[i] = V::default();
                i
            }
        }
    }

    /// Writable access: materializes the zero value on first touch.
    #[inline]
    pub fn get_mut(&mut self, key: &K) -> &mut V {
        let i = self.entry_index(key);
        &mut self.slots[i]
    }

    /// Resolve `key` once (materializing the zero value, like [`Mapping::get_mut`]) and return a
    /// handle for later [`Mapping::at_mut`] accesses. The handle stays valid until `remove(key)`;
    /// growing the slab keeps indices. Generated code only takes handles on mappings it never
    /// removes from; debug builds check the handle against the key on every access.
    #[inline]
    pub fn slot(&mut self, key: &K) -> Slot<K> {
        let i = self.entry_index(key) as u32;
        Slot {
            i,
            #[cfg(debug_assertions)]
            key: *key,
            #[cfg(not(debug_assertions))]
            _key: std::marker::PhantomData,
        }
    }

    /// Writable access through a handle from [`Mapping::slot`]: a plain slab index.
    #[inline]
    pub fn at_mut(&mut self, s: Slot<K>) -> &mut V {
        #[cfg(debug_assertions)]
        debug_assert!(self.index.get(&s.key) == Some(&s.i), "stale mapping slot handle");
        &mut self.slots[s.i as usize]
    }

    pub fn set(&mut self, key: K, value: V) {
        let i = match self.slot_of(&key) {
            Some(i) => i,
            None => self.claim_slot(key),
        };
        self.slots[i] = value;
    }

    /// `self[dst] = self[src]`, cloning into `dst`'s existing (or recycled) storage.
    pub fn clone_entry(&mut self, src: &K, dst: K) {
        let Some(s) = self.slot_of(src) else {
            self.set(dst, V::default());
            return;
        };
        let d = match self.slot_of(&dst) {
            Some(d) => d,
            None => self.claim_slot(dst),
        };
        if s == d {
            return;
        }
        let (lo, hi) = self.slots.split_at_mut(s.max(d));
        if s < d {
            hi[0].clone_from(&lo[s]);
        } else {
            lo[d].clone_from(&hi[0]);
        }
    }

    /// `delete mapping[key]`: the slot is recycled, its stale value overwritten on reuse.
    pub fn remove(&mut self, key: &K) {
        if let Some(i) = self.index.remove(key) {
            self.free.push(i);
            self.last.set(NO_CACHED_SLOT);
        self.prev.set(NO_CACHED_SLOT);
        }
    }
}

/// A mapping key that may index a [`DenseMapping`] page directly.
pub trait DenseKey: Eq + Hash + Copy {
    /// The key as an index, or None when it is too large to store densely.
    fn dense_index(&self) -> Option<usize>;
}

impl DenseKey for U256 {
    #[inline]
    fn dense_index(&self) -> Option<usize> {
        let l = self.as_limbs();
        if (l[1] | l[2] | l[3]) == 0 && l[0] < DENSE_LIMIT as u64 {
            Some(l[0] as usize)
        } else {
            None
        }
    }
}

macro_rules! dense_key_uint {
    ($($t:ty),*) => {$(
        impl DenseKey for $t {
            #[inline]
            fn dense_index(&self) -> Option<usize> {
                if (*self as u128) < DENSE_LIMIT as u128 { Some(*self as usize) } else { None }
            }
        }
    )*};
}
dense_key_uint!(u8, u16, u32, u64, u128);

/// Keys below this index live in pages; larger ones spill to a hashed [`Mapping`].
const DENSE_LIMIT: usize = 1 << 12;
/// Entries per page (log2). Engine layouts stride per mon (`mon * 64 + i` effects, `mon * 16 + i`
/// boost words), so a page holds one mon's effects or four mons' boost words.
const DENSE_PAGE_SHIFT: u32 = 6;

/// Storage mapping for keys that are small dense integers (selected per mapping type by the Rust
/// config's `denseMappings`). Same semantics as [`Mapping`]: missing keys read as the zero value,
/// writable access materializes it, `remove` resets the entry to zero. Keys index fixed-size pages
/// that grow to the highest entry touched, so a lookup is two bounds checks and a fork clone copies
/// only the entries in use; keys past [`DENSE_LIMIT`] spill to a hashed mapping, keeping every key
/// exact.
#[derive(Debug)]
pub struct DenseMapping<K: DenseKey, V: Clone + Default> {
    pages: Vec<Vec<V>>,
    spill: Mapping<K, V>,
}

impl<K: DenseKey, V: Clone + Default> Clone for DenseMapping<K, V> {
    fn clone(&self) -> Self {
        DenseMapping { pages: self.pages.clone(), spill: self.spill.clone() }
    }

    fn clone_from(&mut self, src: &Self) {
        // Page by page into existing allocations. Surplus pages are emptied rather than dropped
        // (an empty page reads as all zero values), so recycled fork storage never reallocates.
        for (p, page) in self.pages.iter_mut().enumerate() {
            match src.pages.get(p) {
                Some(sp) => page.clone_from(sp),
                None => page.clear(),
            }
        }
        if src.pages.len() > self.pages.len() {
            self.pages.extend_from_slice(&src.pages[self.pages.len()..]);
        }
        if !(self.spill.slots.is_empty() && src.spill.slots.is_empty()) {
            self.spill.clone_from(&src.spill);
        }
    }
}

impl<K: DenseKey, V: Clone + Default> Default for DenseMapping<K, V> {
    fn default() -> Self {
        DenseMapping { pages: Vec::new(), spill: Mapping::new() }
    }
}

impl<K: DenseKey, V: Clone + Default> DenseMapping<K, V> {
    pub fn new() -> Self {
        Self::default()
    }

    #[inline]
    fn split(i: usize) -> (usize, usize) {
        (i >> DENSE_PAGE_SHIFT, i & ((1 << DENSE_PAGE_SHIFT) - 1))
    }

    #[inline]
    fn stored(&self, i: usize) -> Option<&V> {
        let (p, o) = Self::split(i);
        self.pages.get(p)?.get(o)
    }

    /// Read: missing keys are Solidity zero values.
    pub fn get(&self, key: &K) -> V {
        self.read(key, V::clone)
    }

    /// Read through a borrow: `f` sees the stored value (or the zero value) without cloning it.
    #[inline]
    pub fn read<R>(&self, key: &K, f: impl FnOnce(&V) -> R) -> R {
        match key.dense_index() {
            Some(i) => match self.stored(i) {
                Some(v) => f(v),
                None => f(&V::default()),
            },
            None => self.spill.read(key, f),
        }
    }

    /// Writable access: materializes the zero value (and any untouched entries below it in the
    /// same page) on first touch.
    #[inline]
    pub fn get_mut(&mut self, key: &K) -> &mut V {
        if let Some(i) = key.dense_index() {
            let (p, o) = Self::split(i);
            if p < self.pages.len() && o < self.pages[p].len() {
                return &mut self.pages[p][o];
            }
        }
        self.materialize(key)
    }

    /// [`DenseMapping::get_mut`]'s first touch: grow the page (or spill).
    #[cold]
    #[inline(never)]
    fn materialize(&mut self, key: &K) -> &mut V {
        let Some(i) = key.dense_index() else {
            return self.spill.get_mut(key);
        };
        let (p, o) = Self::split(i);
        if p >= self.pages.len() {
            self.pages.resize_with(p + 1, Vec::new);
        }
        let page = &mut self.pages[p];
        if o >= page.len() {
            page.resize_with(o + 1, V::default);
        }
        &mut page[o]
    }

    pub fn set(&mut self, key: K, value: V) {
        *self.get_mut(&key) = value;
    }

    /// `delete mapping[key]`: reads then see the zero value.
    pub fn remove(&mut self, key: &K) {
        match key.dense_index() {
            Some(i) => {
                let (p, o) = Self::split(i);
                if let Some(v) = self.pages.get_mut(p).and_then(|pg| pg.get_mut(o)) {
                    *v = V::default();
                }
            }
            None => self.spill.remove(key),
        }
    }
}

/// Address -> small `Copy` value table for the dispatch registry: every external call looks its
/// target up here. Open addressing on the address's low two bytes with linear probing, so a lookup
/// is one index and one 20-byte compare in the common case (registered addresses are hashes, so
/// their low bits spread). Missing addresses read as `V::default()`, like a mapping.
pub struct AddressTable<V: Copy + Default> {
    slots: Vec<Option<(Address, V)>>,
    len: usize,
}

impl<V: Copy + Default> Default for AddressTable<V> {
    fn default() -> Self {
        AddressTable { slots: vec![None; 16], len: 0 }
    }
}

impl<V: Copy + Default> AddressTable<V> {
    pub fn new() -> Self {
        Self::default()
    }

    #[inline]
    fn home(&self, a: &Address) -> usize {
        let b = a.as_slice();
        (u16::from_le_bytes([b[19], b[18]]) as usize) & (self.slots.len() - 1)
    }

    #[inline]
    pub fn get(&self, a: &Address) -> V {
        let mask = self.slots.len() - 1;
        let mut i = self.home(a);
        loop {
            match &self.slots[i] {
                Some((k, v)) if k == a => return *v,
                Some(_) => i = (i + 1) & mask,
                None => return V::default(),
            }
        }
    }

    pub fn set(&mut self, a: Address, v: V) {
        // Keep the load at most a quarter so probes stay short (and a free slot always exists).
        if (self.len + 1) * 4 > self.slots.len() {
            let grown = vec![None; self.slots.len() * 2];
            let old = std::mem::replace(&mut self.slots, grown);
            self.len = 0;
            for (k, v) in old.into_iter().flatten() {
                self.set(k, v);
            }
        }
        let mask = self.slots.len() - 1;
        let mut i = self.home(&a);
        loop {
            match &mut self.slots[i] {
                Some((k, slot_v)) if *k == a => {
                    *slot_v = v;
                    return;
                }
                Some(_) => i = (i + 1) & mask,
                empty @ None => {
                    *empty = Some((a, v));
                    self.len += 1;
                    return;
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Tests — golden vectors pinned against solc/viem behavior
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(b: &[u8]) -> String {
        b.iter().map(|x| format!("{x:02x}")).collect()
    }

    #[test]
    fn sol_mul_matches_the_wide_multiply() {
        let edges = [U256::ZERO, U256::from(1u8), U256::from(u64::MAX), U256::from(1u8) << 64, U256::from(u128::MAX)];
        for a in edges {
            for b in edges {
                assert_eq!(a.sol_mul(b), a.checked_mul(b).unwrap());
            }
        }
    }

    #[test]
    fn sol_div_and_rem_match_the_wide_division() {
        let edges = [
            U256::ZERO,
            U256::from(1u8),
            U256::from(100u8),
            U256::from(u32::MAX),
            U256::from(1u64 << 32),
            U256::from(u64::MAX),
            U256::from(1u8) << 64,
            U256::MAX - U256::from(6u8),
            U256::MAX,
        ];
        for a in edges {
            for b in edges.into_iter().filter(|b| !b.is_zero()) {
                assert_eq!(a.sol_div(b), a.checked_div(b).unwrap(), "{a} / {b}");
                assert_eq!(a.sol_rem(b), a.checked_rem(b).unwrap(), "{a} % {b}");
            }
            assert!(std::panic::catch_unwind(|| a.sol_div(U256::ZERO)).is_err());
            assert!(std::panic::catch_unwind(|| a.sol_rem(U256::ZERO)).is_err());
        }
    }

    #[test]
    fn keccak_of_abi_encoded_one() {
        // keccak256(abi.encode(uint256(1))) — canonical vector
        let enc = abi_encode(&[Token::Uint(U256::from(1u8), 256)]);
        assert_eq!(enc.len(), 32);
        assert_eq!(
            format!("{}", keccak256(&enc)),
            "0xb10e2d527612073b26eecdfd717e6a320cf44b4afac2b0732d9fcbe2b7fa0cf6"
        );
    }

    #[test]
    fn keccak_memo_matches_uncached_hash() {
        // Enough distinct inputs to force slot collisions, each hashed twice in interleaved order;
        // lengths run past the memo cap so both sides of it are covered.
        let inputs: Vec<Vec<u8>> = (0..20_000u32)
            .map(|i| (0..(i % 240) as usize).map(|j| (i as usize * 31 + j * 7) as u8).collect())
            .collect();
        for _ in 0..2 {
            for x in &inputs {
                assert_eq!(keccak256(x), alloy_primitives::keccak256(x));
            }
        }
    }

    #[test]
    fn abi_encode_two_uints_and_string() {
        // abi.encode(uint256(7), uint256(1), "EFFECT") — matches solc layout:
        // head: 7, 1, offset 0x60; tail: len 6, "EFFECT" right-padded.
        let enc = abi_encode(&[
            Token::Uint(U256::from(7u8), 256),
            Token::Uint(U256::from(1u8), 256),
            Token::Str("EFFECT".into()),
        ]);
        assert_eq!(enc.len(), 160);
        let h = hex(&enc);
        assert_eq!(&h[0..64], &format!("{:064x}", 7));
        assert_eq!(&h[64..128], &format!("{:064x}", 1));
        assert_eq!(&h[128..192], &format!("{:064x}", 0x60));
        assert_eq!(&h[192..256], &format!("{:064x}", 6));
        assert_eq!(&h[256..268], hex("EFFECT".as_bytes()));
        assert!(h[268..].chars().all(|c| c == '0'));
    }

    #[test]
    fn keccak256_abi_matches_heap_encoding() {
        let word = |i: u64| Token::Uint(U256::from(i) << 200usize, 256);
        for n in 0..=9u64 {
            let tokens: Vec<Token> = (0..n).map(word).collect();
            assert_eq!(keccak256_abi(&tokens), keccak256(&abi_encode(&tokens)), "{n} words");
        }
        let mixed = [Token::Int(I256::MINUS_ONE, 32), Token::Bool(true), Token::Str("x".into())];
        assert_eq!(keccak256_abi(&mixed), keccak256(&abi_encode(&mixed)));
    }

    #[test]
    fn abi_encode_two_dynamic_tokens() {
        // abi.encode("a", uint256(5), bytes(33 x 0xff)): offsets 0x60 and 0xa0, second tail padded to 64.
        let enc = abi_encode(&[
            Token::Str("a".into()),
            Token::Uint(U256::from(5u8), 256),
            Token::Bytes(vec![0xff; 33]),
        ]);
        assert_eq!(enc.len(), 96 + 64 + 96);
        let h = hex(&enc);
        assert_eq!(&h[0..64], &format!("{:064x}", 0x60));
        assert_eq!(&h[64..128], &format!("{:064x}", 5));
        assert_eq!(&h[128..192], &format!("{:064x}", 0xa0));
        assert_eq!(&h[192..256], &format!("{:064x}", 1));
        assert_eq!(&h[256..320], format!("61{}", "0".repeat(62)));
        assert_eq!(&h[320..384], &format!("{:064x}", 33));
        assert_eq!(&h[384..450], "ff".repeat(33));
        assert!(h[450..].chars().all(|c| c == '0'));
    }

    #[test]
    fn sha256_move_miss_event_type() {
        // bytes32 constant MOVE_MISS_EVENT_TYPE = sha256(abi.encode("MoveMiss"));
        // abi.encode("MoveMiss") = offset(0x20) ++ len(8) ++ "MoveMiss" padded
        let enc = abi_encode(&[Token::Str("MoveMiss".into())]);
        assert_eq!(enc.len(), 96);
        let digest = sha256(&enc);
        // Pinned digest of sha256(offset(0x20) ++ len(8) ++ padded "MoveMiss").
        assert_eq!(
            format!("{digest}"),
            "0x6f6345c78aae6673b83f2eb9bd47536b05ac4786f8c998e4a6259d5a0ef9f21e"
        );
    }

    #[test]
    fn shifts_match_evm() {
        assert_eq!(U256::from(1u8).sol_shl(255), U256::from(1u8) << 255usize);
        assert_eq!(U256::from(1u8).sol_shl(256), U256::ZERO);
        assert_eq!(U256::MAX.sol_shr(256), U256::ZERO);
        assert_eq!(0x80u8.sol_shl(1), 0x00u8);
        assert_eq!(0x80u8.sol_shr(8), 0);
        assert_eq!((-8i32).sol_shr(2), -2);
        assert_eq!((-1i32).sol_shr(200), -1);
        assert_eq!(7i32.sol_shr(200), 0);
    }

    #[test]
    fn pow_semantics() {
        assert_eq!(pow_checked(2u32, 10), 1024);
        assert_eq!(pow_wrapping(0u128, 0), 1);
        assert_eq!(pow_wrapping(1u8, u64::MAX), 1);
        // 100^exp wraps to 0 mod 2^256 for exp >= 128 (StatBoostLib comment)
        assert_eq!(U256::from(100u8).pow(U256::from(128u16)), U256::ZERO);
        let r = std::panic::catch_unwind(|| pow_checked(16u8, 2));
        assert!(r.is_err(), "checked pow must panic on overflow");
    }

    #[test]
    fn masks_and_conversions() {
        assert_eq!(mask_bits(U256::MAX, 168), (U256::from(1u8) << 168usize) - U256::from(1u8));
        assert_eq!(u256_from_i128(-1), U256::MAX);
        assert_eq!(
            address_from_u256(U256::from(0xdeadu64)),
            Address::from_word(B256::from(U256::from(0xdeadu64)))
        );
        assert_eq!(b256_to_u256(u256_to_b256(U256::from(12345u64))), U256::from(12345u64));
        let neg = mask_bits_signed(I256::try_from(-5i8).unwrap(), 8);
        assert_eq!(neg, I256::try_from(-5i8).unwrap());
    }

    #[test]
    fn mapping_zero_defaults() {
        let mut m: Mapping<U256, u32> = Mapping::new();
        assert_eq!(m.get(&U256::from(9u8)), 0);
        *m.get_mut(&U256::from(9u8)) += 3;
        assert_eq!(m.get(&U256::from(9u8)), 3);
        m.remove(&U256::from(9u8));
        assert_eq!(m.get(&U256::from(9u8)), 0);
    }

    #[test]
    fn mapping_cache_survives_growth_and_clone() {
        let mut m: Mapping<U256, u64> = Mapping::new();
        *m.get_mut(&U256::from(1u8)) = 7;
        // Growth rehashes the table; the cached pointer must not survive it.
        for i in 2..200u64 {
            m.set(U256::from(i), i);
            assert_eq!(m.get(&U256::from(1u8)), 7);
        }
        let c = m.clone();
        *m.get_mut(&U256::from(1u8)) = 9;
        assert_eq!(c.get(&U256::from(1u8)), 7);
        assert_eq!(m.get(&U256::from(1u8)), 9);
        m.remove(&U256::from(1u8));
        assert_eq!(m.get(&U256::from(1u8)), 0);
        assert_eq!(m.read(&U256::from(5u8), |v| *v), 5);
    }

    #[test]
    fn mapping_recycles_removed_slots_as_zero_or_clones() {
        let mut m: Mapping<u64, Vec<u8>> = Mapping::new();
        m.set(1, vec![1, 2, 3]);
        m.set(2, vec![9]);
        m.remove(&1);
        // A recycled slot reads as zero on first touch, never as its stale value.
        assert!(m.get_mut(&3).is_empty());
        m.remove(&3);
        m.clone_entry(&2, 4);
        assert_eq!(m.get(&4), vec![9]);
        m.clone_entry(&4, 2);
        m.clone_entry(&7, 2);
        assert!(m.get(&2).is_empty());
        m.set(2, vec![5]);
        m.clone_entry(&2, 4);
        assert_eq!(m.get(&4), vec![5]);
        assert_eq!(m.get(&1), Vec::<u8>::new());
        // A removed key is forgotten even while its slot is unclaimed.
        m.get(&4);
        m.get(&2);
        m.remove(&4);
        assert!(m.get(&4).is_empty());
    }

    #[test]
    fn mapping_slot_handles_survive_growth_and_materialize_zero() {
        let mut m: Mapping<u64, Vec<u8>> = Mapping::new();
        m.set(1, vec![1]);
        m.remove(&1);
        // A handle on a new key materializes the zero value, even in a recycled slot.
        let s = m.slot(&2);
        assert!(m.at_mut(s).is_empty());
        m.at_mut(s).push(7);
        // Growth reallocates the slab but keeps indices.
        for k in 3..200u64 {
            m.set(k, vec![k as u8]);
        }
        m.at_mut(s).push(8);
        assert_eq!(m.get(&2), vec![7, 8]);
        assert_eq!(m.get(&150), vec![150]);
    }

    #[test]
    #[cfg(debug_assertions)]
    #[should_panic(expected = "stale mapping slot handle")]
    fn mapping_slot_handle_is_checked_after_remove() {
        let mut m: Mapping<u64, u8> = Mapping::new();
        let s = m.slot(&1);
        m.remove(&1);
        m.set(2, 5); // reuses the freed slot
        let _ = m.at_mut(s);
    }

    #[test]
    fn dense_mapping_matches_mapping() {
        // Random get / get_mut / set / remove / clone_from over dense, page-edge and spilled keys,
        // checked against the hashed Mapping after every step.
        let keys: Vec<U256> = [0u64, 1, 63, 64, 65, 130, 511, 4095, 4096, 1 << 40]
            .iter()
            .map(|&k| U256::from(k))
            .chain([U256::MAX, U256::from(1u8) << 64])
            .collect();
        let mut d: DenseMapping<U256, u64> = DenseMapping::new();
        let mut m: Mapping<U256, u64> = Mapping::new();
        let mut snap: DenseMapping<U256, u64> = DenseMapping::new();
        let mut msnap: Mapping<U256, u64> = Mapping::new();
        let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
        for step in 0..20_000u64 {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            let k = keys[(x % keys.len() as u64) as usize];
            match (x >> 32) % 5 {
                0 => *d.get_mut(&k) += step,
                1 => d.set(k, step),
                2 => d.remove(&k),
                3 => snap.clone_from(&d),
                _ => {}
            }
            match (x >> 32) % 5 {
                0 => *m.get_mut(&k) += step,
                1 => m.set(k, step),
                2 => m.remove(&k),
                3 => msnap = m.clone(),
                _ => {}
            }
            for k in &keys {
                assert_eq!(d.read(k, |v| *v), m.get(k));
                assert_eq!(snap.get(k), msnap.get(k));
            }
        }
        let c = d.clone();
        for k in &keys {
            assert_eq!(c.get(k), m.get(k));
        }
        assert_eq!(d.get(&U256::from(7u8)), m.get(&U256::from(7u8)));
    }

    #[test]
    fn address_table_matches_a_map() {
        // Colliding low bytes, overwrites and growth past the initial capacity.
        let mut t: AddressTable<u32> = AddressTable::new();
        let mut m: std::collections::HashMap<Address, u32> = Default::default();
        for i in 0..300u32 {
            let mut b = [0u8; 20];
            b[0] = (i % 7) as u8;
            b[18] = (i % 3) as u8; // low two bytes collide in threes
            b[19] = (i / 3) as u8;
            let a = Address::from(b);
            t.set(a, i);
            m.insert(a, i);
            if i % 5 == 0 {
                t.set(a, i + 1000);
                m.insert(a, i + 1000);
            }
        }
        for (a, v) in &m {
            assert_eq!(t.get(a), *v);
        }
        assert_eq!(t.get(&Address::repeat_byte(0xee)), 0);
    }

    #[test]
    fn packed_encoding_widths() {
        let enc = abi_encode_packed(&[
            Token::Uint(U256::from(0xABCDu16), 16),
            Token::Bool(true),
            Token::Str("ab".into()),
        ]);
        assert_eq!(enc, vec![0xAB, 0xCD, 0x01, b'a', b'b']);
    }
}
