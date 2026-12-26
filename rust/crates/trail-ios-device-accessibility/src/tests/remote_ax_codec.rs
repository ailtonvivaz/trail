use super::remote_ax_fixture::RemoteAxFixture;
use crate::*;

fn entry(key: &str, value: BinaryPlistValue) -> BinaryPlistEntry {
    BinaryPlistEntry::new(key, value)
}

fn text(value: &str) -> BinaryPlistValue {
    BinaryPlistValue::String(value.to_owned())
}

#[test]
fn binary_plist_roundtrips_every_value_kind() {
    let value = BinaryPlistValue::Dictionary(vec![
        entry("text", text("olá, mundo")),
        entry("ascii", text("hello")),
        entry("flag", BinaryPlistValue::Bool(true)),
        entry("small", BinaryPlistValue::Integer(7)),
        entry("big", BinaryPlistValue::Integer((u64::MAX - 3) as i64)),
        entry("negative", BinaryPlistValue::Integer(-5)),
        entry("real", BinaryPlistValue::Real(1.5)),
        entry("data", BinaryPlistValue::Data(vec![1, 2, 3])),
        entry("uid", BinaryPlistValue::Uid(300)),
        entry("long", text(&"x".repeat(40))),
        entry("list", BinaryPlistValue::Array((0..300).map(BinaryPlistValue::Integer).collect())),
    ]);
    assert_eq!(BinaryPlist::decode(&BinaryPlist::encode(&value)).unwrap(), value);
}

#[test]
fn binary_plist_rejects_garbage() {
    assert!(BinaryPlist::decode(b"nope").is_err());
    let mut truncated = BinaryPlist::encode(&BinaryPlistValue::Array(vec![text("abc")]));
    truncated.truncate(truncated.len() - 10);
    assert!(BinaryPlist::decode(&truncated).is_err());
}

#[test]
fn keyed_archive_roundtrips_the_values_the_host_sends() {
    let key = |name: &str| KeyedArchiveValue::String(name.to_owned());
    let value = KeyedArchiveValue::Dictionary(vec![
        KeyedArchiveEntry::new(
            key("attributes"),
            KeyedArchiveValue::Array(vec![KeyedArchiveValue::Integer(8), KeyedArchiveValue::Integer(21)]),
        ),
        KeyedArchiveEntry::new(key("point"), KeyedArchiveValue::Point { x: 10.5, y: 20.0 }),
        KeyedArchiveEntry::new(key("text"), key("hi")),
    ]);
    for value in [value, KeyedArchiveValue::Bool(true), KeyedArchiveValue::Data(vec![9])] {
        assert_eq!(KeyedArchive::decode(&KeyedArchive::encode(&value)).unwrap(), value);
    }
}

#[test]
fn request_archive_carries_the_translation_object_and_type() {
    let object = AxpTranslationObject { pid: 42, object_id: u64::MAX - 1, is_application_element: true };
    let archived = AxpCodec::encode_request(&AxpTranslatorRequest::attributes(object));
    let KeyedArchiveValue::Other { class_name, fields } = KeyedArchive::decode(&archived).unwrap() else {
        panic!("request did not decode as an object");
    };
    assert_eq!(class_name, "AXPTranslatorRequest");
    let field = |name: &str| fields.iter().find(|field| field.name == name).map(|field| field.value.clone());
    assert_eq!(field("requestType"), Some(KeyedArchiveValue::Integer(5)));
    assert_eq!(field("clientType"), Some(KeyedArchiveValue::Integer(2)));
    assert_eq!(field("translation"), Some(KeyedArchiveValue::Object(object)));
}

