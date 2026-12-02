# frozen_string_literal: true

require "test_helper"

# The compile-time claim, checked at the generator: an edit rewrites only the crates it concerns, and no view
# crate depends on another, so cargo has nothing else to rebuild. test_e2e checks the same against cargo itself.
class TestGranularity < Minitest::Test
  include GpuiTest

  def emit(src, dir) = GpuiDsl::Emitter.new(GpuiDsl.compile("inbox.rbst", text: src), "inbox.rbst").write(dir)

  def test_an_edit_rewrites_only_what_it_touches
    src = File.read(INBOX)
    Dir.mktmpdir do |dir|
      refute_empty emit(src, dir)
      assert_empty emit(src, dir), "re-emitting the same source writes nothing"

      label = src.sub('"Mark read"', '"Read"')
      assert_equal ["views/thread_row/src/lib.rs"], emit(label, dir)

      layout = label.sub("p: 2 do", "p: 3 do")
      assert_equal ["views/sidebar/src/lib.rs"], emit(layout, dir)

      body = layout.sub("@threads[id].unread = false", "@threads[id].unread = !true")
      assert_equal ["state/src/lib.rs"], emit(body, dir), "an action body is state-crate only"
    end
  end

  def test_non_ascii_text_is_not_rewritten
    src = app_src("view :Main do\n  text \"Import…  ×\"\nend")
    write = ->(dir) { GpuiDsl::Emitter.new(compile_src(src), "t.rbst").write(dir) }
    Dir.mktmpdir do |dir|
      refute_empty write.(dir)
      assert_empty write.(dir), "unchanged bytes are left alone, non-ASCII text included"
    end
  end

  def test_a_deleted_view_s_crate_is_removed

    two = app_src("view :Main do\n  column do\n    extra\n  end\nend\nview :Extra do\n  text \"x\"\nend")
    one = app_src("view :Main do\n  column do\n    text \"y\"\n  end\nend")
    write = ->(src, dir) { GpuiDsl::Emitter.new(compile_src(src), "t.rbst").write(dir) }
    Dir.mktmpdir do |dir|
      write.(two, dir)
      FileUtils.mkdir_p(File.join(dir, "views/mine"))
      File.write(File.join(dir, "views/mine/Cargo.toml"), "[package]\nname = \"mine\"\n")
      assert_includes write.(one, dir), "views/extra (removed)"
      refute File.exist?(File.join(dir, "views/extra")), "the deleted view's crate is gone"
      assert File.exist?(File.join(dir, "views/mine/Cargo.toml")), "a crate gpui_dsl did not generate is left alone"
      assert File.exist?(File.join(dir, "views/main/Cargo.toml"))
    end
  end

  def test_view_crates_depend_only_on_the_store

    files = GpuiDsl::Emitter.new(GpuiDsl.compile(INBOX), INBOX).files
    views = files.keys.grep(%r{\Aviews/[^/]+/Cargo\.toml\z})
    assert_equal 3, views.size
    views.each do |toml|
      deps = files[toml].split("[dependencies]\n", 2)[1].split("\n[features]", 2)[0].lines.map { |l| l.split(".").first }
      assert_equal %w[gpui inbox_store], deps, "#{toml} depends on another view"
    end
  end

  def test_absolute_root_view_is_not_wrapped_in_cached_box
    src = app_src(<<~RUBY)
      view :Backdrop do
        div :absolute, :size_full, left: 0, top: 0 do
          text "bg"
        end
      end
      view :Main do
        div :relative, :size_full do
          backdrop
          text "fg"
        end
      end
    RUBY
    files = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files
    backdrop_rs = files.fetch("views/backdrop/src/lib.rs")
    refute_includes backdrop_rs, ".cached(root_style())", "an :absolute view must not be wrapped in a normal-flow cached box"
  end
end
