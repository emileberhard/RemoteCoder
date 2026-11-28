use std::path::Path;

const SKILL: &str = include_str!("../../skills/visuals/SKILL.md");

pub(crate) fn install(state_root: &Path) -> anyhow::Result<()> {
    let directory = state_root.join("skills/visuals");
    let path = directory.join("SKILL.md");
    if std::fs::read(&path).as_deref().ok() != Some(SKILL.as_bytes()) {
        super::private_state::ensure_private_directory(&directory)?;
        super::private_state::replace(&path, SKILL.as_bytes())?;
    }
    Ok(())
}