#[test]
fn dtx_message_roundtrips_with_arguments_across_arbitrary_chunk_boundaries() {
    let message = DtxMessage {
        identifier: 9,
        conversation_index: 1,
        channel: -2,
        expects_reply: true,
        kind: DtxMessage::INVOKE,
        arguments: vec![vec![1, 2, 3], vec![7; 100]],
        payload: KeyedArchive::encode(&KeyedArchiveValue::String("hi".into())),
        wire_bytes: 0,
    };
    let wire = DtxCodec::encode(&message);
    for chunk in [1, 3, 31, 32, 33, wire.len()] {
        let mut decoder = DtxStreamDecoder::new();
        let out: Vec<DtxMessage> = wire.chunks(chunk).flat_map(|part| decoder.feed(part).unwrap()).collect();
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].identifier, 9);
        assert_eq!(out[0].channel, -2);
        assert!(out[0].expects_reply);
        assert_eq!(out[0].arguments, message.arguments);
        assert_eq!(out[0].selector().as_deref(), Some("hi"));
    }
}

#[test]
fn dtx_reassembles_a_fragmented_message() {
    let mut message = DtxMessage::new(5, DtxMessage::INVOKE);
    message.payload = KeyedArchive::encode(&KeyedArchiveValue::String("frag".into()));
    let full = DtxCodec::encode(&message);
    let body = &full[DtxCodec::HEADER_SIZE..];
    let half = body.len() / 2;
    let header = |fragment: u16, length: usize| {
        let mut data = full[..DtxCodec::HEADER_SIZE].to_vec();
        data[8] = (fragment & 0xFF) as u8;
        data[10] = 3;
        data[12..16].copy_from_slice(&(length as u32).to_le_bytes());
        data
    };
    let mut wire = header(0, body.len());
    wire.extend(header(1, half));
    wire.extend_from_slice(&body[..half]);
    wire.extend(header(2, body.len() - half));
    wire.extend_from_slice(&body[half..]);
    let out = DtxStreamDecoder::new().feed(&wire).unwrap();
    assert_eq!(out.len(), 1);
    assert_eq!(out[0].selector().as_deref(), Some("frag"));
}

#[test]
fn dtx_detects_a_stream_out_of_sync() {
    assert_eq!(DtxStreamDecoder::new().feed(&[0; 40]), Err(DtxError::OutOfSync));
}

#[test]
fn recorded_settings_session_decodes_with_the_selectors_of_the_index() {
    let fixture = RemoteAxFixture::settings_accessibility();
    let mut decoder = DtxStreamDecoder::new();
    let mut received = Vec::new();
    for entry in fixture.entries("rx") {
        received.extend(decoder.feed(&fixture.bytes(entry)).unwrap());
    }
    let expected = fixture
        .entries("rx")
        .filter(|entry| entry.fragments.unwrap_or(1) <= 1 || entry.fragment == Some(entry.fragments.unwrap_or(1) - 1))
        .count();
    assert_eq!(received.len(), expected);
    let selectors: Vec<String> = received.iter().filter_map(DtxMessage::selector).collect();
    assert!(selectors.iter().any(|selector| selector == "hostAPIVersion"));
    assert!(selectors.iter().any(|selector| selector == "_notifyOfPublishedCapabilities:"));

    let mut sender = DtxStreamDecoder::new();
    let mut sent = Vec::new();
    for entry in fixture.entries("tx") {
        sent.extend(sender.feed(&fixture.bytes(entry)).unwrap());
    }
    // The fixture keeps the handshake, the front-app and tree exchange and one attributes request
    // out of a longer session, so two `processDataFromHost:` sends remain.
    let sent: Vec<String> = sent.iter().filter_map(DtxMessage::selector).collect();
    assert_eq!(sent.iter().filter(|selector| *selector == "processDataFromHost:").count(), 2);
    assert!(sent.iter().any(|selector| selector == "clientNeedsAccessibility:"));
}

