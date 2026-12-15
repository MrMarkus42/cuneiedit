//! Release tool (not shipped): writes `update.txt`. It is signed by
//! `packaging/sign-release.sh` on the owner's computer.
//!
//! ```text
//! cuneiedit-release manifest <version> <notes-file> [<platform> <file>]... > update.txt
//! ```

use std::path::Path;
use std::process::ExitCode;
use std::{env, fs, io};

use cuneiedit_update::manifest::{Asset, Manifest, Version, is_safe_name};
use cuneiedit_update::sha256;

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("manifest") if args.len() >= 3 && args.len() % 2 == 1 => manifest(&args[1..]),
        _ => Err("usage: cuneiedit-release manifest <version> <notes-file> \
                  [<platform> <file>]..."
            .to_owned()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("cuneiedit-release: {message}");
            ExitCode::FAILURE
        }
    }
}

fn io_error(err: io::Error) -> String {
    err.to_string()
}

fn manifest(args: &[String]) -> Result<(), String> {
    let version = Version::parse(&args[0]).ok_or("the version must be major.minor.patch")?;
    let notes = fs::read_to_string(&args[1]).map_err(io_error)?;
    let mut assets = Vec::new();
    for pair in args[2..].chunks(2) {
        let path = Path::new(&pair[1]);
        let name = path
            .file_name()
            .and_then(|name| name.to_str())
            .filter(|name| is_safe_name(name))
            .ok_or_else(|| format!("unsuitable file name: {}", pair[1]))?;
        if !is_safe_name(&pair[0]) {
            return Err(format!("unsuitable platform: {}", pair[0]));
        }
        let bytes = fs::read(path).map_err(io_error)?;
        assets.push(Asset {
            platform: pair[0].clone(),
            name: name.to_owned(),
            size: bytes.len() as u64,
            sha256: sha256(&bytes),
        });
    }
    let manifest = Manifest {
        version,
        notes: notes.trim().to_owned(),
        assets,
    };
    let text = manifest.to_text();
    if Manifest::parse(&text).as_ref() != Some(&manifest) {
        return Err("the manifest does not read back".to_owned());
    }
    print!("{text}");
    Ok(())
}
