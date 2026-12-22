//! Who uses each device, worked out from the leases on its Session.

use std::collections::{HashMap, HashSet};

use trail_base::DeviceId;
use trail_runtime::{ScreenTouchAuthor, SessionClientKindExt, SessionOwnerSnapshot, SessionSnapshot};
use trail_session::{SessionLeaseChange, SessionLeaseChangeKind};
use trail_wire::DeviceDriverEntry;

/// How long a client stays present after its last lease ends.
pub const DRIVER_GRACE_NANOSECONDS: u64 = 15_000_000_000;

#[derive(Debug, Clone, PartialEq)]
struct Entry {
    author: ScreenTouchAuthor,
    since: u64,
    /// When its last lease ended; `None` while it holds one.
    released_at: Option<u64>,
}

impl Entry {
    fn is_present(&self, now: u64) -> bool {
        self.released_at.is_none_or(|released_at| now < released_at.wrapping_add(DRIVER_GRACE_NANOSECONDS))
    }
}

struct Live {
    author: ScreenTouchAuthor,
    since: u64,
    named_at: Option<u64>,
}

/// The clients (CLI, MCP, Desktop) that hold a lease on a device's Session, and those that let go
/// less than the grace ago, so an agent that runs the CLI once per command stays present between
/// commands. The daemon's own owners and tests never count (`SessionClientKind::is_presence`).
///
/// Pure state, kept per lease: the directory seeds it with the Sessions as they are, then feeds it
/// every lease taken and let go (`SessionLeaseChange`) and every deadline it asks for. A lease
/// taken and let go between two reads still shows its client.
#[derive(Debug, Clone, Default)]
pub struct DeviceDriverPresence {
    /// The presence-counting leases held now, by device and lease key.
    leases: HashMap<DeviceId, HashMap<String, SessionOwnerSnapshot>>,
    devices: HashMap<DeviceId, HashMap<String, Entry>>,
}

fn lease_key(owner: &SessionOwnerSnapshot) -> String {
    owner.lease_id.clone().unwrap_or_else(|| format!("owner:{}", owner.owner_id))
}

impl DeviceDriverPresence {
    pub fn new() -> Self {
        Self::default()
    }

    /// The clients using `device_id`, oldest first.
    pub fn drivers(&self, device_id: &DeviceId) -> Vec<DeviceDriverEntry> {
        let mut drivers: Vec<DeviceDriverEntry> = self
            .devices
            .get(device_id)
            .into_iter()
            .flat_map(HashMap::values)
            .map(|entry| DeviceDriverEntry {
                author: entry.author.clone(),
                active: entry.released_at.is_none(),
                since_monotonic_nanoseconds: entry.since,
            })
            .collect();
        drivers.sort_by(|a, b| {
            (a.since_monotonic_nanoseconds, &a.author.instance_id)
                .cmp(&(b.since_monotonic_nanoseconds, &b.author.instance_id))
        });
        drivers
    }

    /// The clients of every device that has any.
    pub fn all_drivers(&self) -> HashMap<DeviceId, Vec<DeviceDriverEntry>> {
        self.devices.keys().map(|device_id| (device_id.clone(), self.drivers(device_id))).collect()
    }

    /// The next moment a client's grace ends, if any client is in its grace.
    pub fn next_deadline(&self) -> Option<u64> {
        self.devices
            .values()
            .flat_map(HashMap::values)
            .filter_map(|entry| Some(entry.released_at?.wrapping_add(DRIVER_GRACE_NANOSECONDS)))
            .min()
    }

    /// Takes the owners of every Session as they are now (the whole truth: a lease not in them has
    /// ended); returns the devices whose drivers changed.
    pub fn apply(&mut self, snapshots: &[SessionSnapshot], now: u64) -> HashSet<DeviceId> {
        let mut held: HashMap<DeviceId, HashMap<String, SessionOwnerSnapshot>> = HashMap::new();
        for snapshot in snapshots {
            for owner in snapshot.owners.iter().filter(|owner| owner.client_kind.is_presence()) {
                held.entry(snapshot.device_id.clone()).or_default().insert(lease_key(owner), owner.clone());
            }
        }
        let known: HashSet<DeviceId> =
            self.leases.keys().chain(held.keys()).chain(self.devices.keys()).cloned().collect();
        self.leases = held;
        known.into_iter().filter(|device_id| self.reconcile(device_id, now)).collect()
    }

