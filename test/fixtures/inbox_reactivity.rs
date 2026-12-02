// Copied into the generated inbox_state crate by test_e2e.rb. These are the critique's cases, headless:
// what one write reports is exactly what changed, so the views can re-render exactly what read it.
use inbox_state::*;

#[test]
fn init_seeds_and_settles_the_derive() {
    let s = State::new();
    assert_eq!(s.threads.len(), 3000);
    assert_eq!(s.unread_count, 1000);
}

#[test]
fn an_equal_write_reports_nothing() {
    let mut s = State::new();
    // Thread 1 is already read (1 % 3 != 0): the generated guard makes this write free.
    assert!(s.mark_read(1).is_empty());
}

#[test]
fn one_write_reports_one_row_and_the_derive_it_moves() {
    let mut s = State::new();
    let ch = s.mark_read(3);
    assert_eq!(ch.threads, vec![(3, THREAD_UNREAD)]);
    assert_eq!(ch.fields, F_UNREAD_COUNT);
    assert_eq!(s.unread_count, 999);
    assert!(s.mark_read(3).is_empty());
}

#[test]
fn a_reader_of_other_fields_is_not_touched() {
    let mut s = State::new();
    let ch = s.mark_read(3);
    assert!(!ch.touches(&Deps { fields: FieldMask::EMPTY, threads: THREAD_TITLE }));
    assert!(ch.touches(&D_UNREAD_COUNT));
}

#[test]
fn a_structural_change_sets_the_list_bit() {
    let mut s = State::new();
    let ch = s.add_thread("new".to_string());
    assert_eq!(ch.fields, F_THREADS | F_UNREAD_COUNT);
    assert!(ch.threads.is_empty());
    assert_eq!(s.threads.len(), 3001);
}

#[test]
fn mark_all_read_reports_exactly_the_rows_that_changed() {
    let mut s = State::new();
    let ch = s.mark_all_read();
    assert_eq!(ch.threads.len(), 1000);
    assert!(ch.threads.iter().all(|(k, m)| k % 3 == 0 && *m == THREAD_UNREAD));
    assert_eq!(s.unread_count, 0);
    assert!(s.mark_all_read().is_empty());
}

#[test]
fn ruby_integer_division_floors() {
    assert_eq!(rb_div(-7, 2), -4);
    assert_eq!(rb_mod(-7, 2), 1);
    assert_eq!(rb_div(7, -2), -4);
    assert_eq!(rb_mod(7, -2), -1);
}

// A result outside i64 stops the app, in release builds too, instead of wrapping.
#[test]
fn integer_arithmetic_is_checked() {
    assert_eq!(rb_mod(i64::MIN, -1), 0);
    assert_eq!(rb_add(2, 3), 5);
    for f in [
        (|| rb_add(i64::MAX, 1)) as fn() -> i64,
        || rb_sub(i64::MIN, 1),
        || rb_mul(i64::MAX, 2),
        || rb_neg(i64::MIN),
        || rb_abs(i64::MIN),
        || rb_div(i64::MIN, -1),
        || rb_div(1, 0),
    ] {
        assert!(std::panic::catch_unwind(f).is_err());
    }
}

// `invert` flips lightness and keeps hue: exact on 8-bit channels and its own inverse.
#[test]
fn invert_is_exact_and_its_own_inverse() {
    assert_eq!(invert(0x09090b), 0xf4f4f6);
    assert_eq!(invert(0x000000), 0xffffff);
    for c in [0x000000i64, 0xffffff, 0x09090b, 0xe5e5e5, 0xf4807b, 0x6cc070, 0x3f3f46, 0x7c3aed, 0x123456] {
        assert_eq!(invert(invert(c)), c, "{c:06x}");
    }
}
