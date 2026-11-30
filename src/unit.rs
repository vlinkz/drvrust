//! Cargo's rustc and build-script invocations for vendored crates, each
//! realised as a floating content-addressed derivation through recursive Nix.

use crate::nixstore::{DaemonClient, Derivation, DerivationOutput, hash_placeholder, store_dir};
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs, io,
    os::unix::{fs::symlink, process::CommandExt},
    path::Path,
    process::Command,
};

// Set per machine or per build, so they would defeat reuse.
const VOLATILE: [&str; 8] = [
    "out",
    "CARGO_BUILD_JOBS",
    "CARGO_MAKEFLAGS",
    "LD_LIBRARY_PATH",
    "NIX_BUILD_CORES",
    "NIX_REMOTE",
    "NUM_JOBS",
    "RUSTC_WRAPPER",
];

fn env_req(k: &str) -> Result<String, String> {
    env::var(k).map_err(|_| format!("missing env {k}"))
}

fn rewrite(s: &str, map: &[(String, String)]) -> String {
    map.iter().fold(s.to_owned(), |s, (from, to)| s.replace(from, to))
}

fn store_paths(s: &str, store: &str, found: &mut BTreeSet<String>) {
    let prefix = format!("{store}/");
    for (i, _) in s.match_indices(&prefix) {
        let name = &s[i + prefix.len()..];
        let end = name
            .find(|c: char| !(c.is_ascii_alphanumeric() || "+-._".contains(c)))
            .unwrap_or(name.len());
        found.insert(format!("{prefix}{}", &name[..end]));
    }
}

fn in_store(path: &str) -> Option<String> {
    let real = fs::canonicalize(path).ok()?.into_os_string().into_string().ok()?;
    real.starts_with(&store_dir()).then_some(real)
}

fn replace_link(target: impl AsRef<Path>, link: &Path) -> Result<(), String> {
    let _ = fs::remove_file(link);
    symlink(target, link).map_err(|e| format!("linking {}: {e}", link.display()))
}

struct Unit {
    daemon: DaemonClient,
    map: Vec<(String, String)>,
}

impl Unit {
    fn new(crate_dir: &str) -> Result<(Self, String), String> {
        let name = crate_dir.rsplit('/').next().unwrap_or(crate_dir).to_owned();
        let mut daemon = DaemonClient::connect(&env_req("NIX_REMOTE")?)?;
        let source = daemon.add_to_store(&name, Path::new(crate_dir))?;
        let map = vec![(crate_dir.to_owned(), source)];
        Ok((Self { daemon, map }, name))
    }

    fn realise(&mut self, name: &str, argv: &[String]) -> Result<String, String> {
        let worker = env::current_exe()
            .map_err(|e| format!("locating worker: {e}"))?
            .to_string_lossy()
            .into_owned();
        let tmp = env_req("NIX_BUILD_TOP")?;
        let outer_out = env_req("out")?;
        let out = hash_placeholder("out");
        self.map.push((outer_out, out.clone()));
        let system = env_req("system")?;
        let mut drv_env: BTreeMap<String, String> = env::vars()
            .filter(|(k, _)| !VOLATILE.contains(&k.as_str()) && !k.starts_with("DRVRUST_"))
            .map(|(k, v)| (k, rewrite(&v, &self.map)))
            .filter(|(_, v)| !v.starts_with(&tmp))
            .collect();
        for (k, v) in [
            ("__contentAddressed", "1"),
            ("builder", &worker),
            ("name", name),
            ("out", &out),
            ("outputHashAlgo", "sha256"),
            ("outputHashMode", "recursive"),
            ("system", &system),
        ] {
            drv_env.insert(k.into(), v.into());
        }
        let mut args = vec!["internal-unit".to_owned()];
        args.extend(argv.iter().cloned());
        let mut input_srcs = BTreeSet::new();
        let store = store_dir();
        for s in args.iter().chain(drv_env.values()) {
            store_paths(s, &store, &mut input_srcs);
        }
        let drv = Derivation {
            outputs: vec![DerivationOutput {
                name: "out".into(),
                path: String::new(),
                hash_algo: "r:sha256".into(),
                hash: String::new(),
            }],
            input_drvs: BTreeMap::new(),
            input_srcs,
            platform: system,
            builder: worker,
            args,
            env: drv_env,
        };
        let drv_path =
            self.daemon
                .add_text_to_store(&format!("{name}.drv"), &drv.to_aterm(), &drv.references())?;
        self.daemon.build(&drv_path)
    }
}

