//! `loverce stage`: load Lua modules into a running Lua state.
//!
//! Nothing is written to the save. A staged module lives in that state's
//! `package.preload` and is gone when the title restarts, which is the
//! point: code that only matters during an investigation cannot break a boot.

use std::path::{Path, PathBuf};

use clap::Args;
use loverce_proto::Target;
use serde_json::Value;

use crate::{Connection, Failure, Outcome, State};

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

fn lua_files(directory: &Path, found: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in std::fs::read_dir(directory)? {
        let path = entry?.path();
        if path.is_dir() {
            lua_files(&path, found)?;
        } else if path.extension().is_some_and(|extension| extension == "lua") {
            found.push(path);
        }
    }
    Ok(())
}

/// The name a file under `root` is required by: its path with slashes as
/// dots, without `.lua`, and without a trailing `init`.
fn module_name(path: &Path, root: &Path, prefix: &str) -> Result<String, String> {
    let relative = path.strip_prefix(root).unwrap_or(path).with_extension("");
    let mut parts: Vec<String> = relative
        .components()
        .map(|part| part.as_os_str().to_string_lossy().into_owned())
        .collect();
    if parts.last().is_some_and(|last| last == "init") {
        parts.pop();
    }
    let name = parts.join(".");
    match (prefix.is_empty(), name.is_empty()) {
        (true, true) => Err(format!(
            "{}: cannot derive a module name; pass --prefix",
            path.display()
        )),
        (true, false) => Ok(name),
        (false, true) => Ok(prefix.to_string()),
        (false, false) => Ok(format!("{prefix}.{name}")),
    }
}

/// Every module to stage, shallower paths first, so a package's own modules
/// are installed before anything that requires them at load time.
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
        if name.is_empty() {
            return Err(format!(
                "{}: cannot derive a module name; pass --prefix",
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
    // Names are relative to the directory's parent, so staging `fs/` gives
    // `fs.stats` and the tree's own require("fs.stats") resolves unchanged.
    let root = source.parent().unwrap_or(Path::new("")).to_path_buf();
    let mut files = Vec::new();
    lua_files(source, &mut files).map_err(|e| format!("{}: {e}", source.display()))?;
    if files.is_empty() {
        return Err(format!("{}: no Lua files", source.display()));
    }
    let depth = |path: &PathBuf| {
        path.strip_prefix(&root)
            .unwrap_or(path)
            .components()
            .count()
    };
    files.sort_by(|a, b| depth(a).cmp(&depth(b)).then_with(|| a.cmp(b)));
    files
        .into_iter()
        .map(|path| {
            Ok(Module {
                name: module_name(&path, &root, prefix)?,
                path,
            })
        })
        .collect()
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

    let mut client = args.connection.client_with(300.0);
    let build = client.attest()?;
    println!(
        "console build {}",
        build.get("build").and_then(Value::as_str).unwrap_or("?")
    );
    let target = Target::from(args.on);
    for module in &modules {
        let source = std::fs::read_to_string(&module.path)
            .map_err(|e| Failure::Refused(format!("{}: {e}", module.path.display())))?;
        client.stage_module(&module.name, &source, target)?;
        println!("  staged {:<46} {:>7} B", module.name, source.len());
    }
    println!(
        "\nstaged into the {} state; gone when the title restarts",
        target.as_str()
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A scratch directory that removes itself.
    struct Scratch(PathBuf);

    impl Scratch {
        fn new(label: &str) -> Scratch {
            let path = std::env::temp_dir().join(format!("loverce-{label}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Scratch(path)
        }

        fn file(&self, name: &str) -> PathBuf {
            let path = self.0.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, "return {}").unwrap();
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
        scratch.file("fs/race/lib/plan.lua");
        scratch.file("fs/stats.lua");
        scratch.file("fs/init.lua");
        scratch.file("fs/race/init.lua");
        scratch.file("fs/notes.txt");
        let modules = plan(&scratch.0.join("fs"), "").unwrap();
        assert_eq!(
            names(&modules),
            ["fs", "fs.stats", "fs.race", "fs.race.lib.plan"]
        );
        let prefixed = plan(&scratch.0.join("fs"), "research").unwrap();
        assert_eq!(names(&prefixed)[..2], ["research.fs", "research.fs.stats"]);
    }

    #[test]
    fn a_single_file_takes_its_stem_or_the_prefix_as_its_whole_name() {
        let scratch = Scratch::new("file");
        let file = scratch.file("stats.lua");
        assert_eq!(names(&plan(&file, "").unwrap()), ["stats"]);
        assert_eq!(
            names(&plan(&file, "launcher.mounts").unwrap()),
            ["launcher.mounts"]
        );
    }

    #[test]
    fn nothing_to_stage_is_refused_with_a_reason() {
        let scratch = Scratch::new("empty");
        scratch.file("only/notes.txt");
        assert!(plan(&scratch.0.join("only"), "")
            .unwrap_err()
            .ends_with("no Lua files"));
        assert!(plan(&scratch.0.join("absent"), "")
            .unwrap_err()
            .ends_with("not a file or directory"));
    }
}
