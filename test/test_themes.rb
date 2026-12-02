# frozen_string_literal: true

require "test_helper"

# The pieces the themes example needs: styles read from state, Ruby's string helpers, and save/load of the
# scalar fields. test_e2e builds the example and round-trips a theme through a file with cargo.
class TestThemes < Minitest::Test
  include GpuiTest

  THEMES = File.join(ROOT, "examples/themes.rbst")

  def files(src) = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files

  # The pedal loads the theme builder's saved theme at start: `data_path(..., app: "themes")` is that app's folder.
  def test_the_pedal_loads_a_theme_the_builder_saved
    pedal = File.join(ROOT, "examples/pedal.rbst")
    state = GpuiDsl::Emitter.new(GpuiDsl.compile(pedal), pedal).files["state/src/lib.rs"]
    assert_includes state, "self.__load_json(&data_path(&String::from(\"themes\"), &String::from(\"themes/test.json\")), &mut __ch)"
    err = assert_raises(GpuiDsl::CompileError) { compile_src(app_src("action :x do\n  load(data_path(\"a.json\", ap: \"b\"))\nend")) }
    assert_includes err.message, "optionally `app: \"other_app\"`"
  end

  def test_the_themes_example_compiles
    f = GpuiDsl::Emitter.new(GpuiDsl.compile(THEMES), THEMES).files
    preview = f["views/preview/src/lib.rs"]
    assert_includes preview, ".font_family(st.font_sans.clone())"
    assert_includes preview, ".rounded(px((st.radius) as f32))"
    assert_includes f["state/src/lib.rs"], "pub fn __load_json(&mut self, path: &str, __ch: &mut Changes) -> bool {"
  end

  def test_an_expression_style_is_pixels_and_a_literal_keeps_the_scale
    main = files(app_src("view :Main do\n  text \"x\", p: 2, px: @count * 2, rounded: @count, text_size: @count, w: @count, font: \"Menlo\"\nend"))["views/main/src/lib.rs"]
    assert_includes main, ".p_2()"
    assert_includes main, ".px(px((rb_mul(st.count, 2i64)) as f32))"
    assert_includes main, ".rounded(px((st.count) as f32))"
    assert_includes main, ".text_size(px((st.count) as f32))"
    assert_includes main, ".w(px((st.count) as f32))"
    assert_includes main, ".font_family(String::from(\"Menlo\"))"
    assert_refused(app_src("view :Main do\n  text \"x\", font: 3\nend"), "expected string, got i64")
    assert_refused(app_src("view :Main do\n  text \"x\", shadow: @count\nend"), "shadow: takes")
  end

  def test_a_text_input_binds_a_field
    f = files(stored_app("view :Main do\n  column do\n    text_input bind: :note, placeholder: \"n\"\n" \
                         "    text_input bind: :font, on_submit: :pick\n  end\nend\naction :pick, f: :string do\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "TextInput::new(\"n\", submit, cx).bound(change)"
    assert_includes main, "edit.update(cx, |s, cx| s.__set_note(text, cx));"
    assert_includes main, "store.update(cx, |s, cx| { s.__set_font(String::new(), cx); s.pick(text, cx); });"
    assert_includes main, "self.input_0.update(cx, |t, _| t.sync(&__v));"
    assert_includes f["store/src/text_input.rs"], "pub fn sync(&mut self, text: &str) {"
    v = ->(el) { stored_app("view :Main do\n  #{el}\nend") }
    assert_refused(v.("text_input bind: :color"), "`text_input` binds a string field; `color` is i64")
    assert_refused(v.("text_input placeholder: \"x\""), "`text_input bind: :field`")
  end

  def test_views_read_the_window_size
    main = main_of("  column w: window_width - 400 do\n    if window_height > 600\n      text \"tall\"\n    end\n  end")
    assert_includes main, ".w(px((rb_sub((f32::from(_window.viewport_size().width) as i64), 400i64)) as f32))"
    assert_includes main, "if ((f32::from(_window.viewport_size().height) as i64) > 600i64) {"
    assert_includes main, "const OWN: Deps = Deps { fields: FieldMask::EMPTY, items: 0 };", "the window size is not a state read"
    assert_refused(app_src("view :Main do\n  text \"x\"\nend\naction :a do\n  @count = window_width\nend"),
                   "`window_width` is the window's size, read only in a view's body")
    props = "view :Main do\n  column do\n    badge n: window_width\n  end\nend\nview :Badge, props: { n: :i64 } do\n  text n.to_s\nend"
    assert_refused(app_src(props), "read only in a view's body (not in props")
  end

  # `count.times do |i| ... end`: the elements once for each index, which their expressions read.
  def test_views_repeat_with_times
    main = main_of("  column do\n    3.times do |i|\n      text i.to_s\n    end\n  end")
    assert_includes main, ".children((0..(3i64).max(0)).flat_map(|__times_i: i64| vec![", "one set of elements per index"
    assert_includes main, "__times_i.to_string()", "the index is an i64 local"
    sized = main_of("  column do\n    3.times do |i|\n      div size: 10 + i * 4\n    end\n  end")
    assert_includes sized, "rb_mul(__times_i, 4i64)", "a size reads the index (the fraction probe sees it)"
    assert_refused(app_src("view :Main do\n  column do\n    3.times do\n      text \"x\"\n    end\n  end\nend"),
                   "takes one parameter, the index")
  end

  # `frame_ms`: the clock, read in a view's body; reading it asks for the next frame, so the view keeps moving.
  def test_views_read_the_clock
    main = main_of("  column w: frame_ms % 400 do\n    text \"x\"\n  end")
    assert_includes main, "_window.request_animation_frame();", "a view reading the clock asks for the next frame"
    assert_includes main, "const OWN: Deps = Deps { fields: FieldMask::EMPTY, items: 0 };", "the clock is not a state read"
    assert_refused(app_src("view :Main do\n  text \"x\"\nend\naction :a do\n  @count = frame_ms\nend"),
                   "`frame_ms` is the clock, read only in a view's body")
  end

  def test_selectable_text_and_size_limits
    f = files(app_src("view :Main do\n  column min_w: 0, max_w: @count do\n    text \"n: #{'#{@count}'}\", selectable: true, p: 2\n  end\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, ".min_w(px(0.0))"
    assert_includes main, ".max_w(px((st.count) as f32))"
    assert_includes main, "TextArea::new(\"\", String::new(), 1, Box::new(|_: String, _: &mut Window, _: &mut App| {}), cx).read_only()"
    assert_includes main, "let st = &self.store.read(cx).state;\n            format!(\"n: {}\", st.count)\n        };\n" \
                          "        self.sel_0.update(cx, |a, _| a.sync(&__v));"
    assert_includes main, ".child(self.sel_0.clone())"
    assert f.key?("store/src/text_area.rs"), "selectable text ships the text area runtime"
    assert_includes f["store/src/text_area.rs"], "pub fn read_only(mut self) -> Self {"
    assert_refused(app_src("view :Main do\n  text \"x\", selectable: 1\nend"), "selectable: takes true")
  end

  def test_a_transition_moves_expression_styles
    f = files(app_src("view :Main do\n  div w: @count * 2, h: 8, bg: (@count > 0 ? 0x00ff00 : 0xff0000), transition: { ms: 400, ease: :linear }\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "let (__gen, __from, __to) = self.tr_0.retarget(&[(rb_mul(st.count, 2i64)) as f32, " \
                          "(((if (st.count > 0i64) { 65280i64 } else { 16711680i64 })) >> 16 & 255) as f32"
    assert_includes main, ".with_animation(ElementId::Name(format!(\"tr0-{}\", __gen).into()), __anim, move |el, t| {"
    assert_includes main, "el.w(px(v(0))).bg(gpui::Rgba { r: v(1) / 255.0, g: v(2) / 255.0, b: v(3) / 255.0, a: 1.0 })"
    assert_includes main, ".h(px(8.0))", "a literal style is not animated"
    refute_includes main, ".w(px((rb_mul", "an animated style is set only by the animation"
    assert_includes main, "tr_0: Tween::new(400, Tween::linear),"
    assert_includes f["store/src/lib.rs"], "pub fn retarget(&mut self, target: &[f32]) -> (u64, Vec<f32>, Vec<f32>) {"
    refute_includes files(app_src("view :Main do\n  text \"x\"\nend"))["store/src/lib.rs"], "pub struct Tween"
    assert_refused(app_src("view :Main do\n  div w: 8, transition: 300\nend"), "transition: animates styles whose value is an expression")
    assert_refused(app_src("view :Main do\n  div w: @count, transition: { ease: :bouncy }\nend"), "ease: :linear")
    assert_refused(app_src("view :Main do\n  spinner transition: 300\nend"), "transition: goes on a container, `text` or `button`")
  end

  # gpui sets text styles at layout, before it knows the mouse: a text style in `hover:` makes the element track the
  # mouse (`on_hover` into `hov_N`) and render again with it; a paint-time style (`bg:`) needs none of that.
  def test_a_hover_text_color_tracks_the_mouse
    main = main_of("  column hover: { bg: 0x111111, color: 0xffffff } do\n    text \"x\"\n  end")
    assert_includes main, "    hov_0: bool,\n"
    assert_includes main, "hov_0: false"
    assert_includes main, ".on_hover(cx.listener(|this: &mut Main, __h: &bool"
    assert_includes main, ".when(self.hov_0, |__s| __s"
    assert_includes main, ".text_color(rgb(0xffffff))"
    assert_includes main, "hitbox.is_hovered(window)", "paint-time hitbox probe reconciles stale hover after dialog close/occlusion"
    refute_includes main_of("  column hover: { bg: 0x111111 } do\n    text \"x\"\n  end"), "on_hover"
  end

  def test_text_center_centers_each_line
    assert_includes main_of("  text \"two\\nlines\", :text_center"), ".text_center()"
  end

  def test_opacity_is_a_percentage_and_fades_with_a_transition
    assert_includes main_of("  div w: 8, opacity: 40"), ".opacity(((40i64) as f32 / 100.0).clamp(0.0, 1.0))"
    faded = main_of("  div w: 8, opacity: (@count > 0 ? 100 : 0), transition: 200")
    assert_includes faded, "el.opacity((v(0) / 100.0).clamp(0.0, 1.0))"
    refute_includes faded, ".opacity(((", "an animated opacity is set only by the animation"
  end

  def test_glow_is_a_soft_shadow_of_a_color
    assert_includes main_of("  div w: 8, glow: 0x33ff66"), ".shadow(vec![gpui::BoxShadow { color: rgb(("
  end

  def test_marks_draw_part_of_a_text_in_other_colors_as_one_piece
    f = files(app_src("view :Main do\n  text \"abc\", marks: [{ from: @count, count: 1, bg: 0x1d3a1d }, { from: 0, count: 1, color: 0x000000 }]\nend"))
    assert_includes f["views/main/src/lib.rs"], "gpui::StyledText::new(text).with_highlights(marks)"
    assert_includes f["views/main/src/lib.rs"], "let marks = text_marks(&text, &[("
    assert_includes f["store/src/lib.rs"], "pub fn text_marks("
    refute_includes files(app_src("view :Main do\n  text \"abc\"\nend"))["store/src/lib.rs"], "text_marks"
  end

  def test_a_mark_may_underline
    f = files(app_src("view :Main do\n  text \"abc\", marks: [{ from: 0, count: 2, underline: @count > 0 }]\nend"))
    assert_includes f["views/main/src/lib.rs"], ", None, None, "
    assert_includes f["store/src/lib.rs"], "underline: look[i].2.then(|| gpui::UnderlineStyle"
    assert_refused(app_src("view :Main do\n  text \"abc\", marks: [{ from: 0, count: 2 }]\nend"), "a mark takes `from:`, `count:` and a `bg:`, a `color:` or `underline: true`")
  end

  def test_a_press_on_a_text_runs_an_action_with_the_character_pressed_on
    at = "action :at, row: :i64, char: :i64 do\n  @count = row + char\nend\n"
    main = files(app_src("#{at}view :Main do\n  text \"abc\", on_click_char: [:at, @count]\nend"))["views/main/src/lib.rs"]
    assert_includes main, "let __layout = __styled.layout().clone();"
    assert_includes main, "match __layout.index_for_position(__e.position) {"
    assert_includes main, "this.store.update(cx, |s, cx| s.at(__a0, __char, cx));"
    assert_refused(app_src("#{at}view :Main do\n  text \"abc\", on_click_char: :at\nend"), "and then the character pressed on, an :i64")
    both = files(app_src("#{at}view :Main do\n  text \"abc\", on_click_char: [:at, @count], on_secondary_click_char: [:at, 7]\nend"))["views/main/src/lib.rs"]
    assert_includes both, "if __e.modifiers.secondary() {\n"
    assert_includes both, "this.store.update(cx, |s, cx| s.at(__b0, __char, cx));"
  end

  def test_a_box_tells_an_action_how_many_characters_fit_across_it
    fit = "action :fit, pane: :i64, chars: :i64 do\n  @count = pane + chars\nend\n"
    main = files(app_src("#{fit}view :Main do\n  column on_width: [:fit, 2] do\n    text \"abc\"\n  end\nend"))["views/main/src/lib.rs"]
    assert_includes main, "    width_0: std::rc::Rc<std::cell::Cell<i64>>,\n"
    assert_includes main, "if __last.replace(__fit) != __fit {"
    assert_includes main, "__store.update(cx, |s, cx| s.fit(__w0, __fit, cx));"
    assert_refused(app_src("#{fit}view :Main do\n  column on_width: :fit do\n    text \"abc\"\n  end\nend"), "and then how many characters fit, an :i64")
  end

  def test_clipboard_gives_the_app_two_effects_that_reach_gpui
    store = files(app_src("clipboard\naction :copy_it do\n  Clipboard.write(\"a\")\n  Clipboard.read(then: :pasted)\nend\n" \
                          "action :pasted, answer: :string do\n  @count = 1\nend\nview :Main do\n  text \"abc\"\nend"))["store/src/lib.rs"]
    assert_includes store, "pub fn clipboard_write(text: &str, cx: &mut App) {"
    assert_includes store, "Effect::ClipboardWrite(text) => clipboard_write(&text, cx),"
    assert_includes store, "let r = clipboard_read(cx);"
  end

  def test_svg_is_one_color_and_turns
    f = files(app_src("view :Main do\n  svg \"p#{'#{@count}'}.svg\", size: 14, color: 0xffffff, rotate: @count.to_f * 2.0\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "gpui::svg().path(std::path::Path::new("
    assert_includes main, ".with_transformation(gpui::Transformation::rotate(gpui::radians("
    assert_includes main, ".text_color(rgb(0xffffff))"
    assert_includes f["app/src/main.rs"], "Application::new().with_assets(FileAssets)", "svg paths load through the app's assets"
    assert_refused(app_src("view :Main do\n  svg \"nope.svg\", size: 14\nend"), "no file")
  end

  def test_a_float_size_is_a_fraction_of_the_parent
    main = main_of("  column w: :full, max_w: 560 do\n    div w: 0.7, h: 8\n    div w: @count.to_f / 5.0, h: 8\n    div w: @count, h: 8\n  end")
    assert_includes main, ".w_full()\n"
    assert_includes main, ".max_w(px(560.0))"
    assert_includes main, ".w(gpui::relative(0.7))"
    assert_includes main, ".w(gpui::relative((((st.count as f64) / 5.0f64)) as f32))"
    assert_includes main, ".w(px((st.count) as f32))", "an integer expression stays pixels"
  end

  def test_contrast_guides_and_values_in_place
    f = files(stored_app("view :Main do\n  column do\n    color_picker bind: :color, against: [[@color, 4.5, \"color\"]]\n" \
                         "    text \"#{'#{contrast(@color, 0xffffff).round(1)}'}:1\"\n" \
                         "    text_input value: @color.to_s, on_submit: :typed\n  end\nend\n" \
                         "action :typed, v: :string do\n  @color = v.to_i\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "(st.color, vec![(st.color, 4.5f64, String::from(\"color\"))], false, )", "the picker's props: value, against, invert_too"
    assert_includes main, "rb_round(contrast(st.color, 16777215i64), 1i64)"
    assert_includes main, "TextInput::new(\"\", submit, cx).controlled()"
    assert_includes main, "self.input_0.update(cx, |t, _| t.sync_idle(&__v, _window));"
    assert_includes f["state/src/lib.rs"], "rb_to_i(&v.clone())"
    assert_includes f["state/src/rt.rs"], "pub fn contrast(a: i64, b: i64) -> f64 {"
    picker = f["store/src/color_picker.rs"]
    assert_includes picker, "pub against: Vec<(i64, f64, String)>,", "the picker component: a tuple-list prop"
    assert_includes picker, "fn __rect(window: &mut Window", "its paint block draws the dimmed region"
    assert_includes picker, "fn __h_drag_to(&mut self, __x: f64, __y: f64, __pressed: bool, window: &mut Window, cx: &mut Context<Self>) {"
    assert_includes picker, "fn __c_shown_hue(&self) -> f64 {"
    assert_includes picker, "contrast(invert(c), invert(__t.0))", "invert_too dims colors that fail inverted"
    v = ->(el) { stored_app("view :Main do\n  #{el}\nend") }
    assert_refused(v.("color_picker bind: :color, against: [[@color, 4.5]]"), "each item is a list of 3")
    assert_refused(v.("color_picker bind: :color, against: 3"), "expected tuples")
    assert_refused(v.("text_input value: \"x\""), "`text_input value: ...` needs `on_submit: :action`")
  end

  def test_invert_flips_a_color
    st = files(app_src("view :Main do\n  text \"x\"\nend\naction :flip do\n  @count = invert(@count)\nend"))["state/src/lib.rs"]
    assert_includes st, "let __v = invert(self.count);"
    assert_refused(app_src("view :Main do\n  text \"x\"\nend\naction :flip do\n  @count = invert(1, 2)\nend"), "`invert(color)` takes one color")
  end

  def test_integer_arithmetic_is_checked






    main = main_of("  text (-(@count + 1) * 2 - @count / 3 % 4).abs.to_s")
    assert_includes main, "rb_abs(rb_sub(rb_mul(rb_neg(rb_add(st.count, 1i64)), 2i64), rb_mod(rb_div(st.count, 3i64), 4i64)))"
    assert_includes main_of("  text (1.5 * 2.0).to_s"), "(1.5f64 * 2.0f64)", "floats are not checked"
  end

  def test_save_and_load_run_only_in_actions

    act = ->(body) { app_src("view :Main do\n  text \"x\"\nend\naction :keep, name: :string do\n#{body}\nend") }
    state = files(act.("  if save(\"t/#{'#{name}'}.json\")\n    @count = 1\n  end\n  load(name)"))["state/src/lib.rs"]
    assert_includes state, "if self.__save_json(&format!(\"t/{}.json\", name.clone())) {"
    assert_includes state, "self.__load_json(&name.clone(), &mut __ch);"
    assert_includes state, "pairs.push((\"count\", JsonVal::Num(self.count as f64)));"
    assert_includes state, "if let Some(JsonVal::Num(v)) = m.get(\"count\") {"
    assert_refused(app_src("view :Main do\n  text (save(\"x\") ? \"a\" : \"b\")\nend"), "runs only in an action or `init`")
    assert_refused(act.("  save"), "`save(path)` takes one path")
  end

  def test_string_helpers_compile_to_the_runtime
    main = files(app_src("view :Main do\n  text \"#\" + @count.to_s(16).rjust(6, \"0\") + \"ff\".delete_prefix(\"#\") + \"x\"\nend"))["views/main/src/lib.rs"]
    assert_includes main, "rb_rjust(&rb_to_s_radix(st.count, 16i64), 6i64, &String::from(\"0\"))"
    assert_includes main, "rb_delete_prefix(&String::from(\"ff\"), &String::from(\"#\"))"
    st = files(app_src("view :Main do\n  text \"x\"\nend\naction :set, hex: :string do\n  @count = hex.hex\nend"))["state/src/lib.rs"]
    assert_includes st, "rb_hex(&hex.clone())"
  end

  def stored_app(extra = "")
    <<~RUBY
      ui "t" do
        state do
          field :color, :i64, default: 1, stored: true
          field :font, :string, default: "Menlo", stored: true
          field :note, :string
          derive :twice, :i64 do
            @color * 2
          end
        end
        action :paint, c: :i64 do
          @color = c
        end
        #{extra}
        window :Main
      end
    RUBY
  end

  def test_stored_fields_are_restored_at_start_and_written_on_change
    f = files(stored_app("view :Main do\n  text \"x\"\nend"))
    state = f["state/src/lib.rs"]
    assert_includes state, "pub const STORED: FieldMask = FieldMask::of(&[F_COLOR, F_FONT]);"
    assert_includes state, "pub const APP_NAME: &str = \"t\";"
    assert_includes state, "pub fn restored() -> Self {\n        let mut s = Self::__defaults();\n        if !STORED.is_empty() {"
    assert_includes state, "STORED, &mut __ch);\n        }\n        s.init();\n        s\n    }",
                    "init runs after the stored fields load, so it sees (and may fix) them"
    assert_includes f["store/src/lib.rs"], "Store { state: State::restored() }"
    assert_includes f["store/src/lib.rs"], "if ch.fields.intersects(STORED) {\n            self.state.__write_stored();"
    refute_includes files(app_src("view :Main do\n  text \"x\"\nend"))["store/src/lib.rs"], "__write_stored"
    bad = stored_app("view :Main do\n  text \"x\"\nend").sub("default: 1, stored: true", "default: 1, stored: 1")
    assert_refused(bad, "stored: takes true or false")
  end

  def test_data_path_names_a_file_in_the_app_folder
    st = files(app_src("view :Main do\n  text \"x\"\nend\naction :keep do\n  save(data_path(\"a.json\"))\nend"))["state/src/lib.rs"]
    assert_includes st, "self.__save_json(&data_path(APP_NAME, &String::from(\"a.json\")));"
  end

  def test_select_and_color_picker_bind_a_field
    f = files(stored_app("view :Main do\n  column do\n    select bind: :font, options: :system_fonts, w: 200\n" \
                         "    select bind: :note, options: [\"a\", \"b\"]\n    color_picker bind: :color\n  end\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "select_options_0: cx.text_system().all_font_names()"
    assert_includes main, "select_options_1: vec![String::from(\"a\"), String::from(\"b\")]"
    assert_includes main, ".font_family(name.clone())", "font options are shown in their own font"
    assert_includes main, "s.__set_font(v, cx)"
    assert_includes main, "(st.color, vec![], false, )", "the picker's value and its defaults (no pairs, not inverted)"
    assert_includes main, "s.__set_color(v, cx)"
    assert_includes f["state/src/lib.rs"], "pub fn __set_color(&mut self, v: i64) -> Changes {"
    assert_includes f["store/src/lib.rs"], "pub mod color_picker;"
    assert f.key?("store/src/color_picker.rs")
    refute files(app_src("view :Main do\n  text \"x\"\nend")).key?("store/src/color_picker.rs")
  end

  def test_a_container_takes_on_click
    main = files(app_src("view :Main do\n  row on_click: :bump, p: 2 do\n    text \"x\"\n  end\nend"))["views/main/src/lib.rs"]
    assert_includes main, ".id(\"c1\")"
    assert_includes main, ".cursor_pointer()"
    assert_includes main, "s.bump(cx)"
    assert_refused(app_src("view :Main do\n  row on_click: :bmp do\n    text \"x\"\n  end\nend"), "unknown action `bmp`")
  end

  # A dialog is a deferred layer, and gpui panics on a deferred draw inside one: a select there opens its list in
  # place (the dialog is already over everything). The dim takes no hover or press for the window under it.
  def test_a_select_in_a_dialog_does_not_defer_again
    main = files(stored_app("action :shut do\n  @color = 0\nend\nview :Main do\n  dialog on_close: :shut do\n    select bind: :note, options: [\"a\", \"b\"]\n" \
                            "  end\nend"))["views/main/src/lib.rs"]
    assert_equal 1, main.scan("deferred(").size, "only the dialog's layer is deferred"
    assert_includes main, "__lifted.push("
    assert_includes main, ".children(__lifted)"
    assert_includes main, ".occlude()\n"
    assert_includes main, ".h(px(32.0))"
    assert_includes main, ".whitespace_nowrap()"
    plain = files(stored_app("view :Main do\n  select bind: :note, options: [\"a\", \"b\"]\nend"))["views/main/src/lib.rs"]
    assert_includes plain, "d.child(deferred(anchored()"
    assert_includes plain, ".position(point(px(__x), px(__y + __h)))"
    [main, plain].each { |src| assert_equal src.count("("), src.count(")"), "the generated view's brackets balance" }
  end

  # `scroll_to:` on a virtual list: the uniform_list tracks a scroll handle and jumps to the row whose key it names,
  # once each time that key changes.
  def test_a_virtual_list_jumps_to_its_scroll_to_row
    src = app_src("view :Main do\n  column do\n    @items.each virtual: true, scroll_to: @count do |i|\n      item_row i\n" \
                  "    end\n  end\nend\nview :ItemRow, row: :items do |item|\n  row h: 20 do\n    text item.name\n  end\nend")
    main = files(src)["views/main/src/lib.rs"]
    assert_includes main, ".track_scroll(self.scroll_0.clone())"
    assert_includes main, "scroll_to_0: Option<i64>,"
    assert_includes main, "self.scroll_0.scroll_to_item(ix, gpui::ScrollStrategy::Center);"
    assert_includes main, "st.count"
    assert_equal main.count("("), main.count(")"), "the generated view's brackets balance"
  end

  def test_a_select_has_a_search_box_that_filters
    f = files(stored_app("view :Main do\n  select bind: :font, options: :system_fonts\nend"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "TextInput::new(\"Search\", submit, cx).with_on_change(change)"
    assert_includes main, ".filter(|o| q.is_empty() || o.to_lowercase().contains(&q))"
    assert_includes main, "window.focus(&this.select_search_0.focus_handle(cx));"
    assert_includes main, "if let Some(v) = this.select_shown_0.first().cloned() {"
    assert f.key?("store/src/text_input.rs"), "a select ships the text field for its search box"
    assert_includes f["app/src/main.rs"], "t_store::text_input::bind_keys(cx);"
  end

  def main_of(body, extra = "") = files(app_src("#{extra}view :Main do\n#{body}\nend"))["views/main/src/lib.rs"]

  def test_overlay_and_dialog_float_over_the_window
    main = main_of("  column do\n    overlay at: :bottom_right do\n      text \"hi\"\n    end\n" \
                   "    dialog on_close: :bump, w: 300 do\n      text \"sure?\"\n    end\n  end")
    assert_includes main, ".anchor(Corner::BottomRight)"
    assert_includes main, ".position(point(_window.viewport_size().width - px(16.0), _window.viewport_size().height - px(16.0)))"
    assert_includes main, ".bg(gpui::hsla(0.0, 0.0, 0.0, 0.55))"
    assert_includes main, "__e: &MouseDownEvent, _: &mut Window, cx: &mut Context<Main>| {"
    assert_includes main, "cx.stop_propagation();"
    animated = main_of("  dialog on_close: :bump, appear: true do\n    text \"sure?\"\n  end")
    assert_operator animated.index(".with_animation("), :<, animated.index(".with_priority(3)"),
                    "a dialog animates its box, inside the deferred layer, not the layer itself"
    assert_refused(app_src("view :Main do\n  overlay at: :middle do\n    text \"x\"\n  end\nend"), "at: takes :top_left")
    assert_refused(app_src("view :Main do\n  dialog do\n    text \"x\"\n  end\nend"), "`dialog on_close: :action do")
  end

  def test_tooltip_spinner_pulse_and_upload
    main = main_of("  column do\n    text \"a\", tooltip: \"tip\"\n    text \"b\", tooltip: { text: \"t\", bg: @count }\n" \
                   "    spinner size: 20\n    text \"c\", pulse: true\n    upload \"Pick\", on_pick: :take\n  end",
                   "action :take, path: :string do\nend\n")
    assert_includes main, "TooltipView::build(__t.clone(), __bg, __fg, cx)"
    assert_includes main, "(String::from(\"t\"), (st.count) as u32, 0xfafafa)"
    assert_includes main, "Animation::new(std::time::Duration::from_millis(1000)).repeat()"
    assert_includes main, "let mut arc = gpui::PathBuilder::stroke(px(2.0));"
    assert_includes main, ".with_animation(\"p"
    assert_includes main, "cx.prompt_for_paths(PathPromptOptions { files: true, directories: false, multiple: false, prompt: None });"
    assert_includes main, "s.take(path, cx)"
    assert_includes files(app_src("view :Main do\n  text \"a\", tooltip: \"t\"\nend"))["store/src/lib.rs"], "pub struct TooltipView"
    refute_includes files(app_src("view :Main do\n  text \"a\"\nend"))["store/src/lib.rs"], "TooltipView"
    assert_refused(app_src("view :Main do\n  text \"a\", pulse: 1\nend"), "pulse: takes true")
    assert_refused(app_src("view :Main do\n  text \"a\", tooltip: { txt: \"t\" }\nend"), "tooltip: takes text:, bg: and color:")
    assert_refused(app_src("view :Main do\n  upload \"Pick\", on_pick: :bump\nend"), "on_pick: runs an action taking the path")
  end

  def test_oat_styles_borders_weight_alpha_and_appear
    main = main_of("  text \"a\", border_l: 8, border_b: 1, weight: :semibold, bg: @count, bg_alpha: 20, appear: true")
    assert_includes main, ".border_l_8()"
    assert_includes main, ".border_b_1()"
    assert_includes main, ".font_weight(gpui::FontWeight::SEMIBOLD)"
    assert_includes main, "let mut c = rgb(st.count as u32);\n"
    assert_includes main, "c.a = ((20i64) as f32 / 100.0).clamp(0.0, 1.0);"
    assert_includes main, "Animation::new(std::time::Duration::from_millis(300)), |el, t| {"
    assert_refused(app_src("view :Main do\n  text \"a\", border_l: 9\nend"), "border_l: takes a width in pixels, 0 to 8")
    assert_refused(app_src("view :Main do\n  text \"a\", weight: :heavy\nend"), "weight: takes :normal")
    assert_refused(app_src("view :Main do\n  text \"a\", appear: 1\nend"), "appear: takes true")
  end

  def test_form_items_checkbox_radio_text_area_slider
    f = files(stored_app("view :Main do\n  column do\n    row toggle: :flag do\n      icon :check, size: 14, color: @color\n    end\n" \
                         "    row set: [:font, \"Mono\"] do\n      icon :dot\n    end\n    text_area bind: :note, rows: 4\n" \
                         "    slider bind: :color, min: 0, max: 10, thumb: @color\n  end\nend").sub("field :note, :string",
                                                                                                "field :note, :string\n    field :flag, :bool"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, "let v = !this.store.read(cx).state.flag;"
    assert_includes main, "let v = String::from(\"Mono\");"
    assert_includes main, "p.line_to(at(9.0, 17.0));"
    assert_includes main, "let mut p = gpui::PathBuilder::fill();"
    assert_includes main, "TextArea::new(\"\", text, 4, change, cx)"
    assert_includes main, "self.area_0.update(cx, |a, _| a.sync(&__v));"
    assert_includes main, "cx.new(|cx| Slider::new(emit, cx))"
    assert_includes main, "(st.color, 0i64, 10i64, 2565930i64, st.color, )", "the slider component's props, default track included"
    assert_includes main, "self.comp_0.update(cx, |c, cx| c.sync(__p.0, __p.1, __p.2, __p.3, __p.4, cx));"
    assert_includes f["store/src/slider.rs"], "pub struct Slider {", "the slider is the library component, emitted"
    assert_includes f["state/src/lib.rs"], "pub fn __set_flag(&mut self, v: bool) -> Changes {"
    assert f.key?("store/src/text_area.rs") && f.key?("store/src/slider.rs")
    assert_includes f["app/src/main.rs"], "t_store::text_area::bind_keys(cx);"
    v = ->(el) { stored_app("view :Main do\n  #{el}\nend") }
    assert_refused(v.("row toggle: :note do\n    text \"x\"\n  end"), "toggle: needs a bool field; `note` is string")
    assert_refused(v.("row set: [:color, @color] do\n    text \"x\"\n  end"), "set: takes a literal value")
    assert_refused(v.("row toggle: :flag, on_click: :paint do\n    text \"x\"\n  end"), "one of `on_click:`, `toggle:` and `set:`")
    assert_refused(v.("icon :star"), "`icon :name` takes one of :check")
    assert_refused(v.("text_area bind: :color"), "`text_area` binds a string field")
  end

  def test_escape_closes_a_dialog
    main = main_of("  dialog on_close: :bump do\n    text \"sure?\"\n  end")
    assert_includes main, "if !(__e.keystroke.key == \"escape\") {"
    assert_includes main, ".track_focus(&self.dialog_focus_0)"
    assert_includes main, "_window.focus(&self.dialog_focus_0);"
    assert_includes main, "dialog_focus_0: cx.focus_handle(),"
  end

  def test_after_runs_an_action_later
    src = app_src("view :Main do\n  text \"x\"\nend\naction :later do\n  after(500, :bump)\nend")
    f = files(src)
    assert_includes f["state/src/lib.rs"], "self.__after.push(((500i64).max(0) as u64, AfterAction::Bump));"
    assert_includes f["state/src/lib.rs"], "pub enum AfterAction {"
    assert_includes f["store/src/lib.rs"], "cx.background_executor().timer(std::time::Duration::from_millis(ms))"
    assert_includes f["store/src/lib.rs"], "AfterAction::Bump => self.bump(cx),"
    refute_includes files(app_src("view :Main do\n  text \"x\"\nend"))["state/src/lib.rs"], "AfterAction"
    assert_refused(app_src("view :Main do\n  text \"x\"\nend\naction :later do\n  after(5, :later2)\nend"), "unknown action `later2`")
    assert_refused(app_src("view :Main do\n  text \"x\"\nend\naction :set, n: :i64 do\nend\naction :later do\n  after(5, :set)\nend"),
                   "`after` runs an action with no arguments")
    assert_refused(app_src("view :Main do\n  text \"x\"\nend\ninit do\n  after(5, :bump)\nend"), "runs only in an action")
  end

  def test_a_select_menu_takes_the_theme
    main = files(stored_app("view :Main do\n  select bind: :font, options: [\"a\"], menu: { bg: @color, item_hover: @color }\nend"))["views/main/src/lib.rs"]
    assert_includes main, "let __hover = rgb((st.color) as u32);"
    assert_includes main, ".bg(rgb(st.color as u32))"
    refute_includes main, ".bg(rgb(0x18181b))"
    assert_refused(stored_app("view :Main do\n  select bind: :font, options: [\"a\"], menu: 3\nend"), "menu: takes styles")
  end

  def test_bind_refusals
    v = ->(el) { stored_app("view :Main do\n  #{el}\nend") }
    assert_refused(v.("color_picker bind: :colr"), "unknown state `colr`; did you mean `color`?")
    assert_refused(v.("color_picker bind: :twice"), "`color_picker` binds a field, and `twice` is a derive")
    assert_refused(v.("color_picker bind: :font"), "`color_picker` binds a i64 field; `font` is string")
    assert_refused(v.("select bind: :color, options: [\"a\"]"), "`select` binds a string field; `color` is i64")
    assert_refused(v.("select bind: :font"), "options: takes :system_fonts, `data_files(\"folder\", \".ext\")`, a binding's list (`Midi.outputs`) or a list of strings")
    assert_refused(v.("select options: [\"a\"]"), "`select` takes `bind: :field`")
  end

  def theme_app(view, theme: "theme do\n    color :primary, 0xe5e5e5\n    size :radius, 4\n    font :sans, \"Inter\"\n  end")
    app_src("#{theme}\nview :Main do\n  #{view}\nend")
  end

  def test_theme_tokens_are_fields_views_name_by_symbol
    f = files(theme_app("text \"x\", bg: :primary, color: (@count > 0 ? :primary : 0x000000), rounded: :radius, " \
                        "p: :radius, text_size: :lg, font: :sans, hover: { bg: :primary }"))
    main = f["views/main/src/lib.rs"]
    assert_includes main, ".bg(rgb(st.primary as u32))"
    assert_includes main, ".text_color(rgb((if (st.count > 0i64) { st.primary } else { 0i64 }) as u32))"
    assert_includes main, ".rounded(px((st.radius) as f32))"
    assert_includes main, ".p(px((st.radius) as f32))"
    assert_includes main, ".text_lg()", "a keyword symbol keeps its scale meaning"
    assert_includes main, ".font_family(st.sans.clone())"
    assert_includes main, "FieldMask::of(&[F_PRIMARY, F_COUNT, F_RADIUS, F_SANS])", "a token read is a dep of the view"
    state = f["state/src/lib.rs"]
    assert_includes state, "primary: 15066597i64,"
    assert_includes state, "pub const STORED: FieldMask = FieldMask::EMPTY;"
    stored = files(theme_app("text \"x\"", theme: "theme stored: true do\n    color :primary, 1\n  end"))
    assert_includes stored["state/src/lib.rs"], "pub const STORED: FieldMask = F_PRIMARY;"
  end

  def test_theme_tokens_are_written_and_bound_like_fields
    theme = "theme do\n    color :primary, 0xe5e5e5\n  end\n  action :reset do\n    @primary = 0x111111\n  end"
    f = files(theme_app("color_picker bind: :primary", theme: theme))
    assert_includes f["views/main/src/lib.rs"], "s.__set_primary(v, cx)"
    assert_includes f["state/src/lib.rs"], "self.primary = __v;"
  end

  def test_theme_refusals
    assert_refused(theme_app("text \"x\", bg: :radius"), "`:radius` is a size token, and this takes a color")
    assert_refused(theme_app("text \"x\", rounded: :primary"), "`:primary` is a color token, and this takes a size")
    assert_refused(theme_app("text \"x\", font: :primary"), "`:primary` is a color token, and this takes a font")
    assert_refused(theme_app("text \"x\", bg: :primry"), "`:primry` is not a theme token; did you mean `primary`?")
    assert_refused(theme_app("text \"x\"", theme: "theme do\n    size :lg, 4\n  end"), "a size token cannot be named `lg`")
    assert_refused(theme_app("text \"x\"", theme: "theme do\n    colr :a, 1\n  end"), "unknown `colr` in `theme`")
    assert_refused(theme_app("text \"x\"", theme: "theme do\n    color :a, \"red\"\n  end"), "a color token's value is an integer literal")
    assert_refused(theme_app("text \"x\"", theme: "theme do\n    color :count, 1\n  end"), "`count` is declared twice in state")
    two = "theme do\n    color :a, 1\n  end\n  theme do\n    color :b, 1\n  end"
    assert_refused(theme_app("text \"x\"", theme: two), "only one `theme` block")
  end

  def test_a_select_lists_data_files_and_runs_on_change
    src = stored_app("view :Main do\n  select bind: :note, options: data_files(\"themes\", \".json\"), on_change: :open\nend\n" \
                     "action :open, name: :string do\n  load(data_path(\"themes/\#{name}.json\"))\nend")
    f = files(src)
    main = f["views/main/src/lib.rs"]
    assert_includes main, "select_options_0: data_files(APP_NAME, \"themes\", \".json\")"
    assert_includes main, "this.select_options_0 = data_files(APP_NAME, \"themes\", \".json\");", "re-read when the list opens"
    assert_includes main, "{ s.__set_note(v.clone(), cx); s.open(v, cx); }"
    assert_includes f["state/src/rt.rs"], "pub fn data_files(app: &str, dir: &str, ext: &str) -> Vec<String> {"
    v = ->(el) { stored_app("view :Main do\n  #{el}\nend") }
    assert_refused(v.("select bind: :note, options: data_files(\"themes\")"), "`data_files(\"folder\", \".ext\")` takes a folder")
    assert_refused(v.("select bind: :note, options: [\"a\"], on_change: :paint"), "on_change: runs an action taking the picked value")
  end
end

