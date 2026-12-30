//! Initiating side of `Phone -> Mac` `universalClipboard` channel pull.
//! Used when the phone broadcasts non-inline clipboard updates such as
//! `text/universal-both-text-html` (239), `text/universal-html` (237),
//! long text (> 3 KiB), or images.
use crate::{
    clipboard, file_transport as ft, message_center as mc,
    wire::{self, Field},
};
use std::{
    io::Write,
    net::{SocketAddr, UdpSocket},
    time::{Duration, Instant},
};

const PULL_TIMEOUT: Duration = Duration::from_secs(12);
const MAX_PULL_TEXT_BYTES: usize = 4 * 1024 * 1024;

struct Output(UdpSocket);
impl Write for Output {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        self.0.send(data)
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

pub(crate) enum Pulled {
    Text(String),
    Rich {
        plain: Option<String>,
        html: Option<String>,
    },
    Image {
        mime: String,
        bytes: Vec<u8>,
    },
}

struct StreamState {
    id: u32,
    size: usize,
    mime: String,
    bytes: Vec<u8>,
}

pub(crate) struct Puller {
    pub sequence: u8,
    pub mimes: Vec<u8>,
    pub nonce: u32,
    key: [u8; 32],
    user_key: [u8; 32],
    client_id: u32,
    pub peer: Option<u8>,
    started: Instant,
    activity: Instant,
    socket: Option<UdpSocket>,
    reliable: Option<kcp::Kcp<Output>>,
    metadata_requested: bool,
    requested_indices: Vec<usize>,
    next_index: usize,
    stream: Option<StreamState>,
    collected: Vec<(String, Vec<u8>)>,
    finished: Option<Pulled>,
}

impl Puller {
    pub fn new(sequence: u8, mimes: Vec<u8>) -> anyhow::Result<Self> {
        let now = Instant::now();
        Ok(Self {
            sequence,
            mimes,
            nonce: u32::from_ne_bytes(crate::private::random()?) & 0x7fff_ffff,
            key: crate::private::random()?,
            user_key: crate::private::random()?,
            client_id: 1,
            peer: None,
            started: now,
            activity: now,
            socket: None,
            reliable: None,
            metadata_requested: false,
            requested_indices: Vec::new(),
            next_index: 0,
            stream: None,
            collected: Vec::new(),
            finished: None,
        })
    }

    pub fn control_wait(&self) -> Duration {
        if self.reliable.is_some() {
            Duration::from_millis(15)
        } else {
            Duration::from_millis(50)
        }
    }

    pub fn last_activity(&self) -> Instant {
        self.activity
    }

    pub fn logical_request(&self) -> Vec<u8> {
        let mut config = wire::integer(1, self.client_id.into());
        config.extend(wire::message(4, &self.key));
        config.extend(wire::message(5, &self.user_key));
        let mut user = wire::integer(1, 5);
        user.extend(wire::message(2, crate::networking::MAC_PACKAGE.as_bytes()));
        user.extend(wire::message(10, &config));
        let mut body = wire::integer(1, 1);
        body.extend(wire::message(
            2,
            crate::file_channel::PHONE_CLIPBOARD_SERVICE.as_bytes(),
        ));
        body.extend(wire::message(3, &user));
        body.extend(wire::integer(4, 48));
        body.extend(wire::integer(5, 10000));
        body.extend(wire::integer(6, 128));
        body.extend(wire::integer(7, 1));
        let mut out = wire::integer(1, 1);
        out.extend(wire::message(2, &body));
        out
    }

    pub fn port_request(&self) -> anyhow::Result<Vec<u8>> {
        let mut body = wire::integer(1, self.client_id.into());
        body.extend(wire::integer(2, 1));
        body.extend(wire::integer(3, self.nonce.into()));
        body.extend(wire::message(4, &self.key));
        body.extend(wire::message(5, &self.user_key));
        crate::file_channel::control_packet(2, 0, &body)
    }