#[test]
fn recorded_responses_decode_into_axp_responses_with_elements() {
    let fixture = RemoteAxFixture::settings_accessibility();
    let mut decoder = DtxStreamDecoder::new();
    let mut responses = Vec::new();
    for entry in fixture.entries("rx") {
        for message in decoder.feed(&fixture.bytes(entry)).unwrap() {
            if message.selector().as_deref() != Some("processDataFromRemoteDevice:") {
                continue;
            }
            if let Some(response) = message.arguments.first().and_then(|bytes| AxpCodec::decode_remote_payload(bytes)) {
                responses.push(response);
            }
        }
    }
    assert!(!responses.is_empty());
    let attributes: Vec<&AxpTranslatorResponse> = responses
        .iter()
        .filter(|response| {
            response.request_type == AxpRequestType::Attributes.raw_value() && response.notification == 0
        })
        .collect();
    assert!(!attributes.is_empty());
    assert!(attributes.iter().any(|response| {
        matches!(response.result.value_for(AxpAttribute::Frame), Some(KeyedArchiveValue::Rect { .. }))
    }));
    // Pushed trees carry the element each attribute answer belongs to.
    assert!(responses.iter().filter_map(|response| response.result.value_for_string_key("treeDump")).any(|dump| {
        matches!(dump, KeyedArchiveValue::Array(list)
            if list.iter().any(|item| matches!(item, KeyedArchiveValue::Response(inner) if inner.object.is_some())))
    }));
    assert!(attributes.iter().any(|response| {
        !response.result.value_for(AxpAttribute::Label).map(KeyedArchiveValue::text).unwrap_or_default().is_empty()
    }));
}

/// A bplist whose array `i` references array `i + 1` twice: tiny on disk, 2^levels objects expanded.
fn shared_array_chain(levels: u8) -> Vec<u8> {
    let mut body = b"bplist00".to_vec();
    let mut offsets = Vec::new();
    for index in 0..levels {
        offsets.push(body.len());
        body.extend([0xA2, index + 1, index + 1]);
    }
    offsets.push(body.len());
    body.push(0xA0);
    let table = body.len() as u64;
    for offset in &offsets {
        body.extend([(offset >> 8) as u8, (offset & 0xFF) as u8]);
    }
    body.extend([0, 0, 0, 0, 0, 0, 2, 1]);
    body.extend((offsets.len() as u64).to_be_bytes());
    body.extend(0u64.to_be_bytes());
    body.extend(table.to_be_bytes());
    body
}

#[test]
fn binary_plist_refuses_shared_containers_that_would_expand_exponentially() {
    let empty = BinaryPlistValue::Array(Vec::new());
    let pair = BinaryPlistValue::Array(vec![empty.clone(), empty]);
    assert_eq!(BinaryPlist::decode(&shared_array_chain(2)).unwrap(), BinaryPlistValue::Array(vec![pair.clone(), pair]));
    assert_eq!(BinaryPlist::decode(&shared_array_chain(40)), Err(BinaryPlistError::TooLarge));
}

#[test]
fn keyed_archive_refuses_shared_uids_that_would_expand_exponentially() {
    let levels = 40;
    let mut objects = vec![text("$null"), BinaryPlistValue::Dictionary(vec![entry("$classname", text("NSArray"))])];
    for level in 0..levels {
        let next = objects.len() as u64 + 1;
        let children = if level == levels - 1 {
            Vec::new()
        } else {
            vec![BinaryPlistValue::Uid(next), BinaryPlistValue::Uid(next)]
        };
        objects.push(BinaryPlistValue::Dictionary(vec![
            entry("$class", BinaryPlistValue::Uid(1)),
            entry("NS.objects", BinaryPlistValue::Array(children)),
        ]));
    }
    let archive = BinaryPlist::encode(&BinaryPlistValue::Dictionary(vec![
        entry("$archiver", text("NSKeyedArchiver")),
        entry("$objects", BinaryPlistValue::Array(objects)),
        entry("$top", BinaryPlistValue::Dictionary(vec![entry("root", BinaryPlistValue::Uid(2))])),
        entry("$version", BinaryPlistValue::Integer(100_000)),
    ]));
    assert_eq!(KeyedArchive::decode(&archive), Err(KeyedArchiveError::TooLarge));
}

