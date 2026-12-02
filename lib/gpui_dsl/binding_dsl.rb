# frozen_string_literal: true

# The runtime half of a binding file. The compiler never runs bindings (it parses them, lib/gpui_dsl/bindings.rb), so
# these do nothing: running a binding matters only for its Ruby bodies, which the tests run as the reference its
# examples are checked against (test/test_bindings.rb).
begin
  require "sorbet-runtime"
rescue LoadError
  # Without sorbet-runtime, `sig` is a no-op so bindings still run.
  module T
    module Sig
      def sig(*, &_block) = nil
    end
  end
end

# The compiler reads the name; Ruby sees an Integer.
::I64 = Integer unless defined?(::I64)

module GpuiDsl
  module BindingDsl
    def crate(_name, _version = nil, path: nil) = nil
    def rust(_expression, effect: false, cx: false, background: false) = nil
    def rust_file(_path, as:) = nil
    def example(_method, *_args, expect:) = nil
  end
end
