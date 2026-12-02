# frozen_string_literal: true

module GpuiDsl
  # A compiled `component`: its root element's builder chain (`render`), each mouse handler's and named handler's
  # statements, its computed values, the elements it measures (`refs`), and Rust for each prop's and state's
  # starting value. `result` is the ViewCompiler result of its root (for tooltips and the like).
  CompiledComponent = Struct.new(:comp, :render, :handlers, :named, :computed, :refs, :prop_defaults, :state_defaults,
                                 :result)

  # Compiles a `component` (see Reader#read_component) to what the emitter writes as one store-crate module: a gpui
  # entity whose fields are its props and state, synced from its owner's render and changed by its handlers.
  class ComponentCompiler
    include Diag

    # A handler's block parameters, in order: [Rust name, Ty]. Mouse handlers get the position relative to the
    # component, and `on_mouse_move`/named handlers whether the left button is down.
    PARAMS = [["__x", :f64], ["__y", :f64], ["__pressed", :bool]].freeze
    COUNTS = { "mouse_down" => 2, "mouse_up" => 2, "mouse_move" => 3, "drag" => 2 }.freeze

    Body = Struct.new(:body)

    def initialize(app, path, comp)
      @app = app
      @path = path
      @comp = comp
    end

    def run
      c = @comp
      own = c.states.to_h { |n, ty, _| [n, ty] }
      locals = c.props.to_h { |n, ty, _| [n, Local.new(ty, "self.#{n}", nil, false)] }
      %w[width height].each do |n|
        bad(c.node, "`#{n}` is the component's laid-out size; a prop cannot take that name") if locals[n]
        locals[n] = Local.new(Ty.scalar(:f64), "self.__#{n}()", nil, false)
      end
      exprs = []
      # Computed values, each reading the props, state and the computed values declared before it.
      computed = c.computed.map do |n, ty, body|
        e = Expr.new(@app, @path, acc: "self", locals: locals, own: own)
        exprs << e
        code = e.typed(e.body_expr(body, "a computed value"), ty)
        locals[n] = Local.new(ty, "self.__c_#{n}()", nil, false)
        [n, ty, code]
      end
      counts = c.named.transform_values { |b| params_of(b, 3).size }
      calls = c.named.transform_values { |b| PARAMS.first(params_of(b, 3).size).map { |_, k| Ty.scalar(k) } }
      view = View.new(c.name, :component, [], nil, nil, Body.new([c.root]), c.node)
      vc = ViewCompiler.new(@app, @path, view, component: [locals, own, c.emits, counts])
      result = vc.run
      exprs << vc.instance_variable_get(:@expr)
      block_code = lambda do |block, max|
        names = params_of(block, max)
        hl = locals.merge(names.each_with_index.to_h { |n, i| [n, Local.new(Ty.scalar(PARAMS[i][1]), PARAMS[i][0], nil, false)] })
        e = Expr.new(@app, @path, acc: "self", locals: hl, own: own, emits: c.emits, calls: calls)
        exprs << e
        e.stmts(block.body)
      end
      handlers = c.handlers.to_h { |kind, block| [kind, block_code.(block, COUNTS.fetch(kind))] }
      named = c.named.to_h { |n, block| [n, [params_of(block, 3).size, block_code.(block, 3)]] }
      exprs.flat_map(&:refs_used).each do |ref, node|
        bad(node, "no element has `ref: :#{ref}`", word: ref, from: result.refs) unless result.refs.include?(ref)
      end
      lit = ->(node, ty) { node ? literal(node, ty) : zero(ty) }
      CompiledComponent.new(c, result.render, handlers, named, computed, result.refs, c.props.map { |_, ty, d| lit.(d, ty) },
                            c.states.map { |_, ty, d| lit.(d, ty) }, result)
    end

    def params_of(block, max)
      names = (block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
      bad(block, "a handler gives at most #{max} values: `do |#{%w[x y pressed].first(max).join(', ')}|`") if names.size > max
      names
    end

    def literal(node, ty)
      e = Expr.new(@app, @path, acc: "self")
      code = e.typed(node, ty)
      bad(node, "a default is a literal") if e.deps.state?
      code
    end

    def zero(ty) = { i64: "0", f64: "0.0", bool: "false", string: "String::new()", tuples: "Vec::new()" }[ty.kind]
  end
end
