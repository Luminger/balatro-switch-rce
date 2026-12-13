//! A JKSV save archive, as `build/build.py` writes it: one save-identity
//! directory of files, plus JKSV's metadata record naming the application.

use std::collections::BTreeMap;
use std::io::{Read, Seek};
use std::path::Path;

pub const META: &str = ".nx_save_meta.bin";
/// JKSV's packed metadata record, revision 1: magic, revision, application id...
const META_SIZE: usize = 86;

#[derive(Debug)]
pub struct Archive {
    pub name: String,
    pub app_id: u64,
    /// The save-identity directory every file sits under.
    pub identity: String,
    /// Save-absolute path (`/identity/...`) to contents.
    pub files: BTreeMap<String, Vec<u8>>,
}

impl Archive {
    pub fn total(&self) -> usize {
        self.files.values().map(Vec::len).sum()
    }

    /// A launcher module the archive carries, by its short name.
    pub fn module(&self, name: &str) -> Option<&str> {
        let path = format!("/{}/launcher/{name}.lua", self.identity);
        std::str::from_utf8(self.files.get(&path)?).ok()
    }
}

/// The application id a metadata record declares.
fn application_id(meta: &[u8]) -> Result<u64, String> {
    if meta.len() != META_SIZE {
        return Err("wrong JKSV metadata size".into());
    }
    if &meta[..4] != b"JKSV" || meta[4] != 1 {
        return Err("unexpected JKSV metadata magic/revision".into());
    }
    Ok(u64::from_le_bytes(
        meta[5..13].try_into().expect("eight bytes"),
    ))
}

/// Validate an archive and index it.
pub fn read<R: Read + Seek>(reader: R, label: &str) -> Result<Archive, String> {
    let mut zip = zip::ZipArchive::new(reader).map_err(|e| format!("{label}: {e}"))?;
    let mut meta = None;
    let mut entries: Vec<(String, Vec<u8>)> = Vec::new();
    for index in 0..zip.len() {
        let mut entry = zip.by_index(index).map_err(|e| format!("{label}: {e}"))?;
        let name = entry.name().to_string();
        let mut data = Vec::new();
        entry
            .read_to_end(&mut data)
            .map_err(|e| format!("{label}: {name}: {e}"))?;
        if name == META {
            meta = Some(data);
        } else {
            entries.push((name, data));
        }
    }
    let meta = meta.ok_or(format!(
        "{label}: no {META}; this is not a JKSV save archive"
    ))?;
    let app_id = application_id(&meta).map_err(|e| format!("{label}: {e}"))?;
    if entries.is_empty() {
        return Err(format!("{label}: carries metadata but no files"));
    }

    let mut roots: Vec<&str> = entries
        .iter()
        .map(|(name, _)| name.split('/').next().unwrap_or(""))
        .collect();
    roots.sort_unstable();
    roots.dedup();
    if roots.len() != 1 {
        return Err(format!(
            "{label}: expected one save-identity directory, found {roots:?}"
        ));
    }
    let identity = roots[0].to_string();

    let mut files = BTreeMap::new();
    for (name, data) in entries {
        if name == identity || name.ends_with('/') {
            return Err(format!(
                "{label}: contains directory entries; expected files only"
            ));
        }
        if name.split('/').any(|part| part == "..") {
            return Err(format!(
                "{label}: refusing a path that escapes the save: {name}"
            ));
        }
        files.insert(format!("/{name}"), data);
    }
    Ok(Archive {
        name: label.to_string(),
        app_id,
        identity,
        files,
    })
}

pub fn open(path: &Path) -> Result<Archive, String> {
    let label = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let file = std::fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    read(file, &label)
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::io::{Cursor, Write};

    /// A metadata record for `app_id`, laid out as `build/jksv_meta.py` does.
    pub fn meta(app_id: u64) -> Vec<u8> {
        let mut record = Vec::with_capacity(META_SIZE);
        record.extend_from_slice(b"JKSV");
        record.push(1);
        record.extend_from_slice(&app_id.to_le_bytes());
        record.resize(META_SIZE, 0);
        record
    }

    /// An archive in memory from `(name, contents)` pairs.
    pub fn zipped(entries: &[(&str, &[u8])]) -> Cursor<Vec<u8>> {
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        for (name, data) in entries {
            if name.ends_with('/') {
                writer
                    .add_directory(*name, zip::write::SimpleFileOptions::default())
                    .unwrap();
            } else {
                writer
                    .start_file(*name, zip::write::SimpleFileOptions::default())
                    .unwrap();
                writer.write_all(data).unwrap();
            }
        }
        Cursor::new(writer.finish().unwrap().into_inner())
    }

    const BALATRO: u64 = 0x0100_CD80_1CE5_E000;

    #[test]
    fn reads_identity_application_id_and_files_as_save_paths() {
        let record = meta(BALATRO);
        let archive = read(
            zipped(&[
                (META, &record),
                (".lovegame/main.lua", b"return 1"),
                (".lovegame/launcher/bytes.lua", b"return {}"),
            ]),
            "a.zip",
        )
        .unwrap();
        assert_eq!(
            (archive.app_id, archive.identity.as_str()),
            (BALATRO, ".lovegame")
        );
        assert_eq!(archive.files["/.lovegame/main.lua"], b"return 1");
        assert_eq!(archive.total(), 17);
        assert_eq!(archive.module("bytes"), Some("return {}"));
        assert_eq!(archive.module("absent"), None);
    }

    #[test]
    fn refuses_what_is_not_one_save_identity_of_plain_files() {
        let record = meta(BALATRO);
        let refused = |entries: &[(&str, &[u8])]| read(zipped(entries), "a.zip").unwrap_err();
        assert!(refused(&[(".lovegame/main.lua", b"x")]).contains("not a JKSV save archive"));
        assert!(refused(&[(META, &record)]).contains("metadata but no files"));
        assert!(
            refused(&[(META, &record), ("a/x.lua", b"x"), ("b/y.lua", b"y")])
                .contains("expected one save-identity directory")
        );
        assert!(
            refused(&[(META, &record), ("a/../../escape.lua", b"x")]).contains("escapes the save")
        );
        assert!(refused(&[(META, &record), ("a/", b""), ("a/x.lua", b"x")])
            .contains("directory entries"));
        assert!(refused(&[(META, b"short"), ("a/x.lua", b"x")]).contains("metadata size"));
    }
}
