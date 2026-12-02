# frozen_string_literal: true

require "test_helper"

# Laws are properties of the state, compiled into the state crate's tests. test_e2e runs the example's with cargo.
class TestLaws < Minitest::Test
  include GpuiTest

  def law_app(laws) = app_src("view :Main do\n  text \"x\"\nend\naction :rename, n: :i64 do\n  @count = n\nend\n#{laws}")

  def test_laws_compile_into_the_state_crate
    src = law_app("law :bump_counts do\n  bump\n  @count == 1\nend\n" \
                  "law :rename_sets, forall: :Item, cases: 8 do |id|\n  rename id\n  @count == id\nend")
    files = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files
    state = files["state/src/lib.rs"]
    assert_includes state, "#[cfg(test)]\nmod laws {"
    assert_includes state, "fn law_bump_counts() -> Result<bool, String> {\n        let mut st = State::new();\n        st.bump();"
    assert_includes state, "fn law_rename_sets(id: i64) -> Result<bool, String> {"
    assert_includes state, "st.rename(id);"
    assert_includes state, "GPUI_DSL_SEED"
    assert_includes files["state/Cargo.toml"], "[dev-dependencies]\nproptest.workspace = true"
    refute_includes GpuiDsl::Emitter.new(compile_src(law_app("")), "t.rbst").files["state/Cargo.toml"], "proptest"
  end

  def test_law_refusals
    assert_refused(law_app("law :x do\n  bump\nend"), "ends in a bool")
    assert_refused(law_app("law :x do\n  @count = 3\n  true\nend"), "state is written by actions")
    assert_refused(law_app("law :x do\n  rename\n  true\nend"), "`rename` takes 1 argument(s), got 0")
    assert_refused(law_app("law :x, forall: :Itm do |id|\n  true\nend"), "`Itm` is not one; did you mean `Item`?")
    assert_refused(law_app("law :x, forall: :Item do |nam|\n  true\nend"), "`nam` is not a field of Item")
    assert_refused(law_app("law :x do\n  true\nend\nlaw :x do\n  true\nend"), "duplicate law `x`")
    assert_refused(law_app("law :x, cases: 4 do\n  true\nend"), "`cases:` needs `forall:`")
    assert_refused(law_app("law :X do\n  true\nend"), "snake_case")
  end
end
