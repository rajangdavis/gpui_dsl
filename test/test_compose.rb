# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"

# The themes example as one part of a binary the r2r kernel composes, beside a clap command
# (test/fixtures/compose/app.rbst). Every run checks the written tree; with GPUI_DSL_CARGO=1 (`make test-compose`) it
# also builds the binary and runs the command part, which opens no window.
class TestCompose < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  R2R = File.expand_path("../../r2r-core/exe/r2r", __dir__)
  # Test only: the clap_dsl checkout beside this one writes the command part.
  LIBS = [File.join(ROOT, "lib"), File.expand_path("../../clap_dsl/lib", __dir__)].flat_map { |l| ["-I", l] }
  FIXTURES = File.join(ROOT, "test/fixtures/compose")

  def test_themes_and_a_clap_command_in_one_binary
    cargo = ENV["GPUI_DSL_CARGO"]
    Dir.mktmpdir do |dir|
      out = File.join(dir, "studio")
      _, err, st = Open3.capture3("ruby", *LIBS, R2R, "build", "app.rbst", *("--emit-only" unless cargo), "-o", out, chdir: FIXTURES)
      assert st.success?, err

      main = File.read(File.join(out, "src/main.rs"))
      assert_match(/^mod editor;$/, main)
      assert_match(/^mod calc;$/, main)
      assert_includes main, "    if word(1) == Some(\"calc\") {\n"
      assert_includes main, "    editor::run()\n"
      editor = File.read(File.join(out, "src/editor.rs"))
      assert_includes editor, "pub fn run() -> std::process::ExitCode {\n"
      refute_includes editor, "fn main()"

      toml = File.read(File.join(out, "Cargo.toml"))
      assert_includes toml, "themes_store = { path = \"editor/store\" }"
      assert_includes toml, "clap = "
      assert_includes toml, "    \"editor/state\",\n    \"editor/store\",\n"
      assert File.file?(File.join(out, "editor/state/src/lib.rs"))
      refute File.exist?(File.join(out, "editor/app"))
      next unless cargo

      # Composed workspace compiles without unused_workspace_dependencies warnings.
      _, check_err, check_st = Open3.capture3("cargo", "check", "--workspace", "--manifest-path", File.join(out, "Cargo.toml"))
      assert check_st.success?, check_err
      refute_match(/unused workspace dependency/, check_err)

      target = ENV["CARGO_TARGET_DIR"] || File.join(out, "target") # the Makefile shares one target dir
      sum, err, st = Open3.capture3(File.join(target, "debug/studio"), "calc", "add", "2", "3")
      assert st.success?, err
      assert_equal "5", sum.strip
    end
  end

  def test_composed_workspace_deps_only_include_member_inherited_crates
    Dir.mktmpdir do |dir|
      out = File.join(dir, "desk")
      _, err, st = Open3.capture3("ruby", *CONNECT_LIBS, R2R, "build", "app.rbst", "--emit-only", "-o", out, chdir: CONNECT)
      assert st.success?, err

      toml = File.read(File.join(out, "Cargo.toml"))
      root_deps = toml[/^\[dependencies\]\n(.*?)(?=^\[|\z)/m, 1]
      ws_deps = toml[/^\[workspace\.dependencies\]\n(.*?)(?=^\[|\z)/m, 1]

      # Root binary depends directly on the view crate and connected async runtime.
      assert_match(/^board_view_board = /, root_deps)
      assert_match(/^tokio = /, root_deps)

      # Member crates inherit gpui, board_state (from store), and board_store (from views/board),
      # but no member crate inherits the view crate or app-only client dependencies.
      assert_match(/^gpui = /, ws_deps)
      assert_match(/^board_state = /, ws_deps)
      assert_match(/^board_store = /, ws_deps)
      refute_match(/^board_view_board = /, ws_deps)
      refute_match(/^tokio = /, ws_deps)
      refute_match(/^rmcp = /, ws_deps)
      refute_match(/^sse-stream = /, ws_deps)
    end
  end

  # test/fixtures/connect: a window connected to an MCP server of the same binary. Test only: the rmcp_dsl checkout
  # beside this one writes the server part and its client.
  CONNECT = File.join(ROOT, "test/fixtures/connect")
  CONNECT_LIBS = [File.join(ROOT, "lib"), File.expand_path("../../rmcp_dsl/lib", __dir__)].flat_map { |l| ["-I", l] }

  def test_a_connected_part_is_a_module_of_effects
    Dir.mktmpdir do |dir|
      out = File.join(dir, "desk")
      _, err, st = Open3.capture3("ruby", *CONNECT_LIBS, R2R, "build", "app.rbst", "--emit-only", "-o", out, chdir: CONNECT)
      assert st.success?, err

      state = File.read(File.join(out, "board/state/src/lib.rs"))
      assert_includes state, "    NotesGreet(String, i64, NotesGreetThen, Option<NotesGreetThen>),\n"
      assert_match(/Effect::NotesGreet\(.*, NotesGreetThen::Show, Some\(NotesGreetThen::Show\)\)/, state)
      assert_match(/Effect::NotesGreet\(.*, NotesGreetThen::Show, None\)/, state)

      store = File.read(File.join(out, "board/store/src/lib.rs"))
      assert_includes store, "pub mod connected {\n"
      assert_includes store, "        pub greet: fn(String, i64) -> Result<String, String>,\n"
      assert_includes store, "    pub static NOTES: std::sync::OnceLock<Notes> = std::sync::OnceLock::new();\n"
      assert_includes store, "pub fn notes_greet(name: &str, times: i64) -> Result<String, String> {\n"
      # A list field is a list written in the call: `Notes.tag(["raj", @shown], [1, 2], then: :show)`.
      assert_includes state, "    NotesTag(Vec<String>, Vec<i64>, NotesTagThen, Option<NotesTagThen>),\n"
      assert_match(/Effect::NotesTag\(vec!\[String::from\("raj"\), .*\], vec!\[1i64, 2i64\], NotesTagThen::Show, None\)/, state)
      assert_includes store, "        pub tag: fn(Vec<String>, Vec<i64>) -> Result<String, String>,\n"
      assert_includes store, "pub fn notes_tag(names: Vec<String>, counts: Vec<i64>) -> Result<String, String> {\n"
      # The call waits for its answer off the main thread; the answer's action runs when it is back.
      assert_includes store, "                        let r = cx.background_executor().spawn(async move { notes_greet(&name, times) }).await;\n"
      assert_includes store, "                            Err(e) => match fail {\n                                Some(NotesGreetThen::Show) => s.show(e.clone(), cx),\n"

      board = File.read(File.join(out, "src/board.rs"))
      assert_includes board, "    let _ = board_store::connected::NOTES.set(board_store::connected::Notes {\n"
      assert_includes board, "        greet: |name, times| connected_wait(crate::notes_client::greet(name, times)),\n"
      assert_includes board, "        tag: |names, counts| connected_wait(crate::notes_client::tag(names, counts)),\n"
      assert_includes File.read(File.join(out, "src/notes/client.rs")), "pub async fn tag(names: Vec<String>, counts: Vec<i64>)"
      assert File.file?(File.join(out, "src/notes/client.rs"))
      assert_match(/^tokio = /, File.read(File.join(out, "Cargo.toml")))
    end
  end

  def test_a_connected_server_that_serve_does_not_name_is_only_a_client
    Dir.mktmpdir do |dir|
      out = File.join(dir, "desk")
      _, err, st = Open3.capture3("ruby", *CONNECT_LIBS, R2R, "build", "apart.rbst", "--emit-only", "-o", out, chdir: CONNECT)
      assert st.success?, err

      main = File.read(File.join(out, "src/main.rs"))
      assert_match(/^mod board;$/, main)
      assert_match(/^mod notes_client;$/, main)
      refute_match(/^mod notes;$/, main)
      refute_includes main, "serve"
      refute File.exist?(File.join(out, "src/notes.rs"))
      assert_includes File.read(File.join(out, "src/notes/client.rs")), %q(const DEFAULT_ADDR: &str = "127.0.0.1:7411";)
    end
  end

  def test_the_app_checked_alone_has_the_parts_its_composition_connects_it_to
    _, err, st = Open3.capture3("ruby", *CONNECT_LIBS, File.join(ROOT, "exe/gpui_dsl"), "check", File.join(CONNECT, "board.rbst"))
    assert st.success?, err
  end

  # The same fixture, built by `gpui_dsl dev` alone: the app gets the client the composition would give it,
  # with the settings module and the store's table filled, so the dev host reaches the server without the binary.
  def test_a_part_run_alone_writes_its_connected_client
    Dir.mktmpdir do |dir|
      out = File.join(dir, "board")
      _, err, st = Open3.capture3("ruby", *CONNECT_LIBS, File.join(ROOT, "exe/gpui_dsl"), "emit", "--dev", "board.rbst", "-o", out, chdir: CONNECT)
      assert st.success?, err

      main = File.read(File.join(out, "app/src/main.rs"))
      assert_includes main, "#[path = \"notes/client.rs\"]\nmod notes_client;\n"
      assert_includes main, "pub mod settings {\n"
      assert_includes main, "fn connected_wait(call: impl std::future::Future<Output = Result<String, String>>) -> Result<String, String> {\n"
      assert_includes main, "board_store::connected::NOTES.set(board_store::connected::Notes {\n"
      assert_includes main, "greet: |name, times| connected_wait(crate::notes_client::greet(name, times)),\n"
      assert File.file?(File.join(out, "app/src/notes/client.rs"))
      assert_includes File.read(File.join(out, "app/src/notes/client.rs")), "pub async fn tag(names: Vec<String>, counts: Vec<i64>)"
      # Called by name in the dev host, an operation's refusal is the call's Err, not a value.
      assert_includes File.read(File.join(out, "store/src/dev.rs")), "Ok(Val::from(notes_greet(&a0, a1)?))\n"

      app = File.read(File.join(out, "app/Cargo.toml"))
      assert_includes app, "rmcp.workspace = true\n"
      assert_includes app, "sse-stream.workspace = true\n"
      assert_includes app, "tokio.workspace = true\n"
      workspace = File.read(File.join(out, "Cargo.toml"))
      assert_includes workspace, "rmcp = { version = \"=3.10.0\", features = [\"client\", \"transport-streamable-http-client\"] }"
      assert_includes workspace, "sse-stream = \"0.2.4\"\n"
      assert_includes workspace, "tokio = { version = \"1\", features = [\"rt\", \"net\"] }\n"
    end
  end
end
