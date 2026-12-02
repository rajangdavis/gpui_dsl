# frozen_string_literal: true

require "test_helper"
require "gpui_dsl/binding_dsl"

# Bindings: `use_bindings :name` loads bindings/name.rb from the app file's folder, and bodies call its functions as
# `Module.method(args)`, each a wrapper in the state crate around the binding's `rust` expression.
class TestBindings < Minitest::Test
  include GpuiTest

  PEDAL = File.join(ROOT, "examples/pedal.rbst")
  HEX = File.join(ROOT, "examples/bindings/hex.rb")

  # Writes an app and its bindings into a temporary folder and compiles it.
  def compile_with(bindings, body)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "bindings"))
      bindings.each { |name, text| File.write(File.join(dir, "bindings", "#{name}.rb"), text) }
      main = File.join(dir, "t.rbst")
      File.write(main, app_src(body))
      yield GpuiDsl.compile(main)
    end
  end

  def refused(bindings, body, fragment)
    err = assert_raises(GpuiDsl::CompileError) { compile_with(bindings, body) { nil } }
    assert_includes err.message, fragment
  end

  WORDS = <<~RUBY
    module Words
      extend T::Sig
      extend GpuiDsl::BindingDsl

      crate "heck", "0.5"

      rust "heck::ToSnakeCase::to_snake_case(s)"
      sig { params(s: String).returns(String) }
      def self.snake(s) = s.downcase.tr(" ", "_")
      example :snake, "Hello World", expect: "hello_world"
    end
  RUBY

  def test_the_hex_examples_hold_for_the_ruby_body
    require HEX
    file = GpuiDsl::Bindings.load("hex", root: File.dirname(HEX))
    refute_empty file.examples
    file.examples.each do |ex|
      assert_equal ex[:expect], Hex.public_send(ex[:method], *ex[:args]), "Hex.#{ex[:method]}(#{ex[:args].join(', ')})"
    end
  end

  def test_the_pedal_calls_the_binding_from_a_derive_and_an_action
    p = GpuiDsl.compile(PEDAL)
    state = GpuiDsl::Emitter.new(p, PEDAL).files["state/src/lib.rs"]
    assert_includes state, "pub fn hex_byte(n: i64) -> String {\n    format!(\"{:02X}\", n)\n}"
    assert_includes state, "fn hex_byte_example_2() {\n        assert_eq!(hex_byte(72i64), \"48\");"
    assert(p.actions.any? { |a| a.code.include?("hex_byte(") }, "an action calls the binding")
    assert_operator state.scan("hex_byte(").size, :>, 6, "the sysex derive calls it once a byte"
  end

  def test_a_bindings_crate_reaches_the_state_crate
    body = "use_bindings :words\naction :name_it do\n  @count = Words.snake(\"A b\").size\nend\nview :Main do\n  text \"x\"\nend"
    compile_with({ "words" => WORDS }, body) do |p|
      files = GpuiDsl::Emitter.new(p, "t.rbst").files
      assert_includes files["Cargo.toml"], "heck = \"0.5\""
      assert_includes files["state/Cargo.toml"], "heck.workspace = true"
      assert_includes files["state/src/lib.rs"], "pub fn words_snake(s: &str) -> String {\n    heck::ToSnakeCase::to_snake_case(s)\n}"
      assert(p.actions.any? { |a| a.code.include?("words_snake(&") }, "a string argument is lent")
    end
  end

  def test_a_crate_on_this_machine_is_named_by_its_folder
    local = WORDS.sub('crate "heck", "0.5"', 'crate "local", path: "../local"')
    view = "\nview :Main do\n  text \"x\"\nend"
    refused({ "words" => local }, "use_bindings :words#{view}", "/local/Cargo.toml")
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "bindings"))
      FileUtils.mkdir_p(File.join(dir, "local"))
      File.write(File.join(dir, "local", "Cargo.toml"), "[package]\nname = \"local\"\n")
      File.write(File.join(dir, "bindings", "words.rb"), local)
      main = File.join(dir, "t.rbst")
      File.write(main, app_src("use_bindings :words#{view}"))
      files = GpuiDsl::Emitter.new(GpuiDsl.compile(main), main).files
      assert_match(%r{^local = \{ path = "/.*/local" \}$}, files["Cargo.toml"])
      assert_includes files["state/Cargo.toml"], "local.workspace = true"
    end
  end

  OUT = <<~RUBY
    module Out
      extend T::Sig
      extend GpuiDsl::BindingDsl

      rust 'eprintln!("{} {}", cc, value)', effect: true
      sig { params(cc: I64, value: I64).void }
      def self.send(cc, value) = nil
    end
  RUBY

  def test_the_pedal_queues_its_sends_and_the_store_runs_them
    files = GpuiDsl::Emitter.new(GpuiDsl.compile(PEDAL), PEDAL).files
    state = files["state/src/lib.rs"]
    store = files["store/src/lib.rs"]
    assert_includes state, "pub enum Effect {\n    MidiConnect(String, MidiConnectThen),\n    MidiSendCc(String, i64, i64, i64),\n" \
                           "    MidiSendSysex(String, String),\n}"
    assert_includes state, "pub enum MidiConnectThen {\n    SetConnected,\n}", "the actions taking one bool"
    assert_includes state, "pub __effects: Vec<Effect>,"
    assert_includes state, "self.__effects.push(Effect::MidiSendCc("
    assert_includes state, "MidiConnectThen::SetConnected));", "connect_to names the action its answer goes to"
    assert_includes state, "st.__effects.contains(&Effect::MidiSendCc(", "the law asks the queue"
    refute_includes state, "fn midi_send_cc", "the state crate never runs an effect"
    refute_includes state, "mod midi_rt", "the rust_file goes where the effects run"
    assert_includes store, "pub mod midi_rt;"
    assert_includes files["store/src/midi_rt.rs"], "pub fn send_cc(name: &str"
    assert_includes files["Cargo.toml"], "midir = \"0.10\""
    assert_includes files["store/Cargo.toml"], "midir.workspace = true"
    assert_includes store, "pub fn midi_send_cc(port: &str, channel: i64, cc: i64, value: i64) {\n    midi_rt::send_cc(port, channel, cc, value);\n}"
    assert_includes store, "pub fn midi_connect(port: &str) -> bool {\n    midi_rt::connect(port)\n}"
    assert_includes store, "MidiConnectThen::SetConnected => self.set_connected(r.clone(), cx),"
    assert_includes store, "pub fn start(cx: &mut Context<Self>) -> Self {\n        let mut s = Self::new();\n        s.__run_effects(cx);",
                    "init's connect runs when the store starts"
    assert_includes store, "        self.__run_effects(cx);\n", "each action runs what it queued"
    assert_includes store, "#[cfg(feature = \"bench\")]\n    pub fn __run_effects(&mut self, _cx: &mut Context<Self>) {\n" \
                           "        self.state.__effects.clear();", "window laws send nothing"
    assert_includes files["app/src/main.rs"], "cx.new(Store::start)"
  end

  SCREEN = <<~RUBY
    module Screen
      extend T::Sig
      extend GpuiDsl::BindingDsl

      rust "cx.defer(|_| ())", effect: true, cx: true
      sig { void }
      def self.full = nil
    end
  RUBY

  # `cx: true`: the effect's Rust reads the app, which the store hands its wrapper.
  def test_an_effect_marked_cx_is_handed_the_app
    view = "\nview :Main do\n  text \"x\"\nend"
    compile_with({ "screen" => SCREEN }, "use_bindings :screen\naction :x do\n  Screen.full\nend#{view}") do |p|
      store = GpuiDsl::Emitter.new(p, "t.rbst").files["store/src/lib.rs"]
      assert_includes store, "pub fn screen_full(cx: &mut App) {\n    cx.defer(|_| ());\n}"
      assert_includes store, "Effect::ScreenFull => screen_full(cx),"
    end
    refused({ "screen" => SCREEN.sub("effect: true, ", "") }, "use_bindings :screen", "`cx: true` is for an effect")
    refused({ "screen" => SCREEN.sub("cx: true", "window: true") }, "use_bindings :screen", "`rust` takes only `effect: true` and")
  end

  ASK = <<~RUBY
    module Ask
      extend T::Sig
      extend GpuiDsl::BindingDsl

      rust "!q.is_empty()", effect: true
      sig { params(q: String).returns(T::Boolean) }
      def self.ask(q) = nil
    end
  RUBY

  def test_an_effect_that_answers_names_its_action
    body = "use_bindings :ask\naction :got, v: :bool do\n  @count = v ? 1 : 0\nend\n" \
           "init do\n  Ask.ask(\"x\", then: :got)\nend\nview :Main do\n  text \"x\"\nend"
    compile_with({ "ask" => ASK }, body) do |p|
      state = GpuiDsl::Emitter.new(p, "t.rbst").files["state/src/lib.rs"]
      assert_includes state, "pub enum AskAskThen {\n    Got,\n}"
      assert_includes state, "AskAskThen::Got));", "init queues it"
    end
  end

  # `background: true`: the effect runs off the window's thread, and its answer's action runs when the answer is back.
  def test_an_effect_marked_background_runs_off_the_windows_thread
    slow = ASK.sub("effect: true", "effect: true, background: true")
    body = "use_bindings :ask\naction :got, v: :bool do\n  @count = v ? 1 : 0\nend\n" \
           "init do\n  Ask.ask(\"x\", then: :got)\nend\nview :Main do\n  text \"x\"\nend"
    compile_with({ "ask" => slow }, body) do |p|
      store = GpuiDsl::Emitter.new(p, "t.rbst").files["store/src/lib.rs"]
      assert_includes store, "                        let r = cx.background_executor().spawn(async move { ask_ask(&q) }).await;\n"
      assert_includes store, "AskAskThen::Got => s.got(r.clone(), cx),"
    end
    refused({ "ask" => slow.sub("background: true", "cx: true, background: true") }, body, "`background: true` is for an effect that answers")
    refused({ "ask" => slow.sub("returns(T::Boolean)", "void") }, "use_bindings :ask", "`background: true` is for an effect that answers")
  end

  PORTS = <<~RUBY
    module Ports
      extend T::Sig
      extend GpuiDsl::BindingDsl

      rust "vec![String::from(\\"a\\")]", effect: true
      sig { returns(T::Array[String]) }
      def self.names = nil
    end
  RUBY

  def test_a_select_lists_a_bindings_names_each_time_it_opens
    files = GpuiDsl::Emitter.new(GpuiDsl.compile(PEDAL), PEDAL).files
    assert_includes files["store/src/lib.rs"], "pub fn midi_outputs() -> Vec<String> {\n    midi_rt::outputs()\n}"
    refute_includes files["state/src/lib.rs"], "MidiOutputs", "a list is never queued"
    view = files["views/pedal/src/lib.rs"]
    assert_includes view, "select_options_0: Vec::new(),", "nothing is listed until it opens"
    assert_match(/this\.select_options_0 = \{\s+let st = &this\.store\.read\(cx\)\.state;\s+midi_outputs\(\)/, view, "read again on open")
  end

  def test_list_refusals
    view = "\nview :Main do\n  text \"x\"\nend"
    refused({ "ports" => PORTS }, "use_bindings :ports\naction :x do\n  Ports.names\nend", "lists what is there when a select opens")
    with_arg = PORTS.sub(", effect: true", "").sub("returns(", "params(n: I64).returns(").sub("self.names = nil", "self.names(n) = [n.to_s]")
    body = "use_bindings :ports\nstate do\n  field :s, :string\nend\nview :Main do\n  select bind: :s, options: Ports.names(@count + 1)\nend"
    compile_with({ "ports" => with_arg }, body) do |p|
      f = GpuiDsl::Emitter.new(p, "t.rbst").files
      assert_includes f["state/src/lib.rs"], "pub fn ports_names(n: i64) -> Vec<String> {", "a pure list is data, in the state crate"
      assert_includes f["views/main/src/lib.rs"], "ports_names(rb_add(st.count, 1i64))", "its arguments read the state"
    end
    refused({ "ports" => with_arg }, body.sub("Ports.names(@count + 1)", "Ports.names"), "takes 1 argument(s), got 0")
    refused({ "ask" => ASK }, "use_bindings :ask\nstate do\n  field :s, :string\nend\nview :Main do\n  select bind: :s, options: Ask.ask\nend",
            "Ask.ask does not")
    refused({ "ports" => PORTS }, "use_bindings :ports\nlaw :l do\n  bump\n  sent?(Ports.names)\nend#{view}", "lists what is there")
  end

  # `select value: ..., on_change: [:action, literal]`: no bound field; a pick runs the action with the literal, then
  # the picked value (macrocosm's preset per pedal).
  def test_select_value_runs_its_action_with_literals
    with_arg = PORTS.sub(", effect: true", "").sub("returns(", "params(n: I64).returns(").sub("self.names = nil", "self.names(n) = [n.to_s]")
    body = "use_bindings :ports\nstate do\n  field :s, :string\nend\naction :pick, slot: :i64, v: :string do\n  @s = v\nend\n" \
           "view :Main do\n  select value: @s, options: Ports.names(2), on_change: [:pick, 3]\nend"
    compile_with({ "ports" => with_arg }, body) do |p|
      view = GpuiDsl::Emitter.new(p, "t.rbst").files["views/main/src/lib.rs"]
      assert_includes view, "s.pick(3i64, v, cx)", "the literal, then the picked value"
      refute_includes view, "__set_s", "no bound field to set"
    end
    refused({ "ports" => with_arg }, body.sub("[:pick, 3]", ":pick"), "runs an action taking the picked value, one `:string`; `pick` takes 2")
    refused({ "ports" => with_arg }, body.sub(", on_change: [:pick, 3]", ""), "needs `on_change:`")
    refused({ "ports" => with_arg }, body.sub("[:pick, 3]", "[:pick, @s]"), "passes literal arguments")
  end

  def test_effect_refusals    view = "\nview :Main do\n  text \"x\"\nend"
    refused({ "out" => OUT }, "use_bindings :out\naction :x do\n  @count = Out.send(1, 2)\nend", "is an effect: it runs when the action returns")
    refused({ "ask" => ASK }, "use_bindings :ask\naction :x do\n  @count = Ask.ask(\"q\") ? 1 : 0\nend", "is an effect: it runs when the action returns")
    refused({ "out" => OUT }, "use_bindings :out\naction :x do\n  Out.send(1, 2, then: :bump)\nend", "nothing for `then:` to hand on")
    refused({ "ask" => ASK }, "use_bindings :ask\naction :x do\n  Ask.ask(\"q\")\nend", "returns a bool: name the action")
    refused({ "ask" => ASK }, "use_bindings :ask\naction :x do\n  Ask.ask(\"q\", then: :bump)\nend", "so `bump` takes one bool argument")
    refused({ "ask" => ASK }, "use_bindings :ask\naction :x do\n  Ask.ask(\"q\", then: :bumq)\nend", "unknown action `bumq`")
    refused({ "ask" => ASK }, "use_bindings :ask\naction :x do\n  Ask.ask(\"q\", via: :bump)\nend", "takes only `then: :action`")
    refused({ "ask" => ASK.sub("extend GpuiDsl::BindingDsl\n", "extend GpuiDsl::BindingDsl\n  rust_file \"gone.rs\", as: :gone\n") },
            "use_bindings :ask", "there is no")
    refused({ "out" => OUT }, "use_bindings :out\naction :x do\n  @count = sent?(Out.send(1, 2)) ? 1 : 0\nend",
            "`sent?` is a law's question")
    refused({ "out" => OUT }, "use_bindings :out\nlaw :l do\n  bump\n  sent?(Out.send(1))\nend#{view}", "takes 2 argument(s), got 1")
    refused({ "words" => WORDS }, "use_bindings :words\naction :x do\n  Words.snake(\"a\")\nend", "returns a value: use it in an expression")
    refused({ "out" => OUT.sub(", effect: true", "") }, "use_bindings :out", "returns nothing, so it is an effect")
    refused({ "out" => OUT.sub("end\n", "example :send, 1, 2, expect: 3\nend\n") }, "use_bindings :out", "a law checks what it sent")
  end

  # A def with no sig and no rust is a helper the Ruby reference bodies share: nothing is emitted, and the app cannot
  # call it.
  def test_a_def_with_no_sig_and_no_rust_is_a_ruby_only_helper
    helper = WORDS.sub("  rust \"heck", "  def self.shout(s) = s.upcase\n\n  rust \"heck")
    view = "\nview :Main do\n  text \"x\"\nend"
    compile_with({ "words" => helper }, "use_bindings :words\naction :x do\n  @count = Words.snake(\"a\").size\nend#{view}") do |p|
      refute_includes GpuiDsl::Emitter.new(p, "t.rbst").files["state/src/lib.rs"], "shout"
    end
    refused({ "words" => helper }, "use_bindings :words\naction :x do\n  @count = Words.shout(\"a\").size\nend", "has no method `shout`")
  end

  def test_refusals
    refused({}, "use_bindings :missing", "no binding named missing")
    refused({ "words" => WORDS }, "use_bindings :words\naction :x do\n  @count = Words.snak(\"a\").size\nend", "did you mean `snake`")
    refused({ "words" => WORDS }, "use_bindings :words\naction :x do\n  @count = Words.snake(\"a\", \"b\").size\nend", "takes 1 argument(s), got 2")
    refused({ "words" => WORDS }, "use_bindings :words\naction :x do\n  @count = Words.snake(4).size\nend", "expected string, got i64")
    no_rust = WORDS.sub(/^  rust .*\n/, "")
    refused({ "words" => no_rust }, "use_bindings :words", "has no `rust \"...\"` line")
    bad_example = WORDS.sub('expect: "hello_world"', "expect: 3")
    refused({ "words" => bad_example }, "use_bindings :words", "returns string, but this example expects 3")
    nilable = WORDS.sub("returns(String)", "returns(T.nilable(String))")
    refused({ "words" => nilable }, "use_bindings :words", "there is no nil in gpui_dsl")
  end
end
