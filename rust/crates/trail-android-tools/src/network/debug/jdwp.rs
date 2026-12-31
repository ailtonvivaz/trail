//! Small JDWP reader for ART. Only the event thread pauses. Closing the socket releases
//! breakpoints and resumes suspended threads, including on cancellation or a missed deadline.

use std::collections::{HashMap, VecDeque};
use std::io::{Error, ErrorKind, Result};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use trail_android::AndroidAdbDeviceTracker;

pub(super) fn invalid() -> Error {
    Error::new(ErrorKind::InvalidData, "Unexpected Android debugger reply")
}

struct Reply {
    data: Vec<u8>,
    offset: usize,
}

impl Reply {
    fn take(&mut self, count: usize) -> Result<&[u8]> {
        let start = self.offset;
        self.offset = start.checked_add(count).ok_or_else(invalid)?;
        self.data.get(start..self.offset).ok_or_else(invalid)
    }

    fn number(&mut self, size: usize) -> Result<u64> {
        Ok(self.take(size)?.iter().fold(0, |value, byte| value << 8 | u64::from(*byte)))
    }

    fn word(&mut self) -> Result<usize> {
        Ok(self.number(4)? as usize)
    }

    fn string(&mut self) -> Result<String> {
        let count = self.word()?;
        Ok(String::from_utf8_lossy(self.take(count)?).into_owned())
    }

    fn tagged(&mut self, object_size: usize) -> Result<u64> {
        let size = match self.number(1)? as u8 {
            b'I' => 4,
            b'J' => 8,
            b'[' | b'L' | b's' | b't' | b'g' | b'l' | b'c' => object_size,
            _ => return Err(invalid()),
        };
        self.number(size)
    }
}

fn put(out: &mut Vec<u8>, value: u64, size: usize) {
    out.extend_from_slice(&value.to_be_bytes()[8 - size..]);
}

fn text(value: &str) -> Vec<u8> {
    let mut out = (value.len() as u32).to_be_bytes().to_vec();
    out.extend_from_slice(value.as_bytes());
    out
}

pub(super) struct Debugger {
    socket: TcpStream,
    sequence: u32,
    pending: VecDeque<Reply>,
    field: usize,
    method: usize,
    object: usize,
    class: usize,
    frame: usize,
    fields: HashMap<u64, HashMap<String, u64>>,
}

pub(super) struct Event {
    pub thread: u64,
    pub request: usize,
    pub prepared: Option<u64>,
}

// No traffic is normal. Once ART starts an event its thread can already be suspended.
async fn read_packet(
    socket: &mut (impl tokio::io::AsyncRead + Unpin),
    deadline: std::time::Duration,
) -> Result<(u32, u8, u16, Vec<u8>)> {
    let first = socket.read_u8().await?;
    tokio::time::timeout(deadline, async {
        let mut length = [first, 0, 0, 0];
        socket.read_exact(&mut length[1..]).await?;
        let size = u32::from_be_bytes(length) as usize;
        if !(11..=512 * 1024).contains(&size) {
            return Err(invalid());
        }
        let id = socket.read_u32().await?;
        let flags = socket.read_u8().await?;
        let code = socket.read_u16().await?;
        let mut data = vec![0; size - 11];
        socket.read_exact(&mut data).await?;
        Ok((id, flags, code, data))
    })
    .await
    .map_err(|_| Error::from(ErrorKind::TimedOut))?
}

impl Debugger {
    pub async fn connect(serial: &str, pid: u32) -> Result<Self> {
        let port = AndroidAdbDeviceTracker::server_port(&std::env::vars().collect());
        let mut socket = TcpStream::connect(("127.0.0.1", port)).await?;
        socket.set_nodelay(true)?;
        for request in [format!("host:transport:{serial}"), format!("jdwp:{pid}")] {
            socket.write_all(format!("{:04x}{request}", request.len()).as_bytes()).await?;
            let mut answer = [0; 4];
            socket.read_exact(&mut answer).await?;
            if &answer != b"OKAY" {
                return Err(invalid());
            }
        }
        socket.write_all(b"JDWP-Handshake").await?;
        let mut answer = [0; 14];
        socket.read_exact(&mut answer).await?;
        if &answer != b"JDWP-Handshake" {
            return Err(invalid());
        }
        let mut vm = Self::from_socket(socket);
        let mut sizes = vm.command(1, 7, vec![]).await?;
        vm.field = sizes.word()?;
        vm.method = sizes.word()?;
        vm.object = sizes.word()?;
        vm.class = sizes.word()?;
        vm.frame = sizes.word()?;
        if [vm.field, vm.method, vm.object, vm.class, vm.frame].iter().any(|n| !matches!(n, 4 | 8)) {
            return Err(invalid());
        }
        Ok(vm)
    }

