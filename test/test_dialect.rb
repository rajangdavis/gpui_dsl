# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "r2r_dialect/gpui"

# gpui_dsl registered with the kernel (lib/r2r_dialect/gpui.rb): `r2r build` finds it by the `ui` root.
class TestDialect < Minitest::Test
  include GpuiTest

  def test_an_app_file_is_the_gpui_dialect
    d = R2rCore::Dialects.for_file(INBOX)
    assert_equal ["gpui", :ui, :ui], [d.name, d.root, d.domain]
  end

  def test_build_emit_only_writes_the_workspace
    Dir.mktmpdir do |dir|
      assert R2rCore::Dialects.for_file(INBOX).build.call(INBOX, out: dir, emit_only: true, release: false)
      assert File.file?(File.join(dir, "Cargo.toml"))
      assert File.file?(File.join(dir, "Cargo.lock"))
    end
  end

  def test_build_reports_a_compile_error_and_fails
    Dir.mktmpdir do |dir|
      bad = File.join(dir, "bad.rbst")
      File.write(bad, "ui \"bad\" do\n  view :Main do\n    nope\n  end\nend\n")
      _, err = capture_io { refute R2rCore::Dialects.for_file(bad).build.call(bad, out: dir, emit_only: true, release: false) }
      assert_match(/bad\.rbst:\d+:\d+: /, err)
    end
  end

  def test_expressions_compile_through_r2r_core_body
    assert_operator GpuiDsl::Expr, :<, R2rCore::Body
    assert_instance_of R2rCore::BodySurface, GpuiDsl::BODY_SURFACE
    assert_predicate GpuiDsl::BODY_SURFACE, :frozen?
    files = GpuiDsl::Emitter.new(compile_src(app_src("view :Main do\n  text \" hi \".strip.reverse\nend")), "t.rbst").files
    assert_includes files["views/main/src/lib.rs"], ".trim_matches("
    assert_includes files["views/main/src/lib.rs"], ".chars().rev().collect::<String>()"
  end
end