    pub fn connect(
        &mut self,
        control: &crate::file_channel::Control<'_>,
        peer: SocketAddr,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.reliable.is_none() && control.kind == 3,
            "Unexpected clipboard pull port response"
        );
        anyhow::ensure!(
            number(control.body, 1)? == u64::from(self.client_id),
            "Wrong clipboard pull client identity"
        );
        let server = u32::try_from(number(control.body, 2)?)?;
        let port = u16::try_from(number(control.body, 3)?)?;
        anyhow::ensure!(server != 0 && port != 0, "Invalid clipboard pull peer port");
        let address = SocketAddr::new(peer.ip(), port);
        let socket = UdpSocket::bind(if peer.is_ipv4() {
            "0.0.0.0:0"
        } else {
            "[::]:0"
        })?;
        socket.connect(address)?;
        socket.set_nonblocking(true)?;
        let mut reliable = kcp::Kcp::new(0x12345678, Output(socket.try_clone()?));
        reliable.set_nodelay(true, 20, 2, true);
        reliable.set_wndsize(32, 128);
        reliable.set_mtu(1400)?;
        let mut info = ft::tlv(3, 0, &server.to_be_bytes())?;
        info.extend(ft::tlv(3, 1, &1u32.to_be_bytes())?);
        info.extend(ft::tlv(3, 2, &0xff00u32.to_be_bytes())?);
        reliable.send(&ft::union(0, 0x100, &info)?)?;
        reliable.update(0)?;
        reliable.flush()?;
        self.socket = Some(socket);
        self.reliable = Some(reliable);
        self.activity = Instant::now();
        crate::diagnostics::log(&format!(
            "Clipboard pull KCP connected to port {port} (seq={}, mimes={:?})",
            self.sequence, self.mimes
        ));
        Ok(())
    }

    pub fn poll(&mut self) -> anyhow::Result<Option<Pulled>> {
        if let Some(done) = self.finished.take() {
            return Ok(Some(done));
        }
        anyhow::ensure!(
            self.started.elapsed() < PULL_TIMEOUT,
            "Clipboard pull timed out"
        );
        let mut incoming = Vec::new();
        {
            let (Some(socket), Some(reliable)) = (self.socket.as_ref(), self.reliable.as_mut())
            else {
                return Ok(None);
            };
            let mut packet = [0u8; 65536];
            loop {
                match socket.recv(&mut packet) {
                    Ok(n) if n > 0 => {
                        reliable.input(&packet[..n])?;
                        self.activity = Instant::now();
                    }
                    Ok(_) => (),
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(e) => {
                        return Err(anyhow::Error::new(e).context("Clipboard pull UDP failed"));
                    }
                }
            }
            reliable.update(self.started.elapsed().as_millis() as u32)?;
            reliable.flush_ack()?;
            while let Ok(length) = reliable.peeksize() {
                anyhow::ensure!(length <= ft::MAX_PACKET, "Oversized clipboard pull frame");
                let mut message = vec![0u8; length];
                let count = reliable.recv(&mut message)?;
                anyhow::ensure!(count == length, "Truncated clipboard pull frame");
                self.activity = Instant::now();
                incoming.push(message);
            }
        }
        for message in incoming {
            self.handle_message(&message)?;
            if let Some(done) = self.finished.take() {
                return Ok(Some(done));
            }
        }
        if let Some(reliable) = self.reliable.as_mut() {
            reliable.flush()?;
        }
        Ok(None)
    }

    fn send_encrypted(&mut self, plain: &[u8]) -> anyhow::Result<()> {
        let reliable = self
            .reliable
            .as_mut()
            .ok_or_else(|| anyhow::anyhow!("Clipboard pull KCP unavailable"))?;
        reliable.send(&ft::seal(&self.key, plain)?)?;
        reliable.flush()?;
        Ok(())
    }

    fn send_clipboard_request(&mut self, kind: u64, field: u32, body: &[u8]) -> anyhow::Result<()> {
        let mut req = wire::integer(1, kind);
        req.extend(wire::message(field, body));
        self.send_encrypted(&ft::sdk_bytes(&req)?)
    }