    fn from_socket(socket: TcpStream) -> Self {
        Self {
            socket,
            sequence: 0,
            pending: VecDeque::new(),
            field: 0,
            method: 0,
            object: 0,
            class: 0,
            frame: 0,
            fields: HashMap::new(),
        }
    }

    async fn packet(&mut self) -> Result<Option<(u32, Reply)>> {
        let (id, flags, code, data) = read_packet(&mut self.socket, std::time::Duration::from_secs(2)).await?;
        let reply = Reply { data, offset: 0 };
        match (flags, code) {
            (128, 0) => Ok(Some((id, reply))),
            (0, 0x4064) if self.pending.len() < 32 => {
                self.pending.push_back(reply);
                Ok(None)
            }
            // ART may announce thread and application details over DDMS.
            (0, 0xc701) => Ok(None),
            _ => Err(invalid()),
        }
    }

    async fn command(&mut self, set: u8, command: u8, body: Vec<u8>) -> Result<Reply> {
        self.sequence = self.sequence.wrapping_add(1);
        let mut bytes = ((body.len() + 11) as u32).to_be_bytes().to_vec();
        bytes.extend(self.sequence.to_be_bytes());
        bytes.extend([0, set, command]);
        bytes.extend(body);
        self.socket.write_all(&bytes).await?;
        loop {
            if let Some((id, reply)) = self.packet().await? {
                return if id == self.sequence { Ok(reply) } else { Err(invalid()) };
            }
        }
    }

    pub async fn next(&mut self) -> Result<Event> {
        while self.pending.is_empty() {
            if self.packet().await?.is_some() {
                return Err(invalid());
            }
        }
        let mut e = self.pending.pop_front().ok_or_else(invalid)?;
        if e.number(1)? != 1 || e.word()? != 1 {
            return Err(invalid());
        }
        let kind = e.number(1)?;
        let request = e.word()?;
        let thread = e.number(self.object)?;
        let prepared = match kind {
            2 => None,
            8 => {
                e.take(1)?;
                Some(e.number(self.class)?)
            }
            _ => return Err(invalid()),
        };
        Ok(Event { thread, request, prepared })
    }

    pub async fn resume(&mut self, thread: u64) -> Result<()> {
        let mut body = vec![];
        put(&mut body, thread, self.object);
        self.command(11, 3, body).await?;
        Ok(())
    }

    pub async fn receiver(&mut self, thread: u64) -> Result<u64> {
        let mut args = vec![];
        put(&mut args, thread, self.object);
        let mut query = args.clone();
        query.extend([0, 0, 0, 0, 0, 0, 0, 1]);
        let mut frames = self.command(11, 6, query).await?;
        if frames.word()? != 1 {
            return Err(invalid());
        }
        args.extend(frames.take(self.frame)?);
        self.command(16, 3, args).await?.tagged(self.object)
    }

    pub async fn class(&mut self, name: &str) -> Result<Option<u64>> {
        let mut classes = self.command(1, 2, text(&format!("L{};", name.replace('.', "/")))).await?;
        if classes.word()? == 0 {
            return Ok(None);
        }
        classes.take(1)?;
        let class = classes.number(self.class)?;
        Ok((classes.word()? & 2 != 0).then_some(class))
    }

    pub async fn watch_class(&mut self, name: &str) -> Result<usize> {
        let mut args = vec![8, 1, 0, 0, 0, 1, 5];
        args.extend(text(name));
        self.command(15, 1, args).await?.word()
    }

