# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "gpui_dsl"

module GpuiTest
  ROOT = File.expand_path("..", __dir__)
  INBOX = File.join(ROOT, "examples/inbox.rbst")

  # A minimal app around `body`, for refusal tests.
  def app_src(body, window: "window :Main")
    <<~RUBY
      ui "t" do
        record :Item, key: :id do
          field :id, :i64
          field :name, :string
          field :done, :bool
        end
        state do
          field :count, :i64
          list :items, of: :Item
        end
        action :bump do
          @count = @count + 1
        end
        #{body}
        #{window}
      end
    RUBY
  end

  def compile_src(src) = GpuiDsl.compile("t.rbst", text: src)

  def assert_refused(src, fragment)
    err = assert_raises(GpuiDsl::CompileError) { compile_src(src) }
    assert_includes err.message, fragment
    err
  end
end
