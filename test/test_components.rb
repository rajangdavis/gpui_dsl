# frozen_string_literal: true

require "test_helper"

# `component`: custom elements written in the DSL (their own state, handlers, `emit`), compiled to a store-crate
# entity. The built-in `slider` is one (lib/gpui_dsl/components/slider.rbst); test_themes covers its use.
class TestComponents < Minitest::Test
  include GpuiTest

  KNOB = <<~RUBY
    component :Knob do
      prop :value, :i64
      prop :color, :i64, default: 0xff0000
      state :held, :bool
      emits :i64
      on_mouse_down do |x, y|
        @held = true
        emit (x / width * 10.0).round
      end
      on_mouse_up do
        @held = false
      end
      div w: 40, h: 40, bg: (@held ? color : 0x000000)
    end
  RUBY

  def files(src) = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files

  def with_knob(view, comp = KNOB) = app_src("#{comp}\nview :Main do\n  #{view}\nend")

  def test_a_component_is_an_entity_in_the_store
    f = files(with_knob("column do\n    knob bind: :count, w: 40\n  end"))
    knob = f["store/src/knob.rs"]
    assert_includes knob, "pub struct Knob {\n    pub value: i64,\n    pub color: i64,\n    held: bool,"
    assert_includes knob, "color: 16711680i64,", "a prop's default"
    assert_includes knob, "fn __on_mouse_down(&mut self, __x: f64, __y: f64, window: &mut Window, cx: &mut Context<Self>) {"
    assert_includes knob, "self.held = true;"
    assert_includes knob, "(self.__emit)((((__x / self.__width()) * 10.0f64).round() as i64), window, cx);"
    assert_includes knob, ".bg(rgb((if self.held { self.color } else { 0i64 }) as u32))"
    assert_includes knob, ".on_mouse_down("
    assert_includes knob, ".on_mouse_up("
    refute_includes knob, ".on_mouse_move(", "only the handlers it declares"
    assert_includes knob, "if self.value != value || self.color != color {", "an equal prop re-renders nothing"
    assert_includes f["store/src/lib.rs"], "pub mod knob;\npub use knob::Knob;"
    main = f["views/main/src/lib.rs"]
    assert_includes main, "cx.new(|cx| Knob::new(emit, cx))"
    assert_includes main, "store.update(cx, |s, cx| s.__set_count(v, cx));"
    assert_includes main, "(st.count, 16711680i64, )"
    refute files(app_src("view :Main do\n  text \"x\"\nend")).key?("store/src/knob.rs")
  end

  # A row view holds a component of its own per row; its props read the row's item.
  def test_a_row_view_holds_a_component
    src = app_src("#{KNOB}\naction :turn, v: :i64 do\n  @count = v\nend\n" \
                  "view :Main do\n  column do\n    @items.each do |i|\n      item_row i\n    end\n  end\nend\n" \
                  "view :ItemRow, row: :items do |item|\n  row h: 40 do\n    knob value: item.id, on_change: :turn\n  end\nend")
    row = files(src)["views/item_row/src/lib.rs"]
    assert_includes row, "comp_0: Entity<Knob>,"
    assert_includes row, "let st = &self.store.read(cx).state;\n            let Some(item) = st.items.get(&self.key) else {\n" \
                         "                return div().into_any_element();\n            };\n            (item.id, 16711680i64, )"
    assert_includes row, "pub const ITEMS: u64 = ITEM_ID;"
  end

  # `on_change: [:action, literal, ...]`: the literals first, then what the component emits (macrocosm_gpui's knobs
  # share one `turn(cc, v)`).
  def test_on_change_passes_literals_ahead_of_the_value
    act = "action :turn, cc: :i64, v: :i64 do\n  @count = cc + v\nend\n"
    src = ->(use) { app_src("#{KNOB}\n#{act}view :Main do\n  #{use}\nend") }
    assert_includes files(src.("knob value: 1, on_change: [:turn, 18]"))["views/main/src/lib.rs"],
                    "store.update(cx, |s, cx| s.turn(18i64, v, cx));"
    assert_refused(src.("knob value: 1, on_change: [:turn]"), "`turn` takes 2")
    assert_refused(src.("knob value: 1, on_change: [:turn, @count]"), "on_change: passes literal arguments")
  end

  # `image "path"`: a file relative to the app file's folder, drawn by gpui's img; a literal path must exist, and a
  # component can draw one from a prop.
  def test_image
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "logo.svg"), "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"/>")
      main = File.join(dir, "t.rbst")
      comp = "component :Badge do\n  prop :pic, :string\n  image pic, w: 8, h: 8\nend\n"
      File.write(main, app_src("#{comp}view :Main do\n  column do\n    image \"logo.svg\", w: 40\n    badge pic: \"logo.svg\"\n  end\nend"))
      f = GpuiDsl::Emitter.new(GpuiDsl.compile(main), main).files
      assert_includes f["views/main/src/lib.rs"], "gpui::img(std::path::Path::new(#{File.expand_path(dir).inspect}).join("
      assert_includes f["store/src/badge.rs"], "gpui::img(std::path::Path::new("
      File.write(main, app_src("view :Main do\n  image \"nope.svg\"\nend"))
      err = assert_raises(GpuiDsl::CompileError) { GpuiDsl.compile(main) }
      assert_includes err.message, "no file #{File.join(File.expand_path(dir), 'nope.svg')}"
    end
  end

  # The pedal example's knob: an app-defined component that draws (circle, line, sin/cos) and emits on change.
  def test_the_pedal_knob
    pedal = File.join(ROOT, "examples/pedal.rbst")
    f = GpuiDsl::Emitter.new(GpuiDsl.compile(pedal), pedal).files
    knob = f["store/src/knob.rs"]
    assert_includes knob, "pub struct Knob {"
    assert_includes knob, "__circle(window, __b, "
    assert_includes knob, "__line(window, __b, "
    assert_includes knob, ".sin()"
    assert_includes knob, "fn __on_drag(&mut self, __x: f64, __y: f64, window: &mut Window, cx: &mut Context<Self>) {"
    assert_includes knob, "window.on_mouse_event(move |e: &MouseMoveEvent", "the drag is captured window-wide"
    assert_includes knob, "if !this.__dragging {", "only the pressed knob follows it"
    main = f["views/pedal/src/lib.rs"]
    assert_includes main, "store.update(cx, |s, cx| s.set_gain(v, cx));", "the knob's change runs the action"
    assert_includes main, "(st.gain, 0i64, 127i64, String::from(\"Gain\"), 72i64, false, st.primary, st.primary_foreground, " \
                          "st.muted_foreground, false, )", "the knob takes its colors from the theme"
  end

  # `triangle`: one filled shape (the macrocosm knob's pointer, which seven strokes drew before).
  def test_paint_draws_a_triangle
    tri = KNOB.sub("div w: 40, h: 40, bg: (@held ? color : 0x000000)",
                   "paint :relative, size: 40 do |w, h|\n    triangle 0.0, h, w / 2.0, 0.0, w, h, color, 100\n  end")
    knob = files(with_knob("knob value: 1", tri))["store/src/knob.rs"]
    assert_includes knob, "fn __triangle(window: &mut Window, b: Bounds<Pixels>, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64,"
    assert_includes knob, "__triangle(window, __b, "
    assert_refused(with_knob("knob value: 1", tri.sub(", color, 100", ", color")), "`triangle x1, y1, x2, y2, x3, y3, color, alpha`")
  end

  # Window laws: the pedal's knob rules, played with the mouse in a headless window (test_e2e runs them).
  def test_the_pedal_window_laws
    pedal = File.join(ROOT, "examples/pedal.rbst")
    f = GpuiDsl::Emitter.new(GpuiDsl.compile(pedal), pedal).files
    bench = f["bench/src/main.rs"]
    assert_includes bench, "#[cfg(test)]\nmod window_laws {"
    assert_includes bench, "fn a_knob_dragged_past_its_end_holds_at_max() {"
    assert_includes bench, "at = vcx.debug_bounds(\"gain\")"
    assert_includes bench, "vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());"
    assert_includes bench, "at = point(px(2000.0), px(160.0));"
    assert_includes bench, "((st.gain == 127i64) && (st.tone == 40i64))"
    assert_includes f["views/pedal/src/lib.rs"], ".debug_selector(|| String::from(\"gain\"))"
    assert_includes f["Cargo.toml"], "default-members", "window laws need the bench crate, outside `cargo build`"
    law = ->(body) { app_src("view :Main do\n  text \"x\"\nend\nlaw :l, window: true do\n#{body}\nend") }
    assert_refused(law.("  press 3\n  true"), "`press :test_id` names an element by its `test_id:`")
    assert_refused(law.("  move_to 1\n  true"), "`move_to x, y` takes the window position in pixels")
    assert_refused(law.("  bmp\n  true"), "did you mean `bump`?")
  end

  def test_an_app_component_replaces_the_library_one
    own = KNOB.sub("component :Knob", "component :Slider")
    f = files(with_knob("slider bind: :count", own))
    assert_includes f["store/src/slider.rs"], "held: bool,"
  end

  # `transition:` on a component's root: the component declares and starts its tween, and the animation wraps the whole
  # chain (`.relative()`, handlers), not the other way round (macrocosm_gpui Pill/Toggle).
  def test_a_component_root_can_transition
    knob = files(with_knob("knob value: 1", KNOB.sub("bg: (@held", "transition: 150, bg: (@held")))["store/src/knob.rs"]
    assert_includes knob, "    tr_0: Tween,\n"
    assert_includes knob, "tr_0: Tween::new(150, Tween::ease_out),"
    assert_includes knob, "self.tr_0.retarget("
    chain = knob[/let \(__gen.*\z/m]
    assert chain.index(".relative()") < chain.index(".with_animation("), "the animation is the last call on the root"
    assert chain.index(".on_mouse_down(") < chain.index(".with_animation(")
    refute_includes knob[/\.with_animation\(.*\z/m], ".relative()"
    assert_includes files(with_knob("knob value: 1", KNOB.sub("bg: (@held", "transition: 150, bg: (@held")))["store/src/lib.rs"],
                    "pub struct Tween"
    refute_includes files(with_knob("knob value: 1"))["store/src/knob.rs"], "Tween"
  end

  def test_component_refusals
    assert_refused(with_knob("knob", KNOB.sub("div w: 40", "div w: @count")),
                   "a component reads its props and its own state; `@count` is not its state")
    assert_refused(with_knob("knob", KNOB.sub("div w: 40, h: 40, bg: (@held ? color : 0x000000)", "button \"x\", on_click: :bump")),
                   "a component cannot hold `on_click:`")
    assert_refused(with_knob("knob bind: :count", KNOB.sub("prop :value, :i64\n", "")),
                   "`bind:` needs `knob` to have `prop :value, :i64`")
    assert_refused(with_knob("knob", KNOB.sub("on_mouse_up", "on_hover")), "unknown handler `on_hover`")
    assert_refused(with_knob("knob", KNOB.sub("emits :i64\n", "")), "this component emits nothing")
    assert_refused(app_src("#{KNOB}\nview :Main do\n  knob\nend\nview :Knob do\n  text \"x\"\nend"),
                   "view `Knob` and component `Knob` would both be used as `knob`")
  end

  def read_comp(src) = GpuiDsl::Reader.new("t.rbst", text: with_knob("knob", src)).read.components["Knob"]

  def test_a_component_declares_its_role
    assert_equal "slider", read_comp(KNOB.sub("emits :i64\n", "emits :i64\n  role :slider\n")).role
    assert_nil read_comp(KNOB).role
    assert_equal "slider", GpuiDsl::Reader.new("t.rbst", text: app_src("view :Main do\n  text \"x\"\nend")).read.components["Slider"].role
  end

  def test_role_refusals
    err = assert_raises(GpuiDsl::CompileError) { compile_src(with_knob("knob", KNOB.sub("emits :i64\n", "emits :i64\n  role :sliderr\n"))) }
    assert_includes err.message, "did you mean `slider`"
    assert_match(/:\d+/, err.message)
    assert_refused(with_knob("knob", KNOB.sub("emits :i64\n", "emits :i64\n  role :slider\n  role :group\n")), "`role :name`, once")
  end

  def test_roles_match_the_state_core_focus_module
    rs = File.read(File.expand_path("../lib/gpui_dsl/state_core/focus.rs", __dir__))
    assert_equal rs.scan(/=> "(\w+)",/).flatten.sort, GpuiDsl::ROLES.sort
  end
end
