//! Focus: where the user is, as the core sees it (never as ratatui or gpui sees it).

/// ARIA role names for interactive nodes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Button,
    Textbox,
    Combobox,
    Checkbox,
    Slider,
    Dialog,
    List,
    Listitem,
    Link,
    Tab,
    Tabpanel,
    Menu,
    Menuitem,
    Group,
}

impl Role {
    pub const ALL: [Role; 14] = [
        Role::Button,
        Role::Textbox,
        Role::Combobox,
        Role::Checkbox,
        Role::Slider,
        Role::Dialog,
        Role::List,
        Role::Listitem,
        Role::Link,
        Role::Tab,
        Role::Tabpanel,
        Role::Menu,
        Role::Menuitem,
        Role::Group,
    ];

    /// The ARIA role name.
    pub fn as_str(self) -> &'static str {
        match self {
            Role::Button => "button",
            Role::Textbox => "textbox",
            Role::Combobox => "combobox",
            Role::Checkbox => "checkbox",
            Role::Slider => "slider",
            Role::Dialog => "dialog",
            Role::List => "list",
            Role::Listitem => "listitem",
            Role::Link => "link",
            Role::Tab => "tab",
            Role::Tabpanel => "tabpanel",
            Role::Menu => "menu",
            Role::Menuitem => "menuitem",
            Role::Group => "group",
        }
    }

    /// The inverse of `as_str`; None for a name that is not one of ours.
    pub fn from_name(name: &str) -> Option<Role> {
        Role::ALL.into_iter().find(|r| r.as_str() == name)
    }
}

/// The focused node.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Focus {
    /// The view's name, then one child index per level, joined with `/`: `inbox/0/2/1`.
    ///
    /// Index rule (matches how `dev_lower.rb` nests nodes):
    /// - A container's children are numbered from 0 in source order; an `if` or `each` is one child and takes one slot.
    /// - An `if` node's index is followed by the index inside the branch that is showing: `inbox/1/0` is the first node
    ///   of whichever branch is live. The other branch has no path.
    /// - An `each` over a state list is one slot. Row views are inlined into it, so a row has no name of its own: the
    ///   slot index is followed by the row's position in the list as the user sees it (after any `select`/`sort_by`),
    ///   then by indexes inside the row body. `inbox/2/5/0` is the first child of the sixth row of the list at slot 2.
    /// - `times` works as `each`, with the loop count as the position.
    /// - A view used from another view starts a new path under its own name; the caller's path is not a prefix.
    pub path: String,
    pub role: Role,
    /// Higher wins when two nodes claim focus at once (a dialog over the page it covers).
    pub priority: u32,
    /// Expansion level or call nesting, which the dive and the stereo layer read.
    pub depth: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn role_names_round_trip() {
        for r in Role::ALL {
            assert_eq!(Role::from_name(r.as_str()), Some(r));
        }
        assert_eq!(Role::from_name("blink"), None);
    }

    #[test]
    fn role_names_are_distinct() {
        for (i, a) in Role::ALL.iter().enumerate() {
            for b in &Role::ALL[i + 1..] {
                assert_ne!(a.as_str(), b.as_str());
            }
        }
    }

    #[test]
    fn focus_compares_by_value() {
        let f = Focus { path: "inbox/0/1".into(), role: Role::Button, priority: 0, depth: 0 };
        assert_eq!(f.clone(), f);
    }
}
