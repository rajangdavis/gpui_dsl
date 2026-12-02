// Copied into the generated themes_state crate by test_e2e.rb: `save`/`load` round-trip every scalar field, and
// the Ruby string helpers the example uses behave as Ruby's do.
use themes_state::*;

#[test]
fn save_then_load_restores_every_field_and_reports_what_moved() {
    let dir = std::env::temp_dir().join(format!("gpui_dsl_themes_{}", std::process::id()));
    let path = dir.join("nested/t.json").to_string_lossy().to_string();
    let mut a = State::new();
    a.set_primary("#123abc".to_string());
    a.__set_font_sans("Helvetica \"Neue\"\n".to_string());
    a.text_bigger();
    assert!(a.__save_json(&path), "save creates the folder and writes");

    let mut b = State::new();
    let mut ch = Changes::default();
    assert!(b.__load_json(&path, &mut ch));
    assert_eq!(b, a, "every field round-trips");
    assert!(ch.fields.intersects(F_PRIMARY));
    assert!(ch.fields.intersects(F_TEXT_SIZE));
    assert!(!ch.fields.intersects(F_BACKGROUND), "an equal value reports nothing");
    let _ = std::fs::remove_dir_all(&dir);
}

// The only test that sets GPUI_DSL_DATA_DIR, so the tests running beside it are unaffected.
#[test]
fn stored_fields_come_back_on_the_next_start_and_the_status_does_not() {
    let dir = std::env::temp_dir().join(format!("gpui_dsl_stored_{}", std::process::id()));
    std::env::set_var("GPUI_DSL_DATA_DIR", &dir);
    assert_eq!(data_path(APP_NAME, "state.json"), dir.join("themes/state.json").to_string_lossy());
    assert!(STORED.intersects(F_PRIMARY));
    assert!(!STORED.intersects(F_STATUS), "the status line is not stored");

    let mut a = State::new();
    a.__set_primary(0x7c3aed);
    a.status = String::from("not stored");
    assert!(a.__write_stored());
    let b = State::restored();
    assert_eq!(b.primary, 0x7c3aed);
    assert_eq!(b.status, State::new().status);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_missing_file_loads_nothing() {
    let mut s = State::new();
    let mut ch = Changes::default();
    assert!(!s.__load_json("/nonexistent/gpui_dsl/none.json", &mut ch));
    assert!(ch.is_empty());
}

#[test]
fn string_helpers_follow_ruby() {
    assert_eq!(rb_hex("e5e5e5"), 0xe5e5e5);
    assert_eq!(rb_hex("0x1F"), 31);
    assert_eq!(rb_hex("12zz"), 0x12);
    assert_eq!(rb_hex("zz"), 0);
    assert_eq!(rb_hex("-ff"), -255);
    assert_eq!(rb_delete_prefix("#fff", "#"), "fff");
    assert_eq!(rb_delete_prefix("fff", "#"), "fff");
    assert_eq!(rb_to_s_radix(0x09090b, 16), "9090b");
    assert_eq!(rb_rjust("9090b", 6, "0"), "09090b");
    assert_eq!(rb_rjust("abcdef", 3, "0"), "abcdef");
}
