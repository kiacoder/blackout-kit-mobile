use super::*;

fn channel(id: u64, carrier: Carrier) -> ChannelLease {
    ChannelLease::from_host(
        NonZeroU64::new(id).unwrap(),
        carrier,
        true,
        true,
        true,
        false,
    )
    .unwrap()
}

#[test]
fn golden_hello_and_accept_are_exact_big_endian_bodies() {
    let hello = Hello::new([0x11; 32], CONNECT_IP, CONNECT_UDP | HTTP_DATAGRAM, 1500).unwrap();
    let mut expected = [0x11; HELLO_LEN];
    expected[0] = VERSION;
    expected[1] = HELLO;
    expected[34..40].copy_from_slice(&[0, 4, 0, 10, 5, 220]);
    assert!(hello.encode() == expected);
    assert!(Hello::decode(&expected).unwrap() == hello);

    let accept = Accept::new([0x11; 32], [0x22; 16], CONNECT_IP | HTTP_DATAGRAM, 1280).unwrap();
    let mut expected = [0x11; ACCEPT_LEN];
    expected[0] = VERSION;
    expected[1] = ACCEPT;
    expected[34..50].fill(0x22);
    expected[50..54].copy_from_slice(&[0, 12, 5, 0]);
    assert!(accept.encode() == expected);
    assert!(Accept::decode(&expected).unwrap() == accept);
}

#[test]
fn only_host_attested_tls13_with_both_identities_and_no_early_data() {
    let id = NonZeroU64::new(1).unwrap();
    for bits in 0..16 {
        let result = ChannelLease::from_host(
            id,
            Carrier::Http2Capsules,
            bits & 1 != 0,
            bits & 2 != 0,
            bits & 4 != 0,
            bits & 8 != 0,
        );
        assert_eq!(result.is_ok(), bits == 7);
    }
}

#[test]
fn independently_negotiated_carriers_admit_only_actual_features() {
    for carrier in [
        Carrier::Http2Capsules,
        Carrier::Http3Capsules,
        Carrier::Http3Datagrams,
    ] {
        let lease = channel(1, carrier);
        let client =
            ClientControl::begin(lease, CONNECT_IP, CONNECT_UDP | HTTP_DATAGRAM, 1500).unwrap();
        let mut relay = RelayControl::new(lease);
        let (body, relay_session) = relay
            .accept(lease, &client.request(), KNOWN_FEATURES, 1400)
            .unwrap();
        let negotiated = client.complete(lease, &body).unwrap();
        assert!(relay_session == negotiated);
        let expected = CONNECT_IP
            | CONNECT_UDP
            | if carrier == Carrier::Http3Datagrams {
                HTTP_DATAGRAM
            } else {
                0
            };
        assert_eq!(negotiated.selected(), expected);
        assert_eq!(negotiated.payload_limit(), 1400);
        assert_eq!(negotiated.channel(), lease);
    }
}

#[test]
fn required_datagrams_are_not_silently_replaced_with_capsules() {
    let lease = channel(1, Carrier::Http2Capsules);
    assert!(matches!(
        ClientControl::begin(lease, CONNECT_UDP | HTTP_DATAGRAM, 0, 1280),
        Err(ShiftError::Unsupported)
    ));
    let lease = channel(2, Carrier::Http3Datagrams);
    let request = ClientControl::begin(lease, CONNECT_UDP | HTTP_DATAGRAM, 0, 1280).unwrap();
    let mut relay = RelayControl::new(lease);
    assert!(matches!(
        relay.accept(lease, &request.request(), CONNECT_UDP, 1280),
        Err(ShiftError::Unsupported)
    ));
}