    fn handle_message(&mut self, message: &[u8]) -> anyhow::Result<()> {
        let Ok(plain) = ft::open(&self.key, message) else {
            let handshake = ft::frame(message)?;
            crate::diagnostics::log(&format!(
                "Clipboard pull SDK handshake reply: kind=0x{:x} tag={}",
                handshake.kind, handshake.tag
            ));
            if !self.metadata_requested {
                self.metadata_requested = true;
                let req_body = wire::integer(1, self.sequence.into());
                let text_mime = self.mimes.iter().any(|&m| {
                    matches!(
                        m,
                        mc::MIME_TEXT_UNIVERSAL
                            | mc::MIME_TEXT_UNIVERSAL_HTML
                            | mc::MIME_TEXT_UNIVERSAL_BOTH
                            | mc::MIME_TEXT_PLAIN
                            | mc::MIME_TEXT_HTML
                    )
                });
                if text_mime {
                    // Text/HTML pull request: kind=0 (omitted in proto3), field 2 = { 1: seq }.
                    let req = wire::message(2, &req_body);
                    self.send_encrypted(&ft::sdk_bytes(&req)?)?;
                    crate::diagnostics::log(&format!(
                        "Clipboard pull sent text request (seq={})",
                        self.sequence
                    ));
                } else {
                    self.send_clipboard_request(1, 3, &req_body)?;
                    crate::diagnostics::log(&format!(
                        "Clipboard pull sent metadata request (seq={})",
                        self.sequence
                    ));
                }
            }
            return Ok(());
        };
        let sdk = ft::frame(&plain)?;
        let fields = ft::nodes(sdk.value)?;
        match (sdk.kind, sdk.tag) {
            (0x100, 1) => {
                anyhow::ensure!(
                    fields.len() == 1 && fields[0].kind == 5 && fields[0].tag == 0,
                    "Invalid clipboard pull bytes frame"
                );
                self.handle_protobuf(fields[0].value)?;
            }
            (0x100, 2) => {
                anyhow::ensure!(fields.len() == 3, "Invalid clipboard pull stream header");
                let id = u32::from_be_bytes(fields[0].value.try_into()?);
                let event = u32::from_be_bytes(fields[1].value.try_into()?);
                if event == 1 {
                    anyhow::ensure!(fields[2].value.len() >= 2, "Truncated stream header");
                    let header = ft::nodes(&fields[2].value[2..])?;
                    let attrs = ft::nodes(header[0].value)?;
                    let size = u64::from_be_bytes(attrs[0].value.try_into()?);
                    let mime = std::str::from_utf8(attrs[1].value)?.to_owned();
                    let limit = if mime.starts_with("image/") {
                        clipboard::MAX_IMAGE_BYTES
                    } else {
                        MAX_PULL_TEXT_BYTES
                    };
                    anyhow::ensure!(
                        size as usize <= limit,
                        "Pulled clipboard item exceeds size limit ({size} bytes)"
                    );
                    crate::diagnostics::log(&format!(
                        "Clipboard pull stream header: id={id} size={size} mime={mime}"
                    ));
                    self.stream = Some(StreamState {
                        id,
                        size: size as usize,
                        mime,
                        bytes: Vec::with_capacity((size as usize).min(65536)),
                    });
                    self.send_encrypted(&ft::sdk_event(id, 2)?)?;
                } else {
                    crate::diagnostics::log(&format!(
                        "Clipboard pull stream event: id={id} event={event}"
                    ));
                }
            }
            (0x100, 3) => {
                anyhow::ensure!(fields.len() == 4, "Invalid clipboard pull data frame");
                let id = u32::from_be_bytes(fields[0].value.try_into()?);
                let offset = i64::from_be_bytes(fields[1].value.try_into()?);
                let count = u32::from_be_bytes(fields[2].value.try_into()?) as usize;
                let chunk = fields[3].value;
                anyhow::ensure!(count == chunk.len(), "Clipboard pull chunk size mismatch");
                let complete = {
                    let stream = self
                        .stream
                        .as_mut()
                        .ok_or_else(|| anyhow::anyhow!("Data arrived without stream header"))?;
                    anyhow::ensure!(stream.id == id, "Unexpected clipboard stream ID");
                    if count == 0 {
                        true
                    } else {
                        anyhow::ensure!(
                            offset >= 0 && offset as usize == stream.bytes.len(),
                            "Out-of-order clipboard stream offset"
                        );
                        anyhow::ensure!(
                            stream.bytes.len() + count <= stream.size,
                            "Clipboard stream overflow"
                        );
                        stream.bytes.extend_from_slice(chunk);
                        stream.bytes.len() == stream.size
                    }
                };
                if complete {
                    let stream = self.stream.take().unwrap();
                    self.send_encrypted(&ft::sdk_event(stream.id, 3)?)?;
                    crate::diagnostics::log(&format!(
                        "Clipboard pull stream completed: mime={} bytes={}",
                        stream.mime,
                        stream.bytes.len()
                    ));
                    self.collected.push((stream.mime, stream.bytes));
                    self.request_next_item()?;
                }
            }
            other => {
                crate::diagnostics::log(&format!(
                    "Clipboard pull ignoring SDK frame kind=0x{:x} tag={}",
                    other.0, other.1
                ));
            }
        }
        Ok(())
    }