    pub async fn breakpoint(&mut self, class: u64, name: &str, signature: &str) -> Result<usize> {
        let mut args = vec![];
        put(&mut args, class, self.class);
        let mut methods = self.command(2, 5, args).await?;
        for _ in 0..methods.word()? {
            let method = methods.number(self.method)?;
            let found = methods.string()?;
            let descriptor = methods.string()?;
            methods.take(4)?;
            if found == name && descriptor == signature {
                // LocationOnly, at entry (DEX PC 0).
                let mut args = vec![2, 1, 0, 0, 0, 1, 7, 1];
                put(&mut args, class, self.class);
                put(&mut args, method, self.method);
                put(&mut args, 0, 8);
                return self.command(15, 1, args).await?.word();
            }
        }
        Err(invalid())
    }

    pub async fn fields<const N: usize>(&mut self, id: u64, names: [&str; N]) -> Result<[u64; N]> {
        if id == 0 {
            return Ok([0; N]);
        }
        let mut args = vec![];
        put(&mut args, id, self.object);
        let mut ty = self.command(9, 1, args.clone()).await?;
        ty.take(1)?;
        let class = ty.number(self.class)?;
        if !self.fields.contains_key(&class) {
            let mut query = vec![];
            put(&mut query, class, self.class);
            let mut fields = self.command(2, 4, query).await?;
            let mut map = HashMap::new();
            for _ in 0..fields.word()? {
                let field = fields.number(self.field)?;
                let name = fields.string()?;
                fields.string()?;
                fields.take(4)?;
                map.insert(name, field);
            }
            self.fields.insert(class, map);
        }
        let map = &self.fields[&class];
        let mut values = [0; N];
        let count = names.iter().filter(|name| map.contains_key(**name)).count();
        if count == 0 {
            return Ok(values);
        }
        put(&mut args, count as u64, 4);
        for name in names {
            if let Some(field) = map.get(name) {
                put(&mut args, *field, self.field)
            }
        }
        let mut result = self.command(9, 2, args).await?;
        if result.word()? != count {
            return Err(invalid());
        }
        for (i, name) in names.iter().enumerate() {
            if self.fields[&class].contains_key(*name) {
                values[i] = result.tagged(self.object)?
            }
        }
        Ok(values)
    }

    pub async fn string(&mut self, id: u64) -> Result<String> {
        let mut args = vec![];
        put(&mut args, id, self.object);
        self.command(10, 1, args).await?.string()
    }