    /// Takes one lease taken or let go; returns the devices whose drivers changed.
    pub fn record(&mut self, change: &SessionLeaseChange, now: u64) -> HashSet<DeviceId> {
        if !change.owner.client_kind.is_presence() {
            return HashSet::new();
        }
        let key = change.owner.lease_id.clone().unwrap_or_else(|| change.lease_id.clone());
        match change.kind {
            SessionLeaseChangeKind::Acquired => {
                self.leases.entry(change.device_id.clone()).or_default().insert(key, change.owner.clone());
            }
            SessionLeaseChangeKind::Released => {
                if let Some(leases) = self.leases.get_mut(&change.device_id) {
                    leases.remove(&key);
                    if leases.is_empty() {
                        self.leases.remove(&change.device_id);
                    }
                }
            }
        }
        if self.reconcile(&change.device_id, now) { HashSet::from([change.device_id.clone()]) } else { HashSet::new() }
    }

    /// Drops the clients whose grace ended by `now`; returns the devices whose drivers changed.
    pub fn expire(&mut self, now: u64) -> HashSet<DeviceId> {
        let mut changed = HashSet::new();
        self.devices.retain(|device_id, entries| {
            let before = entries.len();
            entries.retain(|_, entry| entry.is_present(now));
            if entries.len() != before {
                changed.insert(device_id.clone());
            }
            !entries.is_empty()
        });
        changed
    }

    /// Evicts a client's lingering inactivity grace on `device_id` (for example after a human Take
    /// Over). Active leases remain untouched. Returns true when the visible drivers changed.
    pub fn clear_grace(&mut self, device_id: &DeviceId, instance_id: &str) -> bool {
        let Some(entries) = self.devices.get_mut(device_id) else { return false };
        if entries.get(instance_id).is_none_or(|entry| entry.released_at.is_none()) {
            return false;
        }
        entries.remove(instance_id);
        if entries.is_empty() {
            self.devices.remove(device_id);
        }
        true
    }

    /// Brings `device_id`'s clients in line with its leases; true when they changed.
    fn reconcile(&mut self, device_id: &DeviceId, now: u64) -> bool {
        let mut live: HashMap<&str, Live> = HashMap::new();
        for owner in self.leases.get(device_id).into_iter().flat_map(HashMap::values) {
            let acquired = owner.acquired_monotonic_nanoseconds;
            let client = live.entry(&owner.client_instance_id).or_insert_with(|| Live {
                author: ScreenTouchAuthor {
                    kind: owner.client_kind,
                    instance_id: owner.client_instance_id.clone(),
                    name: None,
                },
                since: acquired,
                named_at: None,
            });
            client.since = client.since.min(acquired);
            // A name from any of the client's leases; the most recently acquired named lease wins.
            if let Some(name) = &owner.client_name
                && acquired >= client.named_at.unwrap_or(0)
            {
                client.author.name = Some(name.clone());
                client.named_at = Some(acquired);
            }
        }
        let before = self.devices.get(device_id).cloned().unwrap_or_default();
        let mut after = before.clone();
        for (instance_id, client) in &live {
            match after.get_mut(*instance_id) {
                Some(entry) => {
                    // A client keeps the name it gave while only its unnamed leases remain.
                    let name = client.author.name.clone().or_else(|| entry.author.name.take());
                    entry.author = ScreenTouchAuthor { name, ..client.author.clone() };
                    entry.released_at = None;
                }
                None => {
                    let entry = Entry { author: client.author.clone(), since: client.since, released_at: None };
                    after.insert((*instance_id).to_owned(), entry);
                }
            }
        }
        for (instance_id, entry) in &mut after {
            if entry.released_at.is_none() && !live.contains_key(instance_id.as_str()) {
                entry.released_at = Some(now);
            }
        }
        after.retain(|_, entry| entry.is_present(now));
        let changed = after != before;
        if after.is_empty() {
            self.devices.remove(device_id);
        } else {
            self.devices.insert(device_id.clone(), after);
        }
        changed
    }
}
