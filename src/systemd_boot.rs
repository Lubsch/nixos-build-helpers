//! What nixpkgs' systemd-boot-builder.py does on almost every switch: write the boot entries of all
//! generations with their kernels and initrds, remove those of deleted ones, and set the default.
//!
//! nixos-build-helpers systemd-boot <builder> <default config>
//!
//! Everything else is done by the builder itself: installing or updating the boot loader, initrds
//! with secrets, and whatever isn't as expected. That's decided before anything is written.

use std::collections::{BTreeMap, HashSet};
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

use anyhow::{Context, Result, bail, ensure};
use nanoserde::DeJson;

use crate::sha256;

const PROFILES: &str = "/nix/var/nix/profiles";

pub fn run(args: Vec<OsString>) -> Result<ExitCode> {
    let (builder, args) = args.split_first().context("systemd-boot needs the builder")?;
    let source = fs::read_to_string(builder).with_context(|| format!("cannot read {builder:?}"))?;
    let config = Config::read(&source);
    match &config {
        Ok(config) => match plan(config, args) {
            Ok(Some(plan)) => {
                let result = plan.carry_out(config);
                // FAT recovers badly from a crash: also after an error
                config.sync();
                return result.map(|()| ExitCode::SUCCESS);
            }
            Ok(None) => {}
            Err(e) => eprintln!("nixos-build-helpers: using nixpkgs' installer: {e:#}"),
        },
        Err(e) => eprintln!("nixos-build-helpers: using nixpkgs' installer: {e:#}"),
    }

    let status = (Command::new(builder).args(args).status())
        .with_context(|| format!("cannot run {builder:?}"))?;
    if !status.success() {
        return Ok(ExitCode::from(status.code().unwrap_or(1) as u8));
    }
    if let Ok(config) = config
        && !config.boot_loader_is_current()
    {
        fs::write(config.marker(), format!("{}\n", config.systemd))?;
    }
    Ok(ExitCode::SUCCESS)
}

/// The values nixpkgs filled into the builder
struct Config {
    esp: PathBuf,
    /// XBOOTLDR, or also the ESP
    boot: PathBuf,
    /// EFI/nixos
    nixos_dir: PathBuf,
    timeout: String,
    editor: bool,
    console_mode: String,
    distro_name: String,
    systemd: String,
    limit: usize,
    reboot_for_bitlocker: bool,
    copy_extra_files: String,
    store_dir: String,
    /// What a new entry's name ends with, for boot counting
    counters: String,
    boot_counting: bool,
    /// The versions of the builder name entries differently.
    generation_in_title: bool,
}

