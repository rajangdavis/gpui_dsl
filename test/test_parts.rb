# frozen_string_literal: true

require "test_helper"

# An app split across files: `require_relative "part"` inside `ui` splices in that file's DSL calls.
class TestParts < Minitest::Test
  include GpuiTest

  def write(dir, files)
    files.each do |name, text|
      path = File.join(dir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
    File.join(dir, "main.rbst")
  end

  MAIN = <<~RUBY
    ui "parts" do
      state do
        field :count, :i64
      end
      require_relative "parts/actions"
      require_relative "parts/views/*"
      window :Main
    end
  RUBY

  def test_parts_are_spliced_into_the_app
    Dir.mktmpdir do |dir|
      main = write(dir, "main.rbst" => MAIN,
                        "parts/actions.rbst" => "fragment dsl: :ui do\n  action :bump do\n    @count = @count + 1\n  end\nend\n",
                        "parts/views/a_main.rbst" => "fragment dsl: :ui do\n  view :Main do\n    column do\n      badge\n    end\n  end\nend\n",
                        "parts/views/b_badge.rbst" => "fragment dsl: :ui do\n  view :Badge do\n    button \"+\", on_click: :bump\n  end\nend\n")
      p = GpuiDsl.compile(main)
      assert_equal %w[bump], p.app.actions.keys
      assert_equal %w[Main Badge], p.app.views.keys, "a glob takes its files in name order"
    end
  end

  def test_state_crate_carries_the_core_modules
    f = GpuiDsl::Emitter.new(GpuiDsl.compile(INBOX), INBOX).files
    %w[mod focus announce actions settings].each { |m| assert f.key?("state/src/state_core/#{m}.rs"), "state_core/#{m}.rs" }
    assert_includes f["state/src/lib.rs"], "pub mod state_core;"
    %w[focus announce actions settings].each { |m| assert_includes f["state/src/state_core/mod.rs"], "pub mod #{m};" }
  end

  def test_actions_table_is_derived_from_actions_and_keys
    lib = GpuiDsl::Emitter.new(GpuiDsl.compile(INBOX), INBOX).files["state/src/lib.rs"]
    assert_includes lib, "pub const ACTIONS: &[state_core::actions::ActionEntry] = &["
    assert_includes lib, 'ActionEntry { name: "mark_read", label: "Mark read", keystroke: None, params: &["id"] },'
    assert_includes lib, 'ActionEntry { name: "mark_all_read", label: "Mark all read", keystroke: Some("secondary-shift-r"), params: &[] },'
    assert_includes lib, 'ActionEntry { name: "toggle_unread_only", label: "Toggle unread only", keystroke: Some("secondary-u"), params: &[] },'
    assert_includes lib, 'ActionEntry { name: "add_thread", label: "Add thread", keystroke: None, params: &["title"] },'
  end

  def test_an_error_names_the_file_it_is_in

    Dir.mktmpdir do |dir|
      main = write(dir, "main.rbst" => MAIN,
                        "parts/actions.rbst" => "fragment dsl: :ui do\n  action :bump do\n    @cont = 1\n  end\nend\n",
                        "parts/views/a.rbst" => VIEW_A)
      err = assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(main) }
      assert_match(%r{parts/actions\.rbst:3:5: unknown state `@cont`}, err.message)
    end
  end

  VIEW_A = "fragment dsl: :ui do\n  view :Main do\n    text \"x\"\n  end\nend\n"

  def test_part_refusals
    Dir.mktmpdir do |dir|
      missing = write(dir, "main.rbst" => MAIN.sub("parts/actions", "parts/nope"),
                           "parts/views/a.rbst" => VIEW_A)
      assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(missing) }.then do |e|
        assert_includes e.message, "no part `parts/nope`"
      end
    end
    Dir.mktmpdir do |dir|
      twice = write(dir, "main.rbst" => MAIN.sub("require_relative \"parts/actions\"", "require_relative \"parts/actions\"\n  require_relative \"parts/actions\""),
                         "parts/actions.rbst" => "fragment dsl: :ui do\n  action :bump do\n  end\nend\n",
                         "parts/views/a.rbst" => VIEW_A)
      e = assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(twice) }
      assert_includes e.message, "is already part of the app"
    end
    Dir.mktmpdir do |dir|
      nested = write(dir, "main.rbst" => MAIN,
                          "parts/actions.rbst" => "fragment dsl: :ui do\n  ui \"x\" do\n  end\nend\n",
                          "parts/views/a.rbst" => VIEW_A)
      e = assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(nested) }
      assert_includes e.message, "a fragment holds what a `ui` body holds, without `ui`"
    end
    Dir.mktmpdir do |dir|
      flat = write(dir, "main.rbst" => MAIN,
                        "parts/actions.rbst" => "action :bump do\nend\n",
                        "parts/views/a.rbst" => VIEW_A)
      e = assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(flat) }
      assert_includes e.message, "a part of an app is one block: `fragment dsl: :ui do ... end`"
    end
    Dir.mktmpdir do |dir|
      other = write(dir, "main.rbst" => MAIN,
                         "parts/actions.rbst" => "fragment dsl: :mcp do\nend\n",
                         "parts/views/a.rbst" => VIEW_A)
      e = assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(other) }
      assert_includes e.message, "a part of an app says `fragment dsl: :ui do`"
    end
  end

  def test_command_actions_derive_palette_matching_and_dispatch
    src = app_src(<<~RUBY)
      action :copy_path, command: "Copy file path" do
        @count = @count + 1
      end
      action :run_it, name: :string do
        run_command name
      end
      key "secondary-b", :bump
      view :Main do
        text commands_matching("copy")
      end
    RUBY
    state = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files["state/src/lib.rs"]
    assert_includes state, 'pub fn __commands_matching(query: &str) -> String {'
    assert_includes state, '("copy_path", "Copy file path", "")'
    assert_includes state, 'fn __run_command(&mut self, name: &str, __ch: &mut Changes) {'
    assert_includes state, '"copy_path" => {'
    assert_refused(app_src("action :bad, n: :i64, command: true do\n  @count = n\nend\nview :Main do\n  text \"x\"\nend"),
                   "`command:` applies only to a no-argument action")
  end
end