#[test]
fn disjoint_required_and_optional_capabilities_with_data_feature() {
    // Exhaustive known-bit sets: required features must include a usable
    // data profile and be disjoint from optional; datagrams need UDP/IP.
    for required in 0..=KNOWN_FEATURES {
        for optional in 0..=KNOWN_FEATURES {
            let expected = required & DATA_FEATURES != 0
                && required & optional == 0
                && (required & HTTP_DATAGRAM == 0 || required & (CONNECT_UDP | CONNECT_IP) != 0)
                && ((required | optional) & HTTP_DATAGRAM == 0
                    || (required | optional) & (CONNECT_UDP | CONNECT_IP) != 0);
            assert_eq!(
                Hello::new([1; 32], required, optional, 1280).is_ok(),
                expected,
                "{required}/{optional}"
            );
        }
    }
    assert_eq!(
        Hello::new([1; 32], CONNECT_IP | 0x8000, 0, 1280).err(),
        Some(ShiftError::Features)
    );
    assert_eq!(
        Accept::new([1; 32], [2; 16], HTTP_DATAGRAM, 1280).err(),
        Some(ShiftError::Features)
    );
}

#[test]
fn relay_cannot_downgrade_required_or_invent_optional_features() {
    let lease = channel(1, Carrier::Http3Datagrams);
    for selected in [TCP_CONNECT, CONNECT_UDP, CONNECT_IP | TCP_CONNECT] {
        let client = ClientControl::begin(lease, CONNECT_IP, CONNECT_UDP, 1500).unwrap();
        let fake = Accept::new(client.hello.nonce, [1; 16], selected, 1400).unwrap();
        assert!(matches!(
            client.complete(lease, &fake.encode()),
            Err(ShiftError::Downgrade)
        ));
    }
}

#[test]
fn carrier_mismatch_and_unsolicited_datagram_feature_refused() {
    let h2 = channel(1, Carrier::Http2Capsules);
    let client = ClientControl::begin(h2, CONNECT_UDP, HTTP_DATAGRAM, 1280).unwrap();
    let response = Accept::new(
        client.hello.nonce,
        [1; 16],
        CONNECT_UDP | HTTP_DATAGRAM,
        1280,
    )
    .unwrap();
    assert!(matches!(
        client.complete(h2, &response.encode()),
        Err(ShiftError::Downgrade)
    ));
}

#[test]
fn limits_are_checked_and_relay_cannot_raise_requested_ceiling() {
    for limit in [0, MIN_PAYLOAD_LIMIT - 1, MAX_PAYLOAD_LIMIT + 1, u16::MAX] {
        assert_eq!(
            Hello::new([1; 32], CONNECT_IP, 0, limit).err(),
            Some(ShiftError::PayloadLimit)
        );
        assert_eq!(
            Accept::new([1; 32], [2; 16], CONNECT_IP, limit).err(),
            Some(ShiftError::PayloadLimit)
        );
    }
    let lease = channel(1, Carrier::Http2Capsules);
    let client = ClientControl::begin(lease, CONNECT_IP, 0, 1280).unwrap();
    let fake = Accept::new(client.hello.nonce, [1; 16], CONNECT_IP, 1281).unwrap();
    assert!(matches!(
        client.complete(lease, &fake.encode()),
        Err(ShiftError::Downgrade)
    ));
}

#[test]
fn connection_identity_is_not_the_peer_supplied_session_identifier() {
    let original = channel(1, Carrier::Http2Capsules);
    let other = channel(2, Carrier::Http2Capsules);
    let client = ClientControl::begin(original, CONNECT_IP, 0, 1280).unwrap();
    let mut relay = RelayControl::new(original);
    assert!(matches!(
        relay.accept(other, &client.request(), CONNECT_IP, 1280),
        Err(ShiftError::Channel)
    ));
    let (body, _) = relay
        .accept(original, &client.request(), CONNECT_IP, 1280)
        .unwrap();
    assert!(matches!(
        client.complete(other, &body),
        Err(ShiftError::Channel)
    ));
}

#[test]
fn response_from_other_request_is_rejected_even_on_same_lease() {
    let lease = channel(1, Carrier::Http2Capsules);
    let client = ClientControl::begin(lease, CONNECT_IP, 0, 1280).unwrap();
    let other = ClientControl::begin(lease, CONNECT_IP, 0, 1280).unwrap();
    assert!(client.hello.nonce != other.hello.nonce);
    let accept = Accept::new(other.hello.nonce, [1; 16], CONNECT_IP, 1280).unwrap();
    assert!(matches!(
        client.complete(lease, &accept.encode()),
        Err(ShiftError::Downgrade)
    ));
}

