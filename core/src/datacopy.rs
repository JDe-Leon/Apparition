//! Copies an installed app's data to another installed app, on the device itself, for apps with a
//! lot of it (a game's downloaded assets: 24 GB in 190,000 files).
//!
//! `migrate` does the same for the copy an install replaces; this one is started by a person and
//! runs for as long as it takes, so it reports progress, copies several files at once, can be
//! stopped, and carries on where it ended: a file that already arrived isn't copied again.
//! Nothing in the old app is changed or removed, and nothing is kept in Apparition.
//!
//! Both apps must be development-signed (house_arrest vends only their containers). The Keychain
//! isn't in the container and can't be copied.

use std::{
    cell::RefCell,
    collections::{HashSet, VecDeque},
    time::{Duration, Instant},
};

use idevice::{
    IdeviceError, RsdService,
    afc::{AfcClient, opcode::AfcFopenMode},
    house_arrest::HouseArrestClient,
};
use rootcause::prelude::*;
use serde_json::{Map, Value, json};

use crate::migrate::{CHUNK, ROOTS, skipped, target_name};

/// Pairs of connections, each copying one file at a time.
const WORKERS: usize = 6;
/// How many of them read folders first when copying starts at once; they copy too afterwards.
const READERS: usize = 2;
/// With this much free storage copying starts at once, while the folders are still being read.
/// With less, everything is read first, so a device without room is told before anything is
/// copied. iOS doesn't say how much data an app holds; FF7EC's is about 24 GB.
const ROOMY: u64 = 40_000_000_000;
/// A copy that fails on this many files is stopped: the rest would fail the same way.
const MAX_FAILURES: usize = 25;
/// Storage left free after the copy, so the device isn't filled to the last byte.
const SPARE: u64 = 1 << 30;
const PROGRESS_EVERY: Duration = Duration::from_millis(500);
/// What opening, writing and closing one file costs, as the bytes copied in that time (measured on
/// a 24 GB copy): without it the bar stands at 99% through the last 150,000 small files.
const FILE_COST: u64 = 64 * 1024;

// MARK: What is copied

const FF7EC_OLD: &str = "com.square-enix.ff7ecww";
const FF7EC_NEW: &str = "com.ff7ec.reunion";
/// FF7EC's downloaded assets, stored by content: the same size is the same file.
const FF7EC_ASSETS: &str = "/Library/octo";
/// What FF7EC Reunion needs of the old game; its logs, web caches and mod test files stay behind.
const FF7EC_DATA: [&str; 8] = [
    "/Documents/MasterData",
    "/Documents/LocalizeText",
    "/Documents/MessagePack",
    "/Library/Application Support",
    "/Library/Preferences",
    FF7EC_ASSETS,
    "/Library/com-facebook-sdk-PersistedAnonymousID.json",
    "/Library/HeimdallrPAG",
];
/// What the game remembers on the device: options, last selections, what was already shown.
const FF7EC_SAVE: &str = "/Documents/GameSave";
const MODS_DIR: &str = "/Documents/ffec";
const MODS_SETTINGS: &str = "/Documents/ffec/ffec-features.json";
const MODS_PARTY: &str = "/Documents/ffec/ffec-party-share.json";
/// Mod settings that are one device's test switches, not the player's choices.
const MODS_TEST_KEYS: [&str; 7] = ["txm", "hookprof", "hooktrace", "harvest", "modsoff", "plainattach", "tapdiag"];

/// The parts of FF7EC a person chose to copy. Any other app is copied whole.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Parts {
    data: bool,
    save: bool,
    settings: bool,
}

impl Parts {
    /// 1 game data, 2 game save, 4 mod settings.
    fn from_bits(bits: u32) -> Self {
        Parts { data: bits & 1 != 0, save: bits & 2 != 0, settings: bits & 4 != 0 }
    }
}

struct Rules {
    from: String,
    to: String,
    ff7ec: bool,
    parts: Parts,
}

fn is_app(bundle_id: &str, base: &str) -> bool {
    // Signers add the team to the end: com.ff7ec.reunion.TEAM.
    bundle_id.strip_prefix(base).is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
}

fn inside(path: &str, dir: &str) -> bool {
    path.strip_prefix(dir).is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
}

impl Rules {
    fn new(from: &str, to: &str, parts: Parts) -> Self {
        Rules { from: from.into(), to: to.into(), ff7ec: is_app(from, FF7EC_OLD) && is_app(to, FF7EC_NEW), parts }
    }

    /// Whether `path` is copied, or is a folder on the way to something that is.
    fn copies(&self, path: &str) -> bool {
        if skipped(path) {
            return false;
        }
        let on_the_way = |root: &str| inside(path, root) || inside(root, path);
        !self.ff7ec
            || (self.parts.data && FF7EC_DATA.iter().any(|root| on_the_way(root)))
            || (self.parts.save && on_the_way(FF7EC_SAVE))
    }

    /// Whether a file of the same size is the same file, whenever it was written.
    fn same_by_size(&self, path: &str) -> bool {
        self.ff7ec && inside(path, FF7EC_ASSETS)
    }
}

// MARK: Containers

