# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "json"
require "open3"

# Builds the examples with cargo (GPUI_DSL_CARGO=1, `make test-cargo`): the inbox's headless state tests, its gpui
# build and the incremental rebuild that measures what an edit recompiles, then the themes example. Each test emits
# its own workspace, so they run in any order.
class TestE2e < Minitest::Test
  include GpuiTest

  OUT = File.join(ROOT, "build/e2e/inbox")

  def setup
    skip "set GPUI_DSL_CARGO=1 (make test-cargo)" unless ENV["GPUI_DSL_CARGO"]
  end

  # Writes the workspace and pins it to the vetted lock, as `gpui_dsl build` does; returns the paths written.
  def emit(src = File.read(INBOX))
    e = GpuiDsl::Emitter.new(GpuiDsl.compile("inbox.rbst", text: src), "inbox.rbst")
    e.write(OUT).tap { e.pin(OUT) }
  end

  def cargo(*args)
    out, status = Open3.capture2e("cargo", *args, "--locked", "--manifest-path", File.join(OUT, "Cargo.toml"))
    [out, status.success?]
  end

  def test_1_state_reactivity_headless
    # Start from the vetted lock, as a new workspace does, not from whatever an earlier run resolved.
    FileUtils.rm_f(File.join(OUT, "Cargo.lock"))
    emit
    FileUtils.mkdir_p(File.join(OUT, "state/tests"))
    FileUtils.cp(File.join(ROOT, "test/fixtures/inbox_reactivity.rs"), File.join(OUT, "state/tests/reactivity.rs"))
    out, ok = cargo("test", "-p", "inbox_state")
    assert ok, out
  end

  def test_2_the_workspace_builds_against_gpui
    emit
    out, ok = cargo("build")
    assert ok, out
  end

  # Edit one view's body: cargo must recompile that view's crate and the app binary, and nothing else.
  def test_3_one_view_edit_recompiles_two_crates
    emit
    _, ok = cargo("build")
    assert ok, "the baseline build failed"
    assert_equal ["views/thread_row/src/lib.rs"], emit(File.read(INBOX).sub('"Mark read"', '"Read"'))
    out, ok = cargo("build", "--message-format=json")
    assert ok, out
    rebuilt = out.lines.filter_map do |l|
      msg = JSON.parse(l) rescue next
      msg["target"]["name"] if msg["reason"] == "compiler-artifact" && msg["fresh"] == false
    end
    assert_equal %w[inbox inbox_view_thread_row], rebuilt.sort
  ensure
    emit if ENV["GPUI_DSL_CARGO"]
  end

  # The inbox's benches run (one quick pass each, debug build): both levels report, and the window level counts
  # renders. `gpui_dsl bench` runs them in release with their `times:`.
  def test_6_the_benches_run
    emit
    out, status = Open3.capture2e({ "GPUI_DSL_BENCH_TIMES" => "1" }, "cargo", "run", "--locked", "-p", "inbox_bench",
                                  "--manifest-path", File.join(OUT, "Cargo.toml"))
    assert status.success?, out
    %w[one_label equal_write every_row hover].each { |b| assert_includes out, "#{b} (inbox.rbst:" }
    assert_includes out, "views rendered:"
    assert_match(/state: .* changed: 1 slot\(s\), 1 item\(s\)/, out, "one_label changes the count and one row")
  end

  # The pedal example builds: its app-defined knob component compiles against gpui.
  def test_7_the_pedal_example_builds_against_gpui
    pedal = File.join(ROOT, "examples/pedal.rbst")
    out_dir = File.join(ROOT, "build/e2e/pedal")
    e = GpuiDsl::Emitter.new(GpuiDsl.compile(pedal), pedal)
    e.write(out_dir)
    e.pin(out_dir)
    out, status = Open3.capture2e("cargo", "build", "--locked", "--manifest-path", File.join(out_dir, "Cargo.toml"))
    assert status.success?, out
    # Its window laws: a knob dragged past either end holds at max or min and turns no other knob, and the expression
    # slider turns the gain and tone knobs.
    out, status = Open3.capture2e("cargo", "test", "--locked", "-p", "pedal_bench", "--manifest-path",
                                  File.join(out_dir, "Cargo.toml"))
    assert status.success?, out
    assert_match(/test result: ok\. 4 passed/, out)
    out, status = Open3.capture2e("cargo", "test", "--locked", "-p", "pedal_state", "--manifest-path",
                                  File.join(out_dir, "Cargo.toml"))
    assert status.success?, out
    # Its state tests: six laws (heel and toe, the sysex never changing with the expression, the bounds, and the MIDI
    # sends: gain's CC, choosing a port, the sysex) and the three examples of its Hex binding, checked against the
    # binding's Rust.
    assert_match(/test result: ok\. 16 passed/, out) # 9 pedal tests + 7 state_core unit tests
  end

  # The themes example: its state crate round-trips a theme through save/load (headless), then it builds.

  THEMES_OUT = File.join(ROOT, "build/e2e/themes")

  def themes_cargo(*args)
    out, status = Open3.capture2e("cargo", *args, "--locked", "--manifest-path", File.join(THEMES_OUT, "Cargo.toml"))
    [out, status.success?]
  end

  def emit_themes
    themes = File.join(ROOT, "examples/themes.rbst")
    e = GpuiDsl::Emitter.new(GpuiDsl.compile(themes), themes)
    e.write(THEMES_OUT).tap { e.pin(THEMES_OUT) }
  end

  def test_4_themes_save_and_load_headless
    emit_themes
    FileUtils.mkdir_p(File.join(THEMES_OUT, "state/tests"))
    FileUtils.cp(File.join(ROOT, "test/fixtures/themes_persist.rs"), File.join(THEMES_OUT, "state/tests/persist.rs"))
    out, ok = themes_cargo("test", "-p", "themes_state", "-p", "themes_store")
    assert ok, out
  end

  def test_5_the_themes_example_builds_against_gpui
    emit_themes
    out, ok = themes_cargo("build")
    assert ok, out
  end

  # An app with >128 state slots (135 slots -> FieldMask([u64; 3])) compiles cleanly with -Dwarnings
  # and passes its laws and multi-word mask/stored/derive tests headless.
  def test_8_more_than_128_state_slots_headless
    fields = (0...134).map do |i|
      stored = (i == 0 || i == 130) ? ", stored: true" : ""
      "  field :f#{i}, :i64, default: 0#{stored}"
    end.join("\n")
    src = <<~RUBY
      ui "wide" do
        state do
      #{fields}
          derive :sum_edge, :i64 do
            @f0 + @f63 + @f64 + @f127 + @f128 + @f133
          end
        end
        action :bump_0 do
          @f0 = @f0 + 1
        end
        action :bump_63 do
          @f63 = @f63 + 1
        end
        action :bump_64 do
          @f64 = @f64 + 1
        end
        action :bump_127 do
          @f127 = @f127 + 1
        end
        action :bump_128 do
          @f128 = @f128 + 1
        end
        action :set_130, v: :i64 do
          @f130 = v
        end
        action :bump_133 do
          @f133 = @f133 + 1
        end
        law :edge_slots_update_derive do
          bump_0
          bump_63
          bump_64
          bump_127
          bump_128
          bump_133
          @sum_edge == 6
        end
        view :Main do
          text @sum_edge.to_s
        end
        window :Main
      end
    RUBY
    out_dir = File.join(ROOT, "build/e2e/wide")
    FileUtils.rm_f(File.join(out_dir, "Cargo.lock"))
    e = GpuiDsl::Emitter.new(GpuiDsl.compile("wide.rbst", text: src), "wide.rbst")
    e.write(out_dir)
    e.pin(out_dir)
    FileUtils.mkdir_p(File.join(out_dir, "state/tests"))
    File.write(File.join(out_dir, "state/tests/wide_mask.rs"), <<~RUST)
      use wide_state::*;

      #[test]
      fn field_mask_spans_three_words() {
          assert_eq!(MASK_WORDS, 3);
          assert_eq!(F_F0.0, [1u64 << 0, 0, 0]);
          assert_eq!(F_F63.0, [1u64 << 63, 0, 0]);
          assert_eq!(F_F64.0, [0, 1u64 << 0, 0]);
          assert_eq!(F_F127.0, [0, 1u64 << 63, 0]);
          assert_eq!(F_F128.0, [0, 0, 1u64 << 0]);
          assert_eq!(F_F130.0, [0, 0, 1u64 << 2]);
          assert_eq!(F_F133.0, [0, 0, 1u64 << 5]);
          assert_eq!(F_SUM_EDGE.0, [0, 0, 1u64 << 6]);
          assert!(FieldMask::EMPTY.is_empty());
          assert!(!F_F128.is_empty());
          assert_eq!((F_F0 | F_F64 | F_F128).count_ones(), 3);
      }

      #[test]
      fn high_slot_action_settles_derive_and_touches_deps() {
          let mut st = State::new();
          let ch = st.bump_128();
          assert_eq!(st.f128, 1);
          assert_eq!(st.sum_edge, 1);
          assert_eq!(ch.fields, F_F128 | F_SUM_EDGE);
          assert_eq!(ch.fields.count_ones(), 2);
          assert!(ch.touches(&D_SUM_EDGE));
          assert!(ch.touches(&Deps { fields: F_F128 }));
          assert!(ch.touches(&Deps { fields: F_SUM_EDGE }));
          assert!(!ch.touches(&Deps { fields: F_F0 }));
          assert!(!ch.touches(&Deps { fields: F_F63 }));
          assert!(!ch.touches(&Deps { fields: F_F64 }));
          assert!(!ch.touches(&Deps { fields: F_F127 }));
          assert!(!ch.touches(&Deps { fields: F_F133 }));
      }

      #[test]
      fn stored_field_above_128_round_trips() {
          let dir = std::env::temp_dir().join(format!("gpui_dsl_wide_{}", std::process::id()));
          std::env::set_var("GPUI_DSL_DATA_DIR", &dir);
          assert!(STORED.intersects(F_F0));
          assert!(STORED.intersects(F_F130));
          assert!(!STORED.intersects(F_F128));

          let mut a = State::new();
          a.bump_0();
          a.bump_128();
          let ch = a.set_130(42);
          assert!(ch.fields.intersects(STORED));
          assert!(a.__write_stored());

          let b = State::restored();
          assert_eq!(b.f0, 1);
          assert_eq!(b.f130, 42);
          assert_eq!(b.f128, 0, "non-stored slot above 128 resets");
          let _ = std::fs::remove_dir_all(&dir);
      }
    RUST
    out, status = Open3.capture2e({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "test", "--locked", "-p", "wide_state",
                                  "--manifest-path", File.join(out_dir, "Cargo.toml"))
    assert status.success?, out
    assert_match(/test result: ok\. 3 passed/, out)
  end
end
