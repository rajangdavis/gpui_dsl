//! The action table: what the user can do, for key help and focus-then-activate.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ActionEntry {
    pub name: &'static str,
    /// Shown to the user; never a code identifier.
    pub label: &'static str,
    /// Invariant: an action with params has no keystroke. It is reached by focus-then-activate.
    pub keystroke: Option<&'static str>,
    /// Parameter names, in order.
    pub params: &'static [&'static str],
}

impl ActionEntry {
    /// True when the entry obeys the keystroke/params invariant.
    pub const fn is_valid(&self) -> bool {
        self.params.is_empty() || self.keystroke.is_none()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ACTIONS: &[ActionEntry] = &[
        ActionEntry { name: "save", label: "Save", keystroke: Some("cmd-s"), params: &[] },
        ActionEntry { name: "pick", label: "Pick item", keystroke: None, params: &["id"] },
    ];

    #[test]
    fn action_with_params_has_no_keystroke() {
        for a in ACTIONS.iter().filter(|a| !a.params.is_empty()) {
            assert!(a.keystroke.is_none());
        }
        assert!(ACTIONS.iter().all(|a| a.is_valid()));
    }

    #[test]
    fn invalid_entry_is_caught() {
        let bad = ActionEntry { name: "x", label: "X", keystroke: Some("a"), params: &["p"] };
        assert!(!bad.is_valid());
    }
}
