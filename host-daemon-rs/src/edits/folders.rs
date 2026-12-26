use std::path::{Component, Path, PathBuf};
use std::sync::LazyLock;

use regex::Regex;

const MAXIMUM_NAMED: usize = 32;

static LEADING_CD: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"^\s*cd\s+(?:"([^"]+)"|'([^']+)'|([^\s;&|<>()'"`*?\[{\\]+))\s*(?:&&|;|\n|$)"#)
        .expect("leading cd")
});
static LITERAL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r#""((?:~|\$HOME|\$\{HOME\}|\.\.)?/[^"\n]*)"|'((?:~|\.\.)?/[^'\n]*)'|(?:^|[\s=:("'`;&|<>])((?:~|\$HOME|\$\{HOME\}|\.\.)?/[^\s'"`;&|<>()*?\[\]{}\\$:,]*|\.\.)"#,
    )
    .expect("literal path")
});

fn resolve(folder: &Path, literal: &str, home: &Path) -> PathBuf {
    let path = ["~", "$HOME", "${HOME}"]
        .iter()
        .find_map(|prefix| {
            let rest = literal.strip_prefix(prefix)?;
            (rest.is_empty() || rest.starts_with('/'))
                .then(|| home.join(rest.trim_start_matches('/')))
        })
        .unwrap_or_else(|| folder.join(literal));
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::ParentDir => {
                normalized.pop();
            }
            Component::CurDir => {}
            component => normalized.push(component),
        }
    }
    normalized
}

fn canonical(path: PathBuf) -> PathBuf {
    path.ancestors()
        .find_map(|ancestor| {
            let real = std::fs::canonicalize(ancestor).ok()?;
            Some(real.join(path.strip_prefix(ancestor).ok()?))
        })
        .unwrap_or(path)
}

pub(super) fn named(folder: Option<&Path>, command: &str, home: &Path) -> Vec<PathBuf> {
    let base = folder.unwrap_or(Path::new("/"));
    let start = LEADING_CD
        .captures(command)
        .and_then(|found| found.iter().skip(1).flatten().next())
        .map(|target| resolve(base, target.as_str(), home))
        .filter(|target| target.is_dir());
    let mut paths: Vec<PathBuf> = start
        .iter()
        .cloned()
        .chain(folder.filter(|_| start.is_none()).map(Path::to_path_buf))
        .collect();
    for found in LITERAL.captures_iter(command) {
        let Some(literal) = found.iter().skip(1).flatten().next() else {
            continue;
        };
        for folder in folder.into_iter().chain(start.as_deref()) {
            let path = resolve(folder, literal.as_str(), home);
            if !paths.contains(&path) {
                paths.push(path);
            }
        }
        if paths.len() >= MAXIMUM_NAMED {
            break;
        }
    }
    paths.into_iter().map(canonical).collect()
}

pub(super) fn added(command: &str, named: &[PathBuf], home: &Path) -> Vec<PathBuf> {
    let base = named.first().map_or(Path::new("/"), PathBuf::as_path);
    let mut added = Vec::new();
    for rest in command.split("worktree add").skip(1) {
        let arguments = rest.split(['&', ';', '|', '\n']).next().unwrap_or_default();
        let destination = self::named(Some(base), arguments, home).split_off(1);
        if destination.is_empty() {
            return named.to_vec();
        }
        added.extend(destination);
    }
    added
}

pub(super) fn checkout(path: &Path) -> Option<PathBuf> {
    path.ancestors()
        .find(|ancestor| std::fs::symlink_metadata(ancestor.join(".git")).is_ok())
        .and_then(|root| std::fs::canonicalize(root).ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_command_names_its_folder_and_every_literal_path() {
        let directory = tempfile::tempdir().unwrap();
        let top = std::fs::canonicalize(directory.path()).unwrap();
        let (home, work) = (top.join("home"), top.join("work"));
        for folder in ["home/care", "home/a b", "work/app"] {
            std::fs::create_dir_all(top.join(folder)).unwrap();
        }
        let root = top.to_str().unwrap();
        for (command, expected) in [
            ("ls", vec!["work"]),
            ("cd app && ls", vec!["work/app"]),
            ("cd ~/care; ls", vec!["home/care"]),
            ("cd \"$HOME/a b\" && ls", vec!["home/a b"]),
            ("cd missing && ls", vec!["work"]),
            ("W=~/care; cd $W", vec!["work", "home/care"]),
            (
                "git worktree add -b x ../new && cd ../new",
                vec!["work", "new"],
            ),
            ("cp a.txt '../home/a b/c'", vec!["work", "home/a b/c"]),
            ("git -C {root}/home/care status", vec!["work", "home/care"]),
            (
                "ls src/a.rs https://example.com",
                vec!["work", "!/example.com"],
            ),
        ] {
            let expected: Vec<_> = expected
                .into_iter()
                .map(|path| match path.strip_prefix('!') {
                    Some(absolute) => PathBuf::from(absolute),
                    None => top.join(path),
                })
                .collect();
            assert_eq!(
                named(Some(&work), &command.replace("{root}", root), &home),
                expected,
                "{command}"
            );
        }
    }
}
