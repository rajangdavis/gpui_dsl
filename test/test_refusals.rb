# frozen_string_literal: true

require "test_helper"

class TestRefusals < Minitest::Test
  include GpuiTest

  MAIN = "view :Main do\n  text \"hi\"\nend"

  def test_the_minimal_app_compiles
    compile_src(app_src(MAIN))
  end

  def test_errors_name_file_line_and_column
    err = assert_refused(app_src("view :Main do\n  text @cuont.to_s\nend"), "unknown state `@cuont`; did you mean `count`?")
    assert_match(/\At\.rbst:\d+:\d+: /, err.message)
  end

  def test_a_derive_is_not_written
    src = app_src("#{MAIN}\naction :x do\n  @n = 1\nend").sub("list :items", "derive :n, :i64 do\n @count\n end\n list :items")
    assert_refused(src, "`@n` is a derive")
  end

  def test_a_derive_reads_only_earlier_derives
    src = app_src(MAIN).sub("list :items", "derive :a, :i64 do\n @b\n end\n derive :b, :i64 do\n 1\n end\n list :items")
    assert_refused(src, "derive `a` reads `@b`, which is not declared before it")
  end

  def test_the_key_field_is_not_written
    assert_refused(app_src("#{MAIN}\naction :x, id: :i64 do\n  @items[id].id = 2\nend"), "`id` is the key of Item")
  end

  def test_unknown_style_suggests
    assert_refused(app_src("view :Main do\n  column :items_centre do\n  end\nend"), "did you mean `items_center`?")
  end

  def test_spacing_is_from_the_scale
    assert_refused(app_src("view :Main do\n  column p: 7 do\n  end\nend"), "p: takes one of")
  end

  def test_a_row_view_is_used_inside_each
    src = app_src("view :Main do\n  column do\n    item_row\n  end\nend\nview :ItemRow, row: :items do |item|\n  text item.name\nend")
    assert_refused(src, "`item_row` is a row view")
  end

  def test_each_needs_a_row_view_of_that_list
    src = app_src("view :Main do\n  column do\n    @items.each do |i|\n      other i\n    end\n  end\nend\nview :Other, props: { n: :i64 } do\n  text n.to_s\nend")
    assert_refused(src, "`other` is not a row view of `items`")
  end

  # Props read the state, literals and, in a row view, the row's item (test_deps); nothing else is in scope.
  def test_props_read_only_state_literals_and_the_row_item
    src = app_src("view :Main do\n  column do\n    @items.each do |i|\n      item_row i\n    end\n  end\nend\n" \
                  "view :ItemRow, row: :items do |item|\n  column h: 24 do\n    badge n: other.name.size\n  end\nend\n" \
                  "view :Badge, props: { n: :i64 } do\n  text n.to_s\nend")
    assert_refused(src, "unknown name `other`")
  end

  def test_a_row_view_root_has_a_height
    src = app_src("view :Main do\n  column do\n    @items.each do |i|\n      item_row i\n    end\n  end\nend\n" \
                  "view :ItemRow, row: :items do |item|\n  row do\n    text item.name\n  end\nend")
    assert_refused(src, "a row view's root needs a height")
  end

  def test_a_virtual_list_is_its_containers_only_child_and_scrolls_itself
    row = "view :ItemRow, row: :items do |item|\n  row h: 20 do\n    text item.name\n  end\nend"
    each = "    @items.each virtual: true do |i|\n      item_row i\n    end\n"
    assert_refused(app_src("view :Main do\n  column do\n#{each}    text \"x\"\n  end\nend\n#{row}"),
                   "a `virtual: true` list fills its container, so it is the container's only child")
    assert_refused(app_src("view :Main do\n  column scroll: :y do\n#{each}  end\nend\n#{row}"),
                   "a `virtual: true` list scrolls itself; drop `scroll:`")
    assert_refused(app_src("view :Main do\n  column do\n    @items.each fast: true do |i|\n      item_row i\n    end\n  end\nend\n#{row}"),
                   "`each` takes only `virtual: true`")
    assert_refused(app_src("view :Main do\n  column do\n    @items.each scroll_to: @count do |i|\n      item_row i\n    end\n  end\nend\n#{row}"),
                   "`scroll_to:` is for a `virtual: true` list")
  end

  def test_a_filtered_list_takes_blocks_and_one_sort_key
    row = "view :ItemRow, row: :items do |item|\n  row h: 20 do\n    text item.name\n  end\nend"
    each = ->(chain) { app_src("view :Main do\n  column do\n    #{chain}.each do |i|\n      item_row i\n    end\n  end\nend\n#{row}") }
    assert_refused(each.("@items.sort_by { |i| i.id }.sort_by { |i| i.name }"), "sort by one key")
    assert_refused(each.("@items.select(:done)"), "`select` takes a block")
    assert_refused(each.("@items.select { |i| i.name }"), "expected bool, got string")
    assert_refused(each.("@count.select { |i| i }"), "`each` runs over a state list")
  end

  def test_hover_takes_plain_styles
    assert_refused(app_src("view :Main do\n  text \"x\", hover: 3\nend"), "hover: takes styles")
    assert_refused(app_src("view :Main do\n  text \"x\", hover: { hover: { bg: 1 } }\nend"), "takes plain styles")
    assert_refused(app_src("view :Main do\n  text \"x\", hover: { bgg: 1 }\nend"), "unknown style `bgg:`")
    files = GpuiDsl::Emitter.new(compile_src(app_src("view :Main do\n  text \"x\", hover: { bg: 0x45475a }\nend")), "t.rbst").files
    assert_includes files["views/main/src/lib.rs"], ".hover(|s| s\n"
  end

  # An action runs another by name; their changes merge. Running itself, directly or through others, is refused.
  def test_an_action_runs_another
    view = "view :Main do\n  text \"x\"\nend\n"
    src = app_src("#{view}action :set, n: :i64 do\n  @count = n\nend\naction :twice do\n  bump\n  set @count + 1\nend")
    state = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files["state/src/lib.rs"]
    assert_includes state, "self.settle(&mut __ch);\n        __ch.merge(self.bump());", "derives settle first, so the other action reads them current"
    assert_includes state, "__ch.merge(self.set("
    assert_includes state, "pub fn merge(&mut self, other: Changes) {"
    assert_refused(app_src("#{view}action :again do\n  again\nend"), "an action cannot run itself")
    assert_refused(app_src("#{view}action :a do\n  b\nend\naction :b do\n  a\nend"), "runs itself through")
    assert_refused(app_src("#{view}action :x do\n  bump 1\nend"), "`bump` takes 0 argument(s), got 1")
  end

  def test_a_key_binds_a_keystroke_to_an_action_without_arguments
    view = "view :Main do\n  text \"x\"\nend\n"
    assert_refused(app_src("#{view}key \"secondary-q\", :bmup"), "unknown action `bmup`; did you mean `bump`?")
    assert_refused(app_src("#{view}key \"hyper-q\", :bump"), "unknown modifier `hyper`")
    assert_refused(app_src("#{view}key \"secondary-q\", :bump\nkey \"secondary-q\", :bump"), "is bound twice")
    assert_refused(app_src("#{view}action :set, n: :i64 do\n  @count = n\nend\nkey \"secondary-q\", :set"),
                   "a key runs an action with no arguments; `set` takes 1")
    files = GpuiDsl::Emitter.new(compile_src(app_src("#{view}key \"secondary-q\", :bump")), "t.rbst").files
    assert_includes files["store/src/lib.rs"], "gpui::actions!(t, [Bump]);"
    assert_includes files["views/main/src/lib.rs"], ".on_action(cx.listener(|this: &mut Main, _: &Bump,"
    assert_includes files["app/src/main.rs"], "KeyBinding::new(\"secondary-q\", t_store::Bump, None),"
  end

  def test_held_keeps_a_bool_field_true_while_a_modifier_is_down
    view = "view :Main do\n  text \"x\"\nend\n"
    state = "state do\n  field :cmd_down, :bool\nend\n"
    assert_refused(app_src("#{view}held \"hyper\", into: :count"), "unknown modifier `hyper`")
    assert_refused(app_src("#{view}held \"secondary\", into: :nope"), "unknown state `@nope`")
    assert_refused(app_src("#{view}held \"secondary\", into: :count"), "`held` writes a `:bool` field of the state; `count` is not one")
    assert_refused(app_src("#{view}#{state}held \"secondary\", into: :cmd_down\nheld \"secondary\", into: :cmd_down"), "is held into a field twice")
    files = GpuiDsl::Emitter.new(compile_src(app_src("#{view}#{state}held \"secondary\", into: :cmd_down")), "t.rbst").files
    assert_includes files["views/main/src/lib.rs"], ".on_modifiers_changed(cx.listener(|this: &mut Main, ev: &gpui::ModifiersChangedEvent,"
    assert_includes files["views/main/src/lib.rs"], "let down = ev.modifiers.secondary();\n                this.store.update(cx, |s, cx| s.__set_cmd_down(down, cx));"
    assert_includes files["app/src/main.rs"], "view.read(cx).focus.focus(window);"
  end

  def test_typed_hands_the_characters_of_a_key_press_to_an_action_taking_a_string
    view = "view :Main do\n  text \"x\"\nend\n"
    add = "action :add, s: :string do\n  @count = @count + s.size\nend\n"
    assert_refused(app_src("#{view}typed :ad"), "unknown action `ad`")
    assert_refused(app_src("#{view}typed :bump"), "`typed` runs an action taking the characters typed, one `:string`; `bump` does not")
    assert_refused(app_src("#{view}#{add}typed :add\ntyped :add"), "only one `typed`")
    files = GpuiDsl::Emitter.new(compile_src(app_src("#{view}#{add}typed :add")), "t.rbst").files
    assert_includes files["views/main/src/lib.rs"], ".on_key_down(cx.listener(|this: &mut Main, ev: &gpui::KeyDownEvent,"
    assert_includes files["views/main/src/lib.rs"], "this.store.update(cx, |s, cx| s.add(text, cx));"
    assert_includes files["app/src/main.rs"], "view.read(cx).focus.focus(window);"
  end

  def test_a_text_input_submits_to_an_action_taking_the_text
    ti = ->(args) { app_src("action :add, title: :string do\n  @count = @count + title.size\nend\nview :Main do\n  column do\n    text_input #{args}\n  end\nend") }
    assert_refused(ti.("placeholder: \"x\""), "`text_input placeholder:")
    assert_refused(ti.("on_submit: :bump"), "runs an action taking the text, one `:string`; `bump` takes nothing")
    assert_refused(ti.("on_submit: :ad"), "unknown action `ad`")
    assert_refused(ti.("on_submit: :add, placeholder: 3"), "placeholder: takes a string literal")
    files = GpuiDsl::Emitter.new(compile_src(ti.("on_submit: :add, placeholder: \"Title\", p: 2")), "t.rbst").files
    assert files.key?("store/src/text_input.rs"), "the runtime ships with an app that uses it"
    assert_includes files["store/Cargo.toml"], "unicode-segmentation.workspace = true"
    assert_includes files["views/main/src/lib.rs"], "s.add(text, cx)"
    assert_includes files["views/main/src/lib.rs"], "TextInput::new(\"Title\", submit, cx)"
    assert_includes files["app/src/main.rs"], "t_store::text_input::bind_keys(cx);"
    refute GpuiDsl::Emitter.new(compile_src(app_src("view :Main do\n  text \"x\"\nend")), "t.rbst").files.key?("store/src/text_input.rs")
  end

  def test_props_must_all_be_given
    src = app_src("view :Main do\n  column do\n    badge\n  end\nend\nview :Badge, props: { n: :i64 } do\n  text n.to_s\nend")
    assert_refused(src, "`badge` is missing `n:`")
  end

  def test_on_click_names_an_action_with_its_arguments
    assert_refused(app_src("view :Main do\n  button \"x\", on_click: :bmup\nend"), "unknown action `bmup`; did you mean `bump`?")
    assert_refused(app_src("view :Main do\n  button \"x\", on_click: [:bump, 1]\nend"), "`bump` takes 0 argument(s), got 1")
  end

  def test_types_do_not_mix_silently
    assert_refused(app_src("#{MAIN}\naction :x do\n  @count = 1.5\nend"), "expected i64, got f64")
    assert_refused(app_src("view :Main do\n  text (@count + 1.0).to_s\nend"), "convert with .to_f or .to_i")
  end

  def test_views_do_not_contain_each_other
    src = app_src("view :Main do\n  column do\n    a\n  end\nend\nview :A do\n  column do\n    b\n  end\nend\nview :B do\n  column do\n    a\n  end\nend")
    assert_refused(src, "views contain each other")
  end

  def test_the_window_view_takes_no_inputs
    src = app_src("view :Main, props: { n: :i64 } do\n  text n.to_s\nend")
    assert_refused(src, "the window's view takes no props")
  end

  def test_there_is_no_nil
    assert_refused(app_src("#{MAIN}\naction :x do\n  @count = nil\nend"), "there is no nil")
  end

  def test_a_label_cannot_read_the_window
    src = app_src("view :Main do\n  button \"x\", on_click: :bump, label: \"w \#{window_width}\"\nend")
    err = assert_refused(src, "`window_width` is the window's size, read only in a view's body")
    assert_match(/\At\.rbst:\d+:\d+: /, err.message)
  end

  def test_a_label_is_a_string
    assert_refused(app_src("view :Main do\n  button \"x\", on_click: :bump, label: 3\nend"), "label: takes a string")
  end

  def test_a_label_is_accepted_on_a_button
    compile_src(app_src("view :Main do\n  button \"x\", on_click: :bump, label: \"n \#{@count}\"\nend"))
  end

  def test_the_neutral_expression_compiler_has_no_gpui_strings
    refute File.read(File.join(ROOT, "lib/gpui_dsl/expr.rb")).include?("_window")
  end
end
