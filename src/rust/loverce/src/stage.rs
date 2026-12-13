//! `loverce stage`: load Lua modules into a running Lua state.
//!
//! Nothing is written to the save. A staged module lives in that state's
//! `package.preload` and is gone when the title restarts, which is the
//! point: code that only matters during an investigation cannot break a boot.

use std::path::{Path, PathBuf};

use clap::Args;
use loverce_proto::{is_module_name, module_names, Session, Target};
use serde_json::Value;

use crate::{legacy_only_runs_chunks, Connection, Failure, Outcome, State};

#[derive(Args)]
pub struct StageArgs {
    #[command(flatten)]
    connection: Connection,
    /// A Lua file, or a directory of them
    source: PathBuf,
    /// Module-name prefix; for a single file, the module's whole name
    #[arg(long, default_value = "")]
    prefix: String,
    /// Which Lua state to load into
    #[arg(long, value_enum, default_value = "main")]
    on: State,
    /// Print what would be staged and stop
    #[arg(long)]
    list: bool,
}

/// One module to stage: the name `require` will answer to, and its file.
#[derive(Debug, PartialEq)]
pub struct Module {
    pub name: String,
    pub path: PathBuf,
}

fn walk(directory: &Path, inside: &str, found: &mut Vec<String>) -> std::io::Result<()> {
    for entry in std::fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let relative = if inside.is_empty() {
            name
        } else {
            format!("{inside}/{name}")
        };
        if entry.path().is_dir() {
            walk(&entry.path(), &relative, found)?;
        } else {
            found.push(relative);
        }
    }
    Ok(())
}

/// Every file under `directory`, as a path inside it with `/` between parts.
pub fn files_in(directory: &Path) -> Result<Vec<String>, String> {
    let mut found = Vec::new();
    walk(directory, "", &mut found).map_err(|e| format!("{}: {e}", directory.display()))?;
    Ok(found)
}

/// A directory's own name, even when it was given as `.` or with a slash.
pub fn directory_name(directory: &Path) -> Result<String, String> {
    let resolved = directory
        .canonicalize()
        .map_err(|e| format!("{}: {e}", directory.display()))?;
    resolved
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .ok_or(format!(
            "{}: has no name to stage under",
            directory.display()
        ))
}

/// The modules among `files` in `directory`, named and ordered for staging.
pub fn modules_of(directory: &Path, files: &[String], prefix: &str) -> Result<Vec<Module>, String> {
    module_names(&directory_name(directory)?, files, prefix)
        .into_iter()
        .map(|(name, relative)| {
            if !is_module_name(&name) {
                return Err(format!(
                    "{}: {name:?} cannot be a module name; use letters, digits, _ and -",
                    directory.join(&relative).display()
                ));
            }
            Ok(Module {
                name,
                path: directory.join(relative),
            })
        })
        .collect()
}

/// Every module to stage from a file or a directory.
pub fn plan(source: &Path, prefix: &str) -> Result<Vec<Module>, String> {
    if source.is_file() {
        // For one file the prefix IS the module name: replacing a named
        // module is the common case.
        let stem = source
            .file_stem()
            .map(|stem| stem.to_string_lossy().into_owned());
        let name = if prefix.is_empty() {
            stem.unwrap_or_default()
        } else {
            prefix.to_string()
        };
        if !is_module_name(&name) {
            return Err(format!(
                "{}: {name:?} cannot be a module name; pass --prefix",
                source.display()
            ));
        }
        return Ok(vec![Module {
            name,
            path: source.to_path_buf(),
        }]);
    }
    if !source.is_dir() {
        return Err(format!("{}: not a file or directory", source.display()));
    }
    // Names start with the directory's own, so staging `fs/` gives
    // `fs.stats` and the tree's own require("fs.stats") resolves unchanged.
    let modules = modules_of(source, &files_in(source)?, prefix)?;
    if modules.is_empty() {
        return Err(format!("{}: no Lua files", source.display()));
    }
    Ok(modules)
}

