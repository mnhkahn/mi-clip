//! Bounded decoder for the message center's compact WLAN topic records.
//! Only call this after authenticating and decrypting the enclosing payload.

pub const CLIPBOARD_TOPIC: u8 = 2;
pub const MAX_INLINE_TEXT: usize = 3072;
const MAX_PACKET: usize = 131_072;

pub const MIME_TEXT_HTML: u8 = 185;
pub const MIME_TEXT_PLAIN: u8 = 189;
pub const MIME_TEXT_RTF: u8 = 191;
pub const MIME_TEXT_UNIVERSAL: u8 = 236;
pub const MIME_TEXT_UNIVERSAL_HTML: u8 = 237;
pub const MIME_IMAGE_UNIVERSAL_BMP: u8 = 238;
pub const MIME_TEXT_UNIVERSAL_BOTH: u8 = 239;
pub const MIME_IMAGE_ANY: u8 = 240;

#[derive(Debug, PartialEq, Eq)]
pub struct Topic<'a> {
    pub id: u8,
    pub sequence: u8,
    pub base: &'a [u8],
    pub extension: &'a [u8],
}

impl<'a> Topic<'a> {
    /// 7-bit BroadcastCodec sequence (`base[0] >> 1`), used when pulling full
    /// content over the `universalClipboard` channel.
    pub fn broadcast_sequence(&self) -> Option<u8> {
        self.base.first().map(|b| b >> 1)
    }

    pub fn needs_channel_pull(&self) -> bool {
        self.base.first().is_some_and(|b| b & 1 != 0)
    }

    pub fn mime_codes(&self) -> &'a [u8] {
        self.base.get(1..).unwrap_or(&[])
    }

    /// Single inline text item only. Long text and rich content require a separate channel.
    pub fn short_text(&self) -> Option<&'a str> {
        if self.id != CLIPBOARD_TOPIC
            || self.base.len() != 2
            || self.base[0] & 1 != 0
            || self.base[1] != MIME_TEXT_UNIVERSAL
        {
            return None;
        }
        std::str::from_utf8(self.extension).ok()
    }

    /// Decode inline single-MIME or multi-MIME (`[index_be_u32, len_be_u32, utf8]`)
    /// short text/HTML items when the broadcast carries inline bytes.
    pub fn inline_items(&self) -> Option<Vec<(u8, &'a str)>> {
        if self.id != CLIPBOARD_TOPIC || self.needs_channel_pull() {
            return None;
        }
        let mimes = self.mime_codes();
        if mimes.is_empty() || self.extension.is_empty() {
            return None;
        }
        if mimes.len() == 1 {
            let code = mimes[0];
            if !matches!(
                code,
                MIME_TEXT_UNIVERSAL | MIME_TEXT_PLAIN | MIME_TEXT_UNIVERSAL_HTML | MIME_TEXT_HTML
            ) {
                return None;
            }
            let text = std::str::from_utf8(self.extension).ok()?;
            return Some(vec![(code, text)]);
        }
        if self.extension.len() < 8 {
            return None;
        }
        let mut items = Vec::new();
        let mut cursor = 0usize;
        while cursor + 8 <= self.extension.len() {
            let idx = u32::from_be_bytes(self.extension[cursor..cursor + 4].try_into().ok()?);
            let len = i32::from_be_bytes(self.extension[cursor + 4..cursor + 8].try_into().ok()?);
            let len = usize::try_from(len).ok()?;
            cursor += 8;
            let slice = self.extension.get(cursor..cursor + len)?;
            cursor += len;
            let text = std::str::from_utf8(slice).ok()?;
            let code = mimes
                .get(idx as usize)
                .copied()
                .unwrap_or(MIME_TEXT_UNIVERSAL);
            items.push((code, text));
        }
        if cursor != self.extension.len() || items.is_empty() {
            return None;
        }
        Some(items)
    }
}

fn take<'a>(input: &mut &'a [u8], length: usize) -> Option<&'a [u8]> {
    let part = input.get(..length)?;
    *input = &input[length..];
    Some(part)
}

