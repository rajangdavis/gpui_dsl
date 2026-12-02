# frozen_string_literal: true

require "json"
require "digest"
require "rbconfig"

module GpuiDsl
  # The sending side of the dev host. Lowers every view body (Prism nodes, never run) into the host's JSON tree
  # (TODO.md, "Dev host", "Frame format"), with partials, `with:` and theme tokens resolved here, so the host never
  # sees them. The app is first compiled and checked as `gpui_dsl check` does; nothing is lowered if that fails.
  #
  # `DevLower.lower(path)` -> Result: `messages` {"view:Name" / "token:name" / "root" => JSON}, the components the
  # views use, the files the app is made of, and `signature`: a digest of everything that is neither a view body nor a
  # theme token's value (state, actions, records, the theme's names, components, bindings, window, keys, init).
  # `DevLower.frames(old, new)` -> the frames to send.
  # `DevLower.classify(old, new, compiled:)` -> :none, :patch (views and token values) or :rebuild.
  class DevLower
    class Error < StandardError; end

    # `interpreted`: the app components the host interprets (a "component:Name" message each); the build lacks none of them.
    # `label_gaps`: the Gaps of the elements that lack a label or a role (see `mark`).
    Result = Struct.new(:messages, :components, :files, :signature, :program, :interpreted, :label_gaps) do
      # The components the running build was compiled with (Emitter#used_components), by name.
      def built_components(path) = Emitter.new(program, path, dev: true).used_components.map(&:name)
    end

    # An interactive element with no accessible label (`kind` :label) or a component with `on_change` and no `role` line
    # (`kind` :role). `path` is positional: FILE:view:N:el (N counts the role-bearing nodes of the view in tree order),
    # with "/role" appended for a role gap. `element`: the element or component name.
    Gap = Struct.new(:path, :element, :file, :line, :kind)

    VC = ViewCompiler
    # Methods the host evaluates on a value (the string and number methods of Expr, and a list's size and key?).
    METHODS = %w[size length count empty? key? upcase downcase to_s to_i to_f hex abs round clamp max min delete_prefix
                 rjust include? start_with? end_with?].freeze
    OPS = %w[+ - * / % == != < > <= >=].freeze
    # gpui's spacing scale: one unit is 4 px (SPACING in view_compiler maps the unit to `p_2`, `gap_1p5`, ...).
    PX_PER_UNIT = 4
    UNSUPPORTED_STYLES = %w[tooltip pulse appear gradient bg_alpha border_alpha].freeze

    # `baseline`: the gap paths already known. Without it gaps are only reported (Result#label_gaps); with it, a gap whose
    # path is not in it raises Error.
    def self.lower(path, text: nil, cache: nil, baseline: nil) = new(path, text: text, cache: cache, baseline: baseline).lower

    def self.frame(json) = "\xF0".b + json.b + "\xF7".b

    # Only what changed: `delete` for a view that is gone, a frame for each view whose JSON changed (and the root).
    def self.frames(old, new)
      out = (old.keys - new.keys).select { |k| k.start_with?("view:", "component:") }.map do |k|
        kind, name = k.split(":", 2)
        frame(JSON.generate({ k: kind == "view" ? "delete" : "delete_component", name: name }, ascii_only: true))
      end
      new.each { |k, json| out << frame(json) if old[k] != json && k != "root" }
      out << frame(new["root"]) if old["root"] != new["root"]
      out
    end

    # :rebuild when anything but view bodies, app components and theme token values changed, or a view now uses a library
    # component the running build lacks (an app component is interpreted, so a new or edited one is a patch).
    def self.classify(old, new, compiled:)
      return :rebuild if old.signature != new.signature || !(new.components - compiled - Array(new.interpreted)).empty?

      old.messages == new.messages ? :none : :patch
    end

    # What lowering one view left: the files it was made from (and their versions in the DevCache), its message (nil for a
    # row view, inlined where its list is shown), the components it uses and the compiled view the analyzer made of it.
    Memo = Struct.new(:versions, :json, :comps, :result, :gaps)

    # `timings`: milliseconds of the last `lower`: :parse (read the files, build the App), :check (the analyzer) and :lower.
    attr_reader :timings

    # `cache`: a DevCache. With it, a file is parsed again only when it changed, the analyzer runs only the views whose
    # files changed (when nothing but view bodies did), and only those views are lowered again. Not used with `text:`.
    def initialize(path, text: nil, cache: nil, baseline: nil)
      @baseline = baseline
      @marks = {}.compare_by_identity
      @path = path
      @text = text
      @cache = text ? nil : cache
      @timings = {}
    end

    def lower
      @cache&.begin_run
      t = DevCache.clock
      reader = Reader.new(@path, text: @text, cache: @cache)
      @app = reader.read
      @timings[:parse] = DevCache.since(t)
      t = DevCache.clock
      sig = signature
      extras = extras_digest
      incremental = @cache&.same?(sig, extras)
      stale = incremental ? @app.views.values.select { |v| @cache.stale?(v.name) } : @app.views.values
      stale_names = stale.to_h { |v| [v.name, true] }
      program = incremental ? recheck(stale_names) : Analyzer.new(@app, @path).run
      @cache&.rechecked&.concat(stale.map(&:name))
      @timings[:check] = DevCache.since(t)
      t = DevCache.clock
      @vc = VC.new(@app, @path, View.new("Dev", :plain, [], nil, nil, nil, nil))
      messages = {}
      memos = {}
      comps = []
      @app.views.each_value do |view|
        memo = stale_names[view.name] ? lowered(view, program) : @cache.memo(view.name)
        memos[view.name] = memo
        comps.concat(memo.comps)
        messages["view:#{view.name}"] = memo.json if memo.json
      end
      messages["root"] = json({ k: "root", name: @app.window.view })
      messages["actions"] = json({ k: "actions", actions: GpuiDsl.action_entries(@app).map do |e|
        { name: e.name.to_s, label: e.label, keystroke: e.keystroke, args: e.params }
      end, typed: @app.typed&.action&.to_s, held: @app.held.map { |h| [h.modifier, h.field.to_s] } })
      # A theme token's value, which the host sets as a bound view sets a field. Not a stored theme's: there what the
      # app stored wins over the file, as in a build.
      @app.slots.each do |s|
        next unless s.token && !s.stored

        value = s.default.is_a?(Prism::IntegerNode) ? s.default.value : s.default.unescaped
        messages["token:#{s.name}"] = json({ k: "token", name: s.name, value: value })
      end
      gaps = memos.values.flat_map(&:gaps)
      enforce(gaps) if @baseline
      # A binding is its .rb file and the Rust it copies in (`rust_file`): a save of either is a change.
      bound = @app.bindings.values.flat_map { |b| [b.path, *b.rust_files.map(&:first)].compact }
      files = reader.included.keys + bound.map { |f| File.expand_path(f) }
      @cache&.commit(sig, extras, program, memos)
      @timings[:lower] = DevCache.since(t)
      Result.new(messages, comps.uniq.sort, files, sig, program, nil, gaps)
    end

    private

    # One view lowered into a Memo.
    def lowered(view, program)
      @comps = []
      @marks = {}.compare_by_identity
      body = lower_view(view)
      gaps = view.kind == :row ? [] : collect_gaps("view:#{view.name}", body, [0])
      @cache&.relowered&.push(view.name)
      text = view.kind == :row ? nil : json({ k: "view", name: view.name, props: view.props.map(&:first), body: body })
      Memo.new(@cache&.versions(view_files(view)), text, @comps.uniq, program.views[view.name], gaps)
    end

    # Only view bodies changed (the signature and `extras_digest` are those of the last good run): the analyzer's view pass
    # for the views in `names` only. analyzer.rb compiles each view on its own (`ViewCompiler.new(app, path, v).run`);
    # what it checks across views, `check_window` and `mount_order`, takes their results, so the others reuse theirs.
    # The one thing the analyzer does to the App first is `assign_bits` (the slots' bits), done again here.
    def recheck(names)
      an = Analyzer.new(@app, @path)
      an.send(:assign_bits)
      results = @app.views.values.to_h do |v|
        [v.name, names[v.name] ? VC.new(@app, @path, v).run : @cache.memo(v.name).result]
      end
      an.send(:check_window, results)
      an.send(:check_keys)
      bound = results.values.flat_map(&:binds).uniq
      program = @cache.program.dup
      program.app = @app
      program.views = results
      program.order = an.send(:mount_order, results)
      program.setters = @app.slots.select { |s| bound.include?(s.name) || @app.held.any? { |h| h.field == s.name } }
      program
    end

    # What `signature` leaves out and the analyzer still checks: laws, benches, each view's header (props, row), and the
    # names of views, partials and components. A change in any of them is a full check, not a per-view one.
    def extras_digest
      a = @app
      parts = [a.laws.map(&:slice), a.benches.map(&:slice),
               a.views.map { |n, v| [n, v.kind, v.props.map { |p, ty| [p, ty.to_s] }, v.row_list, v.item_var] },
               a.partials.keys.sort, a.components.keys.sort]
      Digest::SHA256.hexdigest(parts.inspect)
    end

    # The files a view is made from: its own, and those of the partials and views its body names (and theirs).
    def view_files(view)
      files = {}
      seen = {}.compare_by_identity
      todo = [view.node]
      until todo.empty?
        n = todo.pop
        next if seen[n]

        seen[n] = true
        files[File.expand_path(GpuiDsl::SOURCES[n.location.send(:source)] || @path)] = true
        each_call(n) do |c|
          target = c.receiver.nil? && (@app.partials[c.name.to_s] || view_named(c.name.to_s)&.node)
          todo << target if target
        end
      end
      files.keys
    end

    def each_call(node, &blk)
      yield node if node.is_a?(Prism::CallNode)
      node.compact_child_nodes.each { |c| each_call(c, &blk) }
    end

    def json(obj) = JSON.generate(obj, ascii_only: true)

    # Everything a running build is made of except view bodies. A comment inside a declaration counts as a change.
    # A theme token that is not stored counts by its name and kind only: its value is a `token` message.
    def signature
      a = @app
      slots = a.slots.map { |s| s.token && !s.stored ? [s.name, s.token] : s.node.slice }
      parts = [a.name, a.title.to_s, a.records.values.map { |r| r.node.slice }, slots, a.init&.slice,
               a.actions.values.map { |x| x.node.slice }, a.window.node.slice, a.keys.map { |k| k.node.slice }, a.held.map { |h| h.node.slice },
               a.bindings.values.map do |b|
                 [b.module_name, [b.path, *b.rust_files.map(&:first)].compact.map { |f| Digest::SHA256.file(f).hexdigest }]
               end, a.servers.map { |sv| sv.node.slice }]
      Digest::SHA256.hexdigest(parts.inspect)
    end

    def unsupported(node, what)
      loc = node.location
      file = GpuiDsl::SOURCES[loc.send(:source)] || @path
      raise Error, "dev: #{what} is not supported in dev yet (#{file}:#{loc.start_line})"
    end

    # ---- views ----

    def lower_view(view)
      @with = []
      @locals = {}
      view.props.each { |n, _| @locals[n] = :scalar }
      @locals[view.item_var] = [:record, view.row_list] if view.kind == :row
      stmts = view.body&.body || []
      node_for(stmts[0])
    end

    def scoped(locals, with: nil)
      saved = [@locals, @with]
      @locals = locals
      @with = with if with
      yield
    ensure
      @locals, @with = saved
    end

    def split(call) = @vc.send(:split, call)
    def component_named(snake) = @vc.component_named(snake)
    def view_named(snake) = @app.views.values.find { |v| v.snake == snake }

    # An element, a partial or another view, given as a statement.
    def node_for(s)
      unsupported(s, "#{s.class.name.split('::').last} as an element") unless s.is_a?(Prism::CallNode) && s.receiver.nil?
      name = s.name.to_s
      if @app.partials.key?(name) && !VC::ELEMENTS.include?(name)
        node_for(@vc.send(:expand_partial, s))
      elsif VC::ELEMENTS.include?(name) || component_named(name)
        element(s)
      elsif (v = view_named(name))
        view_node(s, v)
      else
        unsupported(s, "`#{name}`")
      end
    end

    def children(block)
      (block&.body&.body || []).map do |s|
        if s.is_a?(Prism::IfNode) || s.is_a?(Prism::UnlessNode)
          if_node(s)
        elsif s.is_a?(Prism::CallNode) && s.name == :each && s.receiver
          each_node(s)
        elsif s.is_a?(Prism::CallNode) && s.name == :times && s.receiver && s.block
          times_node(s)
        else
          node_for(s)
        end
      end
    end

    def element(n)
      name = n.name.to_s
      pos, flags, kw = split(n)
      comp = !VC::ELEMENTS.include?(name) && component_named(name)
      return component_node(n, comp, pos, flags, kw) if comp

      case name
      when "column", "row", "div" then container(n, name, flags, kw)
      when "text" then text_node(n, pos, flags, kw)
      when "button" then button_node(n, pos, flags, kw)
      when "image" then image_node(n, pos, flags, kw)
      when "svg" then svg_node(n, pos, flags, kw)
      when "select" then select_node(n, flags, kw)
      when "text_input" then text_input_node(n, flags, kw)
      when "tree" then tree_node(n, pos, flags, kw)
      when "paint" then paint_node(n, pos, flags, kw)
      when "dialog" then dialog_node(n, pos, flags, kw)
      else unsupported(n, "`#{name}`")
      end
    end

    # `dialog on_close: :close do ... end`: its box as a column (children and styles), and the action a press on the
    # dimmed window around it runs. In the dev host Escape does not close it (the compiled app's does).
    def dialog_node(n, pos, flags, kw)
      close = kw.delete("on_close")
      unsupported(n, "`dialog` other than `dialog on_close: :action do ... end`") unless pos.empty? && n.block && close
      label = kw.delete("label")
      node = container(n, "column", flags, kw)
      node["el"] = "dialog"
      node["on"] = { "close" => action(close) }
      mark(node, n, "dialog", label ? expr(label) : joined_label(node["children"]))
      node
    end

    def container(n, name, flags, kw)
      %w[ref on_mouse_down on_mouse_move on_mouse_up].each { |k| unsupported(kw[k], "`#{k}:`") if kw[k] } unless @comp
      click = kw.delete("on_click")
      context = kw.delete("with")
      label = kw.delete("label")
      node = { "el" => name }
      flip = kw.delete("toggle")
      choose = kw.delete("set")
      unsupported(n, "more than one of `on_click:`, `toggle:` and `set:`") if [click, flip, choose].compact.size > 1
      comp_events(n, node, kw, [click, flip, choose]) if @comp
      node["on"] = { "click" => action(click) } if click
      node["on"] = { "click" => field_click(flip, choose) } if flip || choose
      # `on_width:` (checked by the view compiler, `width_child`): the host adds how many characters fit to the arguments.
      width = kw.delete("on_width")
      (node["on"] ||= {})["width"] = action(width) if width
      styled(node, flags, kw)
      @with.push(with_context(context))
      begin
        node["children"] = children(n.block)
      ensure
        @with.pop
      end
      mark(node, n, "button", label ? expr(label) : joined_label(node["children"])) if click || flip || choose
      node
    end

    # `toggle: :wifi` and `set: [:plan, "pro"]` as a click on the reserved actions `__toggle` (field) and `__set`
    # (field, literal), which the host runs through `Store::dev_set`; the field is checked at run time.
    def field_click(flip, choose)
      return { "action" => "__toggle", "args" => [{ "s" => flip.unescaped }] } if flip.is_a?(Prism::SymbolNode)

      ok = choose.is_a?(Prism::ArrayNode) && choose.elements.size == 2 && choose.elements[0].is_a?(Prism::SymbolNode) &&
           [Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::TrueNode, Prism::FalseNode].any? { |k| choose.elements[1].is_a?(k) }
      unsupported(flip || choose, "`toggle:` that is not a field, or `set:` that is not [:field, literal]") unless ok
      { "action" => "__set", "args" => [{ "s" => choose.elements[0].unescaped }, expr(choose.elements[1])] }
    end

    def with_context(node)
      return {} unless node

      node.elements.to_h { |e| [e.key.unescaped, e.value] }
    end

    def with_value(prop)
      @with.reverse_each { |h| return h[prop] if h.key?(prop) }
      nil
    end

    def text_node(n, pos, flags, kw)
      unsupported(kw["selectable"], "`selectable:`") if kw["selectable"]
      # The view compiler has checked the marks' shape (`marked_code`).
      marks = kw.delete("marks")&.elements&.map { |m| m.elements.to_h { |el| [el.key.unescaped, expr(el.value)] } }
      node = { "el" => "text", "value" => expr(pos[0]) }
      node["marks"] = marks if marks
      # `on_click_char:` (checked likewise, `clicked_text`): the host adds the character pressed on to the arguments.
      click = kw.delete("on_click_char")
      node["on"] = { "click_char" => action(click) } if click
      second = kw.delete("on_secondary_click_char")
      node["on"]["secondary_click_char"] = action(second) if second
      # `tokens:` and `token_colors:` (checked likewise): the color of each kind, in TOKEN_KINDS' order.
      colors = kw.delete("token_colors")
      if (tokens = kw.delete("tokens"))
        by_kind = colors.elements.to_h { |el| [el.key.unescaped, expr(el.value)] }
        node["tokens"] = expr(tokens)
        node["token_colors"] = TOKEN_KINDS.map { |k| by_kind[k] }
      end
      styled(node, flags, kw)
    end

    # The compiler's own expansion of `button`: a clickable div holding the label.
    def button_node(n, pos, flags, kw)
      click = kw.delete("on_click")
      label = kw.delete("label")
      node = { "el" => "div", "on" => { "click" => action(click) } }
      styled(node, flags + [], kw)
      node["flags"] << "cursor_pointer"
      node["children"] = [{ "el" => "text", "value" => expr(pos[0]), "flags" => [], "style" => {} }]
      mark(node, n, "button", label ? expr(label) : node["children"][0]["value"])
      node
    end

    def image_node(n, pos, flags, kw) = styled({ "el" => "image", "src" => expr(pos[0]) }, flags, kw)

    def svg_node(n, pos, flags, kw)
      kw = kw.dup
      rot = kw.delete("rotate")
      node = { "el" => "svg", "src" => expr(pos[0]) }
      node["rotate"] = expr(rot) if rot
      styled(node, flags, kw)
    end

    def select_node(n, flags, kw)
      menu = kw.delete("menu")
      opts = kw.delete("options")
      unless opts.is_a?(Prism::CallNode) && opts.receiver.is_a?(Prism::ConstantReadNode) && @app.bindings[opts.receiver.name.to_s]
        unsupported(opts || n, "`select` options other than a binding's list")
      end
      node = { "el" => "select", "options" => expr(opts) }
      if (value = kw.delete("value"))
        node["value"] = expr(value)
      else
        node["bind"] = kw.delete("bind").unescaped
      end
      change = kw.delete("on_change")
      node["on_change"] = action(change) if change
      if menu
        unsupported(menu, "`menu:` that is not a hash of styles") unless menu.is_a?(Prism::HashNode)
        mkw = menu.elements.to_h { |el| [el.key.unescaped, el.value] }
        ih = mkw.delete("item_hover")
        mfl = []
        mst = {}
        style_map(mkw, mfl, mst)
        mobj = { "flags" => mfl, "style" => mst }
        mobj["item_hover"] = expr(ih) if ih
        node["menu"] = mobj
      end
      label = kw.delete("label")
      styled(node, flags, kw)
      mark(node, n, "combobox", label && expr(label))
      node
    end

    # Beyond the written contract: Enter runs `on_submit` with the text (appended to its args).
    def text_input_node(n, flags, kw)
      node = { "el" => "text_input", "placeholder" => kw.delete("placeholder")&.unescaped.to_s }
      node["bind"] = kw.delete("bind").unescaped if kw["bind"]
      node["value"] = expr(kw.delete("value")) if kw["value"]
      node["on_submit"] = action(kw.delete("on_submit")) if kw["on_submit"]
      label = kw.delete("label")
      styled(node, flags, kw)
      mark(node, n, "textbox", label && expr(label))
      node
    end

    # `tree @nodes, on_pick: :action`: the list's name; the host reads its rows (key, `label`, `parent`).
    def tree_node(n, pos, flags, kw)
      node = { "el" => "tree", "list" => pos[0].name.to_s.delete_prefix("@"), "on_pick" => action(kw.delete("on_pick")) }
      label = kw.delete("label")
      styled(node, flags, kw)
      mark(node, n, "list", label && expr(label))
      node
    end

    def component_node(n, comp, pos, flags, kw)
      unsupported(n, "a component inside a component") if @comp
      unsupported(kw["bind"], "`bind:` on a component") if kw["bind"]
      change = kw.delete("on_change")
      props = {}
      # A prop not given is left out: the host fills in the component's own default (the interpreted one, or the compiled
      # one's `new`), so this view's message does not depend on the component's source.
      comp.props.each do |pn, _, _|
        if (v = kw.delete(pn)) then props[pn] = expr(v)
        elsif (v = with_value(pn)) then props[pn] = expr(v)
        end
      end
      label = kw.delete("label")
      @comps << comp.name
      node = { "el" => "component", "name" => comp.name, "props" => props }
      node["on_change"] = action(change) if change
      styled(node, flags, kw, always: false)
      mark(node, n, comp.role || "group", label && expr(label), role_ok: !comp.role.nil?) if change
      node
    end

    def view_node(s, v)
      _, _, kw = split(s)
      { "el" => "view", "name" => v.name, "props" => v.props.to_h { |pn, _| [pn, expr(kw[pn])] } }
    end

    def if_node(s)
      cond = expr(s.predicate)
      cond = { "op" => "!", "args" => [cond] } if s.is_a?(Prism::UnlessNode)
      els = s.is_a?(Prism::UnlessNode) ? s.else_clause : s.subsequent
      unsupported(els, "`elsif`") if els.is_a?(Prism::IfNode)
      { "el" => "if", "cond" => cond, "then" => branch(s.statements), "else" => els ? branch(els.statements) : [] }
    end

    def branch(stmts) = (stmts&.body || []).map { |s| node_for(s) }

    # `count.times do |i| ... end`: the block's elements once for each i, `i` a scalar local (the compiler checks it).
    def times_node(s)
      var = s.block.parameters&.parameters&.requireds&.first&.name&.to_s
      unsupported(s, "`times` without its index parameter") unless var
      count = expr(s.receiver)
      body = scoped(@locals.merge(var => :scalar)) { children(s.block) }
      { "el" => "times", "count" => count, "var" => var, "body" => body }
    end

    # `@list.select { }.sort_by { }.each do |t| row_view t end`: the row view's body is inlined with its item.
    def each_node(s)
      root, steps = @vc.send(:list_chain, s.receiver)
      unsupported(root, "`each` over anything but a state list") unless root.is_a?(Prism::InstanceVariableReadNode)
      list = root.name.to_s.delete_prefix("@")
      call = s.block.body.body[0]
      row = view_named(call.name.to_s)
      node = { "el" => "each", "list" => list, "var" => row.item_var }
      kw = split(s)[2]
      node["virtual"] = true if kw["virtual"].is_a?(Prism::TrueNode)
      node["scroll_to"] = expr(kw["scroll_to"]) if kw["scroll_to"]
      unless steps.empty?
        node["steps"] = steps.map do |kind, block|
          param = block.parameters.parameters.requireds[0].name.to_s
          body = scoped(@locals.merge(param => [:record, list])) { expr(block.body.body[0]) }
          { "op" => kind.to_s, "var" => param, "body" => body }
        end
      end
      inner = scoped({ row.item_var => [:record, list] }, with: []) { [node_for(row.body.body[0])] }
      node["body"] = inner
      node
    end

    # ---- roles and labels ----

    # Gives an interactive node its `role` and `label` (an empty {"s"=>""} when it has none) and notes what it lacks.
    # `n`: the Prism node, for the gap's line. `role_ok`: false when the role is only a placeholder.
    def mark(node, n, role, label, role_ok: true)
      node["role"] = role
      node["label"] = label || { "s" => "" }
      no_label = node["label"] == { "s" => "" }
      @marks[node] = [n, no_label, !role_ok] if no_label || !role_ok
    end

    # The text children of a node (looking through plain containers), joined by spaces; nil when there are none.
    def joined_label(children)
      vals = []
      label_texts(children, vals)
      return nil if vals.empty?
      return vals[0] if vals.size == 1

      { "interp" => vals.flat_map { |v| [{ "s" => " " }, *(v.key?("interp") ? v["interp"] : [v])] }.drop(1) }
    end

    def label_texts(nodes, out)
      Array(nodes).each do |c|
        if c["el"] == "text" then out << c["value"]
        elsif %w[column row div].include?(c["el"]) && !c.key?("role") then label_texts(c["children"], out)
        end
      end
    end

    # The gaps of one view's tree, numbering the role-bearing nodes in tree order (`count`: a one-element counter).
    def collect_gaps(key, tree, count, gaps = [])
      case tree
      when Hash
        if tree.key?("el") && tree.key?("role")
          count[0] += 1
          if (src, no_label, no_role = @marks[tree])
            file, line = where(src)
            base = "#{File.basename(@path)}:#{key}:#{count[0]}:#{tree["el"]}"
            name = tree["el"] == "component" ? tree["name"] : tree["el"]
            gaps << Gap.new(base, name, file, line, :label) if no_label
            gaps << Gap.new("#{base}/role", name, file, line, :role) if no_role
          end
        end
        tree.each_value { |v| collect_gaps(key, v, count, gaps) }
      when Array then tree.each { |v| collect_gaps(key, v, count, gaps) }
      end
      gaps
    end

    def where(node)
      loc = node.location
      [GpuiDsl::SOURCES[loc.send(:source)] || @path, loc.start_line]
    end

    # With a baseline, a gap it does not list is an error.
    def enforce(gaps)
      g = gaps.find { |x| !@baseline.include?(x.path) }
      return unless g

      what = if g.kind == :role
               "component #{g.element} with `on_change` needs a `role :name` line"
             elsif g.element == "text_input"
               "text_input has no label (a placeholder is not a label): add `label: \"...\"`"
             else
               "#{g.element} has no label: add `label: \"...\"`"
             end
      raise Error, "dev: #{what} (#{g.file}:#{g.line})"
    end

    # ---- styles ----

    # Adds "flags" and "style" (and "hover") to a node, from positional flags and the remaining keywords.
    def styled(node, flags, kw, always: true)
      fl = flags.map(&:unescaped)
      st = {}
      hv = nil
      kw.each do |k, v|
        next if k == "test_id" # names an element for window laws; nothing to draw

        if k == "transition"
          node["transition"] = transition(v)
          next
        end
        unsupported(v, "`#{k}:`") if UNSUPPORTED_STYLES.include?(k)

        if k == "hover"
          unsupported(v, "`hover:` that is not a hash of styles") unless v.is_a?(Prism::HashNode)
          hfl = []
          hst = {}
          style_map(v.elements.to_h { |el| [el.key.unescaped, el.value] }, hfl, hst)
          hv = { "flags" => hfl, "style" => hst }
        else
          style_map({ k => v }, fl, st)
        end
      end
      node["flags"] = fl if always || !fl.empty?
      node["style"] = st if always || !st.empty?
      node["hover"] = hv if hv
      node
    end

    # `transition: 300` or `transition: { ms: 300, ease: :ease_in_out }` -> {"ms":300,"ease":"ease_in_out"} (ease_out by
    # default, as the compiler has it).
    def transition(v)
      ms = 300
      ease = "ease_out"
      case v
      when Prism::IntegerNode then ms = v.value
      when Prism::HashNode
        v.elements.each do |el|
          case el.key.unescaped
          when "ms" then el.value.is_a?(Prism::IntegerNode) ? ms = el.value.value : unsupported(el.value, "`transition:` ms other than an integer")
          when "ease"
            name = el.value.is_a?(Prism::SymbolNode) ? el.value.unescaped : nil
            VC::EASES.key?(name) ? ease = name : unsupported(el.value, "`transition:` ease other than #{VC::EASES.keys.join(", ")}")
          else unsupported(el, "`transition:` key `#{el.key.unescaped}`")
          end
        end
      else unsupported(v, "`transition:` other than milliseconds or { ms:, ease: }")
      end
      { "ms" => ms, "ease" => ease }
    end

    def style_map(kw, fl, st)
      kw.each do |k, v|
        if VC::BORDER_KEYS.include?(k) then st[k] = { "i" => v.value }
        elsif k == "weight" then st[k] = { "s" => v.unescaped }
        elsif k == "scroll" then st[k] = { "s" => v.unescaped }
        elsif v.is_a?(Prism::TrueNode) && VC::FLAGS.include?(k) then fl << k
        elsif k == "font" || k == "ligatures" then st[k] = expr(v)
        elsif (VC::DIM_KEYS.include?(k) || VC::LIMIT_KEYS.include?(k)) && v.is_a?(Prism::FloatNode) then st[k] = { "f" => v.value }
        elsif VC::LIMIT_KEYS.include?(k) || VC::POS_KEYS.include?(k) || k == "line_height" then st[k] = expr(v)
        elsif (VC::SPACE_KEYS.include?(k) || VC::DIM_KEYS.include?(k) || VC::PX_KEYS.key?(k)) && !style_literal?(v) then st[k] = expr(v)
        elsif VC::SPACE_KEYS.include?(k)
          px = (v.value * PX_PER_UNIT)
          st[k] = { "i" => px == px.to_i ? px.to_i : px }
        elsif VC::COLOR_KEYS.key?(k) then st[k] = expr(v)
        elsif VC::DIM_KEYS.include?(k)
          v.is_a?(Prism::SymbolNode) ? fl << "#{k}_full" : st[k] = { "i" => v.value }
        elsif VC::ENUM_KEYS.key?(k) then fl << VC::ENUM_KEYS[k][v.unescaped]
        elsif k == "opacity" || k == "glow" then st[k] = expr(v)
        else unsupported(v, "`#{k}:`")
        end
      end
    end

    def style_literal?(v) = @vc.send(:style_literal?, v)

    # ---- actions and expressions ----

    # `:name` or `[:name, arg, ...]`.
    def action(node)
      name, *args = node.is_a?(Prism::ArrayNode) ? node.elements : [node]
      { "action" => name.unescaped, "args" => args.map { |a| expr(a) } }
    end

    def expr(n)
      case n
      when Prism::IntegerNode then { "i" => n.value }
      when Prism::FloatNode then { "f" => n.value }
      when Prism::StringNode then { "s" => n.unescaped }
      when Prism::TrueNode then { "b" => true }
      when Prism::FalseNode then { "b" => false }
      when Prism::InterpolatedStringNode then { "interp" => n.parts.map { |p| interp_part(p) } }
      when Prism::InstanceVariableReadNode then @comp ? comp_state(n) : { "state" => n.name.to_s.delete_prefix("@") }
      when Prism::SymbolNode
        unsupported(n, "a symbol that is not a theme token") unless @app.slot(n.unescaped)&.token
        { "state" => n.unescaped }
      when Prism::LocalVariableReadNode then local(n, n.name.to_s)
      when Prism::ParenthesesNode then expr(n.body.body[0])
      when Prism::AndNode then { "op" => "&&", "args" => [expr(n.left), expr(n.right)] }
      when Prism::OrNode then { "op" => "||", "args" => [expr(n.left), expr(n.right)] }
      when Prism::IfNode
        { "cond" => expr(n.predicate), "then" => expr(n.statements.body[0]), "else" => expr(n.subsequent.statements.body[0]) }
      when Prism::CallNode then call(n)
      else unsupported(n, n.class.name.split("::").last)
      end
    end

    def interp_part(p)
      case p
      when Prism::StringNode then { "s" => p.unescaped }
      when Prism::EmbeddedStatementsNode then expr(p.statements.body[0])
      else unsupported(p, "this interpolation")
      end
    end

    def local(n, name)
      unsupported(n, "`#{name}`") unless @locals[name] == :scalar
      { "local" => name }
    end

    # The record local a receiver names (a row view's item, a `select { |t| }` parameter), as its list, or nil.
    def item_list(r)
      return nil unless r.is_a?(Prism::LocalVariableReadNode) || (r.is_a?(Prism::CallNode) && r.receiver.nil? && r.arguments.nil?)

      l = @locals[r.name.to_s]
      l.is_a?(Array) ? l[1] : nil
    end

    def call(n)
      args = n.arguments&.arguments || []
      name = n.name.to_s
      unsupported(n.block, "a block in an expression") if n.block
      r = n.receiver
      if r.nil?
        return { "method" => name, "recv" => nil, "args" => args.map { |a| expr(a) } } if %w[contrast invert sin cos sqrt].include?(name)
        return comp_box(n, name, args) if @comp && %w[left top width height].include?(name) && !args.empty?
        return { "window" => name.delete_prefix("window_") } if %w[window_width window_height].include?(name)
        return { "window" => "frame" } if name == "frame_ms"
        return local(n, name) if args.empty? && @locals.key?(name)

        unsupported(n, "`#{name}`")
      end
      if r.is_a?(Prism::ConstantReadNode) && @app.bindings[r.name.to_s]
        return { "call" => "#{r.name}.#{name}", "args" => args.map { |a| expr(a) } }
      end
      return { "op" => name, "args" => [expr(r), expr(args[0])] } if OPS.include?(name) && args.size == 1
      return { "op" => "!", "args" => [expr(r)] } if name == "!"
      return { "op" => "-", "args" => [expr(r)] } if name == "-@"

      if r.is_a?(Prism::CallNode) && r.name == :[] && r.receiver.is_a?(Prism::InstanceVariableReadNode)
        return { "item" => r.receiver.name.to_s.delete_prefix("@"), "key" => expr(r.arguments.arguments[0]), "field" => name }
      end
      if (list = item_list(r))
        return { "item" => list, "key" => { "local" => r.name.to_s }, "field" => name }
      end
      return { "method" => name, "recv" => expr(r), "args" => args.map { |a| expr(a) } } if METHODS.include?(name)

      unsupported(n, "`.#{name}`")
    end
  end

  # What `gpui_dsl dev` keeps between saves: each file's parsed statements (until its mtime or size changes) and, per view,
  # the last DevLower::Memo, valid while the files the view is made from are at the versions it saw. `relowered` and
  # `rechecked` name the views the last run lowered and ran the analyzer on.
  class DevCache
    attr_reader :parses, :relowered, :rechecked, :program

    def self.clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def self.since(t) = (clock - t) * 1000

    def initialize
      @files = {}
      @parses = 0
      @memos = {}
      @sig = nil
      @extras = nil
      @program = nil
      begin_run
    end

    def begin_run
      @relowered = []
      @rechecked = []
    end

    # The statements of `path`, from `yield text` when the file is new or its mtime or size changed.
    def statements(path)
      key = File.expand_path(path)
      st = File.stat(key)
      stamp = [st.mtime, st.size]
      hit = @files[key]
      return hit[1] if hit && hit[0] == stamp

      stmts = yield File.read(key)
      @parses += 1
      @files[key] = [stamp, stmts, @parses]
      stmts
    end

    def version(path) = @files[File.expand_path(path)]&.at(2)
    def versions(files) = files.to_h { |f| [f, version(f)] }
    def memo(name) = @memos[name]

    # A view with no memo, or one a file of which was parsed again since.
    def stale?(name)
      m = @memos[name]
      m.nil? || m.versions.any? { |f, v| v.nil? || version(f) != v }
    end

    # The last good run had this signature and these extras, so only view bodies differ.
    def same?(sig, extras) = !@program.nil? && @sig == sig && @extras == extras

    def commit(sig, extras, program, memos)
      @sig = sig
      @extras = extras
      @program = program
      @memos = memos
    end
  end

  # The slowest crates of a `cargo build --timings`, read from the HTML cargo writes to TARGET/cargo-timings/
  # (its `const UNIT_DATA = [...]` line: one JSON object a compilation unit, with `name`, `mode` and `duration` in
  # seconds). -> ["a 3.1s, b 1.2s", html path], or nil when the report is missing or its shape is not what is expected.
  module BuildTimings
    def self.slowest(target, top: 5)
      html = File.join(target, "cargo-timings", "cargo-timing.html")
      line = File.foreach(html).find { |l| l.start_with?("const UNIT_DATA = ") }
      return nil unless line

      units = JSON.parse(line.sub("const UNIT_DATA = ", "").strip.chomp(";"))
      worst = units.sort_by { |u| -u["duration"].to_f }.first(top)
      [worst.map { |u| format("%s%s %.1fs", u["name"], u["mode"] == "run-custom-build" ? " (build script)" : "", u["duration"].to_f) }.join(", "), html]
    rescue SystemCallError, JSON::ParserError, NoMethodError
      nil
    end
  end

  # `gpui_dsl dev FILE`: builds the app once with `--dev`, runs it with GPUI_DSL_DEV=1 and its stdin a pipe, sends the
  # lowered views, and watches the app's files. A save that changed only view bodies and theme token values sends
  # those; any other change rebuilds, restarts the app and sends everything again.
  class DevServer
    EXE = File.expand_path("../../exe/gpui_dsl", __dir__)
    LIB = File.expand_path("..", __dir__)
    POLL = 0.005
    # How often gpui_dsl's own files are checked: a change there restarts `gpui_dsl dev` itself (its Ruby is loaded
    # once, and the dev host's Rust is built into the app).
    OWN_POLL = 0.5

    def initialize(path, out: nil, io: $stdout)
      @path = path
      @out = out
      @io = io
      @out_arg = out
      @cache = DevCache.new
    end

    # Returns the exit code. Lowering errors on the first read propagate (CompileError, DevLower::Error).
    def run
      @last = DevLower.lower(@path, cache: @cache)
      @out ||= File.join("build", @last.program.app.name)
      return 3 unless build(@last)

      @mtimes = snapshot(@last.files)
      @own = snapshot(own_files)
      @own_at = clock
      start_child
      deliver(DevLower.frames(@built, @last.messages))
      @stop = false
      trap("INT") { @stop = true }
      trap("TERM") { @stop = true }
      until @stop
        sleep POLL
        restart_dead_child
        poll
        restart_if_gpui_dsl_changed
      end
      0
    ensure
      stop_child
    end

    private

    # Flushed: behind a pipe (`make dev | tee dev.log`) Ruby buffers stdout, and a patch line would show minutes late.
    def say(line) = (@io.puts("dev: #{line}"); @io.flush)
    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def ms(t) = format("%.1fms", (clock - t) * 1000)
    def snapshot(files) = files.to_h { |f| [f, (File.mtime(f) rescue nil)] }

    def build(result)
      t = clock
      # GPUI_DSL_TIMINGS=1: the build runs cargo with --timings and prints `dev: build <ms> slowest: ...` (exe/gpui_dsl)
      unless system({ "GPUI_DSL_TIMINGS" => "1" }, RbConfig.ruby, EXE, "build", "--dev", @path, "-o", @out)
        say("build failed")
        return false
      end
      @compiled = result.built_components(@path)
      # The theme token values the build starts with: a start sends only the ones a save changed since.
      @built = result.messages.select { |k, _| k.start_with?("token:") }
      say("build ok in #{ms(t)}")
      true
    end

    def start_child
      r, @pipe = IO.pipe
      bin = File.join(ENV["CARGO_TARGET_DIR"] || File.join(@out, "target"), "debug", @last.program.app.name)
      @pid = Process.spawn({ "GPUI_DSL_DEV" => "1" }, bin, in: r)
      r.close
      @pipe.sync = true
      @started = clock
    end

    def stop_child
      return unless @pid

      @pipe.close unless @pipe.closed?
      begin
        Process.kill("TERM", @pid)
        Process.wait(@pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
      @pid = nil
    end

    # Not the language server (lsp/): `gpui_dsl dev` does not run it, so a change there restarts nothing.
    def own_files = Dir[File.join(LIB, "**", "*.{rb,rs}")].reject { |f| f.start_with?(File.join(LIB, "gpui_dsl", "lsp", "")) } + [EXE]

    # A saved change to gpui_dsl: once it loads, `gpui_dsl dev` runs again in this process (exec), which rebuilds the
    # app with it. A change that does not load is reported and the running app is kept.
    def restart_if_gpui_dsl_changed
      return if clock - @own_at < OWN_POLL

      @own_at = clock
      seen = snapshot(own_files)
      return if seen == @own

      @own = seen
      unless system(RbConfig.ruby, "-I", LIB, "-e", "require 'gpui_dsl'", out: File::NULL)
        say("gpui_dsl changed but does not load (keeping the running app)")
        return
      end
      say("gpui_dsl changed; restarting")
      stop_child
      exec(RbConfig.ruby, "-I", LIB, EXE, "dev", @path, *(@out_arg ? ["-o", @out_arg] : []))
    end

    def restart_dead_child
      dead = begin
        Process.wait(@pid, Process::WNOHANG)
      rescue Errno::ECHILD
        true
      end
      return unless dead

      say("the app exited; starting it again")
      sleep 1 if clock - @started < 2
      @pipe.close unless @pipe.closed?
      start_child
      deliver(DevLower.frames(@built, @last.messages))
    end

    def deliver(frames)
      @pipe.write(frames.join)
    rescue Errno::EPIPE, IOError
      nil # the app is gone; restart_dead_child sends the last good set
    end

    def poll
      seen = snapshot(@last.files)
      return if seen == @mtimes

      @mtimes = seen
      t = clock
      begin
        lowerer = DevLower.new(@path, cache: @cache)
        fresh = lowerer.lower
      rescue GpuiDsl::CompileError, DevLower::Error, SystemCallError => e
        say("error #{e.message} (keeping the last good views)")
        return
      end
      lower = ms(t)
      kind = DevLower.classify(@last, fresh, compiled: @compiled)
      @mtimes = snapshot(fresh.files)
      case kind
      when :none
        @last = fresh
        say("unchanged lower=#{lower}")
      when :patch
        td = clock
        frames = DevLower.frames(@last.messages, fresh.messages)
        diff = ms(td)
        tw = clock
        deliver(frames)
        write = ms(tw)
        @last = fresh
        tokens = frames.count { |f| f.include?('"k":"token"'.b) }
        views = frames.count { |f| !f.include?('"k":"root"'.b) } - tokens
        tm = lowerer.timings
        n = fresh.program.views.size
        say("patch views=#{views} tokens=#{tokens} bytes=#{frames.sum(&:bytesize)} parse=#{format("%.1fms", tm[:parse])} " \
            "check=#{format("%.1fms", tm[:check])} lower=#{format("%.1fms", tm[:lower])} diff=#{diff} write=#{write} " \
            "total=#{ms(t)} rechecked=#{@cache.rechecked.size}/#{n} relowered=#{@cache.relowered.size}/#{n} parsed=#{@cache.parses}")
      when :rebuild
        why = @last.signature == fresh.signature ? "a component the build lacks" : "a change outside views"
        say("rebuild: #{why} lower=#{lower}")
        return unless build(fresh)

        stop_child
        @last = fresh
        start_child
        deliver(DevLower.frames(@built, @last.messages))
      end
    end
  end
end