    /// Pipeline StringReference.Value for a header block. A round trip per field can
    /// otherwise keep the app thread stopped for seconds on a busy transport.
    pub async fn strings(&mut self, ids: &[u64]) -> Result<Vec<String>> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let first = self.sequence.wrapping_add(1);
        let mut batch = Vec::new();
        for id in ids {
            self.sequence = self.sequence.wrapping_add(1);
            put(&mut batch, (11 + self.object) as u64, 4);
            batch.extend(self.sequence.to_be_bytes());
            batch.extend([0, 10, 1]);
            put(&mut batch, *id, self.object);
        }
        self.socket.write_all(&batch).await?;
        let mut strings = vec![None; ids.len()];
        let mut bytes = 0;
        for _ in ids {
            let (id, mut reply) = loop {
                if let Some(packet) = self.packet().await? {
                    break packet;
                }
            };
            let slot = strings.get_mut(id.wrapping_sub(first) as usize).ok_or_else(invalid)?;
            let string = reply.string()?;
            bytes += string.len();
            if bytes > 64 * 1024 || slot.replace(string).is_some() {
                return Err(invalid());
            }
        }
        strings.into_iter().map(|value| value.ok_or_else(invalid)).collect()
    }

    async fn array(&mut self, id: u64, start: usize, count: usize) -> Result<Reply> {
        let mut args = vec![];
        put(&mut args, id, self.object);
        put(&mut args, start as u64, 4);
        put(&mut args, count as u64, 4);
        let mut result = self.command(13, 2, args).await?;
        result.take(1)?;
        if result.word()? != count {
            return Err(invalid());
        }
        Ok(result)
    }

    pub async fn bytes(&mut self, id: u64, start: usize, count: usize) -> Result<Vec<u8>> {
        Ok(self.array(id, start, count).await?.take(count)?.to_vec())
    }

    pub async fn pairs(&mut self, id: u64) -> Result<Vec<(u64, u64)>> {
        if id == 0 {
            return Ok(vec![]);
        }
        let mut args = vec![];
        put(&mut args, id, self.object);
        let count = self.command(13, 1, args).await?.word()?;
        if count == 0 || count > 256 || count % 2 != 0 {
            return Ok(vec![]);
        }
        let mut result = self.array(id, 0, count).await?;
        (0..count / 2).map(|_| Ok((result.tagged(self.object)?, result.tagged(self.object)?))).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn preparation_during_lookup_installs_one_response_hook_and_resumes_the_thread() {
        use super::super::http::Inspector;
        use tokio::net::TcpListener;

        // A synthetic VM prepares the engine during the lookup. It can notify only an
        // existing observer, and its reply can describe the same class as the queued event.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
        let (mut peer, _) = listener.accept().await.unwrap();
        let mut vm = Debugger::from_socket(client);
        vm.class = 4;
        vm.method = 4;
        vm.object = 4;
        let script = async move {
            let mut watched = false;
            let mut installed = 0;
            loop {
                let (id, _, command, data) = read_packet(&mut peer, std::time::Duration::from_secs(2)).await.unwrap();
                let mut reply = Vec::new();
                match command {
                    0x0f01 => {
                        if data[0] == 8 {
                            watched = true;
                        } else {
                            installed += 1;
                        }
                        reply.extend(id.to_be_bytes());
                    }
                    0x0102 if id <= 2 => {
                        assert!(watched, "the class prepared before observation began");
                        reply.extend(1_u32.to_be_bytes());
                        reply.push(1);
                        reply.extend(7_u32.to_be_bytes());
                        reply.extend(2_u32.to_be_bytes());
                    }
                    0x0102 => reply.extend(0_u32.to_be_bytes()),
                    0x0205 => {
                        reply.extend(1_u32.to_be_bytes());
                        reply.extend(3_u32.to_be_bytes());
                        reply.extend(text("followUpRequest"));
                        reply.extend(text("()Lcom/android/okhttp/Request;"));
                        reply.extend(0_u32.to_be_bytes());
                    }
                    0x0b03 => assert_eq!(data, 9_u32.to_be_bytes()),
                    _ => panic!("unexpected synthetic operation {command}"),
                }
                peer.write_all(&((reply.len() + 11) as u32).to_be_bytes()).await.unwrap();
                peer.write_all(&id.to_be_bytes()).await.unwrap();
                peer.write_all(&[128, 0, 0]).await.unwrap();
                peer.write_all(&reply).await.unwrap();
                if command == 0x0b03 {
                    return installed;
                }
            }
        };
        let inspect = async {
            let mut inspector = Inspector::attach(&mut vm, std::sync::Arc::new(|_| {})).await.unwrap();
            inspector.inspect(&mut vm, Event { request: 1, prepared: Some(7), thread: 9 }).await.unwrap();
        };
        let (installed, ()) = tokio::join!(script, inspect);
        assert_eq!(installed, 1);
    }

    #[test]
    fn decodes_the_target_id_size_and_rejects_partial_values() {
        for size in [4, 8] {
            let mut data = vec![b'L'];
            put(&mut data, 42, size);
            data.extend(text("GET"));
            data.extend([b'I', 0, 0]);
            let mut reply = Reply { data, offset: 0 };
            assert_eq!(reply.tagged(size).unwrap(), 42);
            assert_eq!(reply.string().unwrap(), "GET");
            assert!(reply.tagged(size).is_err());
        }
    }

    #[test]
    fn a_claimed_string_length_cannot_read_past_the_packet() {
        let mut reply = Reply { data: vec![255; 4], offset: 0 };
        assert!(reply.string().is_err());
    }

    #[tokio::test]
    async fn idle_is_unbounded_but_a_partial_packet_has_a_deadline() {
        let (mut writer, mut reader) = tokio::io::duplex(64);
        let short = std::time::Duration::from_millis(10);
        assert!(tokio::time::timeout(short * 3, read_packet(&mut reader, short)).await.is_err());
        for fragment in [&[0u8][..], &[0, 0, 0, 12, 0, 0, 0, 1, 128, 0, 0][..]] {
            writer.write_all(fragment).await.unwrap();
            let result = tokio::time::timeout(short * 10, read_packet(&mut reader, short)).await.unwrap();
            assert_eq!(result.err().unwrap().kind(), ErrorKind::TimedOut);
        }
    }
}
