//! Bounded, transport-neutral RFC 9000/9297/9298 framing for Shift.
//! These functions perform no I/O, authentication, routing or allocation.
//! A host must enforce the authenticated stream identity, transport deadline,
//! byte budget and access policy independently.
use super::MAX_PAYLOAD_LIMIT;

pub const MAX_BODY: usize = MAX_PAYLOAD_LIMIT as usize + 8;
pub const MAX_HEADER: usize = 16;

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum CapsuleError {
    #[error("truncated or incorrectly sized capsule")]
    Length,
    #[error("QUIC variable-length integer out of range")]
    Varint,
    #[error("capsule exceeds the configured resource limit")]
    Limit,
    #[error("capsule reader closed or in an invalid state")]
    State,
}

pub fn encode_varint(value: u64, out: &mut [u8]) -> Result<usize, CapsuleError> {
    let (width, prefix) = match value {
        0..=63 => (1, 0_u64),
        64..=16383 => (2, 0x4000),
        16384..=1073741823 => (4, 0x80000000),
        1073741824..=0x3fffffffffffffff => (8, 0xc000000000000000),
        _ => return Err(CapsuleError::Varint),
    };
    let dst = out.get_mut(..width).ok_or(CapsuleError::Length)?;
    dst.copy_from_slice(&(value | prefix).to_be_bytes()[8 - width..]);
    Ok(width)
}

pub fn decode_varint(bytes: &[u8]) -> Result<(u64, usize), CapsuleError> {
    let first = *bytes.first().ok_or(CapsuleError::Length)?;
    let width = 1 << (first >> 6);
    let encoded = bytes.get(..width).ok_or(CapsuleError::Length)?;
    let mut value = u64::from(first & 0x3f);
    for &byte in &encoded[1..] {
        value = (value << 8) | u64::from(byte);
    }
    Ok((value, width))
}

fn validate_limit(limit: usize) -> Result<(), CapsuleError> {
    if !(1..=MAX_PAYLOAD_LIMIT as usize).contains(&limit) {
        return Err(CapsuleError::Limit);
    }
    Ok(())
}

/// Decode RFC 9298 context ID 0 (also used by the narrow CONNECT-IP
/// fixture). Unknown contexts are distinguished from empty datagrams.
pub fn context_zero(body: &[u8], limit: usize) -> Result<Option<&[u8]>, CapsuleError> {
    validate_limit(limit)?;
    if body.len() > limit + 8 {
        return Err(CapsuleError::Limit);
    }
    let (context, width) = decode_varint(body)?;
    if context != 0 {
        return Ok(None);
    }
    let payload = &body[width..];
    if payload.len() > limit {
        return Err(CapsuleError::Limit);
    }
    Ok(Some(payload))
}

/// Write a complete type-0 capsule and context-0 datagram into caller
/// storage. No output is changed on error, including insufficient space.
pub fn encode_datagram(
    payload: &[u8],
    limit: usize,
    out: &mut [u8],
) -> Result<usize, CapsuleError> {
    validate_limit(limit)?;
    if payload.len() > limit {
        return Err(CapsuleError::Limit);
    }
    let mut header = [0_u8; MAX_HEADER + 1];
    // Type 0, length (including the single-byte context), context 0.
    let len_width = encode_varint((payload.len() + 1) as u64, &mut header[1..])?;
    let header_len = 2 + len_width;
    let total = header_len + payload.len();
    let dst = out.get_mut(..total).ok_or(CapsuleError::Length)?;
    dst[..header_len].copy_from_slice(&header[..header_len]);
    dst[header_len..].copy_from_slice(payload);
    Ok(total)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    Header,
    Body { kind: u64, len: usize },
    Finished,
    Failed,
}

/// Two-stage reader policy for a carrier: consume exactly two varints,
/// admit the declared body before reading it, then give the complete body
/// to complete(). Every capsule, even an unknown one, consumes budget.
/// Any malformed sequence poisons the reader, with no retry/resync.
pub struct CapsuleDecoder {
    payload_limit: usize,
    remaining_capsules: usize,
    state: State,
}

