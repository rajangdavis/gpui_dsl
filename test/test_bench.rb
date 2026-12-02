# frozen_string_literal: true

require "test_helper"

# `bench` blocks: the bench crate measures each on the bare state and in a headless gpui window. test_e2e runs it.
class TestBench < Minitest::Test
  include GpuiTest

  def files(src) = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files

  def test_the_inbox_benches_make_a_bench_crate
    f = GpuiDsl::Emitter.new(GpuiDsl.compile(INBOX), INBOX).files
    ws = f["Cargo.toml"]
    assert_includes ws, "    \"bench\",\n]\ndefault-members = [\n    \"state\","
    refute_includes ws.split("default-members")[1], "\"bench\"", "cargo build leaves the bench crate out"
    assert_includes f["bench/Cargo.toml"], "gpui = { workspace = true, features = [\"test-support\"] }"
    assert_includes f["bench/Cargo.toml"], "inbox_view_thread_row = { workspace = true, features = [\"bench\"] }"
    assert_includes f["views/thread_row/Cargo.toml"], "bench = [\"inbox_store/bench\"]"
    assert_includes f["views/thread_row/src/lib.rs"], "#[cfg(feature = \"bench\")]\n        RENDERS.fetch_add(1"
    assert_includes f["store/src/lib.rs"], "pub static RENDERS: std::sync::atomic::AtomicU64"
    main = f["bench/src/main.rs"]
    assert_includes main, "let c = st.mark_read(3000i64);"
    assert_includes main, "s.mark_read(3000i64, cx)"
    assert_includes main, "vcx.simulate_mouse_move(point(px(380.0), px(200.0)), None, Modifiers::default());"
    assert_includes main, "let n = times(20);"
    assert_includes main, "inbox_view_sidebar::Sidebar::new(root, cx)"
    assert_includes main, "inbox_store::text_input::bind_keys(cx);", "the bench sets the app up as main.rs does"
  end

  def test_an_app_without_benches_has_no_bench_crate
    f = files(app_src("view :Main do\n  text \"x\"\nend"))
    refute f.key?("bench/Cargo.toml")
    refute_includes f["Cargo.toml"], "default-members"
    refute_includes f["store/src/lib.rs"], "RENDERS"
    refute_includes f["views/main/src/lib.rs"], "RENDERS"
  end

  def bench(body, opts = "") = app_src("view :Main do\n  text \"x\"\nend\nbench :b#{opts} do\n#{body}\nend")

  def test_bench_refusals
    assert_refused(bench("  bmp"), "unknown action `bmp`; did you mean `bump`?")
    assert_refused(bench("  hover 1"), "`hover x, y` takes the point in the window")
    assert_refused(bench(""), "a bench runs at least one action or `hover`")
    assert_refused(bench("  bump", ", times: 0"), "times: takes a whole number above 0")
    assert_refused(bench("  bump", ", runs: 3"), "`bench` takes no `runs:`")
    assert_refused(bench("  @count = 1"), "steps are actions and `hover x, y`")
    two = app_src("view :Main do\n  text \"x\"\nend\nbench :b do\n  bump\nend\nbench :b do\n  bump\nend")
    assert_refused(two, "bench `b` is declared twice")
    arg = app_src("action :set, n: :i64 do\n  @count = n\nend\nview :Main do\n  text \"x\"\nend\nbench :b do\n  set @count\nend")
    assert_refused(arg, "a bench's arguments are literals")
  end
end
