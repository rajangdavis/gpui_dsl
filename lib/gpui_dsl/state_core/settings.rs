//! User accessibility settings, read by every back end.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Settings {
    /// Turns off the stereo and dive effects (WCAG 2.3.3).
    pub reduced_motion: bool,
    pub high_contrast: bool,
    /// Time limits and delays as a percentage of the default: 100 is as designed (WCAG 2.2.1).
    pub timing: u32,
    /// Chords can be pressed one key at a time.
    pub sticky_keys: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { reduced_motion: false, high_contrast: false, timing: 100, sticky_keys: false }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults() {
        let s = Settings::default();
        assert!(!s.reduced_motion && !s.high_contrast && !s.sticky_keys);
        assert_eq!(s.timing, 100);
    }
}