/// Decode static topic IDs. Extended topic definitions (254/255) are not yet supported.
/// Reject truncated records instead of treating missing content as an empty clipboard.
pub fn decode(packet: &[u8]) -> Option<Vec<Topic<'_>>> {
    if packet.len() > MAX_PACKET {
        return None;
    }
    let mut input = packet;
    let _packet_flags = *take(&mut input, 1)?.first()?;
    if input.is_empty() {
        return None;
    }
    let mut topics = Vec::new();
    while !input.is_empty() {
        if topics.len() == 256 {
            return None;
        }
        let header = take(&mut input, 2)?;
        let id = header[0];
        if id >= 254 {
            return None;
        }
        let base = take(&mut input, usize::from(header[1] >> 4))?;
        let low = take(&mut input, 1)?[0];
        let length = if low & 0x80 == 0 {
            usize::from(low)
        } else {
            let high = take(&mut input, 1)?[0];
            // This format uses at most two seven-bit groups.
            if high & 0x80 != 0 {
                return None;
            }
            usize::from(low & 0x7f) | (usize::from(high) << 7)
        };
        let extension = take(&mut input, length)?;
        topics.push(Topic {
            id,
            sequence: header[1] & 15,
            base,
            extension,
        });
    }
    Some(topics)
}

pub fn topic_name(id: u8) -> &'static str {
    match id {
        1 => "power",
        CLIPBOARD_TOPIC => "universalClipboard",
        3 => "relay",
        4 => "handoff",
        5 => "notify",
        _ => "unknown",
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum ClipboardEvent<'a> {
    Text(&'a str),
    Rich {
        plain: Option<&'a str>,
        html: Option<&'a str>,
    },
    Pull {
        sequence: u8,
        mimes: Vec<u8>,
    },
    Unsupported,
}

fn is_pullable_mime(code: u8) -> bool {
    matches!(
        code,
        MIME_TEXT_UNIVERSAL
            | MIME_TEXT_UNIVERSAL_HTML
            | MIME_TEXT_UNIVERSAL_BOTH
            | MIME_TEXT_PLAIN
            | MIME_TEXT_HTML
            | MIME_IMAGE_UNIVERSAL_BMP
            | MIME_IMAGE_ANY
            | 151..=159 | 241 | 242
    )
}

pub fn clipboard_event(payload: &[u8]) -> Option<ClipboardEvent<'_>> {
    use crate::wire;
    if payload.first() != Some(&1) {
        return None;
    }
    let networking = &payload[1..];
    if !wire::fields(networking)?.contains(&wire::Field::Integer(1, 4)) {
        return None;
    }
    let message = wire::bytes_field(networking, 8)?;
    let packet = wire::bytes_field(message, 1)?;
    let topics = decode(packet)?;
    let topic = topics.into_iter().rev().find(|t| t.id == CLIPBOARD_TOPIC)?;
    if let Some(text) = topic.short_text() {
        return Some(ClipboardEvent::Text(text));
    }
    if let Some(items) = topic.inline_items() {
        let plain = items
            .iter()
            .find(|(code, _)| matches!(*code, MIME_TEXT_UNIVERSAL | MIME_TEXT_PLAIN))
            .map(|(_, text)| *text);
        let html = items
            .iter()
            .find(|(code, _)| matches!(*code, MIME_TEXT_UNIVERSAL_HTML | MIME_TEXT_HTML))
            .map(|(_, text)| *text);
        if plain.is_some() || html.is_some() {
            return Some(if html.is_none() {
                ClipboardEvent::Text(plain.unwrap())
            } else {
                ClipboardEvent::Rich { plain, html }
            });
        }
    }
    let mimes = topic.mime_codes();
    if let Some(sequence) = topic.broadcast_sequence() {
        let requires_pull = topic.needs_channel_pull()
            || mimes.contains(&MIME_TEXT_UNIVERSAL_BOTH)
            || (topic.extension.is_empty() && !mimes.is_empty());
        if requires_pull && mimes.iter().any(|&code| is_pullable_mime(code)) {
            return Some(ClipboardEvent::Pull {
                sequence,
                mimes: mimes.to_vec(),
            });
        }
    }
    Some(ClipboardEvent::Unsupported)
}

pub fn payload_text(payload: &[u8]) -> Option<&str> {
    match clipboard_event(payload)? {
        ClipboardEvent::Text(text) => Some(text),
        ClipboardEvent::Rich { plain, .. } => plain,
        ClipboardEvent::Pull { .. } | ClipboardEvent::Unsupported => None,
    }
}

/// Encode one inline UTF-8 text item, including its networking module envelope.
pub fn text_payload(text: &str, sequence: u8) -> Option<Vec<u8>> {
    use crate::wire::{integer, message};
    if text.is_empty() || text.len() > MAX_INLINE_TEXT {
        return None;
    }
    let mut packet = vec![
        0,
        CLIPBOARD_TOPIC,
        0x20 | (sequence & 15),
        (sequence & 127) << 1,
        236,
    ];
    let length = text.len();
    if length < 128 {
        packet.push(length as u8);
    } else {
        packet.push((length as u8 & 127) | 128);
        packet.push((length >> 7) as u8);
    }
    packet.extend(text.as_bytes());
    let mut payload = vec![1];
    payload.extend(integer(1, 4));
    payload.extend(message(8, &message(1, &packet)));
    Some(payload)
}

