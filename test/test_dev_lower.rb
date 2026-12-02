# frozen_string_literal: true

require "test_helper"
require "json"

# The dev host's sending side: every view lowered to the frame format, only changed views sent, and what makes a
# save a rebuild instead of a patch.
class TestDevLower < Minitest::Test
  include GpuiTest

  MACROCOSM = File.expand_path("../../macrocosm_gpui/macrocosm.rbst", ROOT)
  ELEMENTS = %w[column row div text image if each view component select text_input paint].freeze
  BADGE = 'text "#{count} unread", text_size: :xl'

  def apps = [INBOX, MACROCOSM].select { |p| File.file?(p) }
  def source(path = INBOX) = File.read(path)
  def lower(path = INBOX, text: nil, cache: nil) = GpuiDsl::DevLower.lower(path, text: text, cache: cache)

  def nodes(tree, &blk)
    case tree
    when Hash
      blk.call(tree) if tree.key?("el")
      tree.each_value { |v| nodes(v, &blk) }
    when Array then tree.each { |v| nodes(v, &blk) }
    end
  end

  # `each virtual: true` keeps its flag, so the dev host scrolls the rows at their height (the inbox's thread list).
  def test_a_virtual_each_says_so
    eaches = []
    lower(INBOX).messages.each_value { |json| nodes(JSON.parse(json)) { |n| eaches << n if n["el"] == "each" } }
    assert(eaches.any? { |n| n["virtual"] == true }, "the inbox's thread list is virtual")
  end

  def test_every_view_lowers_to_one_ascii_message_and_a_root
    apps.each do |path|
      app = GpuiDsl.compile(path).app
      r = lower(path)
      app.views.each_value do |v|
        next if v.kind == :row # inlined where its list is shown

        msg = JSON.parse(r.messages.fetch("view:#{v.name}"))
        assert_equal "view", msg["k"], path
        assert_equal v.props.map(&:first), msg["props"], path
        assert msg["body"].key?("el"), "#{path}: #{v.name} has a body"
      end
      assert_equal({ "k" => "root", "name" => app.window.view }, JSON.parse(r.messages.fetch("root")), path)
      r.messages.each_value { |json| assert json.ascii_only?, "#{path}: ASCII only, so F0 and F7 cannot occur" }
    end
  end

  def test_partials_and_with_leave_nothing_for_the_host_to_resolve
    skip "no macrocosm_gpui beside gpui_dsl" unless File.file?(MACROCOSM)
    app = GpuiDsl.compile(MACROCOSM).app
    refute_empty app.partials
    r = lower(MACROCOSM)
    views = app.views.values.map(&:name)
    r.messages.each do |key, json|
      next if %w[root actions].include?(key)

      refute_includes json, "partial", key
      refute_includes json, '"with"', key
      nodes(JSON.parse(json)["body"]) do |n|
        assert_includes ELEMENTS, n["el"], key
        assert_includes views, n["name"], key if n["el"] == "view"
        assert_includes app.components.keys, n["name"], key if n["el"] == "component"
      end
    end
    assert_includes r.components, "Knob"
    # A partial's parameters are replaced by the call's arguments: the Hedra page has no `cc_knob` left, and its
    # knobs carry the literal action arguments.
    hedra = JSON.parse(r.messages.fetch("view:HedraPage"))
    knobs = []
    nodes(hedra["body"]) { |n| knobs << n if n["el"] == "component" && n["name"] == "Knob" }
    refute_empty knobs
    assert knobs.all? { |k| k["on_change"]["action"] == "turn" && k["on_change"]["args"].first.key?("i") }
  end

  def test_an_unchanged_set_sends_nothing
    apps.each do |path|
      a = lower(path)
      assert_empty GpuiDsl::DevLower.frames(a.messages, lower(path).messages), path
    end
  end

  def test_a_one_view_edit_sends_exactly_that_view
    old = lower
    edited = lower(text: source.sub(BADGE, 'text "#{count} unread!", text_size: :xl'))
    frames = GpuiDsl::DevLower.frames(old.messages, edited.messages)
    assert_equal 1, frames.size
    assert frames[0].start_with?("\xF0".b) && frames[0].end_with?("\xF7".b)
    body = JSON.parse(frames[0][1...-1])
    assert_equal "view", body["k"]
    assert_equal "UnreadBadge", body["name"]
    assert_equal :patch, GpuiDsl::DevLower.classify(old, edited, compiled: [])
  end

  def test_a_removed_view_sends_delete
    frames = GpuiDsl::DevLower.frames({ "view:A" => "{}", "view:B" => "{}", "root" => "r" }, { "view:A" => "{}", "root" => "r" })
    assert_equal 1, frames.size
    assert_equal({ "k" => "delete", "name" => "B" }, JSON.parse(frames[0][1...-1]))
  end

  def test_an_unsupported_construct_raises_with_its_line
    text = source.sub(BADGE, "#{BADGE}, tooltip: \"hi\"")
    err = assert_raises(GpuiDsl::DevLower::Error) { lower(text: text) }
    line = text.lines.index { |l| l.include?("tooltip: \"hi\"") } + 1
    assert_match(/\Adev: `tooltip:` is not supported in dev yet \(.*:#{line}\)\z/, err.message)
  end

  def test_toggle_and_set_lower_to_the_reserved_field_clicks
    toggled = lower(text: source.sub(BADGE, "column toggle: :unread_only do\n      text \"x\"\n    end")).messages.values.join
    assert_includes toggled, "\"on\":{\"click\":{\"action\":\"__toggle\",\"args\":[{\"s\":\"unread_only\"}]}}"
    set = lower(text: source.sub(BADGE, "column set: [:unread_only, true] do\n      text \"x\"\n    end")).messages.values.join
    assert_includes set, "\"on\":{\"click\":{\"action\":\"__set\",\"args\":[{\"s\":\"unread_only\"},{\"b\":true}]}}"
  end

  def test_transition_lowers_to_milliseconds_and_ease
    box = ->(spec) { "column w: (@unread_only ? 10 : 20), transition: #{spec} do\n      text \"x\"\n    end" }
    plain = lower(text: source.sub(BADGE, box.("120"))).messages.values.join
    assert_includes plain, "\"transition\":{\"ms\":120,\"ease\":\"ease_out\"}"
    full = lower(text: source.sub(BADGE, box.("{ ms: 300, ease: :ease_in_out }"))).messages.values.join
    assert_includes full, "\"transition\":{\"ms\":300,\"ease\":\"ease_in_out\"}"
  end

  def test_opacity_lowers_to_its_percentage
    faded = lower(text: source.sub(BADGE, "column opacity: (@unread_only ? 100 : 0), transition: 200 do\n      text \"x\"\n    end"))
    assert_includes faded.messages.values.join, "\"opacity\":{"
  end

  def test_svg_lowers_with_its_turn
    turned = lower(text: source.sub(BADGE, "svg \"x#{'#{@unread_only}'}.svg\", size: 14, rotate: 45.0")).messages.values.join
    assert_includes turned, "\"el\":\"svg\""
    assert_includes turned, "\"rotate\":{\"f\":45.0}"
  end

  def test_a_dialog_lowers_to_its_box_and_close_action
    shown = lower(text: source.sub(BADGE, "dialog on_close: :mark_all_read, w: 300 do\n      text \"sure?\"\n    end")).messages.values.join
    assert_includes shown, "\"el\":\"dialog\""
    assert_includes shown, "\"close\":{\"action\":\"mark_all_read\",\"args\":[]}"
    assert_includes shown, "\"value\":{\"s\":\"sure?\"}"
  end

  def test_a_program_that_fails_the_check_sends_nothing
    assert_raises(GpuiDsl::CompileError) { lower(text: source.sub("text_size: :xl", "text_size: :nope")) }
  end

  def test_outside_a_view_is_a_rebuild
    old = lower
    edited = lower(text: source.sub("@unread_only = !@unread_only", "@unread_only = true"))
    assert_equal :rebuild, GpuiDsl::DevLower.classify(old, edited, compiled: [])
    assert_equal :none, GpuiDsl::DevLower.classify(old, lower, compiled: [])
  end

  # A theme token's value is a message of its own, so a new value is one `token` frame and no rebuild. A new token, and
  # any token of a stored theme, is still a rebuild.
  def test_a_theme_token_value_is_a_patch
    theme = "theme do\n    color :primary, 0xe5e5e5\n    font :sans, \"Inter\"\n  end"
    app = ->(t) { lower("t.rbst", text: app_src("#{t}\nview :Main do\n  text \"x\", color: :primary\nend")) }
    sent = ->(a, b) { GpuiDsl::DevLower.frames(a.messages, b.messages).map { |f| JSON.parse(f[1...-1]) } }
    old = app.(theme)
    recolored = app.(theme.sub("0xe5e5e5", "0x112233"))
    assert_equal :patch, GpuiDsl::DevLower.classify(old, recolored, compiled: [])
    assert_equal [{ "k" => "token", "name" => "primary", "value" => 0x112233 }], sent.(old, recolored)
    assert_equal [{ "k" => "token", "name" => "sans", "value" => "Menlo" }], sent.(old, app.(theme.sub("Inter", "Menlo")))
    assert_equal :rebuild, GpuiDsl::DevLower.classify(old, app.(theme.sub("font", "color :accent, 1\n    font")), compiled: [])
    stored = app.(theme.sub("theme do", "theme stored: true do"))
    assert_empty stored.messages.keys.grep(/\Atoken:/)
    restored = app.(theme.sub("theme do", "theme stored: true do").sub("0xe5e5e5", "0x112233"))
    assert_equal :rebuild, GpuiDsl::DevLower.classify(stored, restored, compiled: [])
  end

  # The app's components are interpreted, so one the build lacks is a patch; a library component the build lacks (it has
  # no message of its own: it is compiled) is a rebuild.
  def test_only_a_library_component_the_build_lacks_is_a_rebuild
    skip "no macrocosm_gpui beside gpui_dsl" unless File.file?(MACROCOSM)
    r = lower(MACROCOSM)
    refute_empty r.components
    assert_equal :none, GpuiDsl::DevLower.classify(r, lower(MACROCOSM), compiled: [])
    library = GpuiDsl::DevLower::Result.new(r.messages, ["Slider"], r.files, r.signature, r.program, [])
    assert_equal :rebuild, GpuiDsl::DevLower.classify(library, library, compiled: [])
    assert_equal :none, GpuiDsl::DevLower.classify(library, library, compiled: ["Slider"])
  end

  DEV_KNOB = <<~RUBY
    component :Knob do
      prop :value, :i64
      prop :min, :i64, default: 0
      prop :max, :i64, default: 127
      prop :ring, :i64, default: 0x000000
      state :held, :bool
      emits :i64
      on_mouse_down do |x|
        @held = true
        pick x
      end
      on_drag do |x|
        pick x
      end
      on :pick do |x|
        if width(:track) > 0.0
          v = min + (((x - left(:track)) / width(:track)).clamp(0.0, 1.0) * (max - min).to_f).round
          emit v if v != value
        end
      end
      computed :disc, :i64 do
        @held ? 59 : 87
      end
      div :relative, :cursor_pointer, w: 118, h: 118, hover: { bg: 0x222222 } do
        paint :absolute, left: 0, top: 0, size: disc do |w, h|
          r = w.min(h) / 2.0
          a = (298.0 * (value - min).to_f / (max - min).max(1).to_f - 149.0) * 3.141592653589793 / 180.0
          circle w / 2.0, h / 2.0, r, ring, 100
          line w / 2.0, h / 2.0, w / 2.0 + sin(a) * r, h / 2.0 - cos(a) * r, 4.0, 0xffffff, 100
        end
        div :absolute, ref: :track, left: 0, top: 0, w: 118, h: 2
      end
    end
  RUBY

  def knob_app(comp: DEV_KNOB, use: "knob value: @count, on_change: [:turn]")
    app_src("#{comp}\naction :turn, v: :i64 do\n  @count = v\nend\nview :Main do\n  column do\n    #{use}\n  end\nend")
  end

  def lower_knob(**opts) = lower("t.rbst", text: knob_app(**opts))

  def test_an_app_component_lowers_to_one_ascii_frame
    r = lower_knob
    assert_equal ["Knob"], r.interpreted
    json = r.messages.fetch("component:Knob")
    assert json.ascii_only?
    msg = JSON.parse(json)
    assert_equal %w[value min max ring], msg["props"].map { |p| p["name"] }
    assert_nil msg["props"][0]["default"]
    assert_equal({ "i" => 127 }, msg["props"][2]["default"])
    assert_equal [{ "name" => "held", "default" => { "b" => false } }], msg["states"]
    assert_equal [{ "name" => "disc", "body" => { "cond" => { "local" => "@held" }, "then" => { "i" => 59 }, "else" => { "i" => 87 } } }],
                 msg["computed"]
    assert_equal ["track"], msg["refs"]
    assert_equal "i64", msg["emits"]
    assert_equal %w[drag mouse_down], msg["handlers"].keys.sort
    assert_equal({ "params" => ["x"], "body" => [{ "run" => "pick", "args" => [{ "local" => "x" }] }] }, msg["handlers"]["drag"])
    assert_equal [{ "set" => "held", "value" => { "b" => true } }, { "run" => "pick", "args" => [{ "local" => "x" }] }],
                 msg["handlers"]["mouse_down"]["body"]
    # `on :pick`: refs and the component's own size are plain names in the host's scope, `emit` and the local are statements.
    pick = msg["named"]["pick"]
    assert_equal ["x"], pick["params"]
    guard = pick["body"][0]
    assert_equal({ "op" => ">", "args" => [{ "local" => "width(:track)" }, { "f" => 0.0 }] }, guard["if"])
    assert_equal "v", guard["then"][0]["let"]
    assert_includes JSON.generate(guard["then"][0]), '{"local":"left(:track)"}'
    assert_equal [{ "emit" => { "local" => "v" } }], guard["then"][1]["then"]
    # The root, the paint and the ref.
    body = msg["body"]
    assert_equal [true, "div"], [body["root"], body["el"]]
    assert_equal ["bg"], body["hover"]["style"].keys
    paint, track = body["children"]
    assert_equal ["paint", %w[w h]], [paint["el"], paint["params"]]
    assert_equal %w[let let draw draw], paint["body"].map { |s| s.keys.first }
    assert_equal %w[circle line], paint["body"].last(2).map { |s| s["draw"] }
    assert_includes JSON.generate(paint["body"]), '{"method":"sin","recv":null,'
    assert_equal "track", track["ref"]
  end

  def test_a_use_site_names_only_the_props_it_gives
    view = JSON.parse(lower_knob.messages.fetch("view:Main"))
    knob = nil
    nodes(view["body"]) { |n| knob = n if n["el"] == "component" }
    assert_equal ["value"], knob["props"].keys, "the host fills in the component's defaults"
    assert_equal({ "action" => "turn", "args" => [] }, knob["on_change"])
  end

  def test_an_edit_inside_a_component_is_a_patch_of_that_component
    old = lower_knob
    edited = lower_knob(comp: DEV_KNOB.sub("h: 118", "h: 120"))
    assert_equal :patch, GpuiDsl::DevLower.classify(old, edited, compiled: [])
    frames = GpuiDsl::DevLower.frames(old.messages, edited.messages)
    assert_equal 1, frames.size
    sent = JSON.parse(frames[0][1...-1])
    assert_equal ["component", "Knob"], [sent["k"], sent["name"]]
    assert_equal({ "i" => 120 }, sent["body"]["style"]["h"])
    handler = lower_knob(comp: DEV_KNOB.sub("emit v if v != value", "emit v"))
    assert_equal :patch, GpuiDsl::DevLower.classify(old, handler, compiled: [])
    assert_equal :none, GpuiDsl::DevLower.classify(old, lower_knob, compiled: [])
    # State slots and actions are still a rebuild.
    assert_equal :rebuild, GpuiDsl::DevLower.classify(old, lower("t.rbst", text: knob_app.sub("@count = v", "@count = v + 1")), compiled: [])
  end

  def test_a_component_no_view_uses_sends_delete_component
    old = lower_knob
    gone = lower("t.rbst", text: knob_app(use: 'text "x"'))
    assert_empty gone.interpreted
    sent = GpuiDsl::DevLower.frames(old.messages, gone.messages).map { |f| JSON.parse(f[1...-1]) }
    assert_includes sent, { "k" => "delete_component", "name" => "Knob" }
  end

  def test_what_a_component_cannot_do_in_dev_is_refused_with_its_line
    text = knob_app(comp: DEV_KNOB.sub("hover: { bg: 0x222222 }", 'tooltip: "hi"'))
    err = assert_raises(GpuiDsl::DevLower::Error) { lower("t.rbst", text: text) }
    assert_match(/\Adev: `tooltip:` is not supported in dev yet \(.*:#{text.lines.index { |l| l.include?('tooltip: "hi"') } + 1}\)\z/, err.message)
    # The compiler's own checks still gate a component edit.
    assert_raises(GpuiDsl::CompileError) { lower("t.rbst", text: knob_app(comp: DEV_KNOB.sub("ref: :track", "ref: :tack"))) }
  end

  def test_macrocosms_knob_pill_and_toggle_lower
    skip "no macrocosm_gpui beside gpui_dsl" unless File.file?(MACROCOSM)
    r = lower(MACROCOSM)
    %w[Knob Pill Toggle].each { |n| assert_includes r.interpreted, n }
    msg = ->(n) { JSON.parse(r.messages.fetch("component:#{n}")) }
    knob = msg.("Knob")
    assert_equal [["track"], "i64", %w[drag mouse_down]], [knob["refs"], knob["emits"], knob["handlers"].keys.sort]
    assert_equal %w[box_w disc_left disc art_left art_top], knob["computed"].map { |c| c["name"] }
    assert_equal ["svg"], knob["body"]["children"].map { |c| c["el"] } & ["svg"], "the pointer is a turned svg, not paint shapes"
    toggle = msg.("Toggle")
    assert_equal ["pads"], toggle["refs"]
    assert_equal 1, toggle["handlers"]["mouse_down"]["body"].size
    assert_equal ["emit"], toggle["handlers"]["mouse_down"]["body"][0].keys
    pill = msg.("Pill")
    assert_equal %w[chosen tint], pill["computed"].map { |c| c["name"] }
    assert_equal({ "ms" => 150, "ease" => "ease_out" }, pill["body"]["transition"])
    assert_equal true, pill["body"]["root"]
  end

  MAIN_PARTS = <<~RUBY
    ui "parts" do
      state do
        field :count, :i64
      end
      action :bump do
        @count = @count + 1
      end
      require_relative "views/*"
      window :Main
    end
  RUBY

  def parts_app(dir, c_text: "x")
    FileUtils.mkdir_p(File.join(dir, "views"))
    File.write(File.join(dir, "main.rbst"), MAIN_PARTS)
    File.write(File.join(dir, "views/a_main.rbst"), "fragment dsl: :ui do\n  view :Main do\n    column do\n      badge\n      other\n    end\n  end\nend\n")
    File.write(File.join(dir, "views/b_badge.rbst"), "fragment dsl: :ui do\n  view :Badge do\n    button \"+\", on_click: :bump\n  end\nend\n")
    File.write(File.join(dir, "views/c_other.rbst"), "fragment dsl: :ui do\n  view :Other do\n    text \"#{c_text}\"\n  end\nend\n")
    File.join(dir, "main.rbst")
  end

  def test_an_unchanged_file_is_not_parsed_again
    Dir.mktmpdir do |dir|
      main = parts_app(dir)
      cache = GpuiDsl::DevCache.new
      first = lower(main, cache: cache)
      parsed = cache.parses
      assert_operator parsed, :>=, 4, "the app, three parts and the library"
      assert_equal %w[Badge Main Other], cache.relowered.sort
      again = lower(main, cache: cache)
      assert_equal parsed, cache.parses
      assert_empty cache.relowered
      assert_empty cache.rechecked
      assert_equal first.messages, again.messages
    end
  end

  def test_a_view_edit_lowers_and_checks_only_the_views_its_file_touches
    Dir.mktmpdir do |dir|
      main = parts_app(dir)
      cache = GpuiDsl::DevCache.new
      old = lower(main, cache: cache)
      parsed = cache.parses
      File.write(File.join(dir, "views/c_other.rbst"), "fragment dsl: :ui do\n  view :Other do\n    text \"xy\"\n  end\nend\n")
      edited = lower(main, cache: cache)
      assert_equal parsed + 1, cache.parses, "only the changed file is parsed"
      # Main renders Other, so it is lowered and checked again too; Badge is not.
      assert_equal %w[Main Other], cache.relowered.sort
      assert_equal %w[Main Other], cache.rechecked.sort
      assert_equal :patch, GpuiDsl::DevLower.classify(old, edited, compiled: [])
      assert_equal 1, GpuiDsl::DevLower.frames(old.messages, edited.messages).size
      assert_equal lower(main).messages, edited.messages, "the same as lowering everything"
      # Badge is used by Main: an edit to Badge's file lowers Badge and Main, not Other.
      File.write(File.join(dir, "views/b_badge.rbst"), "fragment dsl: :ui do\n  view :Badge do\n    button \"++\", on_click: :bump\n  end\nend\n")
      lower(main, cache: cache)
      assert_equal %w[Badge Main], cache.relowered.sort
    end
  end

  def test_an_edit_that_is_not_a_view_body_is_checked_in_full
    Dir.mktmpdir do |dir|
      main = parts_app(dir)
      cache = GpuiDsl::DevCache.new
      lower(main, cache: cache)
      File.write(main, MAIN_PARTS.sub("@count + 1", "@count + 2"))
      lower(main, cache: cache)
      assert_equal %w[Badge Main Other], cache.rechecked.sort
      assert_equal %w[Badge Main Other], cache.relowered.sort
    end
  end

  def test_a_view_edit_that_fails_the_check_is_refused_under_the_cache
    Dir.mktmpdir do |dir|
      main = parts_app(dir)
      cache = GpuiDsl::DevCache.new
      lower(main, cache: cache)
      File.write(File.join(dir, "views/c_other.rbst"), "fragment dsl: :ui do\n  view :Other do\n    text @nope\n  end\nend\n")
      assert_raises(GpuiDsl::CompileError) { lower(main, cache: cache) }
    end
  end

  def test_the_build_timings_name_the_slowest_crates
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "cargo-timings"))
      units = [{ "name" => "a", "mode" => "build", "duration" => 3.1 }, { "name" => "b", "mode" => "run-custom-build", "duration" => 5.0 }]
      File.write(File.join(dir, "cargo-timings/cargo-timing.html"), "<script>\nconst UNIT_DATA = #{JSON.generate(units)};\n</script>\n")
      text, html = GpuiDsl::BuildTimings.slowest(dir)
      assert_equal "b (build script) 5.0s, a 3.1s", text
      assert html.end_with?("cargo-timing.html")
      assert_nil GpuiDsl::BuildTimings.slowest(File.join(dir, "missing"))
    end
  end

  def test_the_build_compiles_the_components_the_views_use
    apps.each { |path| assert_equal lower(path).components, lower(path).built_components(path), path }
  end

  # ---- roles, labels and the actions message ----

  LABEL_BASELINE = File.expand_path("fixtures/label_baseline.txt", __dir__)

  def baseline = File.readlines(LABEL_BASELINE, chomp: true).reject { |l| l.empty? || l.start_with?("#") }

  def gap_paths(path) = lower(path).label_gaps.map(&:path)

  def unlabeled_input_app
    app_src("action :say, t: :string do\n  @count = 1\nend\nview :Main do\n  column do\n    text_input placeholder: \"Name\", on_submit: :say\n  end\nend")
  end

  def test_every_interactive_node_has_a_known_role_and_a_label_or_a_baselined_gap
    known = baseline
    apps.each do |path|
      r = lower(path)
      gaps = r.label_gaps.map(&:path)
      r.messages.each do |key, json|
        next unless key.start_with?("view:")

        n = 0
        nodes(JSON.parse(json)["body"]) do |node|
          next unless node.key?("role")

          n += 1
          assert_includes GpuiDsl::ROLES, node["role"], "#{path}: #{key}"
          empty = node["label"] == { "s" => "" }
          path_key = "#{File.basename(path)}:#{key}:#{n}:#{node["el"]}"
          assert_includes(gaps, path_key, "#{path}: #{key} node #{n} has no label") if empty
          assert_includes(known, path_key, "#{path}: #{key} node #{n} is not in the baseline") if empty
        end
      end
    end
  end

  def test_a_button_and_a_clickable_container_are_labeled_by_their_text
    src = app_src("view :Main do\n  column do\n    button \"Go\", on_click: :bump\n    " \
                  "row on_click: :bump do\n      text \"A\"\n      column do\n        text \"B\"\n      end\n    end\n  end\nend")
    found = []
    nodes(JSON.parse(lower("t.rbst", text: src).messages.fetch("view:Main"))["body"]) { |n| found << n if n["role"] }
    assert_equal %w[button button], found.map { |n| n["role"] }
    assert_equal({ "s" => "Go" }, found[0]["label"])
    assert_equal({ "interp" => [{ "s" => "A" }, { "s" => " " }, { "s" => "B" }] }, found[1]["label"])
  end

  def test_an_explicit_label_wins_and_a_placeholder_is_not_one
    src = app_src("action :say, t: :string do\n  @count = 1\nend\nview :Main do\n  column do\n    text_input placeholder: \"P\", on_submit: :say, label: \"Name\"\n    text_input placeholder: \"Q\", on_submit: :say\n  end\nend")
    r = lower("t.rbst", text: src)
    found = []
    nodes(JSON.parse(r.messages.fetch("view:Main"))["body"]) { |n| found << n if n["role"] }
    assert_equal [{ "s" => "Name" }, { "s" => "" }], found.map { |n| n["label"] }
    assert_equal %w[t.rbst:view:Main:2:text_input], r.label_gaps.map(&:path)
  end

  def test_an_unlabeled_text_input_is_refused_with_its_line_when_enforcing
    text = unlabeled_input_app
    line = text.lines.index { |l| l.include?("text_input") } + 1
    assert_empty lower("t.rbst", text: text).label_gaps.reject { |g| g.kind == :label }
    err = assert_raises(GpuiDsl::DevLower::Error) { GpuiDsl::DevLower.lower("t.rbst", text: text, baseline: []) }
    assert_match(/\Adev: text_input has no label \(a placeholder is not a label\): add `label: "\.\.\."` \(.*:#{line}\)\z/, err.message)
    path = lower("t.rbst", text: text).label_gaps.map(&:path)
    assert_equal 1, path.size
    GpuiDsl::DevLower.lower("t.rbst", text: text, baseline: path)
  end

  def test_a_component_with_on_change_and_no_role_is_refused_when_enforcing
    text = knob_app
    gaps = lower("t.rbst", text: text).label_gaps
    assert_equal %i[label role], gaps.map(&:kind)
    err = assert_raises(GpuiDsl::DevLower::Error) do
      GpuiDsl::DevLower.lower("t.rbst", text: text, baseline: [gaps[0].path])
    end
    assert_match(/\Adev: component Knob with `on_change` needs a `role :name` line \(.*:\d+\)\z/, err.message)
    GpuiDsl::DevLower.lower("t.rbst", text: text, baseline: gaps.map(&:path))
  end

  def test_the_actions_message_lists_every_action
    apps.each do |path|
      app = GpuiDsl.compile(path).app
      msg = JSON.parse(lower(path).messages.fetch("actions"))
      assert_equal "actions", msg["k"], path
      assert_equal app.actions.keys.map(&:to_s).sort, msg["actions"].map { |a| a["name"] }.sort, path
      msg["actions"].each { |a| assert_equal %w[args keystroke label name], a.keys.sort }
    end
    turn = JSON.parse(lower("t.rbst", text: knob_app).messages.fetch("actions"))["actions"].find { |a| a["name"] == "turn" }
    assert_equal ["v"], turn["args"]
    assert_nil turn["keystroke"]
  end

  def test_every_baseline_entry_is_still_a_gap
    skip "no macrocosm_gpui beside gpui_dsl" unless File.file?(MACROCOSM)
    real = apps.flat_map { |p| gap_paths(p) }
    stale = baseline - real
    assert_empty stale, "fixed gaps: remove them from test/fixtures/label_baseline.txt"
  end
end