/// `RUSTC_WRAPPER`: `argv` is the real rustc followed by Cargo's arguments.
pub fn rustc(argv: &[String]) -> Result<(), String> {
    let vendor = env_req("DRVRUST_VENDOR")?;
    let tmp = env_req("NIX_BUILD_TOP")?;
    let direct = || {
        let err = Command::new(&argv[0])
            .args(&argv[1..])
            .arg(format!("--remap-path-prefix={tmp}=/build"))
            .arg(format!("--remap-path-prefix={vendor}=/vendor"))
            .exec();
        Err(format!("running {}: {err}", argv[0]))
    };
    let prefix = format!("{vendor}/");
    let Some(source) = argv
        .iter()
        .find_map(|a| a.strip_prefix(&prefix).filter(|a| a.ends_with(".rs")))
    else {
        return direct();
    };
    let crate_dir = format!("{prefix}{}", source.split('/').next().unwrap_or(source));

    // A dependency or build script built outside the store keeps this unit outside too.
    let mut externs = Vec::new();
    for pair in argv.windows(2).filter(|p| p[0] == "--extern") {
        if let Some((_, path)) = pair[1].split_once('=') {
            let Some(real) = in_store(path) else {
                return direct();
            };
            externs.push((path.to_owned(), real));
        }
    }
    let out_dir = match env::var("OUT_DIR") {
        Ok(dir) => match in_store(&dir) {
            Some(real) => Some((dir, real)),
            None => return direct(),
        },
        Err(_) => None,
    };

    let (mut unit, krate) = Unit::new(&crate_dir)?;
    let mut args = vec![
        argv[0].clone(),
        format!("--remap-path-prefix={}=/vendor/{krate}", unit.map[0].1),
    ];
    if let Some((_, real)) = &out_dir {
        args.push(format!("--remap-path-prefix={real}=/build/{krate}"));
    }
    let mut dep_dirs = BTreeSet::new();
    for (_, real) in &externs {
        dep_dirs.insert(real.rsplit_once('/').map_or("", |p| p.0).to_owned());
    }
    for dir in dep_dirs {
        args.extend(["-L".into(), format!("dependency={dir}")]);
    }
    unit.map.extend(externs);
    unit.map.extend(out_dir);

    let mut target_dir = "";
    let mut crate_name = "";
    let mut rest = argv[1..].iter();
    while let Some(arg) = rest.next() {
        match arg.as_str() {
            "--out-dir" => {
                target_dir = rest.next().ok_or("--out-dir without a value")?;
                args.extend([arg.clone(), hash_placeholder("out")]);
            }
            "-L" if rest.as_slice().first().is_some_and(|v| v.starts_with("dependency=")) => {
                rest.next();
            }
            _ => {
                if arg == "--crate-name" {
                    crate_name = rest.as_slice().first().map_or("", String::as_str);
                }
                args.push(rewrite(arg, &unit.map));
            }
        }
    }

    let out = unit.realise(&format!("{krate}-{crate_name}"), &args)?;
    let target_dir = Path::new(target_dir);
    for entry in fs::read_dir(&out).map_err(|e| format!("reading {out}: {e}"))? {
        let entry = entry.map_err(|e| format!("reading {out}: {e}"))?;
        if entry.path().is_symlink() {
            continue;
        }
        let link = target_dir.join(entry.file_name());
        if crate_name.starts_with("build_script_") && link.extension().is_none() {
            // Cargo runs this path; `build_script` below builds the real program's output.
            replace_link(entry.path(), &target_dir.join("exe"))?;
            replace_link(env::current_exe().map_err(|e| e.to_string())?, &link)?;
        } else {
            replace_link(entry.path(), &link)?;
        }
    }
    Ok(())
}

/// Stands in for a vendored crate's compiled build script when Cargo runs it.
pub fn build_script(arg0: &str) -> Result<(), String> {
    let exe = in_store(&Path::new(arg0).with_file_name("exe").to_string_lossy())
        .ok_or("build script program is not in the store")?;
    let out_dir = env_req("OUT_DIR")?;
    let (mut unit, krate) = Unit::new(&env_req("CARGO_MANIFEST_DIR")?)?;
    unit.map
        .push((out_dir.clone(), format!("{}/out", hash_placeholder("out"))));
    let out = unit.realise(&format!("{krate}-build-script-run"), &[exe])?;
    let mut output =
        fs::File::open(format!("{out}/output")).map_err(|e| format!("reading {out}/output: {e}"))?;
    io::copy(&mut output, &mut io::stdout()).map_err(|e| format!("writing output: {e}"))?;
    let _ = fs::remove_dir(&out_dir);
    replace_link(format!("{out}/out"), Path::new(&out_dir))
}

/// Builder of a unit derivation: runs `argv` the way Cargo would have.
pub fn internal(argv: &[String]) -> Result<(), String> {
    let out = env_req("out")?;
    fs::create_dir_all(&out).map_err(|e| format!("mkdir {out}: {e}"))?;
    let mut cmd = Command::new(argv.first().ok_or("internal-unit: missing command")?);
    cmd.args(&argv[1..]).current_dir(env_req("CARGO_MANIFEST_DIR")?);
    if let Some(dir) = env::var("OUT_DIR").ok().filter(|dir| dir.starts_with(&out)) {
        fs::create_dir_all(&dir).map_err(|e| format!("mkdir {dir}: {e}"))?;
        let output = fs::File::create(format!("{out}/output")).map_err(|e| e.to_string())?;
        cmd.stdout(output).env("NUM_JOBS", env_req("NIX_BUILD_CORES")?);
    }
    let status = cmd.status().map_err(|e| format!("running {}: {e}", argv[0]))?;
    if !status.success() {
        return Err(format!("{} failed: {status}", argv[0]));
    }
    // Dependents find transitive dependencies through their direct ones.
    for dir in argv.iter().filter_map(|a| a.strip_prefix("dependency=")) {
        for entry in fs::read_dir(dir).map_err(|e| format!("reading {dir}: {e}"))? {
            let entry = entry.map_err(|e| format!("reading {dir}: {e}"))?;
            let _ = symlink(entry.path(), Path::new(&out).join(entry.file_name()));
        }
    }
    Ok(())
}