/// Native clipboard pull announcement for text: MIME 239 with the pull bit set
/// and an empty extension; the peer requests bytes over `universalClipboard`.
pub(crate) fn text_pull_payload(sequence: u8) -> Vec<u8> {
    use crate::wire::{integer, message};
    let sequence = sequence & 127;
    let packet = [
        0,
        CLIPBOARD_TOPIC,
        0x20 | (sequence & 15),
        ((sequence & 127) << 1) | 1,
        MIME_TEXT_UNIVERSAL_BOTH,
        0,
    ];
    let mut payload = vec![1];
    payload.extend(integer(1, 4));
    payload.extend(message(8, &message(1, &packet)));
    payload
}

/// A lazy file announcement. The extension is a display name, never a file
/// path or inline content; the authenticated peer must request the file bytes.
pub(crate) fn file_payload(name: &str, sequence: u8, mimes: &[u8]) -> Option<Vec<u8>> {
    use crate::wire::{integer, message};
    if name.is_empty() || name.len() > 240 || !(1..=128).contains(&mimes.len()) {
        return None;
    }
    // Native BroadcastCodec emits up to seven file MIME codes.
    let mut base = vec![((sequence & 127) << 1) | 1];
    base.extend(mimes.iter().take(7));
    let mut packet = vec![
        0,
        CLIPBOARD_TOPIC,
        ((base.len() as u8) << 4) | (sequence & 15),
    ];
    packet.extend(base);
    if name.len() < 128 {
        packet.push(name.len() as u8);
    } else {
        packet.extend([(name.len() as u8 & 127) | 128, (name.len() >> 7) as u8]);
    }
    packet.extend(name.as_bytes());
    let mut payload = vec![1];
    payload.extend(integer(1, 4));
    payload.extend(message(8, &message(1, &packet)));
    Some(payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn file_announcement_matches_native_lazy_encoding_and_never_becomes_text() {
        let payload = file_payload("sample.bin", 7, &[0]).unwrap();
        let body = crate::wire::bytes_field(&payload[1..], 8).unwrap();
        let topic = decode(crate::wire::bytes_field(body, 1).unwrap())
            .unwrap()
            .remove(0);
        // Cross-checked with the native encoder using a synthetic file only.
        assert_eq!(topic.base, &[0x0f, 0]);
        assert_eq!(topic.extension, b"sample.bin");
        assert!(payload_text(&payload).is_none());
    }
    #[test]
    fn text_envelope_handles_utf8_lengths_and_rejects_long_content() {
        for text in [
            "测试 Rust".to_owned(),
            "x".repeat(127),
            "y".repeat(128),
            "z".repeat(MAX_INLINE_TEXT),
        ] {
            assert_eq!(
                payload_text(&text_payload(&text, 127).unwrap()),
                Some(text.as_str())
            );
        }
        assert!(text_payload("", 0).is_none());
        assert!(text_payload(&"x".repeat(MAX_INLINE_TEXT + 1), 0).is_none());
        assert!(payload_text(&[0, 8, 4]).is_none());
    }

    #[test]
    fn text_pull_announcement_matches_native_shape_and_decodes_to_pull() {
        for sequence in [1u8, 7, 63, 127] {
            let payload = text_pull_payload(sequence);
            let body = crate::wire::bytes_field(&payload[1..], 8).unwrap();
            let topic = decode(crate::wire::bytes_field(body, 1).unwrap())
                .unwrap()
                .remove(0);
            assert_eq!(topic.id, CLIPBOARD_TOPIC);
            assert_eq!(topic.sequence, sequence & 15);
            assert_eq!(
                topic.base,
                [((sequence & 127) << 1) | 1, MIME_TEXT_UNIVERSAL_BOTH]
            );
            assert!(topic.extension.is_empty());
            assert!(payload_text(&payload).is_none());
            assert_eq!(
                clipboard_event(&payload),
                Some(ClipboardEvent::Pull {
                    sequence,
                    mimes: vec![MIME_TEXT_UNIVERSAL_BOTH],
                })
            );
        }
    }

    #[test]
    fn relay_is_not_clipboard() {
        let topics = decode(&[0, 3, 0x49, 0, 0, 0, 0, 0]).unwrap();
        assert_eq!(topics[0].id, 3);
        assert_ne!(topics[0].id, CLIPBOARD_TOPIC);
        assert_eq!(topics[0].sequence, 9);
        assert_eq!(topics[0].base.len(), 4);
        assert!(topics[0].extension.is_empty());
    }

    #[test]
    fn multiple_topics_and_two_byte_length() {
        let mut packet = vec![0, 1, 0, 0, 2, 0x21, 0, 236, 0x80, 1];
        packet.extend([b'x'; 128]);
        let topics = decode(&packet).unwrap();
        assert_eq!(topics.len(), 2);
        assert_eq!(topics[1].id, CLIPBOARD_TOPIC);
        assert_eq!(topics[1].base, &[0, 236]);
        assert_eq!(topics[1].extension.len(), 128);
    }

    #[test]
    fn truncation_cannot_become_empty_clipboard() {
        let packet = [0, 2, 0x20, 0, 236, 3, b'a', b'b', b'c'];
        for end in 0..packet.len() {
            assert!(decode(&packet[..end]).is_none(), "prefix {end}");
        }
        assert!(decode(&packet).is_some());
        assert!(decode(&[0, 2, 0, 0x80, 0x80]).is_none());
        assert!(decode(&[0, 255, 0, 0]).is_none());
        assert!(decode(&vec![0; MAX_PACKET + 1]).is_none());
    }

    #[test]
    fn unsupported_clipboard_content_is_distinct_from_malformed_or_unrelated_packets() {
        use crate::wire::{integer, message};
        // Non-pullable unknown MIME with inline payload stays Unsupported.
        let packet = [0, 2, 0x20, 0, 99, 1, 42];
        let mut payload = vec![1];
        payload.extend(integer(1, 4));
        payload.extend(message(8, &message(1, &packet)));
        assert_eq!(clipboard_event(&payload), Some(ClipboardEvent::Unsupported));
        assert!(payload_text(&payload).is_none());
        payload.pop();
        assert!(clipboard_event(&payload).is_none());

        // Observed Xiaomi 15 Pro Feishu copy: base=[0xce, 239], ext_len=0 -> Pull(seq=103, [239]).
        let feishu = [0, 2, 0x27, 0xce, MIME_TEXT_UNIVERSAL_BOTH, 0];
        let mut payload = vec![1];
        payload.extend(integer(1, 4));
        payload.extend(message(8, &message(1, &feishu)));
        assert_eq!(
            clipboard_event(&payload),
            Some(ClipboardEvent::Pull {
                sequence: 103,
                mimes: vec![MIME_TEXT_UNIVERSAL_BOTH],
            })
        );

        // Multi-MIME inline short text: [0, len, plain, 1, len, html]
        let plain = "飞书";
        let html = "<b>飞书</b>";
        let mut ext = Vec::new();
        ext.extend(0u32.to_be_bytes());
        ext.extend((plain.len() as u32).to_be_bytes());
        ext.extend(plain.as_bytes());
        ext.extend(1u32.to_be_bytes());
        ext.extend((html.len() as u32).to_be_bytes());
        ext.extend(html.as_bytes());
        let mut multi = vec![
            0,
            2,
            0x31,
            10,
            MIME_TEXT_UNIVERSAL,
            MIME_TEXT_UNIVERSAL_HTML,
        ];
        multi.push(ext.len() as u8);
        multi.extend(&ext);
        let mut payload = vec![1];
        payload.extend(integer(1, 4));
        payload.extend(message(8, &message(1, &multi)));
        assert_eq!(
            clipboard_event(&payload),
            Some(ClipboardEvent::Rich {
                plain: Some(plain),
                html: Some(html),
            })
        );
    }

    #[test]
    fn short_text_requires_clipboard_topic_inline_flag_and_text_mime() {
        let text = "测试 Rust".as_bytes();
        let topic = Topic {
            id: 2,
            sequence: 0,
            base: &[8, 236],
            extension: text,
        };
        assert_eq!(topic.short_text(), Some("测试 Rust"));
        assert!(Topic { id: 3, ..topic }.short_text().is_none());
        assert!(
            Topic {
                base: &[9, 236],
                ..topic
            }
            .short_text()
            .is_none()
        );
        assert!(
            Topic {
                base: &[8, 237],
                ..topic
            }
            .short_text()
            .is_none()
        );
        assert!(
            Topic {
                extension: &[255],
                ..topic
            }
            .short_text()
            .is_none()
        );
    }
}
