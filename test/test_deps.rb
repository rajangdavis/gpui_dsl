# frozen_string_literal: true

require "test_helper"

# The dependency analysis is the part GPUI leaves to the application author: which view re-renders on which
# write. These pin it for the inbox example.
class TestDeps < Minitest::Test
  include GpuiTest

  def setup
    @p = GpuiDsl.compile(INBOX)
  end

  def test_the_sidebar_reads_the_keys_and_what_its_filter_reads
    d = @p.views["Sidebar"].deps
    assert_equal Set["threads", "unread_only"], d.fields
    assert_equal Set["unread", "id"], d.items["threads"], "the filter reads `unread` and the sort `id`; the rows read the rest"
  end

  def test_the_badge_reads_its_props_and_its_props_read_the_derive
    assert_equal false, @p.views["UnreadBadge"].deps.state?
    site = @p.views["Sidebar"].child_sites.first
    assert_equal "UnreadBadge", site.view.name
    assert_equal Set["unread_count"], site.props_deps.fields
  end

  def test_a_row_reads_its_own_item_and_nothing_else
    d = @p.views["ThreadRow"].deps
    assert_equal Set["title", "unread", "id"], d.own
    assert_equal false, d.state?, "a row with no state reads needs no subscription of its own"
  end

  # `@items[k].name` reads one item by key: a missing key reads the empty value, `key?` tells.
  def test_a_keyed_read_depends_on_the_keys_and_that_field
    src = app_src("view :Main do\n  text (@items.key?(@count) ? @items[@count].name : \"none\")\nend")
    p = compile_src(src)
    d = p.views["Main"].deps
    assert_equal Set["items", "count"], d.fields
    assert_equal Set["name"], d.items["items"]
    main = GpuiDsl::Emitter.new(p, "t.rbst").files["views/main/src/lib.rs"]
    assert_includes main, "st.items.get(&st.count).is_some()"
    assert_includes main, "st.items.get(&st.count).map(|__r| __r.name.clone()).unwrap_or_default()"
    assert_refused(app_src("view :Main do\n  text @items[1].nam\nend"), "Item has no field `nam`; did you mean `name`?")
    assert_refused(app_src("view :Main do\n  text @items[\"a\"].name\nend"), "expected i64, got string")
    assert_refused(app_src("view :Main do\n  text @items[1].to_s\nend"), "Item has no field `to_s`")
  end

  # A view inside a row takes props from the row's item: the props closure looks the item up by the row's key.
  def test_props_inside_a_row_read_its_item
    src = app_src("view :Main do\n  column do\n    @items.each do |i|\n      item_row i\n    end\n  end\nend\n" \
                  "view :ItemRow, row: :items do |it|\n  row h: 24 do\n    label value: it.name, n: @count\n  end\nend\n" \
                  "view :Label, props: { value: :string, n: :i64 } do\n  text value\nend")
    p = compile_src(src)
    site = p.views["ItemRow"].child_sites.first
    assert site.keyed
    assert_equal Set["count"], site.props_deps.fields
    assert_equal Set["name"], site.props_deps.items["items"]
    row = GpuiDsl::Emitter.new(p, "t.rbst").files["views/item_row/src/lib.rs"]
    assert_includes row, "let __key = key.clone();"
    assert_includes row, "Box::new(move |st: &State| {"
    assert_includes row, "let __item = st.items.get(&__key).unwrap_or(&__none);"
    assert_includes row, "LabelProps { value: __item.name.clone(), n: st.count }"
    plain = compile_src(src.sub("value: it.name", "value: \"x\"")).views["ItemRow"].child_sites.first
    refute plain.keyed, "props that do not read the item need no key"
  end

  # The shown keys (a filter and sort over 3,000 threads) are recomputed only after a change that touches what they
  # read, not on every render: a hover or a row's own change re-renders the sidebar without the pass.
  def test_the_sidebar_caches_its_shown_keys
    site = @p.views["Sidebar"].each_sites.first
    assert_equal Set["threads", "unread_only"], site.keys_deps.fields
    assert_equal Set["unread", "id"], site.keys_deps.items["threads"]
    sidebar = GpuiDsl::Emitter.new(@p, INBOX).files["views/sidebar/src/lib.rs"]
    assert_includes sidebar, "keys_stale_0: true,"
    assert_includes sidebar, "if self.keys_stale_0 {"
    assert_includes sidebar, "self.keys_stale_0 = false;"
    assert_includes sidebar, "if ch.touches(&Deps { fields: FieldMask::of(&[F_UNREAD_ONLY, F_THREADS]), threads: THREAD_UNREAD | THREAD_ID }) {\n" \
                             "                this.keys_stale_0 = true;"
  end

  def test_the_derive_reads_the_list_and_one_item_field



    d = @p.derives.first
    assert_equal "unread_count", d.slot.name
    assert_equal Set["threads"], d.deps.fields
    assert_equal Set["unread"], d.deps.items["threads"]
  end

  def test_each_site_owns_keyed_rows
    site = @p.views["Sidebar"].each_sites.first
    assert_equal "threads", site.list.name
    assert_equal "ThreadRow", site.row_view.name
  end

  # A row that reads state besides its item is notified by the list's owner, which holds the only subscription:
  # N rows cost one callback per change, not N.
  def test_rows_that_read_state_are_notified_through_the_owner
    src = app_src("view :Main do\n  column do\n    @items.each do |i|\n      item_row i\n    end\n  end\nend\n" \
                  "view :ItemRow, row: :items do |item|\n  row h: 20 do\n    text \"#{'#{item.name}'} #{'#{@count}'}\"\n  end\nend")
    files = GpuiDsl::Emitter.new(compile_src(src), "t.rbst").files
    row = files["views/item_row/src/lib.rs"]
    assert_includes row, "const OWN: Deps = Deps { fields: F_COUNT, items: 0 };"
    assert_includes row, "pub const DEPS: Deps = OWN;"
    refute_includes row, "cx.subscribe", "a row does not subscribe on its own"
    assert_includes files["views/main/src/lib.rs"], "if ch.touches(&views.item_row.deps) {"
    assert_includes files["app/src/main.rs"], "deps: t_view_item_row::DEPS"
  end

  # Filters and the sort key compile into the owner's render, and what they read becomes the owner's deps.
  def test_a_filtered_sorted_list_computes_its_keys_in_the_owner
    src = app_src("view :Main do\n  column do\n    @items.reject { |i| i.done }.select { |i| i.id > @count }" \
                  ".sort_by { |i| i.name }.each do |i|\n      item_row i\n    end\n  end\nend\n" \
                  "view :ItemRow, row: :items do |item|\n  row h: 20 do\n    text item.name\n  end\nend")
    p = compile_src(src)
    d = p.views["Main"].deps
    assert_equal Set["items", "count"], d.fields
    assert_equal Set["done", "id", "name"], d.items["items"]
    main = GpuiDsl::Emitter.new(p, "t.rbst").files["views/main/src/lib.rs"]
    assert_includes main, ".filter(|i| !(i.done))"
    assert_includes main, ".filter(|i| (i.id > st.count))"
    assert_includes main, "let __key = |i: &Item| i.name.clone();"
  end

  # Apps with >128 state slots widen FieldMask to [u64; N] (no 128-slot ceiling).
  def test_more_than_128_state_slots
    fields = (0...134).map do |i|
      stored = (i == 0 || i == 130) ? ", stored: true" : ""
      "  field :f#{i}, :i64, default: 0#{stored}"
    end.join("\n")
    src = <<~RUBY
      ui "wide" do
        state do
      #{fields}
          derive :sum_edge, :i64 do
            @f0 + @f63 + @f64 + @f127 + @f128 + @f133
          end
        end
        action :bump_128 do
          @f128 = @f128 + 1
        end
        view :Main do
          text @sum_edge.to_s
        end
        window :Main
      end
    RUBY
    p = compile_src(src)
    assert_equal 135, p.app.slots.size
    state = GpuiDsl::Emitter.new(p, "wide.rbst").files["state/src/lib.rs"]
    assert_includes state, "pub const MASK_WORDS: usize = 3;"
    assert_includes state, "pub const F_F0: FieldMask = FieldMask::bit(0);"
    assert_includes state, "pub const F_F63: FieldMask = FieldMask::bit(63);"
    assert_includes state, "pub const F_F64: FieldMask = FieldMask::bit(64);"
    assert_includes state, "pub const F_F127: FieldMask = FieldMask::bit(127);"
    assert_includes state, "pub const F_F128: FieldMask = FieldMask::bit(128);"
    assert_includes state, "pub const F_SUM_EDGE: FieldMask = FieldMask::bit(134);"
    assert_includes state, "pub const STORED: FieldMask = FieldMask::of(&[F_F0, F_F130]);"
    assert_includes state, "pub const D_SUM_EDGE: Deps = Deps { fields: FieldMask::of(&[F_F0, F_F63, F_F64, F_F127, F_F128, F_F133]) };"
  end
end