impl Config {
    fn read(source: &str) -> Result<Config> {
        // The first string in `NAME = …`
        let value = |name: &str| -> Result<String> {
            let start = source.find(&format!("\n{name} = ")).map(|i| &source[i..]);
            let value = start.and_then(|s| s.split('"').nth(1));
            let value = value.with_context(|| format!("the builder has no {name}"))?;
            ensure!(!value.contains(['\\', '\n']), "{name} has escapes");
            Ok(value.into())
        };
        let boot_counting = value("BOOT_COUNTING")? == "True";
        let generation_in_title = source.contains(r#"f"version {generation}""#);
        ensure!(
            generation_in_title != source.contains(r#"f"version {description}""#),
            "the builder's entries are new"
        );
        Ok(Config {
            esp: normal(&value("EFI_SYS_MOUNT_POINT")?),
            boot: normal(&value("BOOT_MOUNT_POINT")?),
            nixos_dir: normal(value("NIXOS_DIR")?.trim_matches('/')),
            timeout: value("TIMEOUT")?,
            editor: value("EDITOR")? == "1",
            console_mode: value("CONSOLE_MODE")?,
            distro_name: value("DISTRO_NAME")?,
            systemd: value("SYSTEMD")?,
            limit: value("CONFIGURATION_LIMIT")?.parse()?,
            reboot_for_bitlocker: !value("REBOOT_FOR_BITLOCKER")?.is_empty(),
            copy_extra_files: value("COPY_EXTRA_FILES")?,
            store_dir: value("STORE_DIR")?,
            counters: if boot_counting {
                format!("+{}", value("BOOT_COUNTING_TRIES")?)
            } else {
                String::new()
            },
            boot_counting,
            generation_in_title,
        })
    }

    /// Which systemd last updated the boot loader. On the ESP itself, so that another ESP gets it.
    fn marker(&self) -> PathBuf {
        self.esp.join("loader/.nixos-bootctl-update")
    }

    /// bootctl compares the installed boot loader with its own systemd's: it would find it current.
    fn boot_loader_is_current(&self) -> bool {
        fs::read_to_string(self.marker()).is_ok_and(|s| s == format!("{}\n", self.systemd))
    }

    fn mount_points(&self) -> impl Iterator<Item = &Path> {
        let other = (self.boot != self.esp).then_some(&*self.esp);
        std::iter::once(&*self.boot).chain(other)
    }

    fn sync(&self) {
        for path in self.mount_points() {
            // SAFETY: the descriptor is open during the call.
            let synced = File::open(path).and_then(|dir| match unsafe { libc::syncfs(dir.as_raw_fd()) } {
                0 => Ok(()),
                _ => Err(io::Error::last_os_error()),
            });
            if let Err(e) = synced {
                eprintln!("could not sync {}: {e}", path.display());
            }
        }
    }

    /// Where a file in the store is copied to
    fn boot_path(&self, file: &str) -> Result<PathBuf> {
        let file = fs::canonicalize(file).with_context(|| format!("cannot find {file}"))?;
        let in_store = (file.strip_prefix(&self.store_dir).ok())
            .and_then(|p| Some((p.to_str()?.split('/').next()?, file.file_name()?.to_str()?)));
        let (store_path, name) = in_store.with_context(|| format!("{file:?} isn't in the store"))?;
        Ok(self.nixos_dir.join(if name == store_path {
            format!("{name}.efi")
        } else {
            format!("{store_path}-{name}.efi")
        }))
    }
}

/// Without duplicate or trailing slashes, as Python's Path
fn normal(path: &str) -> PathBuf {
    Path::new(path).components().collect()
}

#[derive(DeJson)]
struct BootJson {
    #[nserde(rename = "org.nixos.bootspec.v1")]
    spec: BootSpec,
    #[nserde(rename = "org.nixos.specialisation.v1")]
    specialisations: BTreeMap<String, BootJson>,
    #[nserde(rename = "org.nixos.systemd-boot")]
    systemd_boot: Option<SystemdBoot>,
    #[nserde(rename = "org.nixos.extra-initrd.v1")]
    extra_initrd: Option<ExtraInitrd>,
}

#[derive(DeJson)]
#[allow(non_snake_case)]
struct BootSpec {
    init: String,
    initrd: String,
    initrdSecrets: Option<String>,
    kernel: String,
    kernelParams: Vec<String>,
    label: String,
}

#[derive(DeJson)]
#[allow(non_snake_case)]
struct SystemdBoot {
    sortKey: Option<String>,
    devicetree: Option<String>,
}

#[derive(DeJson)]
struct ExtraInitrd {
    paths: Option<Vec<String>>,
}

enum Source {
    Copy(String),
    Contents(String),
}

#[derive(Default)]
struct Plan {
    /// In the order they're written: an entry after what it boots
    files: Vec<(PathBuf, Source)>,
    default_entry: Option<String>,
    warnings: Vec<String>,
}

/// None for what's left to the builder
fn plan(config: &Config, args: &[OsString]) -> Result<Option<Plan>> {
    let is_set = |name| std::env::var_os(name).is_some_and(|v| v == "1");
    let [default_config] = args else { return Ok(None) };
    if default_config.as_bytes().starts_with(b"-")
        || is_set("NIXOS_INSTALL_BOOTLOADER")
        || is_set("NIXOS_INSTALL_GRUB")
        || !config.boot_loader_is_current()
        || !are_mounted(config)?
    {
        return Ok(None);
    }
    let machine_id = match fs::read_to_string("/etc/machine-id") {
        Ok(id) => {
            let id = id.lines().next().unwrap_or_default().trim();
            ensure!(!id.is_empty(), "/etc/machine-id is empty");
            Some(id.to_string())
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e).context("cannot read /etc/machine-id"),
    };

    let mut plan = Plan::default();
    let mut any = false;
    for profile in profiles()? {
        let link = match &profile {
            Some(name) => format!("{PROFILES}/system-profiles/{name}"),
            None => format!("{PROFILES}/system"),
        };
        for generation in generations(Path::new(&link), config.limit)? {
            any = true;
            let dir = PathBuf::from(format!("{link}-{generation}-link"));
            let json = fs::canonicalize(&dir).unwrap_or(dir.clone()).join("boot.json");
            if !json.is_file() {
                let of = profile.as_ref().map_or(String::new(), |p| format!(" of profile {p}"));
                (plan.warnings).push(format!("skipping generation {generation}{of}: {} does not exist", json.display()));
                continue;
            }
            let json = fs::read_to_string(&json).and_then(|s| BootJson::deserialize_json(&s).map_err(io::Error::other));
            let json = json.with_context(|| format!("boot.json of generation {generation}"))?;

            let specialisations = json.specialisations.iter().map(|(name, json)| (Some(name), json));
            for (specialisation, json) in std::iter::once((None, &json)).chain(specialisations) {
                if json.spec.initrdSecrets.is_some() {
                    return Ok(None);
                }
                let dir = match specialisation {
                    Some(name) => dir.join("specialisation").join(name),
                    None => dir.clone(),
                };
                let built = local_date(fs::metadata(&dir).with_context(|| format!("{dir:?}"))?.ctime())?;
                let mut name = config.distro_name.clone();
                name.extend(profile.iter().map(|p| format!(" [{p}]")));
                name.extend(specialisation.iter().map(|s| format!(" ({s})")));
                let id = plan.add(config, json, &name, generation, &built, machine_id.as_deref())?;
                if Path::new(&json.spec.init).parent() == Some(Path::new(default_config)) {
                    plan.default_entry = Some(id);
                }
            }
        }
    }
    // The builder refuses to remove all entries.
    Ok(any.then_some(plan))
}

impl Plan {
    /// An entry and its files. Returns the entry's id.
    fn add(&mut self, config: &Config, json: &BootJson, name: &str, generation: u64, built: &str, machine_id: Option<&str>) -> Result<String> {
        let BootSpec { init, initrd, kernel, kernelParams, label, .. } = &json.spec;
        let mut copy = |file: &str| -> Result<String> {
            let path = config.boot_path(file)?;
            let shown = path.display().to_string();
            self.files.push((path, Source::Copy(file.into())));
            Ok(shown)
        };
        let extension = json.systemd_boot.as_ref();
        let description = format!("Generation {generation} {label}, built on {built}");
        let mut lines = if config.generation_in_title {
            vec![format!("title {name} ({description})"), format!("version {generation}")]
        } else {
            vec![format!("title {name}"), format!("version {description}")]
        };
        lines.push(format!("linux /{}", copy(kernel)?));
        lines.push(format!("initrd /{}", copy(initrd)?));
        for path in json.extra_initrd.iter().flat_map(|e| e.paths.iter().flatten()) {
            lines.push(format!("initrd /{}", normal(path).display()));
        }
        let params: Vec<_> = [format!("init={init}")].into_iter().chain(kernelParams.iter().cloned()).collect();
        lines.push(format!("options {}", params.join(" ")));
        lines.extend(machine_id.map(|id| format!("machine-id {id}")));
        if let Some(file) = extension.and_then(|e| e.devicetree.as_ref()).filter(|f| !f.is_empty()) {
            lines.push(format!("devicetree /{}", copy(file)?));
        }
        let sort_key = extension.and_then(|e| e.sortKey.as_deref()).unwrap_or("nixos");
        lines.push(format!("sort-key {sort_key}"));

        let contents = lines.join("\n");
        let hash = sha256::hex(contents.as_bytes());
        let id = format!("nixos-{hash}.conf");
        let file = match existing_entry(&config.boot.join("loader/entries"), &hash)? {
            Some(name) => name,
            None => format!("nixos-{hash}{}.conf", config.counters),
        };
        self.files.push((Path::new("loader/entries").join(file), Source::Contents(contents)));
        Ok(id)
    }

    fn carry_out(self, config: &Config) -> Result<()> {
        for warning in &self.warnings {
            eprintln!("warning: {warning}");
        }
        let nixos_dir = config.boot.join(&config.nixos_dir);
        let entries = config.boot.join("loader/entries");
        for dir in [&nixos_dir, &entries] {
            fs::create_dir_all(dir).with_context(|| format!("cannot create {dir:?}"))?;
        }

        // First, to have space for the new ones
        let keep: HashSet<PathBuf> = self.files.iter().map(|(path, _)| config.boot.join(path)).collect();
        for (dir, only_entries) in [(&nixos_dir, false), (&entries, true)] {
            for path in list(dir)? {
                let name = path.file_name().unwrap_or_default().as_bytes();
                let entry = (name.strip_prefix(b"nixos-")).and_then(|n| n.strip_suffix(b".conf"));
                if (!only_entries || entry.is_some_and(|n| !n.is_empty())) && !keep.contains(&path) && path.is_file() {
                    fs::remove_file(&path).with_context(|| format!("cannot remove {path:?}"))?;
                }
            }
        }

        for (path, source) in &self.files {
            let path = config.boot.join(path);
            if !path.exists() {
                write(&path, source, 0o600).with_context(|| format!("cannot write {path:?}"))?;
            }
        }

        let loader_conf = config.esp.join("loader/loader.conf");
        let contents = self.loader_conf(config);
        if fs::read(&loader_conf).ok().as_deref() != Some(contents.as_bytes()) {
            write(&loader_conf, &Source::Contents(contents), 0o666).context("cannot write loader.conf")?;
        }

        copy_extra_files(config, &nixos_dir.join(".extra-files"))?;

        // From before XBOOTLDR was used
        if config.boot != config.esp {
            for path in list(&config.esp.join("loader/entries"))? {
                if path.file_name().unwrap_or_default().as_bytes().starts_with(b"nixos") {
                    fs::remove_file(&path).with_context(|| format!("cannot remove {path:?}"))?;
                }
            }
            let nixos_dir = config.esp.join(&config.nixos_dir);
            if nixos_dir.is_dir() {
                fs::remove_dir_all(&nixos_dir).with_context(|| format!("cannot remove {nixos_dir:?}"))?;
            }
        }
        Ok(())
    }

    fn loader_conf(&self, config: &Config) -> String {
        let mut lines = vec![format!("timeout {}", config.timeout)];
        match &self.default_entry {
            None => lines.push("default nixos-*".into()),
            Some(id) if config.boot_counting => {
                lines.extend([format!("preferred {id}"), "default nixos-*".into()]);
            }
            Some(id) => lines.push(format!("default {id}")),
        }
        if !config.editor {
            lines.push("editor 0".into());
        }
        if config.reboot_for_bitlocker {
            lines.push("reboot-for-bitlocker yes".into());
        }
        lines.push(format!("console-mode {}\n", config.console_mode));
        lines.join("\n")
    }
}

fn are_mounted(config: &Config) -> Result<bool> {
    let mounts = fs::read("/proc/self/mountinfo").context("cannot read the mounts")?;
    let mounts: HashSet<&[u8]> = (mounts.split(|b| *b == b'\n'))
        .filter_map(|line| line.split(|b| *b == b' ').nth(4))
        .collect();
    Ok(config.mount_points().all(|path| {
        let escaped = (path.to_string_lossy().replace('\\', "\\134"))
            .replace(' ', "\\040")
            .replace('\t', "\\011");
        mounts.contains(escaped.as_bytes())
    }))
}

/// None (the system's own profile), then those of `nixos-rebuild --profile-name`
fn profiles() -> Result<Vec<Option<String>>> {
    let mut profiles = vec![None];
    for path in list(&Path::new(PROFILES).join("system-profiles"))? {
        let name = path.file_name().and_then(|n| n.to_str()).context("a profile's name isn't UTF-8")?;
        if !name.ends_with("-link") {
            profiles.push(Some(name.into()));
        }
    }
    Ok(profiles)
}

/// The last `limit` (0: all) generations of a profile
fn generations(profile: &Path, limit: usize) -> Result<Vec<u64>> {
    let prefix = format!("{}-", profile.file_name().unwrap_or_default().display());
    let mut generations: Vec<u64> = (list(profile.parent().unwrap_or(Path::new("/")))?.iter())
        .filter_map(|path| {
            let number = path.file_name()?.to_str()?.strip_prefix(&prefix)?.strip_suffix("-link")?;
            number.parse().ok()
        })
        .collect();
    generations.sort_unstable();
    let skipped = if limit == 0 { 0 } else { generations.len().saturating_sub(limit) };
    Ok(generations.split_off(skipped))
}

/// The entry with these contents, whose name may have boot counters, which systemd-boot changes. One
/// with other contents than its name says is written again.
fn existing_entry(entries: &Path, hash: &str) -> Result<Option<String>> {
    for path in list(entries)? {
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else { continue };
        let counters = (name.strip_prefix("nixos-"))
            .and_then(|n| n.strip_prefix(hash)?.strip_suffix(".conf"));
        if counters.is_some_and(are_counters) && sha256::hex(&fs::read(&path)?) == hash {
            return Ok(Some(name.into()));
        }
    }
    Ok(None)
}

/// (+[0-9]+(-[0-9]+)?)?
fn are_counters(s: &str) -> bool {
    let number = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    match s.strip_prefix('+') {
        None => s.is_empty(),
        Some(s) => s.split_once('-').map_or(number(s), |(left, done)| number(left) && number(done)),
    }
}

/// A directory's entries in its order, none if there's no directory
fn list(dir: &Path) -> Result<Vec<PathBuf>> {
    let entries = match fs::read_dir(dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries.and_then(|e| e.map(|e| Ok(e?.path())).collect()),
    };
    entries.with_context(|| format!("cannot list {dir:?}"))
}

/// Never leaves a partial file at `path`. The mode only matters if XBOOTLDR isn't FAT.
fn write(path: &Path, source: &Source, mode: u32) -> Result<()> {
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".tmp");
    let mut file = (File::options().write(true).create(true).truncate(true))
        .mode(mode)
        .open(&tmp)?;
    let written = match source {
        Source::Copy(from) => File::open(from).and_then(|mut from| io::copy(&mut from, &mut file).map(|_| ())),
        Source::Contents(contents) => file.write_all(contents.as_bytes()),
    };
    if let Err(e) = written.and_then(|()| file.sync_all()).and_then(|()| fs::rename(&tmp, path)) {
        let _ = fs::remove_file(&tmp);
        bail!(e);
    }
    Ok(())
}

/// boot.loader.systemd-boot.extraFiles and extraEntries: `records` has an empty file for each that
/// was copied by the last installation.
fn copy_extra_files(config: &Config, records: &Path) -> Result<()> {
    if records.is_dir() {
        remove_recorded(records, &config.boot)?;
    }
    fs::create_dir_all(records).with_context(|| format!("cannot create {records:?}"))?;
    let script = fs::read_to_string(&config.copy_extra_files).context("cannot read copy-extra-files")?;
    // Without any, it's only the interpreter line.
    if script.lines().skip(1).any(|line| !line.trim().is_empty()) {
        let status = Command::new(&config.copy_extra_files).status().context("cannot run copy-extra-files")?;
        ensure!(status.success(), "copy-extra-files failed: {status}");
    }
    Ok(())
}

fn remove_recorded(records: &Path, actual: &Path) -> Result<()> {
    for record in list(records)? {
        let actual = actual.join(record.file_name().unwrap_or_default());
        if record.is_dir() {
            remove_recorded(&record, &actual)?;
            fs::remove_dir(&record).with_context(|| format!("cannot remove {record:?}"))?;
            if actual.is_dir() && list(&actual)?.is_empty() {
                fs::remove_dir(&actual).with_context(|| format!("cannot remove {actual:?}"))?;
            }
        } else {
            match fs::remove_file(&actual) {
                Err(e) if e.kind() != io::ErrorKind::NotFound => {
                    return Err(e).with_context(|| format!("cannot remove {actual:?}"));
                }
                _ => fs::remove_file(&record).with_context(|| format!("cannot remove {record:?}"))?,
            }
        }
    }
    Ok(())
}

/// %F in the local time zone
fn local_date(time: i64) -> Result<String> {
    // SAFETY: `tm` is plain data, and nothing else runs that changes the environment.
    let tm = unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        libc::tzset();
        ensure!(!libc::localtime_r(&time, &mut tm).is_null(), "{time} isn't a date");
        tm
    };
    Ok(format!("{:04}-{:02}-{:02}", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday))
}
