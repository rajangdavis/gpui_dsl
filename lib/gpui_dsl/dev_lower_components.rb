# frozen_string_literal: true

module GpuiDsl
  class DevLower
    # The app's own components, interpreted by the dev host like views (TODO.md, "Dev host", "Frame format":
    # `{"k":"component", ...}`). Prepended to DevLower: `lower` adds a "component:Name" message for each app component
    # some view uses, after the compiler has checked it (ComponentCompiler, as the analyzer does), so an edit to a
    # component is a patch. Library components (slider, color_picker) stay compiled.
    #
    # A component's names are `{"local": ...}` in the host: its props by name, its state as `@name`, its computed values
    # by name, `width` and `height` (its laid-out size), and `left(:ref)`, `top(:ref)`, `width(:ref)`, `height(:ref)`.
    # Handler bodies are statement lists: set (`@y = v`), let (a local), if, emit, run (a named handler), and in `paint`
    # draw (rect, circle, line, triangle).
    module Components
      ZERO = { i64: { "i" => 0 }, f64: { "f" => 0.0 }, bool: { "b" => false }, string: { "s" => "" } }.freeze
      DRAW = { "rect" => 6, "circle" => 5, "line" => 7, "triangle" => 8 }.freeze

      def lower
        result = super
        used = result.components.select { |n| (c = @app.components[n]) && !c.library }
        used.each do |name|
          comp = @app.components[name]
          ComponentCompiler.new(@app, @path, comp).run
          result.messages["component:#{name}"] = json(lower_component(comp))
        end
        result.interpreted = used
        result
      end

      private

      def lower_component(c)
        @comp = c
        @comp_refs = []
        @paint = false
        @with = []
        @locals = {}
        (c.props + c.states).each do |n, ty, _|
          unsupported(c.node, "`#{n}`, a list of tuples, in a component") if ty.kind == :tuples
        end
        (c.props.map(&:first) + c.computed.map(&:first) + %w[width height]).each { |n| @locals[n] = :scalar }
        body = node_for(c.root)
        unsupported(c.root, "a component whose root is not a `column`, `row` or `div`") unless %w[column row div].include?(body["el"])
        body["root"] = true
        {
          "k" => "component", "name" => c.name,
          "props" => c.props.map { |n, _, d| d ? { "name" => n, "default" => expr(d) } : { "name" => n } },
          "states" => c.states.map { |n, ty, d| { "name" => n, "default" => d ? expr(d) : ZERO.fetch(ty.kind) } },
          "computed" => c.computed.map { |n, _, b| { "name" => n, "body" => expr(b.body[0]) } },
          "refs" => @comp_refs.uniq,
          "handlers" => c.handlers.transform_values { |blk| handler(blk) },
          "named" => c.named.transform_values { |blk| handler(blk) },
          "emits" => c.emits&.kind&.to_s,
          "body" => body
        }
      ensure
        @comp = nil
      end

      # `do |x, y| ... end` -> {"params": ["x", "y"], "body": [statements]}
      def handler(block)
        names = (block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
        saved = @locals
        @locals = @locals.merge(names.to_h { |p| [p, :scalar] })
        { "params" => names, "body" => statements(block.body) }
      ensure
        @locals = saved
      end

      # The names a block makes (`v = ...`) are gone after it, as in the compiler.
      def statements(body)
        saved = @locals
        (body&.body || []).map { |s| statement(s) }
      ensure
        @locals = saved
      end

      def statement(s)
        case s
        when Prism::InstanceVariableWriteNode
          name = s.name.to_s.delete_prefix("@")
          unsupported(s, "writing `@#{name}` in `paint`") if @paint
          unsupported(s, "`@#{name}`, which is not a state of #{@comp.name}") unless @comp.states.any? { |n, _, _| n == name }
          { "set" => name, "value" => expr(s.value) }
        when Prism::LocalVariableWriteNode
          value = expr(s.value)
          @locals = @locals.merge(s.name.to_s => :scalar)
          { "let" => s.name.to_s, "value" => value }
        when Prism::IfNode, Prism::UnlessNode then if_statement(s)
        when Prism::CallNode then call_statement(s)
        else unsupported(s, s.class.name.split("::").last)
        end
      end

      def if_statement(s)
        cond = expr(s.predicate)
        cond = { "op" => "!", "args" => [cond] } if s.is_a?(Prism::UnlessNode)
        els = s.is_a?(Prism::UnlessNode) ? s.else_clause : s.subsequent
        other = if els.is_a?(Prism::IfNode) then [statement(els)]
                elsif els then statements(els.statements)
                else []
                end
        { "if" => cond, "then" => statements(s.statements), "else" => other }
      end

      def call_statement(s)
        args = s.arguments&.arguments || []
        name = s.name.to_s
        unsupported(s, "`#{name}` as a statement") unless s.receiver.nil? && s.block.nil?
        if @paint
          unsupported(s, "`#{name}` in `paint` (it draws: rect, circle, line, triangle)") unless DRAW.key?(name)
          unsupported(s, "`#{name}` with #{args.size} values (it takes #{DRAW[name]})") unless args.size == DRAW[name]
          return { "draw" => name, "args" => args.map { |a| expr(a) } }
        end
        if name == "emit"
          unsupported(s, "`emit` in a component that emits nothing") unless @comp.emits
          unsupported(s, "`emit` with other than one value") unless args.size == 1
          return { "emit" => expr(args[0]) }
        end
        if (block = @comp.named[name])
          want = (block.parameters&.parameters&.requireds || []).size
          unsupported(s, "`#{name}` with #{args.size} values (it takes #{want})") unless args.size == want
          return { "run" => name, "args" => args.map { |a| expr(a) } }
        end
        unsupported(s, "`#{name}` as a statement")
      end

      # `paint :absolute, size: disc do |w, h| ... end`
      def paint_node(n, pos, flags, kw)
        unsupported(n, "`paint` outside a component") unless @comp
        unsupported(n, "`paint do |w, h| ... end`") unless pos.empty? && n.block
        names = (n.block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
        unsupported(n.block, "`paint` with more than its width and height") if names.size > 2
        saved = @locals
        @paint = true
        @locals = @locals.merge(names.to_h { |p| [p, :scalar] })
        styled({ "el" => "paint", "params" => names, "body" => statements(n.block.body) }, flags, kw)
      ensure
        @paint = false
        @locals = saved if saved
      end

      # `ref: :track` and `on_mouse_down: :grab` on a container of a component.
      def comp_events(node_at, node, kw, clicks)
        if clicks.compact.any?
          unsupported(node_at, "`on_click:`, `toggle:` or `set:` in a component (it reaches its owner only through `emit`)")
        end
        if (ref = kw.delete("ref"))
          unsupported(ref, "`ref:` that is not a name") unless ref.is_a?(Prism::SymbolNode)
          node["ref"] = ref.unescaped
          @comp_refs << ref.unescaped
        end
        events = %w[mouse_down mouse_move mouse_up].to_h { |k| [k, kw.delete("on_#{k}")] }.compact
        events.each do |k, v|
          ok = v.is_a?(Prism::SymbolNode) && @comp.named[v.unescaped]
          unsupported(v, "`on_#{k}:` that does not name an `on :name` handler") unless ok
        end
        node["events"] = events.transform_values(&:unescaped) unless events.empty?
      end

      def comp_state(n)
        name = n.name.to_s.delete_prefix("@")
        unsupported(n, "`@#{name}`, which is not a state of #{@comp.name}") unless @comp.states.any? { |s, _, _| s == name }
        { "local" => "@#{name}" }
      end

      # `left(:track)` and the rest: a measured element's box, relative to the component.
      def comp_box(n, name, args)
        unsupported(n, "`#{name}(:ref)` with other than a ref name") unless args.size == 1 && args[0].is_a?(Prism::SymbolNode)
        unsupported(n, "`#{name}(:ref)` in `paint`") if @paint
        { "local" => "#{name}(:#{args[0].unescaped})" }
      end
    end

    prepend Components
  end
end