    fn handle_protobuf(&mut self, bytes: &[u8]) -> anyhow::Result<()> {
        let root = wire::fields(bytes)
            .ok_or_else(|| anyhow::anyhow!("Malformed clipboard pull protobuf"))?;
        let kind = number_in(&root, 1)?;
        if crate::diagnostics::active() {
            let schema: Vec<_> = root
                .iter()
                .map(|f| match f {
                    Field::Integer(n, v) => format!("{n}:int({v})"),
                    Field::Bytes(n, b) => format!("{n}:bytes({})", b.len()),
                })
                .collect();
            crate::diagnostics::log(&format!(
                "Clipboard pull protobuf reply: kind={kind} fields=[{}]",
                schema.join(", ")
            ));
        }
        match kind {
            2 => {
                // Direct text/HTML payload response in field 4 (`{ 1: seq, 5: utf8, ... }`).
                if let Some(body) = wire::bytes_field(bytes, 4) {
                    if let Some(pulled) = decode_direct_text_response(body, &self.mimes) {
                        self.finished = Some(pulled);
                        return Ok(());
                    }
                }
                // Fall back to file metadata pull if text response had no inline bytes.
                let req_body = wire::integer(1, self.sequence.into());
                self.send_clipboard_request(1, 3, &req_body)?;
            }
            3 => {
                // Metadata response in field 5.
                let body = wire::bytes_field(bytes, 5)
                    .ok_or_else(|| anyhow::anyhow!("Missing clipboard metadata body"))?;
                let fields = wire::fields(body)
                    .ok_or_else(|| anyhow::anyhow!("Malformed clipboard metadata body"))?;
                if let Some(pulled) = decode_direct_text_response(body, &self.mimes) {
                    self.finished = Some(pulled);
                    return Ok(());
                }
                let mut indices = Vec::new();
                for field in &fields {
                    if let Field::Bytes(3, entry_bytes) = field {
                        if let Some(entry_fields) = wire::fields(entry_bytes) {
                            let idx = number_in(&entry_fields, 1).unwrap_or(0) as usize;
                            indices.push(idx);
                        }
                    }
                }
                anyhow::ensure!(
                    !indices.is_empty(),
                    "Phone offered no pullable clipboard items"
                );
                self.requested_indices = indices;
                self.next_index = 0;
                self.request_next_item()?;
            }
            5 => {
                // Stream start acknowledgement; actual bytes arrive in SDK stream frames.
                if let Some(body) = wire::bytes_field(bytes, 7) {
                    if let Some(pulled) = decode_direct_text_response(body, &self.mimes) {
                        self.finished = Some(pulled);
                    }
                }
            }
            other => {
                anyhow::bail!("Unsupported clipboard pull protobuf kind {other}");
            }
        }
        Ok(())
    }

    fn request_next_item(&mut self) -> anyhow::Result<()> {
        if self.next_index < self.requested_indices.len() {
            let index = self.requested_indices[self.next_index];
            self.next_index += 1;
            let mut body = wire::integer(1, self.sequence.into());
            if index != 0 {
                body.extend(wire::integer(2, index as u64));
            }
            self.send_clipboard_request(4, 6, &body)?;
            crate::diagnostics::log(&format!(
                "Clipboard pull requested item index={index} (seq={})",
                self.sequence
            ));
        } else {
            self.finished = Some(finalize_collected(&self.collected, &self.mimes)?);
        }
        Ok(())
    }
}

fn decode_direct_text_response(body: &[u8], mimes: &[u8]) -> Option<Pulled> {
    let fields = wire::fields(body)?;
    // Check for direct UTF-8 payload fields (common shapes: field 2 = text/html,
    // field 3 = html/secondary when not a nested index/meta entry).
    let mut text_candidates: Vec<(u32, String)> = Vec::new();
    for f in &fields {
        if let Field::Bytes(id, raw) = f {
            if raw.is_empty() || raw.len() > MAX_PULL_TEXT_BYTES {
                continue;
            }
            // Skip nested metadata entry `{ 1: index, 2: { 1: name, 2: size } }` on field 3.
            if *id == 3 && looks_like_metadata_entry(raw) {
                continue;
            }
            if let Ok(s) = std::str::from_utf8(raw) {
                if !s.is_empty() && !s.chars().any(|c| c == '\0') {
                    text_candidates.push((*id, s.to_owned()));
                }
            }
        }
    }
    if text_candidates.is_empty() {
        return None;
    }
    if text_candidates.len() == 1 {
        let (_, text) = text_candidates.remove(0);
        return Some(classify_text_payload(&text, mimes));
    }
    let mut plain = None;
    let mut html = None;
    for (_, s) in text_candidates {
        if looks_like_html(&s) && html.is_none() {
            html = Some(s);
        } else if plain.is_none() {
            plain = Some(s);
        }
    }
    if plain.is_none() {
        plain = html.as_deref().map(strip_html).filter(|s| !s.is_empty());
    }
    Some(Pulled::Rich { plain, html })
}