/// Stage `modules` into `target`, calling `staged` after each one.
pub fn send(
    session: &mut Session,
    modules: &[Module],
    target: Target,
    mut staged: impl FnMut(&Module, usize),
) -> Result<(), Failure> {
    for module in modules {
        let source = std::fs::read_to_string(&module.path)
            .map_err(|e| Failure::Refused(format!("{}: {e}", module.path.display())))?;
        match session {
            Session::JsonRpc(client) => {
                client.stage_module(&module.name, &source, target)?;
            }
            // A release from before JSON-RPC has one state to stage into.
            Session::Legacy { .. } if target == Target::Main => {
                session.stage_main(&module.name, &source)?;
            }
            Session::Legacy { .. } => return Err(legacy_only_runs_chunks("staging into a worker")),
        }
        staged(module, source.len());
    }
    Ok(())
}

pub fn stage(args: StageArgs) -> Outcome {
    let modules = plan(&args.source, &args.prefix)?;
    let size = |module: &Module| {
        std::fs::metadata(&module.path)
            .map(|m| m.len())
            .unwrap_or(0)
    };
    println!(
        "{} module(s), {} bytes",
        modules.len(),
        modules.iter().map(size).sum::<u64>()
    );
    if args.list {
        for module in &modules {
            println!("  {:<48} {}", module.name, module.path.display());
        }
        return Ok(());
    }

    let mut session = args.connection.session(300.0)?;
    if let Session::JsonRpc(client) = &mut session {
        let build = client.attest()?;
        println!(
            "console build {}",
            build.get("build").and_then(Value::as_str).unwrap_or("?")
        );
    }
    let target = Target::from(args.on);
    send(&mut session, &modules, target, |module, bytes| {
        println!("  staged {:<46} {bytes:>7} B", module.name);
    })?;
    println!(
        "\nstaged into the {} state; gone when the title restarts",
        target.as_str()
    );
    Ok(())
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// A scratch directory that removes itself.
    pub struct Scratch(pub PathBuf);

    impl Scratch {
        pub fn new(label: &str) -> Scratch {
            let path = std::env::temp_dir().join(format!("loverce-{label}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Scratch(path)
        }

        pub fn file(&self, name: &str, contents: &str) -> PathBuf {
            let path = self.0.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, contents).unwrap();
            path
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn names(modules: &[Module]) -> Vec<&str> {
        modules.iter().map(|module| module.name.as_str()).collect()
    }

    #[test]
    fn a_tree_is_named_by_path_and_ordered_shallowest_first() {
        let scratch = Scratch::new("tree");
        scratch.file("fs/race/lib/plan.lua", "return {}");
        scratch.file("fs/stats.lua", "return {}");
        scratch.file("fs/init.lua", "return {}");
        scratch.file("fs/race/init.lua", "return {}");
        scratch.file("fs/notes.txt", "not a module");
        let modules = plan(&scratch.0.join("fs"), "").unwrap();
        assert_eq!(
            names(&modules),
            ["fs", "fs.stats", "fs.race", "fs.race.lib.plan"]
        );
        assert_eq!(
            modules[3].path,
            scratch.0.join("fs").join("race/lib/plan.lua")
        );
        let prefixed = plan(&scratch.0.join("fs"), "research").unwrap();
        assert_eq!(names(&prefixed)[..2], ["research.fs", "research.fs.stats"]);
        // Given with a trailing slash, the directory still has its name.
        let slashed = plan(&scratch.0.join("fs/"), "").unwrap();
        assert_eq!(names(&slashed)[0], "fs");
    }

    #[test]
    fn a_single_file_takes_its_stem_or_the_prefix_as_its_whole_name() {
        let scratch = Scratch::new("file");
        let file = scratch.file("stats.lua", "return {}");
        assert_eq!(names(&plan(&file, "").unwrap()), ["stats"]);
        assert_eq!(
            names(&plan(&file, "launcher.mounts").unwrap()),
            ["launcher.mounts"]
        );
    }

    #[test]
    fn what_cannot_be_staged_is_refused_with_a_reason() {
        let scratch = Scratch::new("refused");
        scratch.file("only/notes.txt", "x");
        assert!(plan(&scratch.0.join("only"), "")
            .unwrap_err()
            .ends_with("no Lua files"));
        assert!(plan(&scratch.0.join("absent"), "")
            .unwrap_err()
            .ends_with("not a file or directory"));
        // A name is written into a Lua string, so it is refused, not escaped.
        scratch.file("tree/has space.lua", "return {}");
        assert!(plan(&scratch.0.join("tree"), "")
            .unwrap_err()
            .contains("cannot be a module name"));
        let odd = scratch.file("odd name.lua", "return {}");
        assert!(plan(&odd, "")
            .unwrap_err()
            .contains("cannot be a module name"));
    }
}
