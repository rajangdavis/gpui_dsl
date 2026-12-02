# frozen_string_literal: true

require "test_helper"
require "open3"

# `connected :name`, for a language server the composition file connects the app to: a module with the effect `opened`, r2r-core's
# client as a crate of the workspace (lsp_client/), and a method of the state that puts what the server found in the
# file in front into the list.
class TestLanguageServer < Minitest::Test
  include GpuiTest

  BODY = <<~RUBY
    record :Problem, key: :id do
      field :id, :i64
      field :path, :string
      field :line, :i64
      field :message, :string
    end
    state do
      list :problems, of: :Problem
    end
    connected :language
    action :tell do
      Language.opened("/a.rbst", "app")
    end
    view :Main do
      text "x"
    end
  RUBY

  # The composition file beside the app, which names the server and connects the app to it.
  COMPOSE = <<~RUBY
    compose :t do
      part :language, external: true, command: "r2r lsp"
      part :t, dsl: :ui, crate: :gpui
      output :binary do
        connect :t, to: :language, over: :lsp
      end
    end
  RUBY

  def files(body = BODY, compose: COMPOSE)

    Dir.mktmpdir do |dir|
      main = File.join(dir, "t.rbst")
      File.write(main, app_src(body))
      File.write(File.join(dir, "compose.rbst"), compose)
      GpuiDsl::Emitter.new(GpuiDsl.compile(main), main).files
    end
  end

  def refused(body, fragment, **opts)
    err = assert_raises(GpuiDsl::CompileError) { files(body, **opts) }
    assert_includes err.message, fragment
  end

  def test_a_server_is_a_module_of_the_app_and_a_client_in_the_store
    out = files
    state = out["state/src/lib.rs"]
    store = out["store/src/lib.rs"]
    assert_includes state, "self.__effects.push(Effect::LanguageOpened(", "telling the server is an effect, queued"
    assert_includes state, "pub fn __language_published(&mut self, path: String, items: Vec<LspDiagnostic>) -> Changes {"
    assert_includes state, "let mut __all: Vec<Problem> = Vec::new();", "the list holds the file in front only"
    assert_includes state, "__all.push(Problem { id: 0, path: path.clone(), line: d.line, message: d.message.clone() });"
    assert_includes state, "pub use r2r_lsp_client::Diagnostic as LspDiagnostic;"
    assert_includes store, "pub use r2r_lsp_client as lsp;"
    assert_includes store, "pub fn language_opened(path: &str, text: &str) {\n    lsp::opened(0, &[\"r2r\", \"lsp\"], path, text, false);\n}"
    assert_includes store, "                0 => self.state.__language_published(p.path, p.items),"
    assert_includes store, "s.__published(lsp::take(), cx)", "the store takes what the server published"
    assert_includes out["lsp_client/src/lib.rs"], "pub fn opened(server: usize, command: &[&str], path: &str, text: &str, tokens: bool) {"
    assert_includes out["lsp_client/Cargo.toml"], "name = \"r2r-lsp-client\""
    assert_includes out["Cargo.toml"], "    \"lsp_client\","
    assert_includes out["Cargo.toml"], "r2r-lsp-client = { path = \"lsp_client\" }"
    assert_includes out["state/Cargo.toml"], "r2r-lsp-client.workspace = true"
    assert_includes out["store/Cargo.toml"], "r2r-lsp-client.workspace = true"
    refute_includes out["store/Cargo.toml"], "serde_json", "the client brings its own"
  end

  def test_a_server_can_be_started_and_stopped
    out = files(BODY.sub("  Language.opened(", "  Language.start\n  Language.stop\n  Language.opened("))
    assert_includes out["store/src/lib.rs"], "lsp::wake(0, &[\"r2r\", \"lsp\"])"
    assert_includes out["store/src/lib.rs"], "lsp::stop(0)"
    assert_includes out["lsp_client/src/lib.rs"], "pub fn wake(server: usize, command: &[&str]) {"
    assert_includes out["lsp_client/src/lib.rs"], "pub fn stop(server: usize) {"
  end

  def test_saved_closed_and_configure_emit_lsp_effects_and_work_in_laws
    extra = <<~'RUBY'
      action :lifecycle do
        Language.saved("/a.rbst")
        Language.closed("/a.rbst")
        Language.focus("/Makefile")
        Language.configure("{\"check\":true}")
      end
      law :lifecycle_effects do
        lifecycle
        sent?(Language.saved("/a.rbst")) &&
          sent?(Language.closed("/a.rbst")) &&
          sent?(Language.focus("/Makefile")) &&
          sent?(Language.configure("{\"check\":true}"))
      end
    RUBY
    out = files(BODY.sub("view :Main do", "#{extra}view :Main do"))
    state = out["state/src/lib.rs"]
    store = out["store/src/lib.rs"]
    client = out["lsp_client/src/lib.rs"]

    assert_includes state, "self.__effects.push(Effect::LanguageSaved("
    assert_includes state, "self.__effects.push(Effect::LanguageClosed("
    assert_includes state, "self.__effects.push(Effect::LanguageFocus("
    assert_includes state, "self.__effects.push(Effect::LanguageConfigure("
    assert_includes state, "st.__effects.contains(&Effect::LanguageSaved("
    assert_includes state, "st.__effects.contains(&Effect::LanguageClosed("
    assert_includes state, "st.__effects.contains(&Effect::LanguageFocus("
    assert_includes state, "st.__effects.contains(&Effect::LanguageConfigure("
    assert_includes store, "pub fn language_saved(path: &str) {\n    lsp::saved(0, &[\"r2r\", \"lsp\"], path);\n}"
    assert_includes store, "pub fn language_closed(path: &str) {\n    lsp::closed(0, path);\n}"
    assert_includes store, "pub fn language_focus(path: &str) {\n    lsp::focus(0, path);\n}"
    assert_includes store, "pub fn language_configure(settings: &str) {\n    lsp::configure(0, &[\"r2r\", \"lsp\"], settings);\n}"
    assert_includes client, "pub fn saved(server: usize, command: &[&str], path: &str) {"
    assert_includes client, "pub fn closed(server: usize, path: &str) {"
    assert_includes client, "pub fn focus(server: usize, path: &str) {"
    assert_includes client, "pub fn configure(server: usize, command: &[&str], settings_json: &str) {"
  end

  def test_lsp_client_rust_unit_tests
    Dir.mktmpdir do |dir|
      main = File.join(dir, "t.rbst")
      File.write(main, app_src(BODY))
      File.write(File.join(dir, "compose.rbst"), COMPOSE)
      out_dir = File.join(dir, "out")
      emitter = GpuiDsl::Emitter.new(GpuiDsl.compile(main), main)
      emitter.write(out_dir)
      emitter.pin(out_dir)
      out, status = Open3.capture2e({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "test", "--locked", "-p", "r2r-lsp-client",
                                    "--manifest-path", File.join(out_dir, "Cargo.toml"))
      assert status.success?, out
      assert_match(/test result: ok\. 15 passed; 0 failed/, out)
    end
  end

  def test_a_record_may_leave_the_path_out
    state = files(BODY.sub("  field :path, :string\n", ""))["state/src/lib.rs"]
    assert_includes state, 'if d.severity == "hint"'
    assert_includes state, "__all.push(Problem { id: 0, line: d.line, message: d.message.clone() });"
  end

  HOVER = BODY.sub("list :problems, of: :Problem\n", "list :problems, of: :Problem\n  list :hint, of: :Line\n")
              .sub("record :Problem", "record :Line, key: :id do\n  field :id, :i64\n  field :text, :string\nend\nrecord :Problem")
              .sub("Language.opened(\"/a.rbst\", \"app\")", "Language.hover(\"/a.rbst\", 1, 2)")

  def test_hover_asks_the_server_and_its_answer_fills_a_list_of_lines
    out = files(HOVER)
    state = out["state/src/lib.rs"]
    store = out["store/src/lib.rs"]
    assert_includes state, "self.__effects.push(Effect::LanguageHover("
    assert_includes state, "pub fn __language_hovered(&mut self, lines: Vec<String>) -> Changes {"
    assert_includes state, "map(|(i, text)| Line { id: i as i64 + 1, text }).collect();"
    assert_includes store, "pub fn language_hover(path: &str, line: i64, col: i64) {\n    lsp::hover(0, &[\"r2r\", \"lsp\"], path, line, col);\n}"
    assert_includes store, "        for h in lsp::take_hovers() {"
    assert_includes store, "                0 => self.state.__language_hovered(h.lines),"
  end

  def test_a_server_without_hover_has_no_hover
    out = files
    refute_includes out["store/src/lib.rs"], "take_hovers"
    refute_includes out["state/src/lib.rs"], "_hovered"
    refused(BODY.sub("Language.opened(\"/a.rbst\", \"app\")", "Language.hover(\"/a.rbst\", 1, 2)"), "Language has no method `hover`")
  end

  TOKENS = BODY.sub("list :problems, of: :Problem\n", "list :problems, of: :Problem\n  list :paint, of: :Paint\n")
               .sub("record :Problem", "record :Paint, key: :id do\n  field :id, :i64\n  field :tokens, :string\nend\nrecord :Problem")
               .sub("text \"x\"", "text \"x\", tokens: (@paint.key?(1) ? @paint[1].tokens : \"\"), token_colors: { comment: 0x1f9e45, string: 0xb8ff5c }")

  def test_tokens_are_asked_for_with_the_text_and_fill_a_list_by_line
    out = files(TOKENS)
    state = out["state/src/lib.rs"]
    store = out["store/src/lib.rs"]
    assert_includes store, "lsp::opened(0, &[\"r2r\", \"lsp\"], path, text, true);", "each telling asks for the tokens"
    assert_includes state, "pub fn __language_tokened(&mut self, lines: Vec<(i64, String)>) -> Changes {"
    assert_includes state, "map(|(id, tokens)| Paint { id, tokens }).collect();"
    assert_includes store, "        for t in lsp::take_tokens() {"
    assert_includes store, "                0 => self.state.__language_tokened(t.lines),"
    main = out["views/main/src/lib.rs"]
    assert_includes main, "let marks = text_marks(&text, &[], &tokens, &[Some((", "a text with tokens and no marks"
    assert_includes main, ") as i64), None, None, None, None, None, None, None]);", "a kind with no color is None, in the kinds' order"
    refute_includes files["store/src/lib.rs"], "take_tokens"
  end

  COMPLETION = BODY.sub("list :problems, of: :Problem\n", "list :problems, of: :Problem\n  list :choices, of: :Choice\n")
                   .sub("record :Problem", "record :Choice, key: :id do\n  field :id, :i64\n  field :text, :string\n  field :detail, :string\nend\nrecord :Problem")
                   .sub("Language.opened(\"/a.rbst\", \"app\")", "Language.complete(\"/a.rbst\", 1, 2)")

  def test_complete_asks_the_server_and_what_it_offers_fills_a_list
    out = files(COMPLETION)
    state = out["state/src/lib.rs"]
    store = out["store/src/lib.rs"]
    assert_includes state, "self.__effects.push(Effect::LanguageComplete("
    assert_includes state, "pub fn __language_completed(&mut self, items: Vec<(String, String)>) -> Changes {"
    assert_includes state, "map(|(i, (text, detail))| Choice { id: i as i64 + 1, text, detail }).collect();"
    assert_includes store, "pub fn language_complete(path: &str, line: i64, col: i64) {\n    lsp::complete(0, &[\"r2r\", \"lsp\"], path, line, col);\n}"
    assert_includes store, "        for c in lsp::take_completions() {"
    assert_includes store, "                0 => self.state.__language_completed(c.items),"
    refute_includes files["store/src/lib.rs"], "take_completions"
    refused(COMPLETION.sub("  field :detail, :string\n", ""), "a record of what is offered is a number, a text and a line about it")
  end

  def test_an_app_without_a_server_has_no_client
    out = files("view :Main do\n  text \"x\"\nend")
    refute out.key?("lsp_client/src/lib.rs")
    refute_includes out["Cargo.toml"], "lsp_client"
    refute_includes out["state/src/lib.rs"], "LspDiagnostic"
  end

  def test_what_is_refused
    refused(BODY.sub("list :problems, of: :Problem", "list :found, of: :Problem"), "into the list `problems`, and the state has none")
    refused(BODY.sub("field :message, :string", "field :text, :string"), "a diagnostic has no `text`")
    refused(BODY.sub("field :line, :i64", "field :line, :string"), "a diagnostic's `line` is :i64")
    refused(BODY.sub("key: :id", "key: :path"), "`record :Problem, key: :id`")
    refused(BODY, "no language server `language` is connected to this app", compose: COMPOSE.sub("    connect :t, to: :language, over: :lsp\n", ""))
    refused(BODY.sub("connected :language", "connected :langauge"), "did you mean `language`?")
    refused(BODY.sub("connected :language", "connected :language do\nend"), "`connected :name`: the server's answers go to the lists")
    refused(HOVER.sub("field :text, :string", "field :line, :string"), "a record of hover lines is a number and a line")
    refused(TOKENS.sub("field :tokens, :string", "field :text, :string"), "a record of tokens is a line's number and its tokens")
    refused(TOKENS.sub("comment: 0x1f9e45", "remark: 0x1f9e45"), "a token is no `remark`")
    refused(TOKENS.sub(", token_colors: { comment: 0x1f9e45, string: 0xb8ff5c }", ""), "a line's tokens and a color for each kind")
    refused(BODY.sub("Language.opened(\"/a.rbst\", \"app\")", "Language.bogus(\"/a.rbst\")"), "Language has no method `bogus`")
  end
end