fn looks_like_metadata_entry(raw: &[u8]) -> bool {
    let Some(fields) = wire::fields(raw) else {
        return false;
    };
    fields.iter().any(|f| {
        matches!(f, Field::Bytes(2, info) if wire::fields(info).is_some_and(|inf| {
            inf.iter().any(|x| matches!(x, Field::Bytes(1, _)))
                && inf.iter().any(|x| matches!(x, Field::Integer(2, _)))
        }))
    })
}

fn finalize_collected(collected: &[(String, Vec<u8>)], mimes: &[u8]) -> anyhow::Result<Pulled> {
    anyhow::ensure!(!collected.is_empty(), "No clipboard items received");
    if collected.len() == 1 && collected[0].0.starts_with("image/") {
        return Ok(Pulled::Image {
            mime: collected[0].0.clone(),
            bytes: collected[0].1.clone(),
        });
    }
    let mut plain: Option<String> = None;
    let mut html: Option<String> = None;
    for (mime, raw) in collected {
        if mime.starts_with("image/") && plain.is_none() && html.is_none() {
            return Ok(Pulled::Image {
                mime: mime.clone(),
                bytes: raw.clone(),
            });
        }
        // Check if payload uses multi-MIME framing `[index_be_u32, len_be_u32, utf8]...`.
        if let Some((p, h)) = decode_multi_mime_bytes(raw, mimes) {
            if p.is_some() {
                plain = p;
            }
            if h.is_some() {
                html = h;
            }
            continue;
        }
        if let Ok(text) = std::str::from_utf8(raw) {
            if mime.contains("html") || looks_like_html(text) {
                html = Some(text.to_owned());
            } else {
                plain = Some(text.to_owned());
            }
        }
    }
    if plain.is_none() && html.is_some() {
        plain = html.as_deref().map(strip_html).filter(|s| !s.is_empty());
    }
    match (plain, html) {
        (Some(p), None) => Ok(Pulled::Text(p)),
        (plain, Some(html)) => Ok(Pulled::Rich {
            plain,
            html: Some(html),
        }),
        (None, None) => {
            anyhow::bail!("Pulled clipboard stream contained no decodable text or image")
        }
    }
}

fn decode_multi_mime_bytes(raw: &[u8], mimes: &[u8]) -> Option<(Option<String>, Option<String>)> {
    if raw.len() < 8 {
        return None;
    }
    let first_idx = u32::from_be_bytes(raw[0..4].try_into().ok()?);
    if first_idx != 0 {
        return None;
    }
    let mut cursor = 0usize;
    let mut parts = Vec::new();
    while cursor + 8 <= raw.len() {
        let idx = u32::from_be_bytes(raw[cursor..cursor + 4].try_into().ok()?);
        let len = i32::from_be_bytes(raw[cursor + 4..cursor + 8].try_into().ok()?);
        let len = usize::try_from(len).ok()?;
        cursor += 8;
        let slice = raw.get(cursor..cursor + len)?;
        cursor += len;
        let text = std::str::from_utf8(slice).ok()?.to_owned();
        parts.push((idx, text));
    }
    if cursor != raw.len() || parts.is_empty() {
        return None;
    }
    let mut plain = None;
    let mut html = None;
    for (idx, text) in parts {
        let code = mimes.get(idx as usize).copied();
        if matches!(
            code,
            Some(mc::MIME_TEXT_UNIVERSAL_HTML | mc::MIME_TEXT_HTML)
        ) || (code.is_none() && looks_like_html(&text))
        {
            html = Some(text);
        } else if plain.is_none() {
            plain = Some(text);
        }
    }
    Some((plain, html))
}

