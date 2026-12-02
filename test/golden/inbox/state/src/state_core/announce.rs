//! Announce: a status message as a plain text line (WCAG 4.1.3). The line writer prints it once, in order; no speech.

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Verbosity {
    /// Only what the user must know (errors, results of their own action).
    Quiet,
    Normal,
    /// Also positional chatter such as list indexes.
    Verbose,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Announce {
    /// The line to print: a label and a state.
    pub what: String,
    /// The `Focus::path` the message is about.
    pub path: String,
    /// The lowest setting at which the line is shown.
    pub verbosity: Verbosity,
}

impl Announce {
    /// Whether a writer set to `level` prints this line.
    pub fn shown_at(&self, level: Verbosity) -> bool {
        self.verbosity <= level
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verbosity_filters_lines() {
        let a = Announce { what: "Saved".into(), path: "inbox/0".into(), verbosity: Verbosity::Normal };
        assert!(!a.shown_at(Verbosity::Quiet));
        assert!(a.shown_at(Verbosity::Normal));
        assert!(a.shown_at(Verbosity::Verbose));
    }
}
