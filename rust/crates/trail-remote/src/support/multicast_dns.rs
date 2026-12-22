//! The DNS messages of a one-shot multicast question (RFC 6762 §5.1): the query for one PTR record,
//! and the answer read back from a response, its names decompressed.

const HEADER_LENGTH: usize = 12;
const PTR: u16 = 12;
const CLASS_IN: u16 = 1;
/// The top bit of a record's class: the cache-flush bit, not part of the class.
const CACHE_FLUSH: u16 = 0x8000;
/// The flag of a response.
const RESPONSE: u16 = 0x8000;
/// Pointers a name may follow before it is taken for a loop.
const MAXIMUM_POINTERS: usize = 32;

/// A standard query for the PTR record of `name` (`4.3.2.1.in-addr.arpa.`), with the message ID
/// `id`; `None` when a label is empty or longer than 63 bytes.
pub(crate) fn ptr_query(id: u16, name: &str) -> Option<Vec<u8>> {
    let mut message = Vec::with_capacity(HEADER_LENGTH + name.len() + 6);
    message.extend_from_slice(&id.to_be_bytes());
    message.extend_from_slice(&0u16.to_be_bytes());
    message.extend_from_slice(&1u16.to_be_bytes());
    message.extend_from_slice(&[0, 0, 0, 0, 0, 0]);
    for label in name.trim_end_matches('.').split('.') {
        let length = u8::try_from(label.len()).ok().filter(|length| (1..=63).contains(length))?;
        message.push(length);
        message.extend_from_slice(label.as_bytes());
    }
    message.push(0);
    message.extend_from_slice(&PTR.to_be_bytes());
    message.extend_from_slice(&CLASS_IN.to_be_bytes());
    Some(message)
}

/// The host name the first live PTR record for `name` points to, labels joined by dots, in a
/// response to the query `id`; `None` when the message holds none.
pub(crate) fn ptr_answer(message: &[u8], id: u16, name: &str) -> Option<String> {
    if message.len() < HEADER_LENGTH {
        return None;
    }
    let field = |offset: usize| u16::from_be_bytes([message[offset], message[offset + 1]]);
    if field(0) != id || field(2) & RESPONSE == 0 {
        return None;
    }
    let questions = field(4);
    let records = usize::from(field(6)) + usize::from(field(8)) + usize::from(field(10));
    let mut offset = HEADER_LENGTH;
    for _ in 0..questions {
        let (_, after) = read_name(message, offset)?;
        offset = after.checked_add(4).filter(|end| *end <= message.len())?;
    }
    let wanted = name.trim_end_matches('.');
    for _ in 0..records {
        let (owner, after) = read_name(message, offset)?;
        let fixed = message.get(after..after + 10)?;
        let record_type = u16::from_be_bytes([fixed[0], fixed[1]]);
        let class = u16::from_be_bytes([fixed[2], fixed[3]]) & !CACHE_FLUSH;
        let time_to_live = u32::from_be_bytes([fixed[4], fixed[5], fixed[6], fixed[7]]);
        let data_length = usize::from(u16::from_be_bytes([fixed[8], fixed[9]]));
        let data_start = after + 10;
        let data_end = data_start.checked_add(data_length).filter(|end| *end <= message.len())?;
        // A record with no time to live is a goodbye: the name is going, not there.
        if record_type == PTR && class == CLASS_IN && time_to_live > 0 && owner.join(".").eq_ignore_ascii_case(wanted) {
            let (target, _) = read_name(message, data_start)?;
            if !target.is_empty() {
                return Some(target.join("."));
            }
        }
        offset = data_end;
    }
    None
}

/// The labels of the name at `offset` and where the bytes after it start, following compression
/// pointers.
fn read_name(message: &[u8], offset: usize) -> Option<(Vec<String>, usize)> {
    let mut labels = Vec::new();
    let mut position = offset;
    let mut end = None;
    let mut pointers = 0;
    loop {
        let length = *message.get(position)?;
        match length & 0xC0 {
            0x00 => {
                if length == 0 {
                    return Some((labels, end.unwrap_or(position + 1)));
                }
                let label = message.get(position + 1..position + 1 + usize::from(length))?;
                labels.push(String::from_utf8_lossy(label).into_owned());
                position += 1 + usize::from(length);
            }
            0xC0 => {
                let low = *message.get(position + 1)?;
                if end.is_none() {
                    end = Some(position + 2);
                }
                pointers += 1;
                if pointers > MAXIMUM_POINTERS {
                    return None;
                }
                position = (usize::from(length & 0x3F) << 8) | usize::from(low);
            }
            _ => return None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A response to `query` with one PTR answer whose owner points back at the question.
    fn response(query: &[u8], target: &[&str], time_to_live: u32) -> Vec<u8> {
        let mut message = query.to_vec();
        message[2] = 0x84;
        message[7] = 1;
        message.extend_from_slice(&[0xC0, 0x0C]);
        message.extend_from_slice(&PTR.to_be_bytes());
        message.extend_from_slice(&(CLASS_IN | CACHE_FLUSH).to_be_bytes());
        message.extend_from_slice(&time_to_live.to_be_bytes());
        let mut data = Vec::new();
        for label in target {
            data.push(label.len() as u8);
            data.extend_from_slice(label.as_bytes());
        }
        data.push(0);
        message.extend_from_slice(&(data.len() as u16).to_be_bytes());
        message.extend_from_slice(&data);
        message
    }

    #[test]
    fn the_query_asks_for_one_ptr_record_of_the_name() {
        let query = ptr_query(0x1234, "20.1.168.192.in-addr.arpa.").unwrap();
        assert_eq!(&query[..12], &[0x12, 0x34, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
        assert_eq!(&query[12..15], &[2, b'2', b'0']);
        assert_eq!(&query[query.len() - 5..], &[0, 0, 12, 0, 1]);
        assert_eq!(ptr_query(1, "a..b"), None);
    }

    #[test]
    fn the_answer_reads_through_compression_and_skips_goodbyes() {
        let name = "20.1.168.192.in-addr.arpa.";
        let query = ptr_query(7, name).unwrap();
        let answered = response(&query, &["iPhone-de-Ada", "local"], 120);
        assert_eq!(ptr_answer(&answered, 7, name).as_deref(), Some("iPhone-de-Ada.local"));
        assert_eq!(ptr_answer(&answered, 8, name), None);
        assert_eq!(ptr_answer(&response(&query, &["iPhone-de-Ada", "local"], 0), 7, name), None);
        assert_eq!(ptr_answer(&query, 7, name), None);
    }

    #[test]
    fn a_pointer_loop_is_no_name() {
        let mut message = vec![0u8; 12];
        message.extend_from_slice(&[0xC0, 0x0C]);
        assert_eq!(read_name(&message, 12), None);
    }
}