fn classify_text_payload(text: &str, mimes: &[u8]) -> Pulled {
    let is_html = mimes.contains(&mc::MIME_TEXT_UNIVERSAL_HTML)
        || mimes.contains(&mc::MIME_TEXT_HTML)
        || (mimes.contains(&mc::MIME_TEXT_UNIVERSAL_BOTH) && looks_like_html(text));
    if is_html {
        let plain = strip_html(text);
        Pulled::Rich {
            plain: (!plain.is_empty()).then_some(plain),
            html: Some(text.to_owned()),
        }
    } else {
        Pulled::Text(text.to_owned())
    }
}

fn looks_like_html(text: &str) -> bool {
    let trimmed = text.trim_start();
    trimmed.starts_with('<') && trimmed.contains('>')
}

pub(crate) fn strip_html(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut chars = html.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '<' {
            let mut tag = String::new();
            for t in chars.by_ref() {
                if t == '>' {
                    break;
                }
                tag.push(t);
            }
            let lower = tag.trim().to_ascii_lowercase();
            if lower.starts_with("br")
                || lower == "/p"
                || lower == "/div"
                || lower == "/li"
                || lower == "/tr"
            {
                if !out.ends_with('\n') && !out.is_empty() {
                    out.push('\n');
                }
            }
        } else if c == '&' {
            let mut entity = String::new();
            while let Some(&next) = chars.peek() {
                if next == ';' || entity.len() >= 10 {
                    if next == ';' {
                        chars.next();
                    }
                    break;
                }
                entity.push(chars.next().unwrap());
            }
            match entity.as_str() {
                "amp" => out.push('&'),
                "lt" => out.push('<'),
                "gt" => out.push('>'),
                "quot" => out.push('"'),
                "apos" | "#39" => out.push('\''),
                "nbsp" => out.push(' '),
                _ => {
                    out.push('&');
                    out.push_str(&entity);
                }
            }
        } else {
            out.push(c);
        }
    }
    out.trim().to_owned()
}

fn number(input: &[u8], id: u32) -> anyhow::Result<u64> {
    let fields =
        wire::fields(input).ok_or_else(|| anyhow::anyhow!("Malformed clipboard pull field"))?;
    number_in(&fields, id)
}

fn number_in(fields: &[Field<'_>], id: u32) -> anyhow::Result<u64> {
    let mut values = fields
        .iter()
        .filter(|f| matches!(f, Field::Integer(n, _) | Field::Bytes(n, _) if *n == id));
    let value = match values.next() {
        Some(Field::Integer(_, v)) => *v,
        None => 0,
        _ => anyhow::bail!("Invalid clipboard pull integer"),
    };
    anyhow::ensure!(values.next().is_none(), "Duplicate clipboard pull integer");
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_html_extracts_plain_text_and_entities() {
        assert_eq!(
            strip_html("<p>飞书&amp;文本<br/>第二行 &lt;ok&gt;</p>"),
            "飞书&文本\n第二行 <ok>"
        );
    }

    #[test]
    fn finalize_collected_decodes_multi_mime_both_text_html() {
        let plain = "飞书消息";
        let html = "<div>飞书消息</div>";
        let mut raw = Vec::new();
        raw.extend(0u32.to_be_bytes());
        raw.extend((plain.len() as u32).to_be_bytes());
        raw.extend(plain.as_bytes());
        raw.extend(1u32.to_be_bytes());
        raw.extend((html.len() as u32).to_be_bytes());
        raw.extend(html.as_bytes());
        let pulled = finalize_collected(
            &[("text/universal-both-text-html".into(), raw)],
            &[mc::MIME_TEXT_UNIVERSAL, mc::MIME_TEXT_UNIVERSAL_HTML],
        )
        .unwrap();
        assert!(matches!(
            pulled,
            Pulled::Rich {
                plain: Some(ref p),
                html: Some(ref h)
            } if p == plain && h == html
        ));
    }

    #[test]
    fn decodes_live_phone_kind2_text_pull_reply() {
        // Matches observed Xiaomi 15 Pro response to kind=0 field=2 text pull:
        // kind=2, field 4 = { 1: 110, 5: utf8_bytes }.
        let mut body = wire::integer(1, 110);
        body.extend(wire::message(5, "飞书富文本同步测试".as_bytes()));
        let pulled = decode_direct_text_response(&body, &[mc::MIME_TEXT_UNIVERSAL_BOTH]).unwrap();
        assert!(matches!(pulled, Pulled::Text(ref t) if t == "飞书富文本同步测试"));
    }
}
