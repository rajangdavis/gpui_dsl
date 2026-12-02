# frozen_string_literal: true

require "test_helper"

# `partial`: one element with parameters, expanded at each use at compile time; and `with:` on a container, props for
# every component inside it that declares them.
class TestPartials < Minitest::Test
  include GpuiTest

  DIAL = <<~RUBY
    component :Dial do
      prop :value, :i64
      prop :label, :string, default: ""
      prop :ring, :i64, default: 0
      emits :i64
      on_mouse_down do |x|
        emit 1
      end
      div w: 10, h: 10, bg: ring do
        text label
      end
    end
    action :turn, cc: :i64, v: :i64 do
      @count = cc + v
    end
  RUBY

  def files(src) = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files

  def with_dial(rest) = app_src("#{DIAL}#{rest}")

  PARTIAL = <<~RUBY
    partial :cc_dial do |cc, label, ring: 0x111111|
      dial value: @count + cc, label: "#{'#{label}'}!", ring: ring, on_change: [:turn, cc]
    end
  RUBY

  def test_a_partial_expands_with_its_arguments
    main = files(with_dial("#{PARTIAL}view :Main do\n  column do\n    cc_dial 22, \"Mix\"\n    cc_dial 7, \"Tone\", ring: @count\n  end\nend"))["views/main/src/lib.rs"]
    assert_includes main, "s.turn(22i64, v, cx)", "a parameter stands where on_change: needs a literal"
    assert_includes main, "s.turn(7i64, v, cx)"
    assert_includes main, "rb_add(st.count, 22i64)", "a parameter in an expression"
    assert_includes main, "\"Mix\"", "a parameter inside interpolation"
    assert_includes main, "1118481i64", "an option's default"
  end

  def test_partial_refusals
    use = ->(call) { with_dial("#{PARTIAL}view :Main do\n  #{call}\nend") }
    assert_refused(use.("cc_dial 22"), "`cc_dial cc, label, ring: 0x111111`: 2 value(s) then options, got 1")
    assert_refused(use.("cc_dial 22, \"Mix\", rang: 1"), "`cc_dial` has no option `rang`; did you mean `ring`?")
    assert_refused(use.("cc_dial \"x\", \"Mix\""), "expected i64")
    two = PARTIAL.sub("  dial value", "  text \"a\"\n  dial value")
    assert_refused(with_dial("#{two}view :Main do\n  text \"x\"\nend"), "a partial holds exactly one element")
  end

  def test_with_hands_props_to_the_components_inside
    view = "view :Main do\n column do\n  column with: { ring: @count } do\n    row do\n      dial value: 1\n      dial value: 2, ring: 5\n    end\n    " \
           "column with: { ring: 9 } do\n      dial value: 3\n    end\n  end\n  dial value: 4\n end\nend"
    main = files(with_dial(view))["views/main/src/lib.rs"]
    assert_includes main, "(1i64, String::from(\"\"), st.count, )", "taken from the container, at any depth"
    assert_includes main, "(2i64, String::from(\"\"), 5i64, )", "an explicit prop wins"
    assert_includes main, "(3i64, String::from(\"\"), 9i64, )", "the nearest container wins"
    assert_includes main, "(4i64, String::from(\"\"), 0i64, )", "outside the container, the default"
    assert_refused(with_dial("view :Main do\n  column with: 3 do\n    dial value: 1\n  end\nend"), "with: takes props")
  end
end