/// A minimal valid plist whose single object is `object`, with a hand-built trailer (offset size 1,
/// reference size 1).
fn plist(object: &[u8]) -> Vec<u8> {
    let mut bytes = b"bplist00".to_vec();
    bytes.extend_from_slice(object);
    let table_offset = bytes.len() as u64;
    bytes.push(8);
    bytes.extend([0, 0, 0, 0, 0, 0, 1, 1]);
    bytes.extend(1u64.to_be_bytes());
    bytes.extend(0u64.to_be_bytes());
    bytes.extend(table_offset.to_be_bytes());
    bytes
}

#[test]
fn binary_plist_lengths_from_the_device_never_panic() {
    let maximum = i64::MAX as u64;
    for marker in [0x40u8, 0x50, 0x60, 0xA0, 0xD0] {
        // 0xF nibble, then an 8-byte integer.
        for length in [maximum, u64::MAX, maximum / 2, maximum / 2 + 1] {
            let mut object = vec![marker | 0x0F, 0x13];
            object.extend(length.to_be_bytes());
            assert!(BinaryPlist::decode(&plist(&object)).is_err(), "marker {marker:#x} length {length}");
        }
    }
}

#[test]
fn binary_plist_rejects_trailers_with_bad_sizes_offsets_and_counts() {
    let good = BinaryPlist::encode(&BinaryPlistValue::Array(vec![text("abc")]));
    let patched = |index: usize, value: u8| {
        let mut data = good.clone();
        let at = data.len() - 32 + index;
        data[at] = value;
        data
    };
    // Offset size, reference size, count, top and table offset.
    for (index, value) in [(6, 0), (7, 0), (6, 255), (7, 255), (8, 0x7F), (16, 0x7F), (24, 0x7F)] {
        assert!(BinaryPlist::decode(&patched(index, value)).is_err(), "byte {index} = {value}");
    }
}

#[test]
fn dtx_keeps_the_largest_conversation_index() {
    let mut message = DtxMessage::new(1, DtxMessage::INVOKE);
    message.conversation_index = u32::MAX;
    let out = DtxStreamDecoder::new().feed(&DtxCodec::encode(&message)).unwrap();
    assert_eq!(out[0].conversation_index, u32::MAX);
    assert_eq!(out[0].conversation_index.wrapping_add(1), 0);
}

fn fragment_header(identifier: u32, fragment: u16, length: usize) -> Vec<u8> {
    let mut data = DtxCodec::encode(&DtxMessage::new(identifier, DtxMessage::INVOKE));
    data.truncate(DtxCodec::HEADER_SIZE);
    data[8..10].copy_from_slice(&fragment.to_le_bytes());
    data[10..12].copy_from_slice(&u16::MAX.to_le_bytes());
    data[12..16].copy_from_slice(&(length as u32).to_le_bytes());
    data[16..20].copy_from_slice(&identifier.to_le_bytes());
    data
}

#[test]
fn dtx_caps_simultaneous_partial_messages() {
    let mut decoder = DtxStreamDecoder::new();
    for identifier in 0..DtxCodec::MAXIMUM_PARTIAL_MESSAGES as u32 {
        decoder.feed(&fragment_header(identifier, 0, 0)).unwrap();
    }
    assert_eq!(decoder.feed(&fragment_header(9_999, 0, 0)), Err(DtxError::TooManyPartials));
}

#[test]
fn dtx_caps_the_total_bytes_held_by_partial_messages() {
    let mut decoder = DtxStreamDecoder::new();
    let chunk = 16 * 1024 * 1024;
    let body = vec![0u8; chunk];
    let mut thrown = None;
    for identifier in 0..(DtxCodec::MAXIMUM_PARTIAL_BYTES / chunk + 2) as u32 {
        decoder.feed(&fragment_header(identifier, 0, 0)).unwrap();
        let mut frame = fragment_header(identifier, 1, chunk);
        frame.extend_from_slice(&body);
        if let Err(error) = decoder.feed(&frame) {
            thrown = Some(error);
            break;
        }
    }
    assert_eq!(thrown, Some(DtxError::PartialTooLarge));
}