impl CapsuleDecoder {
    pub fn new(payload_limit: usize, capsule_budget: usize) -> Result<Self, CapsuleError> {
        validate_limit(payload_limit)?;
        if capsule_budget == 0 {
            return Err(CapsuleError::Limit);
        }
        Ok(Self {
            payload_limit,
            remaining_capsules: capsule_budget,
            state: State::Header,
        })
    }

    pub fn begin(&mut self, kind: u64, length: u64) -> Result<usize, CapsuleError> {
        if self.state != State::Header {
            self.state = State::Failed;
            return Err(CapsuleError::State);
        }
        if kind >= (1 << 62)
            || length > (self.payload_limit + 8) as u64
            || self.remaining_capsules == 0
        {
            self.state = State::Failed;
            return Err(CapsuleError::Limit);
        }
        let len = length as usize;
        self.remaining_capsules -= 1;
        self.state = State::Body { kind, len };
        Ok(len)
    }

    pub fn complete<'a>(&mut self, body: &'a [u8]) -> Result<Option<&'a [u8]>, CapsuleError> {
        let state = std::mem::replace(&mut self.state, State::Failed);
        let State::Body { kind, len } = state else {
            return Err(CapsuleError::State);
        };
        if body.len() != len {
            return Err(CapsuleError::Length);
        }
        let payload = if kind == 0 {
            context_zero(body, self.payload_limit)?
        } else {
            None
        };
        self.state = State::Header;
        Ok(payload)
    }

    /// Invalidate the decoder after a carrier read error, cancellation or
    /// truncated header. The same stream cannot be resumed or resynchronized.
    pub fn abort(&mut self) {
        self.state = State::Failed;
    }

    /// EOF is valid only between complete capsules. Caller must abort
    /// on partial header varints instead of invoking finish().
    pub fn finish(&mut self) -> Result<(), CapsuleError> {
        if matches!(self.state, State::Header | State::Finished) {
            self.state = State::Finished;
            Ok(())
        } else {
            self.state = State::Failed;
            Err(CapsuleError::State)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn varint_boundaries_and_all_two_byte_values() {
        for value in (0..=16383).chain([16384, (1 << 30) - 1, 1 << 30, (1 << 62) - 1]) {
            let mut encoded = [0xaa; 8];
            let width = encode_varint(value, &mut encoded).unwrap();
            assert_eq!(decode_varint(&encoded[..width]), Ok((value, width)));
            for truncated in 0..width {
                assert_eq!(
                    decode_varint(&encoded[..truncated]),
                    Err(CapsuleError::Length)
                );
            }
            assert!(encoded[width..].iter().all(|&b| b == 0xaa));
        }
        let mut guard = [0x5a; 8];
        assert_eq!(
            encode_varint(1 << 62, &mut guard),
            Err(CapsuleError::Varint)
        );
        assert_eq!(
            encode_varint(64, &mut guard[..1]),
            Err(CapsuleError::Length)
        );
        assert_eq!(guard, [0x5a; 8]);
        for legal in [
            &[0][..],
            &[0x40, 0],
            &[0x80, 0, 0, 0],
            &[0xc0, 0, 0, 0, 0, 0, 0, 0],
        ] {
            assert_eq!(decode_varint(legal), Ok((0, legal.len())));
        }
    }

    #[test]
    fn datagram_encoder_exact_bounds_and_no_partial_write() {
        for len in [0, 1, 62, 63, 1200, 1400, 4096] {
            let payload = vec![0x7b; len];
            let mut out = [0x55; MAX_BODY + MAX_HEADER];
            let total = encode_datagram(&payload, 4096, &mut out).unwrap();
            let (kind, width) = decode_varint(&out).unwrap();
            let (length, length_width) = decode_varint(&out[width..]).unwrap();
            let body = &out[width + length_width..total];
            assert_eq!(kind, 0);
            assert_eq!(length as usize, len + 1);
            assert_eq!(context_zero(body, 4096), Ok(Some(payload.as_slice())));
            assert!(out[total..].iter().all(|&b| b == 0x55));
            let mut guard = [0x55; MAX_BODY + MAX_HEADER];
            assert_eq!(
                encode_datagram(&payload, 4096, &mut guard[..total - 1]),
                Err(CapsuleError::Length)
            );
            assert!(guard.iter().all(|&b| b == 0x55));
        }
        let mut out = [0x55; 32];
        assert_eq!(
            encode_datagram(&[0; 2], 1, &mut out),
            Err(CapsuleError::Limit)
        );
        assert_eq!(encode_datagram(&[], 0, &mut out), Err(CapsuleError::Limit));
        assert_eq!(
            encode_datagram(&[], 4097, &mut out),
            Err(CapsuleError::Limit)
        );
        assert_eq!(out, [0x55; 32]);
    }

    #[test]
    fn context_zero_distinguishes_empty_unknown_and_invalid() {
        assert_eq!(context_zero(&[0], 1), Ok(Some(&[][..])));
        assert_eq!(context_zero(&[0x40, 0, 9], 1), Ok(Some(&[9][..])));
        assert_eq!(context_zero(&[7, 1], 1), Ok(None));
        assert_eq!(context_zero(&[], 1), Err(CapsuleError::Length));
        assert_eq!(context_zero(&[0xc0, 0], 1), Err(CapsuleError::Length));
        assert_eq!(context_zero(&[0, 1, 2], 1), Err(CapsuleError::Limit));
        assert_eq!(context_zero(&[0; 10], 1), Err(CapsuleError::Limit));
    }

    #[test]
    fn every_capsule_consumes_budget_and_failures_poison() {
        let mut decoder = CapsuleDecoder::new(1200, 3).unwrap();
        assert_eq!(decoder.begin(77, 0), Ok(0));
        assert_eq!(decoder.complete(&[]), Ok(None));
        assert_eq!(decoder.begin(0, 2), Ok(2));
        assert_eq!(decoder.complete(&[7, 1]), Ok(None));
        assert_eq!(decoder.begin(0, 1), Ok(1));
        assert_eq!(decoder.complete(&[0]), Ok(Some(&[][..])));
        assert_eq!(decoder.begin(0, 1), Err(CapsuleError::Limit));
        assert_eq!(decoder.finish(), Err(CapsuleError::State));
        assert_eq!(decoder.begin(0, 1), Err(CapsuleError::State));
        assert!(CapsuleDecoder::new(0, 1).is_err());
        assert!(CapsuleDecoder::new(4097, 1).is_err());
        assert!(CapsuleDecoder::new(1200, 0).is_err());
    }

    #[test]
    fn reader_never_accepts_wrong_lifecycle_or_oversize() {
        for bad_length in [1209, 1 << 30, (1 << 62) - 1, u64::MAX] {
            let mut d = CapsuleDecoder::new(1200, 2).unwrap();
            assert_eq!(d.begin(0, bad_length), Err(CapsuleError::Limit));
            assert!(d.complete(&[0]).is_err());
        }
        let mut d = CapsuleDecoder::new(1200, 2).unwrap();
        assert_eq!(d.begin(0, 2), Ok(2));
        assert_eq!(d.complete(&[0]), Err(CapsuleError::Length));
        assert!(d.begin(0, 1).is_err());
        let mut d = CapsuleDecoder::new(1200, 2).unwrap();
        assert_eq!(d.begin(0, 1), Ok(1));
        assert!(d.finish().is_err());
        assert!(d.complete(&[0]).is_err());
        let mut d = CapsuleDecoder::new(1200, 2).unwrap();
        assert_eq!(d.begin(0, 1), Ok(1));
        assert!(d.begin(0, 1).is_err());
        assert!(d.complete(&[0]).is_err());
        let mut d = CapsuleDecoder::new(1200, 2).unwrap();
        assert!(d.finish().is_ok());
        assert!(d.finish().is_ok());
        assert!(d.begin(0, 1).is_err());
        let mut d = CapsuleDecoder::new(1200, 2).unwrap();
        d.abort();
        assert!(d.finish().is_err());
        assert!(d.begin(0, 1).is_err());
        let mut d = CapsuleDecoder::new(1200, 2).unwrap();
        assert_eq!(d.begin(0, 0), Ok(0));
        assert_eq!(d.complete(&[]), Err(CapsuleError::Length));
        assert!(d.begin(0, 1).is_err());
    }
}
