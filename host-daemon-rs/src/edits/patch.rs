use imara_diff::{Algorithm, Diff, InternedInput};
use serde::{Deserialize, Serialize};

const CONTEXT_LINES: u32 = 3;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Lines {
    pub(crate) additions: u64,
    pub(crate) deletions: u64,
}

impl std::ops::AddAssign for Lines {
    fn add_assign(&mut self, other: Self) {
        self.additions += other.additions;
        self.deletions += other.deletions;
    }
}

pub(super) struct Comparison<'a> {
    input: InternedInput<&'a [u8]>,
    diff: Diff,
}

fn write(output: &mut Vec<u8>, marker: u8, line: &[u8]) {
    output.push(marker);
    output.extend_from_slice(line);
    if !line.ends_with(b"\n") {
        output.extend_from_slice(b"\n\\ No newline at end of file\n");
    }
}

impl<'a> Comparison<'a> {
    pub(super) fn new(before: &'a [u8], after: &'a [u8]) -> Self {
        let input = InternedInput::new(before, after);
        let mut diff = Diff::compute(Algorithm::Myers, &input);
        diff.postprocess_lines(&input);
        Self { input, diff }
    }

    pub(super) fn lines(&self) -> Lines {
        Lines {
            additions: self.diff.count_additions().into(),
            deletions: self.diff.count_removals().into(),
        }
    }

    pub(super) fn hunks(&self, maximum_bytes: usize) -> Option<Vec<u8>> {
        let input = &self.input;
        let mut groups: Vec<Vec<_>> = Vec::new();
        for hunk in self.diff.hunks() {
            match groups.last_mut() {
                Some(group)
                    if group.last().is_some_and(|last: &imara_diff::Hunk| {
                        hunk.before.start - last.before.end <= 2 * CONTEXT_LINES
                    }) =>
                {
                    group.push(hunk);
                }
                _ => groups.push(vec![hunk]),
            }
        }
        let mut output = Vec::new();
        let total = input.before.len() as u32;
        for group in groups {
            let (first, last) = (&group[0], &group[group.len() - 1]);
            let lead = first.before.start.min(CONTEXT_LINES);
            let trail = (total - last.before.end).min(CONTEXT_LINES);
            let start = |start: u32, count: u32| if count == 0 { start } else { start + 1 };
            let before = (first.before.start - lead, last.before.end + trail);
            let after = (first.after.start - lead, last.after.end + trail);
            let (removed, added) = (before.1 - before.0, after.1 - after.0);
            let header = format!(
                "@ -{},{removed} +{},{added} @@\n",
                start(before.0, removed),
                start(after.0, added)
            );
            write(&mut output, b'@', header.as_bytes());
            let mut position = before.0;
            for hunk in &group {
                for line in position..hunk.before.start {
                    write(
                        &mut output,
                        b' ',
                        input.interner[input.before[line as usize]],
                    );
                }
                for line in hunk.before.clone() {
                    write(
                        &mut output,
                        b'-',
                        input.interner[input.before[line as usize]],
                    );
                }
                for line in hunk.after.clone() {
                    write(
                        &mut output,
                        b'+',
                        input.interner[input.after[line as usize]],
                    );
                }
                position = hunk.before.end;
                if output.len() > maximum_bytes {
                    return None;
                }
            }
            for line in position..before.1 {
                write(
                    &mut output,
                    b' ',
                    input.interner[input.before[line as usize]],
                );
            }
        }
        (output.len() <= maximum_bytes).then_some(output)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hunks_read_like_git() {
        let numbered = |changed: &[(usize, &str)]| {
            (1..=20)
                .map(|line| {
                    changed
                        .iter()
                        .find(|(at, _)| *at == line)
                        .map_or(format!("{line}\n"), |(_, text)| (*text).to_owned())
                })
                .collect::<String>()
        };
        for (before, after, expected) in [
            (
                String::new(),
                "a\nb".into(),
                "@@ -0,0 +1,2 @@\n+a\n+b\n\\ No newline at end of file\n",
            ),
            ("a\n".into(), String::new(), "@@ -1,1 +0,0 @@\n-a\n"),
            (
                numbered(&[]),
                numbered(&[(2, "two\n"), (19, "")]),
                "@@ -1,5 +1,5 @@\n 1\n-2\n+two\n 3\n 4\n 5\n@@ -16,5 +16,4 @@\n 16\n 17\n 18\n-19\n 20\n",
            ),
        ] {
            let comparison = Comparison::new(before.as_bytes(), after.as_bytes());
            let patch = String::from_utf8(comparison.hunks(expected.len()).unwrap()).unwrap();
            assert_eq!(patch, expected);
            assert!(comparison.hunks(expected.len() - 1).is_none());
            let counted = comparison.lines();
            let starting = |marker| {
                patch
                    .lines()
                    .filter(|line| line.starts_with(marker))
                    .count()
            };
            assert_eq!(counted.additions, starting('+') as u64);
            assert_eq!(counted.deletions, starting('-') as u64);
        }
    }
}
