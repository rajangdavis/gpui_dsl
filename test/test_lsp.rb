# frozen_string_literal: true

require "test_helper"
require "json"
require "stringio"
require "fileutils"
require "gpui_dsl/lsp/server"

# `gpui_dsl lsp`, driven with framed messages in a StringIO: the first error of an app, in the file it is in.
class TestLsp < Minitest::Test
  MAIN = <<~RUBY
    ui "parts" do
      state do
        field :count, :i64
      end
      require_relative "parts/actions"
      require_relative "parts/view"
      window :Main
    end
  RUBY
  ACTIONS = "fragment dsl: :ui do\n  action :bump do\n    @count = 1\n  end\nend\n"
  TYPO = ACTIONS.sub("@count", "@cont")
  VIEW = "fragment dsl: :ui do\n  view :Main do\n    text \"x\"\n  end\nend\n"

  def setup
    @dir = Dir.mktmpdir
    { "main.rbst" => MAIN, "parts/actions.rbst" => ACTIONS, "parts/view.rbst" => VIEW }.each do |name, text|
      FileUtils.mkdir_p(File.dirname(File.join(@dir, name)))
      File.write(File.join(@dir, name), text)
    end
  end

  def teardown = FileUtils.remove_entry(@dir)

  def uri(name) = "file://#{File.join(@dir, name)}"

  def frame(hash)
    body = JSON.generate(hash)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def did_open(name, text) = frame(jsonrpc: "2.0", method: "textDocument/didOpen", params: { textDocument: { uri: uri(name), text: text } })

  def did_change(name, text)
    frame(jsonrpc: "2.0", method: "textDocument/didChange", params: { textDocument: { uri: uri(name) }, contentChanges: [{ text: text }] })
  end

  # The messages the server wrote for these frames.
  def converse(*frames)
    out = StringIO.new
    GpuiDsl::Lsp::Server.new(StringIO.new(frames.join), out).run
    out.string.split(/Content-Length: \d+\r\n\r\n/).drop(1).map { |body| JSON.parse(body) }
  end

  # uri => the diagnostics last published for it.
  def published(messages)
    messages.select { |m| m["method"] == "textDocument/publishDiagnostics" }.to_h { |m| [m["params"]["uri"], m["params"]["diagnostics"]] }
  end

  def test_a_clean_app_has_no_problems
    assert_equal({ uri("main.rbst") => [] }, published(converse(did_open("main.rbst", MAIN))))
  end

  def test_an_error_typed_into_a_part_shows_in_the_part_and_goes_when_fixed
    typed = published(converse(did_open("parts/actions.rbst", TYPO)))[uri("parts/actions.rbst")]
    assert_equal 1, typed.size
    assert_match(/unknown state `@cont`/, typed[0]["message"])
    assert_equal({ "start" => { "line" => 2, "character" => 4 }, "end" => { "line" => 2, "character" => 13 } }, typed[0]["range"])
    assert_equal 1, typed[0]["severity"]

    fixed = published(converse(did_open("parts/actions.rbst", TYPO), did_change("parts/actions.rbst", ACTIONS)))
    assert_equal [], fixed[uri("parts/actions.rbst")]
  end

  def test_an_error_in_a_part_that_is_not_open_is_told_for_the_part
    File.write(File.join(@dir, "parts/actions.rbst"), TYPO)
    told = published(converse(did_open("main.rbst", MAIN)))
    assert_equal [], told[uri("main.rbst")]
    assert_match(/unknown state `@cont`/, told[uri("parts/actions.rbst")][0]["message"])
  end

  def test_a_syntax_error_is_a_problem
    told = published(converse(did_open("parts/view.rbst", VIEW.sub("text \"x\"", "text \"x"))))
    assert_match(/syntax error/, told[uri("parts/view.rbst")][0]["message"])
  end

  def test_other_requests_are_answered_with_nothing
    asked = frame(jsonrpc: "2.0", id: 4, method: "textDocument/definition", params: { textDocument: { uri: uri("main.rbst") }, position: { line: 0, character: 0 } })
    answer = converse(did_open("main.rbst", MAIN), asked).find { |m| m["id"] == 4 }
    assert_nil answer["result"]
  end

  def ask(id, method, name, line, character)
    frame(jsonrpc: "2.0", id: id, method: "textDocument/#{method}", params: { textDocument: { uri: uri(name) }, position: { line: line, character: character } })
  end

  def test_hover_says_what_a_name_of_the_app_is
    answers = converse(did_open("parts/actions.rbst", ACTIONS), ask(4, "hover", "parts/actions.rbst", 2, 6), ask(5, "hover", "parts/actions.rbst", 1, 12),
                       ask(6, "hover", "parts/actions.rbst", 0, 2))
    assert_equal "field count: i64", answers.find { |m| m["id"] == 4 }["result"]["contents"]["value"]
    assert_equal "action bump()", answers.find { |m| m["id"] == 5 }["result"]["contents"]["value"]
    assert_equal GpuiDsl::Docs.of("fragment"), answers.find { |m| m["id"] == 6 }["result"]["contents"]["value"]
  end

  # `action` at the start of a line says what an action is; `:bump`, a name of the app, still says what `bump` is, and
  # `dsl:`, a key, says nothing.
  def test_hover_says_what_a_word_of_the_dsl_is
    answers = converse(did_open("parts/actions.rbst", ACTIONS), ask(4, "hover", "parts/actions.rbst", 1, 4), ask(5, "hover", "parts/actions.rbst", 0, 10))
    assert_equal "action :name, param: :type do ... end", answers.find { |m| m["id"] == 4 }["result"]["contents"]["value"].lines.first.chomp
    assert_nil answers.find { |m| m["id"] == 5 }["result"]
  end

  def test_every_word_the_reader_and_the_view_compiler_know_is_documented
    words = %w[ui fragment require_relative partial field list derive prop computed emits role on] + GpuiDsl::Reader::TOP +
            GpuiDsl::Reader::TOKENS.keys + GpuiDsl::Reader::HANDLERS.map { |h| "on_#{h}" } + GpuiDsl::ViewCompiler::ELEMENTS
    assert_empty words.uniq - GpuiDsl::Docs::CALLS.keys
  end

  # `bump` in the main file's part is declared in parts/actions.rbst, `@count` in main.rbst.
  def test_definition_says_where_a_name_is_declared
    answers = converse(did_open("parts/actions.rbst", ACTIONS), ask(4, "definition", "parts/actions.rbst", 2, 6),
                       ask(5, "definition", "parts/actions.rbst", 1, 12), ask(6, "definition", "parts/actions.rbst", 0, 2))
    at = ->(line, character) { { "line" => line, "character" => character } }
    assert_equal({ "uri" => uri("main.rbst"), "range" => { "start" => at.(2, 4), "end" => at.(2, 4) } }, answers.find { |m| m["id"] == 4 }["result"])
    assert_equal({ "uri" => uri("parts/actions.rbst"), "range" => { "start" => at.(1, 2), "end" => at.(1, 2) } }, answers.find { |m| m["id"] == 5 }["result"])
    assert_nil answers.find { |m| m["id"] == 6 }["result"]
  end

  # `require_relative "parts/view"` in main.rbst: the string leads to the top of parts/view.rbst.
  def test_definition_of_a_file_name_is_the_file
    answer = converse(did_open("main.rbst", MAIN), ask(4, "definition", "main.rbst", 5, 22), ask(5, "definition", "main.rbst", 0, 6))
    top = { "line" => 0, "character" => 0 }
    assert_equal({ "uri" => uri("parts/view.rbst"), "range" => { "start" => top, "end" => top } }, answer.find { |m| m["id"] == 4 }["result"])
    assert_nil answer.find { |m| m["id"] == 5 }["result"]
  end

  # `Words.size` in an action is declared in bindings/words.rb, at its `def self.size`.
  def test_definition_of_a_binding_function_is_its_def
    FileUtils.mkdir_p(File.join(@dir, "bindings"))
    File.write(File.join(@dir, "bindings/words.rb"), "# typed: true\nmodule Words\n  extend T::Sig\n  extend GpuiDsl::BindingDsl\n\n" \
                                                     "  rust \"text.len() as i64\"\n  sig { params(text: String).returns(I64) }\n  def self.size(text) = text.size\nend\n")
    File.write(File.join(@dir, "main.rbst"), MAIN.sub("  state do", "  use_bindings :words\n  state do"))
    answer = converse(did_open("parts/actions.rbst", ACTIONS.sub("@count = 1", "@count = Words.size(\"ab\")")), ask(4, "definition", "parts/actions.rbst", 2, 20))
    at = { "line" => 7, "character" => 2 }
    assert_equal({ "uri" => uri("bindings/words.rb"), "range" => { "start" => at, "end" => at } }, answer.find { |m| m["id"] == 4 }["result"])
  end

  # Asked for a file's symbols, the server answers with what the whole app declares, each in the namespace of its file,
  # in the order of the tree.
  def test_symbols_are_what_the_app_declares_by_namespace
    asked = frame(jsonrpc: "2.0", id: 4, method: "textDocument/documentSymbol", params: { textDocument: { uri: uri("parts/actions.rbst") } })
    found = converse(did_open("parts/actions.rbst", ACTIONS), asked).find { |m| m["id"] == 4 }["result"]
    assert_equal [["parts", ""], ["parts", "parts"], ["actions", "parts/parts"], ["action bump", "parts/parts/actions"], ["view", "parts/parts"],
                  ["view Main", "parts/parts/view"], ["field count", "parts"]], found.map { |s| [s["name"], s["containerName"]] }
    at = { "line" => 1, "character" => 2 }
    assert_equal({ "uri" => uri("parts/actions.rbst"), "range" => { "start" => at, "end" => at } }, found.find { |s| s["name"] == "action bump" }["location"])
  end

  # A file of keys is not an empty namespace: each `key` is in it, named with its keystroke and its action.
  def test_symbols_show_the_keys
    keys = "fragment dsl: :ui do\n  key \"secondary-b\", :bump\nend\n"
    File.write(File.join(@dir, "parts/keys.rbst"), keys)
    File.write(File.join(@dir, "main.rbst"), MAIN.sub("  window", "  require_relative \"parts/keys\"\n  window"))
    asked = frame(jsonrpc: "2.0", id: 4, method: "textDocument/documentSymbol", params: { textDocument: { uri: uri("parts/keys.rbst") } })
    found = converse(did_open("parts/keys.rbst", keys), asked).find { |m| m["id"] == 4 }["result"]
    assert_includes found.map { |s| [s["name"], s["containerName"], s["kind"]] }, ["key secondary-b bump", "parts/parts/keys", 20]
  end

  # An app that a composition file beside it names as a part is shown in the composition: the composition on top,
  # the app as the namespace of its part, and another part as one row at its `part` line.
  def test_symbols_of_a_part_of_a_composition_are_the_compositions
    File.write(File.join(@dir, "compose.rbst"), "compose :demo do\n  part :main, dsl: :ui, crate: :gpui\n  part :language, external: true, command: \"r2r lsp\"\n" \
                                                "  output :binary do\n    entry :main\n  end\nend\n")
    asked = frame(jsonrpc: "2.0", id: 4, method: "textDocument/documentSymbol", params: { textDocument: { uri: uri("parts/actions.rbst") } })
    found = converse(did_open("parts/actions.rbst", ACTIONS), asked).find { |m| m["id"] == 4 }["result"]
    assert_equal [["demo", "", 3], ["main", "demo", 3], ["parts", "demo/main", 3], ["actions", "demo/main/parts", 3],
                  ["action bump", "demo/main/parts/actions", 12], ["view", "demo/main/parts", 3], ["view Main", "demo/main/parts/view", 5],
                  ["field count", "demo/main", 8], ["language", "demo", 2]], found.map { |s| [s["name"], s["containerName"], s["kind"]] }
    at = { "line" => 2, "character" => 0 }
    assert_equal({ "uri" => uri("compose.rbst"), "range" => { "start" => at, "end" => at } }, found.last["location"])
  end

  def test_completion_offers_the_names_that_begin_with_what_is_typed_from_the_last_clean_reading
    typing = ACTIONS.sub("@count = 1", "@co")
    answer = converse(did_open("parts/actions.rbst", ACTIONS), did_change("parts/actions.rbst", typing), ask(4, "completion", "parts/actions.rbst", 2, 7))
    assert_equal [{ "label" => "@count", "detail" => "field count: i64" }], answer.find { |m| m["id"] == 4 }["result"]
  end
end