#[test]
fn relay_consumes_attempt_after_success_or_failure() {
    let lease = channel(1, Carrier::Http2Capsules);
    let request = ClientControl::begin(lease, CONNECT_IP, 0, 1280)
        .unwrap()
        .request();
    let mut relay = RelayControl::new(lease);
    assert!(relay.accept(lease, &request, CONNECT_IP, 1280).is_ok());
    assert!(matches!(
        relay.accept(lease, &request, CONNECT_IP, 1280),
        Err(ShiftError::Consumed)
    ));
    let mut relay = RelayControl::new(lease);
    assert!(matches!(
        relay.accept(lease, &request[..39], CONNECT_IP, 1280),
        Err(ShiftError::Length)
    ));
    assert!(matches!(
        relay.accept(lease, &request, CONNECT_IP, 1280),
        Err(ShiftError::Consumed)
    ));
}

#[test]
fn malformed_lengths_headers_and_zero_identifiers_are_refused() {
    let hello = Hello::new([1; 32], CONNECT_IP, 0, 1280).unwrap().encode();
    let accept = Accept::new([1; 32], [2; 16], CONNECT_IP, 1280)
        .unwrap()
        .encode();
    for len in 0..HELLO_LEN {
        assert_eq!(Hello::decode(&hello[..len]).err(), Some(ShiftError::Length));
    }
    for len in 0..ACCEPT_LEN {
        assert_eq!(
            Accept::decode(&accept[..len]).err(),
            Some(ShiftError::Length)
        );
    }
    assert_eq!(
        Hello::decode(&[0; HELLO_LEN + 1]).err(),
        Some(ShiftError::Length)
    );
    assert_eq!(
        Accept::decode(&[0; ACCEPT_LEN + 1]).err(),
        Some(ShiftError::Length)
    );
    let mut malformed = hello;
    malformed[0] = 2;
    assert_eq!(Hello::decode(&malformed).err(), Some(ShiftError::Version));
    malformed[0] = VERSION;
    malformed[1] = ACCEPT;
    assert_eq!(
        Hello::decode(&malformed).err(),
        Some(ShiftError::MessageKind)
    );
    malformed[1] = HELLO;
    malformed[2..34].fill(0);
    assert_eq!(
        Hello::decode(&malformed).err(),
        Some(ShiftError::Identifier)
    );
    let mut malformed = accept;
    malformed[34..50].fill(0);
    assert_eq!(
        Accept::decode(&malformed).err(),
        Some(ShiftError::Identifier)
    );
}

#[test]
fn deterministic_byte_mutation_is_bounded_and_roundtrips_if_valid() {
    let hello = Hello::new([1; 32], CONNECT_IP, CONNECT_UDP | HTTP_DATAGRAM, 1500)
        .unwrap()
        .encode();
    let accept = Accept::new([1; 32], [2; 16], CONNECT_IP | CONNECT_UDP, 1400)
        .unwrap()
        .encode();
    for i in 0..HELLO_LEN {
        for byte in 0..=255 {
            let mut fixture = hello;
            fixture[i] = byte;
            if let Ok(parsed) = Hello::decode(&fixture) {
                assert!(parsed.encode() == fixture);
            }
        }
    }
    for i in 0..ACCEPT_LEN {
        for byte in 0..=255 {
            let mut fixture = accept;
            fixture[i] = byte;
            if let Ok(parsed) = Accept::decode(&fixture) {
                assert!(parsed.encode() == fixture);
            }
        }
    }
}

#[test]
fn relay_can_choose_only_required_when_optional_not_supported() {
    let lease = channel(1, Carrier::Http3Datagrams);
    let client =
        ClientControl::begin(lease, TCP_CONNECT, CONNECT_UDP | HTTP_DATAGRAM, 1280).unwrap();
    let mut relay = RelayControl::new(lease);
    let (body, _) = relay
        .accept(lease, &client.request(), TCP_CONNECT, 1500)
        .unwrap();
    assert_eq!(
        client.complete(lease, &body).unwrap().selected(),
        TCP_CONNECT
    );
}
