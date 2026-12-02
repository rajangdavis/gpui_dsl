# frozen_string_literal: true

require "prism"
require "set"
begin
  require "laws"
rescue LoadError
  # r2r-laws is not installed: use the sibling checkout, as the Gemfile's path entry does.
  $LOAD_PATH.unshift(File.expand_path("../../r2r-laws/lib", __dir__))
  require "laws"
end
# The client of an app's language servers is r2r-core's crate (R2rCore::Lsp::Client), and the composition file says
# what an app is connected to (R2rCore::Compose.links_of). The sibling r2r-core checkout wins over an
# installed gem, as in r2r_dialect/gpui.rb.
r2r_core_sibling = File.expand_path("../../r2r-core/lib", __dir__)
$LOAD_PATH.unshift(r2r_core_sibling) if File.directory?(r2r_core_sibling) && !$LOAD_PATH.include?(r2r_core_sibling)
require "r2r_core"
require_relative "gpui_dsl/version"

module GpuiDsl
  # Every error is "FILE:LINE:COL: message" (col is 1-based).
  class CompileError < StandardError; end

  # The file each parsed source came from (an app can span several files: `require_relative` in `ui`), so an
  # error names the file its node is in.
  SOURCES = {}.compare_by_identity

  def self.register(result, path) = SOURCES[result.source] = path

  module Diag
    def nodename(node) = node.class.name.split("::").last

    def bad(node, msg, word: nil, from: nil)
      if word && from
        near = DidYouMean::SpellChecker.new(dictionary: from.map(&:to_s)).correct(word.to_s)
        msg = "#{msg}; did you mean #{near.first(2).map { |n| "`#{n}`" }.join(' or ')}?" unless near.empty?
      end
      loc = node.location
      path = SOURCES[loc.send(:source)] || @path
      raise CompileError, "#{path}:#{loc.start_line}:#{loc.start_column + 1}: #{msg}"
    end
  end

  module Notify
    def self.add(*) = nil
  end

  module TypeNames
    def self.display(sym) = sym.to_s
  end

  module JsonLiteral; end

  SNAKE = /\A[a-z][a-z0-9_]*\z/
  RUST_KW = %w[as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod
               move mut pub ref return self Self static struct super trait true type unsafe use where while abstract
               become box do final macro override priv try typeof unsized virtual yield].freeze
  SIG = {}.freeze

  RUST_ESC = { "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\x00" => "\\0" }.freeze

  def self.esc(str) = str.gsub(/[\\"\n\r\t\x00]/, RUST_ESC)
  def self.rstr(str) = "\"#{esc(str)}\""
  def self.rchar(chr) = "'#{chr}'"

  # "ThreadRow" -> "thread_row"
  def self.snake(name) = name.to_s.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase

  def self.indent(text, by) = text.gsub(/^(?=.)/, " " * by)

  # Read and analyse a .rbst file: raises CompileError, returns the analysed Program.
  # `connect`: the connections a composition hands this app (R2rCore::Compose). Alone, an app has those of the
  # composition file beside it (Reader#initialize): a call of a connected part's module (`Daemon.text(...)`) compiles,
  # and when it runs it fails, since the part's client is in the composed binary only.
  def self.compile(path, text: nil, connect: nil)
    app = Reader.new(path, text: text, connect: connect).read
    Analyzer.new(app, path).run
  end
end

require_relative "gpui_dsl/ir"
require_relative "gpui_dsl/bindings"
require_relative "gpui_dsl/reader"
require_relative "gpui_dsl/expr_gpui"
require_relative "gpui_dsl/expr"
require_relative "gpui_dsl/view_compiler"
require_relative "gpui_dsl/component_compiler"
require_relative "gpui_dsl/analyzer"
require_relative "gpui_dsl/dev_reflection"
require_relative "gpui_dsl/emit"
require_relative "gpui_dsl/lockfile"
require_relative "gpui_dsl/dev_lower"
require_relative "gpui_dsl/dev_lower_components"
