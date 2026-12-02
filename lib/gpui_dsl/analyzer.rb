# frozen_string_literal: true

module GpuiDsl
  # Everything the emitter needs, compiled and checked: no file is written until all of it succeeds.
  # `laws`: law records (lib/laws), compiled to property tests in the state crate.
  # `setters`: the field slots some view binds (`select`/`color_picker bind:`); each gets a generated setter.
  # `benches`: the `bench` blocks (Bench), emitted as the `bench` crate.
  # `components`: {name => CompiledComponent} for every component the app or the library declares; the emitter writes
  # the ones a view uses.
  # `window_laws`: laws with `window: true` (WindowLaw), run against a headless window in the bench crate.
  Program = Struct.new(:app, :defaults, :derives, :init, :actions, :views, :order, :laws, :setters, :benches, :components,
                       :window_laws)
  # A window law: `steps` are [:press, id], [:click, id], [:move_to, x, y], [:release] or [:action, name, [args]];
  # `expr` is the Rust bool over `st` it ends in.
  WindowLaw = Struct.new(:name, :steps, :expr, :line)
  # One `bench`: `steps` are [:action, name, [rust args]] or [:hover, x, y]; `line` names it in the report.
  Bench = Struct.new(:name, :times, :steps, :line)
  CompiledDerive = Struct.new(:slot, :code, :deps)
  CompiledAction = Struct.new(:action, :code)

  class Analyzer
    include Diag

    # A record's field mask is a u64; the state's own change mask is an unbounded FieldMask([u64; N]).
    MAX_BITS = 64

    def initialize(app, path)
      @app = app
      @path = path
    end

    def run
      assign_bits
      defaults = @app.slots.select { |s| s.kind == :field }.to_h { |s| [s.name, default(s)] }
      derives = @app.derives.map do |s|
        e = Expr.new(@app, @path, acc: "self", upto: s)
        CompiledDerive.new(s, e.typed(e.body_expr(s.body, "a derive"), s.ty), e.deps)
      end
      init = @app.init ? Expr.new(@app, @path, acc: "self", effects: :init).stmts(@app.init) : ""
      actions = @app.actions.values.map do |a|
        locals = a.params.to_h { |n, ty| [n, Local.new(ty, n, nil, false)] }
        CompiledAction.new(a, Expr.new(@app, @path, acc: "self", locals: locals, effects: true, action: a.name).stmts(a.body))
      end
      check_action_cycles
      check_component_names
      components = @app.components.values.to_h { |c| [c.name, ComponentCompiler.new(@app, @path, c).run] }
      views = @app.views.values.to_h { |v| [v.name, ViewCompiler.new(@app, @path, v).run] }
      check_window(views)
      check_keys
      bound = views.values.flat_map(&:binds).uniq
      setters = @app.slots.select { |s| bound.include?(s.name) || @app.held.any? { |h| h.field == s.name } }
      Program.new(@app, defaults, derives, init, actions, views, mount_order(views), compile_laws, setters, compile_benches,
                  components, compile_window_laws)
    end

    LAW_USAGE = "`law :name do ... end`, or `law :name, forall: :Record, cases: 64 do |field, ...| ... end`"

    # A law is a property of the state: starting from `State::new()` (so after `init`), its body runs actions and
    # sets locals, then ends in a bool. `forall: :Record` generates its block parameters from that record's fields.
    # lib/laws reads it and emits the test; this supplies the record domains and the body compiler.
    # `law :name, window: true do ... end`: drives the app's window (headless) rather than its state.
    def window_law?(node)
      (node.arguments&.arguments || []).grep(Prism::KeywordHashNode).flat_map(&:elements)
                                       .any? { |el| el.key.unescaped == "window" && el.value.is_a?(Prism::TrueNode) }
    end

    WINDOW_LAW_USAGE = "a window law presses, moves and releases the mouse (`press :test_id`, `move_to x, y`, `release`, " \
                       "`click :test_id`) and runs actions, then ends in a bool over the state"

    # `law :clamps, window: true do press :gain; move_to 2000, 100; release; @gain == 127 end`: the app in a
    # headless gpui window of its size; `:gain` is an element's `test_id:`. Checked by `gpui_dsl test` (the bench
    # crate's tests, which have gpui's test platform).
    def compile_window_laws
      @app.laws.select { |n| window_law?(n) }.map do |node|
        pos = (node.arguments&.arguments || []).reject { |a| a.is_a?(Prism::KeywordHashNode) }
        bad(node, "`law :name, window: true do ... end`") unless pos.size == 1 && pos[0].is_a?(Prism::SymbolNode) && node.block
        kw = (node.arguments.arguments.grep(Prism::KeywordHashNode).flat_map(&:elements)).map { |el| el.key.unescaped }
        (kw - %w[window]).each { |k| bad(node, "a window law takes no `#{k}:`") }
        name = pos[0].unescaped
        bad(pos[0], "a law's name is snake_case (it names a Rust test)") unless name.match?(/\A[a-z][a-z0-9_]*\z/)
        stmts = node.block.body&.body || []
        bad(node.block, WINDOW_LAW_USAGE) if stmts.empty?
        steps = stmts[0..-2].map { |s| window_step(s) }
        e = Expr.new(@app, @path, acc: "st")
        WindowLaw.new(name, steps, e.bool(stmts[-1]), node.location.start_line)
      end
    end

    def window_step(s)
      bad(s, WINDOW_LAW_USAGE) unless s.is_a?(Prism::CallNode) && s.receiver.nil? && s.block.nil?
      args = s.arguments&.arguments || []
      case s.name
      when :press, :click
        bad(s, "`#{s.name} :test_id` names an element by its `test_id:`") unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
        [s.name, args[0].unescaped]
      when :move_to
        bad(s, "`move_to x, y` takes the window position in pixels") unless args.size == 2 && args.all?(Prism::IntegerNode)
        [:move_to, args[0].value, args[1].value]
      when :release
        bad(s, "`release` takes nothing") unless args.empty?
        [:release]
      else
        a = @app.actions[s.name.to_s]
        bad(s, WINDOW_LAW_USAGE, word: s.name, from: %w[press click move_to release] + @app.actions.keys) unless a
        bad(s, "`#{a.name}` takes #{a.params.size} argument(s), got #{args.size}") unless args.size == a.params.size
        e = Expr.new(@app, @path, acc: "st")
        [:action, a.name, args.each_with_index.map { |x, i| e.typed(x, a.params[i][1]) }]
      end
    end

    def compile_laws
      known = []
      @app.laws.reject { |n| window_law?(n) }.map do |node|
        pos = []
        kw = {}
        (node.arguments&.arguments || []).each do |a|
          a.is_a?(Prism::KeywordHashNode) ? a.elements.each { |el| kw[el.key.unescaped] = el.value } : pos << a
        end
        bad(node, LAW_USAGE) unless pos.size == 1 && pos[0].is_a?(Prism::SymbolNode) && node.block.is_a?(Prism::BlockNode)
        name = pos[0].unescaped
        bad(pos[0], "a law's name is snake_case (it names a Rust test)") unless name.match?(/\A[a-z][a-z0-9_]*\z/)
        (kw.keys - %w[forall cases]).each { |k| bad(kw[k], "`law` takes no `#{k}:`", word: k, from: %w[forall cases]) }
        forall = kw["forall"]
        bad(forall, "forall: takes a record, such as `forall: :Thread`") if forall && !forall.is_a?(Prism::SymbolNode)
        cases = kw["cases"]
        bad(cases, "cases: takes an integer") if cases && !cases.is_a?(Prism::IntegerNode)
        params = (node.block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
        law = Laws::Decl.read(node: node, blk: node.block, name: name, forall: forall&.unescaped, cases: cases&.value,
                              params: params, known: known, diag: self,
                              resolve: ->(r) { law_record(forall, r) },
                              compile: ->(label, names, domains) { law_body(node.block, label, names, domains) })
        known << name
        law
      end
    end

    BENCH_USAGE = "`bench :name, times: 50 do some_action(arg) ... end`; steps are actions and `hover x, y`"

    # `bench :one_label, times: 50 do mark_read 3 end`: what one interaction costs, measured twice by `gpui_dsl bench`:
    # on the bare state (the actions alone, and what they report changed) and in a headless gpui window (the
    # actions plus the re-render, and how many views rendered). Each run starts from `State::new()`. `hover x, y`
    # moves the mouse to that point of the window (window level only).
    def compile_benches
      names = []
      @app.benches.map do |node|
        pos = []
        kw = {}
        (node.arguments&.arguments || []).each do |a|
          a.is_a?(Prism::KeywordHashNode) ? a.elements.each { |el| kw[el.key.unescaped] = el.value } : pos << a
        end
        bad(node, BENCH_USAGE) unless pos.size == 1 && pos[0].is_a?(Prism::SymbolNode) && node.block.is_a?(Prism::BlockNode)
        name = pos[0].unescaped
        bad(pos[0], "a bench's name is snake_case") unless name.match?(/\A[a-z][a-z0-9_]*\z/)
        bad(pos[0], "bench `#{name}` is declared twice") if names.include?(name)
        names << name
        (kw.keys - %w[times]).each { |k| bad(kw[k], "`bench` takes no `#{k}:`", word: k, from: %w[times]) }
        times = kw["times"]
        bad(times, "times: takes a whole number above 0") if times && !(times.is_a?(Prism::IntegerNode) && times.value.positive?)
        bad(node.block, "a bench takes no block parameters") if node.block.parameters
        stmts = node.block.body&.body || []
        bad(node.block, "a bench runs at least one action or `hover`") if stmts.empty?
        Bench.new(name, times ? times.value : 50, stmts.map { |s| bench_step(s) }, node.location.start_line)
      end
    end

    def bench_step(s)
      bad(s, BENCH_USAGE) unless s.is_a?(Prism::CallNode) && s.receiver.nil? && s.block.nil?
      args = s.arguments&.arguments || []
      if s.name == :hover
        unless args.size == 2 && args.all? { |a| a.is_a?(Prism::IntegerNode) && a.value >= 0 }
          bad(s, "`hover x, y` takes the point in the window, in pixels")
        end
        return [:hover, args[0].value, args[1].value]
      end
      a = @app.actions[s.name.to_s]
      bad(s, "unknown action `#{s.name}`", word: s.name, from: @app.actions.keys + ["hover"]) unless a
      bad(s, "`#{a.name}` takes #{a.params.size} argument(s), got #{args.size}") unless args.size == a.params.size
      e = Expr.new(@app, @path, acc: "st")
      code = args.each_with_index.map { |x, i| e.typed(x, a.params[i][1]) }
      bad(s, "a bench's arguments are literals (each run starts from a new state)") if e.deps.state?
      [:action, a.name, code]
    end

    def law_record(node, name)

      rec = @app.records[name]
      bad(node, "forall: names a record; `#{name}` is not one", word: name, from: @app.records.keys) unless rec
      { "name" => rec.name, "fields" => rec.fields.map { |f| { "name" => f.name, "type" => f.ty.kind.to_s } } }
    end

    def law_body(blk, label, names, domains)
      locals = names.zip(domains).to_h { |n, d| [n, Local.new(Ty.scalar(d["type"].to_sym), n, nil, false)] }
      e = Expr.new(@app, @path, acc: "st", locals: locals, law: true)
      stmts = blk.body&.body || []
      last = stmts[-1]
      if last.nil? || (last.is_a?(Prism::CallNode) && last.receiver.nil? && @app.actions[last.name.to_s])
        bad(last || blk, "#{label} ends in a bool: run actions, then state the property, such as `@unread_count == 0`")
      end
      lines = ["let mut st = State::new();"]
      stmts[0..-2].each { |s| lines << law_stmt(s, e) }
      { "locals" => lines, "expr" => e.bool(last) }
    end

    def law_stmt(s, e)
      if s.is_a?(Prism::CallNode) && s.receiver.nil? && (a = @app.actions[s.name.to_s])
        args = s.arguments&.arguments || []
        bad(s, "`#{a.name}` takes #{a.params.size} argument(s), got #{args.size}") unless args.size == a.params.size
        "st.#{a.name}(#{args.each_with_index.map { |x, i| e.typed(x, a.params[i][1]) }.join(', ')});"
      elsif s.is_a?(Prism::LocalVariableWriteNode)
        e.write_local(s)
      elsif s.is_a?(Prism::CallNode) && s.name == :times && s.receiver && s.block.is_a?(Prism::BlockNode) &&
            (s.arguments.nil? || s.arguments.arguments.empty?)
        count = e.typed(s.receiver, Ty.scalar(:i64))
        params = s.block.parameters&.parameters&.requireds || []
        bad(s.block, "`times` takes at most one index parameter") if params.size > 1
        var = params[0]&.name&.to_s
        body = e.scoped do
          e.bind(var, Local.new(Ty.scalar(:i64), var, nil, false)) if var
          (s.block.body&.body || []).map { |inner| law_stmt(inner, e) }.join("\n")
        end
        "for #{var || '_'} in 0..(#{count}).max(0) {\n#{GpuiDsl.indent(body, 4)}\n}"
      else
        bad(s, "a law runs actions and sets locals, then ends in a bool (state is written by actions)")
      end
    end

    def assign_bits
      @app.slots.each_with_index { |s, i| s.bit = i }
      @app.records.each_value do |r|
        bad(r.node, "#{r.name} has more than #{MAX_BITS} fields") if r.fields.size > MAX_BITS
      end
      names = @app.slots.map(&:name) + @app.actions.keys
      dup = names.find { |n| names.count(n) > 1 }
      bad(@app.actions[dup]&.node || @app.node, "`#{dup}` is both a state slot and an action") if dup
    end

    def default(slot)
      return nil unless slot.default

      e = Expr.new(@app, @path, acc: "self")
      code = e.typed(slot.default, slot.ty)
      bad(slot.default, "a default is a literal") if e.deps.state?
      code
    end

    # An action may run others by name (`list_presets`), but never, through them, itself: that would not end.
    def check_action_cycles
      calls = @app.actions.values.to_h do |a|
        found = []
        walk = lambda do |n|
          found << n.name.to_s if n.is_a?(Prism::CallNode) && n.receiver.nil? && @app.actions.key?(n.name.to_s)
          n.compact_child_nodes.each(&walk)
        end
        walk.call(a.body) if a.body
        [a.name.to_s, found.uniq]
      end
      calls.each_key do |start|
        path = [start]
        visit = lambda do |name|
          calls[name].each do |nxt|
            bad(@app.actions[start].node, "`#{start}` runs itself through #{(path + [nxt]).join(' -> ')}") if nxt == start
            next if path.include?(nxt)

            path.push(nxt)
            visit.call(nxt)
            path.pop
          end
        end
        visit.call(start)
      end
    end

    # A component is used by its snake_case name, like a view and like the built-in elements.
    def check_component_names
      @app.components.each_value do |c|
        if (v = @app.views.values.find { |x| x.snake == c.snake })
          bad(v.node, "view `#{v.name}` and component `#{c.name}` would both be used as `#{c.snake}`")
        end
        bad(c.node, "`#{c.snake}` is a built-in element; name the component differently") if ViewCompiler::ELEMENTS.include?(c.snake)
      end
    end

    def check_window(views)
      w = @app.window
      v = @app.views[w.view]
      bad(w.node, "unknown view `#{w.view}`", word: w.view, from: @app.views.keys) unless v
      bad(w.node, "the window's view takes no props and is not a row view") unless v.kind == :plain
    end

    def check_keys
      @app.keys.each do |k|
        a = @app.actions[k.action]
        bad(k.node, "unknown action `#{k.action}`", word: k.action, from: @app.actions.keys) unless a
        bad(k.node, "a key runs an action with no arguments; `#{k.action}` takes #{a.params.size}") unless a.params.empty?
      end
      @app.held.each do |h|
        slot = @app.slot(h.field)
        bad(h.node, "unknown state `@#{h.field}`", word: h.field, from: @app.slots.map(&:name)) unless slot
        bad(h.node, "`held` writes a `:bool` field of the state; `#{h.field}` is not one") unless slot.kind == :field && slot.ty == Ty.scalar(:bool)
      end
      return unless (t = @app.typed)

      a = @app.actions[t.action]
      bad(t.node, "unknown action `#{t.action}`", word: t.action, from: @app.actions.keys) unless a
      takes_text = a.params.size == 1 && a.params[0][1].kind == :string
      bad(t.node, "`typed` runs an action taking the characters typed, one `:string`; `#{t.action}` does not") unless takes_text
    end

    # Child views are created when their parent mounts, so the view graph must be acyclic. Returns the views
    # children first (the order nothing depends on, but it keeps emitted output stable).
    def mount_order(views)
      order = []
      state = {}
      visit = lambda do |name, from|
        case state[name]
        when :done then return
        when :active then bad(@app.views[from].node, "views contain each other: #{name} is inside itself")
        end
        state[name] = :active
        r = views[name]
        (r.children.map(&:name) + r.each_sites.map { |s| s.row_view.name }).each { |c| visit.call(c, name) }
        state[name] = :done
        order << name
      end
      views.each_key { |n| visit.call(n, n) }
      order
    end
  end
end