enum Fault {
    /// The device refused this one file or folder.
    File(String),
    /// The connection is gone: nothing more can be copied.
    Lost(String),
}

impl From<IdeviceError> for Fault {
    fn from(error: IdeviceError) -> Self {
        match error {
            IdeviceError::Afc(error) => Fault::File(error.to_string()),
            error => Fault::Lost(error.to_string()),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Kind {
    Folder,
    File,
    Other,
}

#[derive(Debug, Clone, Copy)]
struct Info {
    kind: Kind,
    size: u64,
    /// Nanoseconds since 1970.
    modified: i64,
}

/// An app's container. AFC on a device; memory in the tests.
trait Container {
    async fn list(&mut self, dir: &str) -> Result<Vec<String>, Fault>;
    async fn info(&mut self, path: &str) -> Result<Info, Fault>;
    async fn make_dir(&mut self, dir: &str) -> Result<(), Fault>;
    async fn read(&mut self, path: &str) -> Result<Vec<u8>, Fault>;
    async fn write(&mut self, path: &str, bytes: &[u8]) -> Result<(), Fault>;
    async fn set_modified(&mut self, path: &str, modified: i64) -> Result<(), Fault>;
    /// Copies the file `path` to `to_path` in `to`; `moved` hears of each part as it arrives.
    async fn copy(&mut self, path: &str, to: &mut Self, to_path: &str, size: u64, moved: &dyn Fn(u64)) -> Result<(), Fault>;
}

impl Container for AfcClient {
    async fn list(&mut self, dir: &str) -> Result<Vec<String>, Fault> {
        Ok(self.list_dir(dir).await?.into_iter().filter(|name| !name.is_empty() && name != "." && name != "..").collect())
    }

    async fn info(&mut self, path: &str) -> Result<Info, Fault> {
        let info = self.get_file_info(path).await?;
        let kind = match info.st_ifmt.as_str() {
            "S_IFDIR" => Kind::Folder,
            "S_IFREG" => Kind::File,
            _ => Kind::Other,
        };
        Ok(Info { kind, size: info.size as u64, modified: info.modified.and_utc().timestamp_nanos_opt().unwrap_or(0) })
    }

    async fn make_dir(&mut self, dir: &str) -> Result<(), Fault> {
        Ok(self.mk_dir(dir).await?)
    }

    async fn read(&mut self, path: &str) -> Result<Vec<u8>, Fault> {
        let mut file = self.open(path, AfcFopenMode::RdOnly).await?;
        let bytes = file.read_entire().await;
        file.close().await?;
        Ok(bytes?)
    }

    async fn write(&mut self, path: &str, bytes: &[u8]) -> Result<(), Fault> {
        let mut file = self.open(path, AfcFopenMode::WrOnly).await?;
        let written = file.write_entire(bytes).await;
        file.close().await?;
        Ok(written?)
    }

    async fn set_modified(&mut self, path: &str, modified: i64) -> Result<(), Fault> {
        Ok(self.set_file_time(path, modified.max(0) as u64).await?)
    }

    async fn copy(&mut self, path: &str, to: &mut Self, to_path: &str, size: u64, moved: &dyn Fn(u64)) -> Result<(), Fault> {
        let mut reader = self.open(path, AfcFopenMode::RdOnly).await?;
        let mut writer = match to.open(to_path, AfcFopenMode::WrOnly).await {
            Ok(writer) => writer,
            Err(error) => {
                reader.close().await?;
                return Err(error.into());
            }
        };
        let mut copied = 0u64;
        let result: Result<(), IdeviceError> = async {
            while copied < size {
                let chunk = reader.read_n(CHUNK.min((size - copied) as usize)).await?;
                if chunk.is_empty() {
                    break;
                }
                writer.write_entire(&chunk).await?;
                copied += chunk.len() as u64;
                moved(chunk.len() as u64);
            }
            Ok(())
        }
        .await;
        // Closed either way: a file the device refused mustn't keep its descriptors open.
        let closed = (reader.close().await, writer.close().await);
        result?;
        closed.0?;
        closed.1?;
        if copied != size {
            return Err(Fault::File(format!("copied {copied} of {size} bytes")));
        }
        Ok(())
    }
}

// MARK: The copy

#[derive(Debug)]
struct Item {
    from: String,
    to: String,
    size: u64,
    modified: i64,
}

/// Where the copy is, for the progress reports and the reply.
#[derive(Default, Clone, Debug)]
struct State {
    copying: bool,
    /// Folders are still being read: the totals grow.
    reading: bool,
    /// Storage the files found so far take.
    needed: u64,
    /// Files to copy; the ones already there aren't among them.
    files_total: u64,
    bytes_total: u64,
    files: u64,
    bytes: u64,
    /// Already in the new app, from an earlier copy.
    kept_files: u64,
    kept_bytes: u64,
    failed: Vec<String>,
}

impl State {
    fn fraction(&self) -> f64 {
        let total = self.bytes_total + self.files_total * FILE_COST;
        if total == 0 { 1.0 } else { (self.bytes + self.files * FILE_COST) as f64 / total as f64 }
    }

    fn report(&self, started: Instant) -> Value {
        json!({
            "phase": if self.copying { "copying" } else { "reading" },
            "reading": self.reading,
            "files": self.files, "filesTotal": self.files_total,
            "bytes": self.bytes, "bytesTotal": self.bytes_total,
            "keptFiles": self.kept_files, "keptBytes": self.kept_bytes,
            "failed": self.failed.len(),
            "fraction": if self.copying && !self.reading { self.fraction() } else { 0.0 },
            "seconds": started.elapsed().as_secs_f64(),
        })
    }

    fn fail(&mut self, path: &str, reason: &str) -> Result<(), Report> {
        self.failed.push(format!("{path}: {reason}"));
        if self.failed.len() >= MAX_FAILURES {
            bail!("Stopped after {} files failed, the last: {path}: {reason}", self.failed.len());
        }
        Ok(())
    }
}

fn lost(reason: &str) -> Report {
    report!("The connection to the device was lost ({reason}). Start the copy again: it carries on where it stopped.").into()
}

/// The folders still to read, and how many are being read (which may add more).
struct Folders {
    waiting: VecDeque<(String, String)>,
    reading: usize,
}

impl Folders {
    fn done(&self) -> bool {
        self.waiting.is_empty() && self.reading == 0
    }
}

fn no_room(needed: u64, free: u64, total: bool) -> Report {
    let (least, after) = if total {
        ("", "Nothing was copied.")
    } else {
        ("at least ", "The copy was stopped; the old app is unchanged. Free up storage and start it again to carry on.")
    };
    report!("Not enough free storage: the copy needs {least}{} and this device had {} free. {after}", gigabytes(needed + SPARE), gigabytes(free)).into()
}

/// Reads folders until none are left, making each in the new app and listing what to copy.
async fn read_folders<C: Container>(
    source: &mut C,
    target: &mut C,
    rules: &Rules,
    folders: &RefCell<Folders>,
    items: &RefCell<VecDeque<Item>>,
    state: &RefCell<State>,
    limit: Option<u64>,
) -> Result<(), Report> {
    loop {
        let next = {
            let mut folders = folders.borrow_mut();
            match folders.waiting.pop_front() {
                Some(next) => {
                    folders.reading += 1;
                    Some(next)
                }
                None if folders.reading == 0 => return Ok(()),
                None => None,
            }
        };
        let Some((from_dir, to_dir)) = next else {
            tokio::time::sleep(Duration::from_millis(2)).await;
            continue;
        };
        let result = read_folder(source, target, rules, &from_dir, &to_dir, folders, items, state).await;
        folders.borrow_mut().reading -= 1;
        result?;
        // Copying already: stop as soon as what was found can't fit.
        let needed = state.borrow().needed;
        if let Some(free) = limit
            && needed + SPARE > free
        {
            return Err(no_room(needed, free, false));
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn read_folder<C: Container>(
    source: &mut C,
    target: &mut C,
    rules: &Rules,
    from_dir: &str,
    to_dir: &str,
    folders: &RefCell<Folders>,
    items: &RefCell<VecDeque<Item>>,
    state: &RefCell<State>,
) -> Result<(), Report> {
    let names = match source.list(from_dir).await {
        Ok(names) => names,
        // An app that never made its Library or Documents has nothing to copy there.
        Err(Fault::File(_)) if ROOTS.contains(&from_dir) => return Ok(()),
        Err(Fault::File(reason)) => return state.borrow_mut().fail(from_dir, &reason),
        Err(Fault::Lost(reason)) => return Err(lost(&reason)),
    };
    // One listing of the new app's folder answers for every file that isn't there yet.
    let there: HashSet<String> = match target.list(to_dir).await {
        Ok(names) => names.into_iter().collect(),
        Err(Fault::Lost(reason)) => return Err(lost(&reason)),
        Err(Fault::File(_)) => {
            match target.make_dir(to_dir).await {
                Ok(()) => {}
                Err(Fault::File(reason)) => return state.borrow_mut().fail(to_dir, &reason),
                Err(Fault::Lost(reason)) => return Err(lost(&reason)),
            }
            HashSet::new()
        }
    };
    for name in names {
        let from = format!("{from_dir}/{name}");
        if !rules.copies(&from) {
            continue;
        }
        let to_name = target_name(from_dir, &name, &rules.from, &rules.to);
        let to = format!("{to_dir}/{to_name}");
        let info = match source.info(&from).await {
            Ok(info) => info,
            Err(Fault::File(reason)) => {
                state.borrow_mut().fail(&from, &reason)?;
                continue;
            }
            Err(Fault::Lost(reason)) => return Err(lost(&reason)),
        };
        match info.kind {
            Kind::Folder => folders.borrow_mut().waiting.push_back((from, to)),
            Kind::Other => {}
            Kind::File => {
                let arrived = there.contains(&to_name)
                    && match target.info(&to).await {
                        // A finished copy carries the original's date, set last. Whole seconds:
                        // the finer part may not survive the trip.
                        Ok(have) => {
                            have.kind == Kind::File
                                && have.size == info.size
                                && (rules.same_by_size(&from) || have.modified / 1_000_000_000 == info.modified / 1_000_000_000)
                        }
                        Err(Fault::File(_)) => false,
                        Err(Fault::Lost(reason)) => return Err(lost(&reason)),
                    };
                let mut state = state.borrow_mut();
                if arrived {
                    state.kept_files += 1;
                    state.kept_bytes += info.size;
                } else {
                    state.files_total += 1;
                    state.bytes_total += info.size;
                    // Each file takes whole 4 KB blocks.
                    state.needed += info.size.div_ceil(4096) * 4096;
                    items.borrow_mut().push_back(Item { from, to, size: info.size, modified: info.modified });
                }
            }
        }
    }
    Ok(())
}

/// Copies the files found, until there are none and no folder is left that could add one.
async fn copy_files<C: Container>(
    source: &mut C,
    target: &mut C,
    folders: &RefCell<Folders>,
    items: &RefCell<VecDeque<Item>>,
    state: &RefCell<State>,
) -> Result<(), Report> {
    loop {
        let next = items.borrow_mut().pop_front();
        let Some(item) = next else {
            if folders.borrow().done() {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
            continue;
        };
        let arrived = std::cell::Cell::new(0u64);
        let moved = |bytes: u64| {
            arrived.set(arrived.get() + bytes);
            state.borrow_mut().bytes += bytes;
        };
        match source.copy(&item.from, target, &item.to, item.size, &moved).await {
            Ok(()) => {
                // Without its date the file is only copied again the next time.
                if let Err(Fault::Lost(reason)) = target.set_modified(&item.to, item.modified).await {
                    return Err(lost(&reason));
                }
                state.borrow_mut().files += 1;
            }
            Err(Fault::File(reason)) => {
                let mut state = state.borrow_mut();
                state.bytes -= arrived.get();
                state.fail(&item.from, &reason)?;
            }
            Err(Fault::Lost(reason)) => return Err(lost(&reason)),
        }
    }
}

/// The old app's mod settings without its test switches; a setting already made in the new app
/// wins. None when there is nothing to write (no settings, or the new app's can't be read).
fn merged_settings(old: &[u8], new: Option<&[u8]>) -> Option<Vec<u8>> {
    let parse = |bytes: &[u8]| -> Option<Map<String, Value>> {
        serde_json::from_slice(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes)).ok()
    };
    let mut merged = parse(old)?;
    merged.retain(|key, _| !MODS_TEST_KEYS.contains(&key.as_str()));
    if let Some(new) = new {
        merged.extend(parse(new)?);
    }
    serde_json::to_vec_pretty(&merged).ok()
}

async fn copy_mod_settings<C: Container>(source: &mut C, target: &mut C, state: &RefCell<State>) -> Result<(), Report> {
    async fn names<C: Container>(container: &mut C) -> Result<Option<Vec<String>>, Report> {
        match container.list(MODS_DIR).await {
            Ok(names) => Ok(Some(names)),
            Err(Fault::File(_)) => Ok(None),
            Err(Fault::Lost(reason)) => Err(lost(&reason)),
        }
    }
    let Some(old) = names(source).await? else { return Ok(()) };
    let new = names(target).await?;
    let has = |names: &[String], path: &str| names.iter().any(|name| path.ends_with(&format!("/{name}")));
    let result: Result<(), Fault> = async {
        if new.is_none() {
            target.make_dir(MODS_DIR).await?;
        }
        let new = new.unwrap_or_default();
        if has(&old, MODS_SETTINGS) {
            let theirs = source.read(MODS_SETTINGS).await?;
            let ours = if has(&new, MODS_SETTINGS) { Some(target.read(MODS_SETTINGS).await?) } else { None };
            if let Some(merged) = merged_settings(&theirs, ours.as_deref()) {
                target.write(MODS_SETTINGS, &merged).await?;
            }
        }
        if has(&old, MODS_PARTY) && !has(&new, MODS_PARTY) {
            let party = source.read(MODS_PARTY).await?;
            target.write(MODS_PARTY, &party).await?;
        }
        Ok(())
    }
    .await;
    match result {
        Ok(()) => Ok(()),
        Err(Fault::File(reason)) => state.borrow_mut().fail(MODS_DIR, &reason),
        Err(Fault::Lost(reason)) => Err(lost(&reason)),
    }
}

fn gigabytes(bytes: u64) -> String {
    format!("{:.1} GB", bytes as f64 / 1e9)
}

/// Copies everything `rules` names from each pair's first container to its second. All pairs
/// are connections to the same two apps. `free` is the device's free storage, when known.
async fn copy_data<C: Container>(pairs: &mut [(C, C)], rules: &Rules, free: Option<u64>, state: &RefCell<State>) -> Result<(), Report> {
    let folders = RefCell::new(Folders {
        waiting: ROOTS.iter().map(|root| (root.to_string(), root.to_string())).collect(),
        reading: 0,
    });
    let items = RefCell::new(VecDeque::new());
    state.borrow_mut().reading = true;

    let at_once = free.is_none_or(|free| free >= ROOMY);
    if !at_once {
        futures_util::future::try_join_all(
            pairs.iter_mut().map(|(source, target)| read_folders(source, target, rules, &folders, &items, state, None)),
        )
        .await?;
        let needed = state.borrow().needed;
        if let Some(free) = free
            && needed > 0
            && needed + SPARE > free
        {
            return Err(no_room(needed, free, true));
        }
        state.borrow_mut().reading = false;
        // Big files first, so the workers finish together on small ones.
        items.borrow_mut().make_contiguous().sort_by(|a: &Item, b: &Item| b.size.cmp(&a.size));
    }
    if rules.ff7ec
        && rules.parts.settings
        && let Some((source, target)) = pairs.first_mut()
    {
        copy_mod_settings(source, target, state).await?;
    }
    state.borrow_mut().copying = true;
    futures_util::future::try_join_all(pairs.iter_mut().enumerate().map(|(index, (source, target))| {
        let (folders, items) = (&folders, &items);
        async move {
            if index < READERS {
                read_folders(source, target, rules, folders, items, state, free).await?;
                state.borrow_mut().reading = false;
            }
            copy_files(source, target, folders, items, state).await
        }
    }))
    .await?;
    Ok(())
}

/// Ends `from` and `to` if they run: a running app writes to its files while they are copied, and
/// keeps its old preferences in memory.
async fn close_apps(
    adapter: &mut idevice::tcp::handle::AdapterHandle,
    handshake: &mut idevice::rsd::RsdHandshake,
    from: &str,
    to: &str,
) -> Result<(), Report> {
    for _ in 0..6 {
        let running: Vec<_> = match crate::tools::processes(adapter, handshake).await {
            Ok(list) => list.into_iter().filter(|p| p.bundle_id.as_deref().is_some_and(|id| id == from || id == to)).collect(),
            // Listing needs the developer disk image; the person was asked to close both.
            Err(error) => {
                tracing::warn!("data copy: couldn't check for running apps: {}", crate::errors::describe(&error));
                return Ok(());
            }
        };
        if running.is_empty() {
            return Ok(());
        }
        for process in running {
            let _ = crate::tools::signal(adapter, handshake, process.pid, 9).await;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    bail!("One of the two apps is still running. Close both, then start the copy again.");
}

async fn open(
    adapter: &mut idevice::tcp::handle::AdapterHandle,
    handshake: &mut idevice::rsd::RsdHandshake,
    bundle_id: &str,
) -> Result<AfcClient, Report> {
    Ok(HouseArrestClient::connect_rsd(adapter, handshake)
        .await
        .context("house_arrest connect failed")?
        .vend_container(bundle_id)
        .await
        .context(format!("{bundle_id}'s data isn't open to Apparition (is it installed, and development-signed?)"))?)
}

/// Copies the data of the installed app `from` to the installed app `to` until done or
/// `tools::stop(key)`. `on_progress` gets `{phase: "reading"|"copying", reading, files, filesTotal, bytes,
/// bytesTotal, keptFiles, keptBytes, failed, fraction, seconds}` twice a second; while `reading`, the
/// totals still grow and `fraction` is 0. Returns the same
/// counts with `ended: "done"|"stopped"` and `failed` as the list of files that didn't arrive.
#[allow(clippy::too_many_arguments)]
async fn copy_app_data(
    adapter: &mut idevice::tcp::handle::AdapterHandle,
    handshake: &mut idevice::rsd::RsdHandshake,
    key: &str,
    from: &str,
    to: &str,
    parts: Parts,
    free: Option<u64>,
    on_progress: &mut (dyn FnMut(Value) + Send),
) -> Result<Value, Report> {
    if from == to {
        bail!("{from} is already the app to copy to");
    }
    let (stop, _session) = crate::tools::begin(key)?;
    let started = Instant::now();
    let rules = Rules::new(from, to, parts);
    if rules.ff7ec && parts == Parts::from_bits(0) {
        bail!("Choose what to copy first");
    }
    let state = RefCell::new(State::default());
    let ended = {
        let work = async {
            close_apps(adapter, handshake, from, to).await?;
            let mut pairs = Vec::new();
            for _ in 0..WORKERS {
                pairs.push((open(adapter, handshake, from).await?, open(adapter, handshake, to).await?));
            }
            copy_data(&mut pairs, &rules, free, &state).await
        };
        let mut work = Box::pin(work);
        let mut tick = tokio::time::interval(PROGRESS_EVERY);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                biased;
                _ = stop.notified() => break "stopped",
                result = &mut work => {
                    result?;
                    break "done";
                }
                _ = tick.tick() => on_progress(state.borrow().report(started)),
            }
        }
    };
    let state = state.into_inner();
    on_progress(state.report(started));
    tracing::info!(
        "data copy {ended}: {} of {} files, {} of {} bytes, {} files already there, {} failed, {:.0} s",
        state.files, state.files_total, state.bytes, state.bytes_total, state.kept_files, state.failed.len(), started.elapsed().as_secs_f64()
    );
    let mut reply = state.report(started);
    reply["ended"] = json!(ended);
    reply["failed"] = json!(state.failed);
    Ok(reply)
}

/// Copies the data of the installed app `from` to the installed app `to` over the open tunnel
/// (borrowed handles), until done or `apparition_tool_stop(key)`; see `copy_app_data` for the
/// progress JSON, which is only valid during the call, and the reply. `parts` (1 game data, 2 game
/// save, 4 mod settings) chooses what FF7EC Reunion gets; any other app is copied whole. `free_bytes` is the
/// device's free storage, 0 when unknown. Blocks for the whole copy; the tunnel must outlive it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn apparition_copy_app_data(
    adapter: *mut idevice_ffi::core_device_proxy::AdapterHandle,
    handshake: *mut idevice_ffi::rsd::RsdHandshakeHandle,
    key: *const std::ffi::c_char,
    from: *const std::ffi::c_char,
    to: *const std::ffi::c_char,
    parts: u32,
    free_bytes: u64,
    on_progress: Option<unsafe extern "C" fn(*mut std::ffi::c_void, *const std::ffi::c_char)>,
    context: *mut std::ffi::c_void,
) -> *mut std::ffi::c_char {
    crate::reply((|| {
        if adapter.is_null() || handshake.is_null() {
            bail!("missing tunnel");
        }
        let key = unsafe { crate::text(key) }?;
        let from = unsafe { crate::text(from) }?;
        let to = unsafe { crate::text(to) }?;
        let adapter = unsafe { &mut (*adapter).0 };
        let handshake = unsafe { &mut (*handshake).0 };
        let context = context as usize;
        let mut on_progress = move |progress: Value| {
            let (Some(on_progress), Ok(text)) = (on_progress, std::ffi::CString::new(progress.to_string())) else { return };
            unsafe { on_progress(context as *mut std::ffi::c_void, text.as_ptr()) }
        };
        let free = (free_bytes > 0).then_some(free_bytes);
        // Boxed: Swift calls in on a small stack (see `stop::stoppable`).
        crate::runtime().block_on(Box::pin(copy_app_data(adapter, handshake, &key, &from, &to, Parts::from_bits(parts), free, &mut on_progress)))
    })())
}

#[cfg(test)]
mod tests {
    use std::{collections::BTreeMap, rc::Rc};

    use super::*;

    const OLD: &str = "com.square-enix.ff7ecww.TEAM";
    const NEW: &str = "com.ff7ec.reunion.TEAM";
    const ALL: Parts = Parts { data: true, save: true, settings: true };

    #[derive(Default)]
    struct Disk {
        dirs: HashSet<String>,
        files: BTreeMap<String, (Vec<u8>, i64)>,
        refuse: HashSet<String>,
        /// Copies still allowed before the connection drops halfway through a file.
        copies_left: Option<usize>,
        copies: usize,
    }

    #[derive(Clone, Default)]
    struct Memory(Rc<RefCell<Disk>>);

    impl Memory {
        fn put(&self, path: &str, bytes: &[u8], seconds: i64) {
            let mut disk = self.0.borrow_mut();
            for (at, _) in path.match_indices('/').skip(1) {
                disk.dirs.insert(path[..at].to_string());
            }
            disk.files.insert(path.to_string(), (bytes.to_vec(), seconds * 1_000_000_000));
        }
        fn get(&self, path: &str) -> Option<String> {
            self.0.borrow().files.get(path).map(|(bytes, _)| String::from_utf8(bytes.clone()).unwrap())
        }
        fn paths(&self) -> Vec<String> {
            self.0.borrow().files.keys().cloned().collect()
        }
    }

    impl Container for Memory {
        async fn list(&mut self, dir: &str) -> Result<Vec<String>, Fault> {
            tokio::task::yield_now().await;
            let disk = self.0.borrow();
            if !disk.dirs.contains(dir) {
                return Err(Fault::File("no such folder".into()));
            }
            let child = |path: &String| path.strip_prefix(dir)?.strip_prefix('/').filter(|rest| !rest.contains('/')).map(String::from);
            Ok(disk.dirs.iter().filter_map(child).chain(disk.files.keys().filter_map(child)).collect())
        }
        async fn info(&mut self, path: &str) -> Result<Info, Fault> {
            let disk = self.0.borrow();
            if disk.dirs.contains(path) {
                return Ok(Info { kind: Kind::Folder, size: 0, modified: 0 });
            }
            let (bytes, modified) = disk.files.get(path).ok_or(Fault::File("no such file".into()))?;
            Ok(Info { kind: Kind::File, size: bytes.len() as u64, modified: *modified })
        }
        async fn make_dir(&mut self, dir: &str) -> Result<(), Fault> {
            self.0.borrow_mut().dirs.insert(dir.into());
            Ok(())
        }
        async fn read(&mut self, path: &str) -> Result<Vec<u8>, Fault> {
            self.0.borrow().files.get(path).map(|file| file.0.clone()).ok_or(Fault::File("no such file".into()))
        }
        async fn write(&mut self, path: &str, bytes: &[u8]) -> Result<(), Fault> {
            self.0.borrow_mut().files.insert(path.into(), (bytes.to_vec(), 999_000_000_000));
            Ok(())
        }
        async fn set_modified(&mut self, path: &str, modified: i64) -> Result<(), Fault> {
            self.0.borrow_mut().files.get_mut(path).unwrap().1 = modified;
            Ok(())
        }
        async fn copy(&mut self, path: &str, to: &mut Self, to_path: &str, size: u64, moved: &dyn Fn(u64)) -> Result<(), Fault> {
            tokio::task::yield_now().await;
            let bytes = self.read(path).await?;
            assert_eq!(bytes.len() as u64, size);
            if to.0.borrow().refuse.contains(to_path) {
                moved(1);
                return Err(Fault::File("refused".into()));
            }
            let parent = to_path.rsplit_once('/').unwrap().0;
            assert!(to.0.borrow().dirs.contains(parent), "{parent} wasn't made first");
            if to.0.borrow().copies_left == Some(0) {
                to.write(to_path, &bytes[..bytes.len() / 2]).await?;
                return Err(Fault::Lost("gone".into()));
            }
            moved(size);
            to.write(to_path, &bytes).await?;
            let mut disk = to.0.borrow_mut();
            disk.copies += 1;
            if let Some(left) = disk.copies_left.as_mut() {
                *left -= 1;
            }
            Ok(())
        }
    }

    async fn run(old: &Memory, new: &Memory, from: &str, to: &str, free: Option<u64>) -> (Result<(), Report>, State) {
        run_parts(old, new, from, to, free, 7).await
    }

    async fn run_parts(old: &Memory, new: &Memory, from: &str, to: &str, free: Option<u64>, parts: u32) -> (Result<(), Report>, State) {
        let mut pairs: Vec<_> = (0..WORKERS).map(|_| (old.clone(), new.clone())).collect();
        let state = RefCell::new(State::default());
        let result = copy_data(&mut pairs, &Rules::new(from, to, Parts::from_bits(parts)), free, &state).await;
        (result, state.into_inner())
    }

    fn game() -> Memory {
        let old = Memory::default();
        old.put("/Documents/GameSave/a.bytes", b"save", 10);
        old.put("/Documents/MasterData/m.bin", b"master", 10);
        old.put("/Documents/Reunion-log.txt", b"log", 10);
        old.put("/Documents/ffec/ffec-mods.js", b"testing copy", 10);
        old.put("/Documents/ffec/no-update", b"", 10);
        old.put("/Documents/ffec/ffec-features.json", br#"{"txm": true, "homemusic": true, "fps": 60}"#, 10);
        old.put("/Documents/ffec/ffec-party-share.json", b"{}", 10);
        old.put("/Library/octo/v1/aa/asset1", b"asset one", 10);
        old.put("/Library/octo/v1/bb/asset2", b"asset two", 10);
        old.put("/Library/Preferences/com.square-enix.ff7ecww.TEAM.plist", b"prefs", 10);
        old.put("/Library/Caches/c", b"cache", 10);
        old.put("/Library/WebKit/w", b"web", 10);
        old
    }

    fn fresh() -> Memory {
        let new = Memory::default();
        for dir in ["/Documents", "/Library"] {
            new.0.borrow_mut().dirs.insert(dir.into());
        }
        new
    }

    #[tokio::test]
    async fn the_game_moves_and_its_leftovers_stay() {
        let (old, new) = (game(), fresh());
        let before = old.paths();
        let (result, state) = run(&old, &new, OLD, NEW, None).await;
        result.unwrap();
        assert_eq!(
            new.paths(),
            [
                "/Documents/GameSave/a.bytes",
                "/Documents/MasterData/m.bin",
                "/Documents/ffec/ffec-features.json",
                "/Documents/ffec/ffec-party-share.json",
                "/Library/Preferences/com.ff7ec.reunion.TEAM.plist",
                "/Library/octo/v1/aa/asset1",
                "/Library/octo/v1/bb/asset2",
            ]
        );
        assert_eq!((state.files, state.files_total, state.failed.len()), (5, 5, 0));
        assert_eq!(state.bytes, state.bytes_total);
        assert_eq!(state.fraction(), 1.0);
        assert_eq!(old.paths(), before);
    }

    #[tokio::test]
    async fn only_the_chosen_parts_move() {
        let (old, new) = (game(), fresh());
        run_parts(&old, &new, OLD, NEW, None, 2).await.0.unwrap();
        assert_eq!(new.paths(), ["/Documents/GameSave/a.bytes"]);

        let new = fresh();
        run_parts(&old, &new, OLD, NEW, None, 4).await.0.unwrap();
        assert_eq!(new.paths(), ["/Documents/ffec/ffec-features.json", "/Documents/ffec/ffec-party-share.json"]);

        // Everything but the old save: the new app's own stays as it is.
        let new = fresh();
        new.put("/Documents/GameSave/a.bytes", b"mine", 77);
        run_parts(&old, &new, OLD, NEW, None, 5).await.0.unwrap();
        assert_eq!(new.get("/Documents/GameSave/a.bytes").unwrap(), "mine");
        assert_eq!(new.paths().len(), 7);
    }

    #[tokio::test]
    async fn reading_first_copies_the_same() {
        // Room for the game, but not enough to start before knowing that.
        let (old, at_once, read_first) = (game(), fresh(), fresh());
        run(&old, &at_once, OLD, NEW, Some(ROOMY)).await.0.unwrap();
        let (result, state) = run(&old, &read_first, OLD, NEW, Some(ROOMY - 1)).await;
        result.unwrap();
        assert_eq!(at_once.paths(), read_first.paths());
        assert!(!state.reading && state.fraction() == 1.0);
    }

    #[tokio::test]
    async fn copying_at_once_stops_when_what_is_found_cannot_fit() {
        let (old, new) = (game(), fresh());
        let folders = RefCell::new(Folders { waiting: VecDeque::from([("/Library".to_string(), "/Library".to_string())]), reading: 0 });
        let (items, state) = (RefCell::new(VecDeque::new()), RefCell::new(State::default()));
        let (mut source, mut target) = (old.clone(), new.clone());
        let result =
            read_folders(&mut source, &mut target, &Rules::new(OLD, NEW, ALL), &folders, &items, &state, Some(SPARE + 4096)).await;
        assert!(crate::errors::describe(&result.unwrap_err()).contains("needs at least"));
    }

    #[tokio::test]
    async fn another_app_moves_whole_but_for_its_caches() {
        let (old, new) = (game(), fresh());
        run(&old, &new, "com.example.app", "com.example.app.TEAM", None).await.0.unwrap();
        assert!(new.get("/Documents/Reunion-log.txt").is_some());
        assert!(new.get("/Library/WebKit/w").is_some());
        assert!(new.get("/Library/Caches/c").is_none());
    }

    #[tokio::test]
    async fn a_second_copy_moves_only_what_is_missing_or_changed() {
        let (old, new) = (game(), fresh());
        run(&old, &new, OLD, NEW, None).await.0.unwrap();
        let (result, state) = run(&old, &new, OLD, NEW, None).await;
        result.unwrap();
        assert_eq!((state.files, state.kept_files), (0, 5));

        // The new app wrote its own save, as long as the old one: it isn't taken for the copy.
        new.put("/Documents/GameSave/a.bytes", b"mine", 77);
        // An asset of the right size is the asset, whenever it was written.
        new.put("/Library/octo/v1/aa/asset1", b"asset one", 88);
        let (result, state) = run(&old, &new, OLD, NEW, None).await;
        result.unwrap();
        assert_eq!((state.files, state.kept_files), (1, 4));
        assert_eq!(new.get("/Documents/GameSave/a.bytes").unwrap(), "save");
    }

    #[tokio::test]
    async fn a_lost_connection_ends_the_copy_and_the_next_one_finishes_it() {
        let (old, new) = (game(), fresh());
        new.0.borrow_mut().copies_left = Some(2);
        let (result, _) = run(&old, &new, OLD, NEW, None).await;
        assert!(crate::errors::describe(&result.unwrap_err()).contains("carries on"));
        new.0.borrow_mut().copies_left = None;
        let (result, state) = run(&old, &new, OLD, NEW, None).await;
        result.unwrap();
        assert_eq!(state.kept_files, 2);
        // The half-written file was copied again, whole.
        assert_eq!(new.get("/Library/octo/v1/aa/asset1").unwrap(), "asset one");
        assert_eq!(new.get("/Library/octo/v1/bb/asset2").unwrap(), "asset two");
        assert_eq!(new.get("/Documents/MasterData/m.bin").unwrap(), "master");
    }

    #[tokio::test]
    async fn a_refused_file_is_reported_and_the_rest_arrives() {
        let (old, new) = (game(), fresh());
        new.0.borrow_mut().refuse.insert("/Documents/GameSave/a.bytes".into());
        let (result, state) = run(&old, &new, OLD, NEW, None).await;
        result.unwrap();
        assert_eq!(state.failed, ["/Documents/GameSave/a.bytes: refused"]);
        assert_eq!((state.files, state.files_total), (4, 5));
        assert_eq!(state.bytes, state.bytes_total - 4);
    }

    #[tokio::test]
    async fn a_full_device_gets_nothing() {
        let (old, new) = (game(), fresh());
        let (result, _) = run(&old, &new, OLD, NEW, Some(SPARE)).await;
        assert!(crate::errors::describe(&result.unwrap_err()).contains("Not enough free storage"));
        assert!(new.paths().is_empty());
        run(&old, &new, OLD, NEW, Some(SPARE + 5 * 4096)).await.0.unwrap();
    }

    #[test]
    fn mod_settings_merge() {
        let merged = |old: &[u8], new: Option<&[u8]>| -> Option<Value> { merged_settings(old, new).map(|b| serde_json::from_slice(&b).unwrap()) };
        let old = br#"{"txm": true, "homemusic": true, "fps": 60}"#;
        assert_eq!(merged(old, None), Some(json!({"homemusic": true, "fps": 60})));
        assert_eq!(merged(old, Some(b"\xef\xbb\xbf{\"fps\": 120}")), Some(json!({"homemusic": true, "fps": 120})));
        // Unreadable settings are left alone, on either side.
        assert_eq!(merged(b"{", None), None);
        assert_eq!(merged(old, Some(b"{\"fps\"")), None);
    }

    #[test]
    fn only_the_old_game_to_the_new_one_gets_the_game_rules() {
        assert!(Rules::new(OLD, NEW, ALL).ff7ec);
        assert!(Rules::new("com.square-enix.ff7ecww", "com.ff7ec.reunion", ALL).ff7ec);
        assert!(!Rules::new(NEW, OLD, ALL).ff7ec);
        assert!(!Rules::new("com.square-enix.ff7ecwwx", NEW, ALL).ff7ec);
    }
}
