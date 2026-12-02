# frozen_string_literal: true

module GpuiDsl
  # What a body reads, by name. `fields`: state slots (any change to a scalar or derive; a list's key set or order).
  # `items`: per list, the record fields read on ANY item. `own`: the record fields a row view reads on its OWN item.
  class Deps
    attr_reader :fields, :items, :own

    def initialize
      @fields = Set.new
      @items = Hash.new { |h, k| h[k] = Set.new }
      @own = Set.new
    end

    def state? = !fields.empty? || items.values.any? { |s| !s.empty? }

    # A Rust `Deps { .. }` literal; every list gets its item mask.
    def rust(app)
      f = fields.map { |n| app.slot(n).const }
      f_expr = case f.size
               when 0 then "FieldMask::EMPTY"
               when 1 then f.first
               else "FieldMask::of(&[#{f.join(', ')}])"
               end
      parts = ["fields: #{f_expr}"]
      app.lists.each do |l|
        rec = app.records[l.ty.name]
        m = items.fetch(l.name, Set.new).map { |n| rec.mask_const(n) }
        parts << "#{l.name}: #{m.empty? ? '0' : m.join(' | ')}"
      end
      "Deps { #{parts.join(', ')} }"
    end
  end

  # A name an expression can see. `rust` is the Rust expression for it. A record local that is an item of a list
  # carries `item_of` (its field reads become item deps); a row view's own item also carries `own`.
  # `var` marks a local the body declared itself, so it may be reassigned.
  Local = Struct.new(:ty, :rust, :item_of, :own, :var)

  # The gpui_dsl surface for R2rCore::Body: bare built-in calls (persist, colors, math, box/window queries),
  # statements (persist, timers, paint draws, component emit), and value-method extensions on scalars, records,
  # keyed lists, and tuple lists. Everything plain Ruby (operators, logic, conditionals, interpolation, core string
  # methods, comparisons) runs through R2rCore::Body itself.
  BODY_SURFACE = R2rCore::BodySurface.build(
    host: self,
    calls: {
      save: R2rCore::BodySurface.handler { |body, n, _env| n.block.nil? ? body.persist_expr(n, body.call_args(n)) : nil },
      load: R2rCore::BodySurface.handler { |body, n, _env| n.block.nil? ? body.persist_expr(n, body.call_args(n)) : nil },
      sent?: R2rCore::BodySurface.handler { |body, n, _env| n.block.nil? ? body.sent_expr(n, body.call_args(n)) : nil },
      contrast: R2rCore::BodySurface.handler { |body, n, _env| body.contrast_expr(n, body.call_args(n)) },
      hsv: R2rCore::BodySurface.handler { |body, n, _env| body.hsv_expr(n, body.call_args(n)) },
      hue: R2rCore::BodySurface.handler { |body, n, _env| body.hsv_expr(n, body.call_args(n)) },
      saturation: R2rCore::BodySurface.handler { |body, n, _env| body.hsv_expr(n, body.call_args(n)) },
      brightness: R2rCore::BodySurface.handler { |body, n, _env| body.hsv_expr(n, body.call_args(n)) },
      sin: R2rCore::BodySurface.handler { |body, n, _env| body.math_expr(n, body.call_args(n)) },
      cos: R2rCore::BodySurface.handler { |body, n, _env| body.math_expr(n, body.call_args(n)) },
      sqrt: R2rCore::BodySurface.handler { |body, n, _env| body.math_expr(n, body.call_args(n)) },
      invert: R2rCore::BodySurface.handler { |body, n, _env| body.invert_expr(n, body.call_args(n)) },
      theme_color: R2rCore::BodySurface.handler { |body, n, _env| body.theme_color_expr(n, body.call_args(n)) },
      theme_color_name: R2rCore::BodySurface.handler { |body, n, _env| body.theme_color_name_expr(n, body.call_args(n)) },
      data_path: R2rCore::BodySurface.handler { |body, n, _env| body.data_path_expr(n, body.call_args(n)) },
      commands_matching: R2rCore::BodySurface.handler { |body, n, _env| body.commands_matching_expr(n, body.call_args(n)) },
      left: R2rCore::BodySurface.handler { |body, n, _env| body.box_expr(n, body.call_args(n)) },
      top: R2rCore::BodySurface.handler { |body, n, _env| body.box_expr(n, body.call_args(n)) },
      width: R2rCore::BodySurface.handler { |body, n, _env| body.box_expr(n, body.call_args(n)) },
      height: R2rCore::BodySurface.handler { |body, n, _env| body.box_expr(n, body.call_args(n)) },
      window_width: R2rCore::BodySurface.handler { |body, n, _env| body.window_expr(n, body.call_args(n)) },
      window_height: R2rCore::BodySurface.handler { |body, n, _env| body.window_expr(n, body.call_args(n)) },
      frame_ms: R2rCore::BodySurface.handler { |body, n, _env| body.window_expr(n, body.call_args(n)) }
    },
    statements: {
      save: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? ["#{body.persist_expr(s, body.call_args(s))[0]};"] : nil },
      load: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? ["#{body.persist_expr(s, body.call_args(s))[0]};"] : nil },
      after: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? [body.after_stmt(s, body.call_args(s))] : nil },
      run_command: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? [body.run_command_stmt(s, body.call_args(s))] : nil },
      theme_set_color: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? [body.theme_set_color_stmt(s, body.call_args(s))] : nil },
      theme_invert: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? [body.theme_invert_stmt(s, body.call_args(s))] : nil },
      theme_reset: R2rCore::BodySurface.handler { |body, s, _env| s.block.nil? ? [body.theme_reset_stmt(s, body.call_args(s))] : nil },
      emit: R2rCore::BodySurface.handler { |body, s, _env| body.emit_stmt(s, body.call_args(s)) },
      rect: R2rCore::BodySurface.handler { |body, s, _env| body.paint_draw_stmt(s, body.call_args(s)) },
      circle: R2rCore::BodySurface.handler { |body, s, _env| body.paint_draw_stmt(s, body.call_args(s)) },
      triangle: R2rCore::BodySurface.handler { |body, s, _env| body.paint_draw_stmt(s, body.call_args(s)) },
      line: R2rCore::BodySurface.handler { |body, s, _env| body.paint_draw_stmt(s, body.call_args(s)) }
    },
    values: {
      gpui_record: R2rCore::BodySurface.handler { |body, n, _env, recv| body.field_read(n, recv[0], body.sym_to_ty(recv[1])) },
      gpui_tuples: R2rCore::BodySurface.handler { |body, n, _env, recv| body.tuples_method(n, recv[0], body.sym_to_ty(recv[1]), body.call_args(n)) },
      gpui_list: R2rCore::BodySurface.handler { |body, n, _env, recv| body.list_method(n, recv[0], body.sym_to_ty(recv[1]), body.call_args(n)) },
      string: R2rCore::BodySurface.handler { |body, n, _env, recv| body.gpui_string_method(n, recv, body.call_args(n)) },
      i64: R2rCore::BodySurface.handler { |body, n, _env, recv| body.gpui_num_method(n, recv, Ty.scalar(:i64), body.call_args(n)) },
      f64: R2rCore::BodySurface.handler { |body, n, _env, recv| body.gpui_num_method(n, recv, Ty.scalar(:f64), body.call_args(n)) }
    }
  )

  # Compiles one body's expressions and statements to Rust via R2rCore::Body, type-checks them and records reactive
  # dependencies. `acc` is the Rust expression for the state (`self` in actions and derives, `st` in views).
  class Expr < R2rCore::Body
    attr_reader :deps

    # In a component: [[ref name, node], ...] read with `width(:name)` and friends, checked against its `ref:`s.
    def refs_used = @host.refs_used

    # `effects`: the body is an action or `init`, so it may read and write files (`save`, `load`).
    # `host`: what the target's expressions add (an ExprGpui: element boxes, the window's size, paint draws).
    # `own`: in a component, {name => Ty} of its own state: `@x` reads and writes `self.x`, and app state is out of
    # reach. `emits`: the Ty a component handler's `emit v` reports.
    # `calls`: in a component handler, {name => [param Tys]} of its named handlers (`pick x, y` runs one).
    # `law`: the body is a law's, which may ask what the actions sent (`sent?(Midi.send_cc(1, 14, 72))`).
    def initialize(app, path, acc:, deps: Deps.new, locals: {}, upto: nil, effects: false, host: nil, own: nil,
                   emits: nil, calls: nil, law: false, action: nil)
      super(BODY_SURFACE, path, { "fields" => [] })
      @law = law
      @action = action
      @app = app
      @acc = acc
      @effects = effects
      @host = host || ExprGpui.new
      @own = own
      @emits = emits
      @calls = calls
      @deps = deps
      @scopes = [locals.dup]
      @upto = upto # a derive may read only the derives declared before it
      @tmp = 0
    end

    def lookup(name) = @scopes.reverse_each.lazy.map { |s| s[name] }.find(&:itself)
    def bind(name, local) = @scopes.last[name] = local

    # Every name in reach here, innermost last (a `times` index included), for a probe that must not record deps.
    def visible_locals = @scopes.reduce({}) { |all, s| all.merge(s) }

    def scoped
      @scopes.push({})
      yield
    ensure
      @scopes.pop
    end

    def fresh(base) = "#{base}#{@tmp += 1}"

    def body_expr(stmts, what)
      list = stmts&.body || []
      bad(stmts || @app.node, "#{what} is one expression") unless list.size == 1
      list[0]
    end

    def ty_to_sym(ty)
      case ty.kind
      when :record then :"gpui_record:#{ty.name}"
      when :list then :"gpui_list:#{ty.name}"
      when :tuples then :"gpui_tuples:#{ty.name.join(',')}"
      else ty.kind
      end
    end

    def sym_to_ty(sym)
      s = sym.to_s
      if s.start_with?("gpui_record:")
        Ty.new(kind: :record, name: s.delete_prefix("gpui_record:"))
      elsif s.start_with?("gpui_list:")
        Ty.new(kind: :list, name: s.delete_prefix("gpui_list:"))
      elsif s.start_with?("gpui_tuples:")
        Ty.tuples(s.delete_prefix("gpui_tuples:").split(",").map(&:to_sym))
      else
        Ty.scalar(sym)
      end
    end

    # -> [rust, Ty]. A list-typed result is a place (`self.threads`), usable only as a receiver.
    def compile(n)
      r = expr(n, {})
      [wrap(r), sym_to_ty(r[1])]
    end

    # `label: "..."` on an element: a string expression that reads state and locals, and nothing of the target (the
    # window, an element's box, a draw). Parsed and type-checked, not drawn yet.
    def label(n)
      code, ty = scalar(n)
      bad(n, "label: takes a string, got #{ty}") unless ty == Ty.scalar(:string)
      bad(n, "label: cannot read an element's box") unless refs_used.empty?
      code
    end

    def bool(n)
      code, ty = compile(n)
      bad(n, "expected a bool, got #{ty}") unless ty.kind == :bool
      code
    end

    def scalar(n)
      code, ty = compile(n)
      bad(n, "expected a value, got #{ty}") unless ty.scalar?
      [code, ty]
    end

    def typed(n, want)
      return tuple_list(n, want) if want.kind == :tuples && n.is_a?(Prism::ArrayNode)
      return item_list(n, want) if LIST_ITEMS.key?(want.kind)

      code, ty = want.scalar? ? scalar(n) : compile(n)
      bad(n, "expected #{want}, got #{ty}") unless ty == want
      code
    end

    LIST_ITEMS = { strings: :string, i64s: :i64, f64s: :f64 }.freeze

    # `["raj", @name]` or `[1, @count]` for a list field of a connected part's operation.
    def item_list(n, want)
      item = Ty.scalar(LIST_ITEMS.fetch(want.kind))
      bad(n, "expected a list of #{item} written out, such as `[a, b]`") unless n.is_a?(Prism::ArrayNode)
      "vec![#{n.elements.map { |e| typed(e, item) }.join(', ')}]"
    end

    # `[[@background, 4.5, "background"], ...]` for a tuple-list prop.
    def tuple_list(n, want)
      items = n.elements.map do |e|
        unless e.is_a?(Prism::ArrayNode) && e.elements.size == want.elems.size
          bad(e, "each item is a list of #{want.elems.size}: #{want.elems.map(&:to_s).join(', ')}")
        end
        "(#{e.elements.zip(want.elems).map { |x, t| typed(x, t) }.join(', ')})"
      end
      "vec![#{items.join(', ')}]"
    end

    # One `{ |t| ... }` block over the items of list `list_name` (a view's `select`/`reject`/`sort_by`): `t`'s field
    # reads become item deps of the body that holds it, and its state reads become slot deps. -> [param, rust, Ty]
    def block_param(blk, *rest)
      return super unless rest.empty?

      gpui_block_param(blk)
    end

    def item_block(block, list_name, rec_name, want: nil)
      param = gpui_block_param(block)
      scoped do
        bind(param, Local.new(Ty.new(kind: :record, name: rec_name), param, list_name, false))
        node = body_expr(block.body, "the block")
        return [param, typed(node, want), want] if want

        code, ty = scalar(node)
        [param, code, ty]
      end
    end

    # ---- BODY_SURFACE call & value handlers ----------------------------------------------------------------------

    # `save(path)` writes every scalar state field to a flat JSON file; `load(path)` sets each field the file has
    # (through the same equality guards as `@x = v`). Both are true when the file was written or read.
    def persist_expr(n, args)
      bad(n, "`#{n.name}(path)` takes one path") unless args.size == 1
      bad(n, "`#{n.name}` reads or writes a file, so it runs only in an action or `init`") unless @effects
      path = typed(args[0], Ty.scalar(:string))
      code = n.name == :save ? "self.__save_json(&#{path})" : "self.__load_json(&#{path}, &mut __ch)"
      [code, :bool, true]
    end

    # `sent?(Midi.send_cc(1, 14, 72))` in a law: true when the law's actions queued that effect with those values.
    def sent_expr(n, args)
      bad(n, "`sent?` is a law's question about what its actions sent") unless @law
      call = args[0]
      file = call.is_a?(Prism::CallNode) && call.receiver.is_a?(Prism::ConstantReadNode) && @app.bindings[call.receiver.name.to_s]
      bad(n, "`sent?(Module.effect(args))` takes one call of a binding's effect") unless args.size == 1 && file && call.block.nil?
      cargs, then_node, fail_node = split_then(call.arguments&.arguments || [])
      fn = binding_fn(call, file, cargs)
      list_only(call, file, fn)
      bad(call, "#{file.module_name}.#{fn.name} is not an effect, so nothing sends it") unless fn.effect
      ["#{@acc}.__effects.contains(&#{effect_value(call, file, fn, cargs, then_node, fail_node)})", :bool, true]
    end

    # WCAG 2 contrast ratio of two 0xRRGGBB colors (1.0 to 21.0): text needs 4.5, large text and borders 3.0.
    def contrast_expr(n, args)
      return nil unless n.block.nil? && lookup("contrast").nil?

      bad(n, "`contrast(fg, bg)` takes two colors") unless args.size == 2
      ["contrast(#{typed(args[0], Ty.scalar(:i64))}, #{typed(args[1], Ty.scalar(:i64))})", :f64, true]
    end

    # Colors in HSV: `hsv(h, s, v)` (h in degrees, s and v 0.0 to 1.0) is 0xRRGGBB; `hue(c)` (degrees),
    # `saturation(c)` and `brightness(c)` (0.0 to 1.0) take one apart.
    def hsv_expr(n, args)
      return nil unless n.block.nil? && lookup(n.name.to_s).nil?

      if n.name == :hsv
        bad(n, "`hsv(h, s, v)` takes three numbers") unless args.size == 3
        hsv = args.map { |a| typed(a, Ty.scalar(:f64)) }
        return ["hsv(#{hsv.join(', ')})", :i64, true]
      end
      bad(n, "`#{n.name}(color)` takes one color") unless args.size == 1
      ["#{n.name}(#{typed(args[0], Ty.scalar(:i64))})", :f64, true]
    end

    # `sin(a)`, `cos(a)` (radians) and `sqrt(x)`, for drawing.
    def math_expr(n, args)
      return nil unless n.block.nil? && lookup(n.name.to_s).nil?

      bad(n, "`#{n.name}(x)` takes one number") unless args.size == 1
      ["(#{typed(args[0], Ty.scalar(:f64))}).#{n.name}()", :f64, true]
    end

    # The color with its lightness inverted (dark <-> light), hue and saturation kept; its own inverse.
    def invert_expr(n, args)
      return nil unless n.block.nil? && lookup("invert").nil?

      bad(n, "`invert(color)` takes one color") unless args.size == 1
      ["invert(#{typed(args[0], Ty.scalar(:i64))})", :i64, true]
    end

    # Reads a declared `theme` color token by its name (0 for an unknown name).
    def theme_color_expr(n, args)
      return nil unless n.block.nil? && lookup("theme_color").nil?

      bad(n, "`theme_color(name)` takes one string") unless args.size == 1
      bad(n, "`theme_color` cannot read app state from a component") if @own
      colors = @app.slots.select { |sl| sl.token == :color }
      colors.each { |sl| @deps.fields << sl.name }
      arms = colors.map { |sl| "#{GpuiDsl.rstr(sl.name)} => #{@acc}.#{sl.name}," }.join(" ")
      ["match (#{typed(args[0], Ty.scalar(:string))}).as_str() { #{arms} _ => 0 }", :i64, true]
    end

    # The 0-based name of a declared `theme` color token in declaration order ("" when out of range).
    def theme_color_name_expr(n, args)
      return nil unless n.block.nil? && lookup("theme_color_name").nil?

      bad(n, "`theme_color_name(index)` takes one integer") unless args.size == 1
      colors = @app.slots.select { |sl| sl.token == :color }
      arms = colors.each_with_index.map { |sl, i| "#{i} => #{GpuiDsl.rstr(sl.name)}," }.join(" ")
      ["match #{typed(args[0], Ty.scalar(:i64))} { #{arms} _ => #{GpuiDsl.rstr("")} }.to_string()", :string, true]
    end

    def theme_set_color_stmt(s, args)
      bad(s, "`theme_set_color` only runs in actions and `init`") if @own || !@effects
      bad(s, "`theme_set_color(name, value)` takes a string and a color") unless args.size == 2
      name = typed(args[0], Ty.scalar(:string))
      val = typed(args[1], Ty.scalar(:i64))
      arms = @app.slots.select { |sl| sl.token == :color }.map do |sl|
        "#{GpuiDsl.rstr(sl.name)} => if self.#{sl.name} != __v { self.#{sl.name} = __v; __ch.fields |= #{sl.const}; },"
      end
      "{\n    let __name = #{name};\n    let __v = #{val};\n    match __name.as_str() {\n#{GpuiDsl.indent(arms.join("\n"), 8)}\n        _ => {}\n    }\n}"
    end

    def theme_invert_stmt(s, args)
      bad(s, "`theme_invert` only runs in actions and `init`") if @own || !@effects
      bad(s, "`theme_invert` takes no arguments") unless args.empty?
      lines = @app.slots.select { |sl| sl.token == :color }.map do |sl|
        "let __v = invert(self.#{sl.name}); if self.#{sl.name} != __v { self.#{sl.name} = __v; __ch.fields |= #{sl.const}; }"
      end
      "{\n#{GpuiDsl.indent(lines.join("\n"), 4)}\n}"
    end

    def theme_reset_stmt(s, args)
      bad(s, "`theme_reset` only runs in actions and `init`") if @own || !@effects
      bad(s, "`theme_reset` takes no arguments") unless args.empty?
      lines = @app.slots.select(&:token).map do |sl|
        "if self.#{sl.name} != __def.#{sl.name} { self.#{sl.name} = __def.#{sl.name}; __ch.fields |= #{sl.const}; }"
      end
      "{\n    let __def = Self::__defaults();\n#{GpuiDsl.indent(lines.join("\n"), 4)}\n}"
    end

    # A path in the app's own data folder (where `stored: true` fields live), for `save` and `load`.
    # `app: "themes"` names another gpui_dsl app's folder, to read what that app saved (a theme).
    def data_path_expr(n, args)
      return nil unless n.block.nil?

      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
      rel = kw ? args[0..-2] : args
      other = kw&.elements&.find { |el| el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "app" }
      ok = rel.size == 1 && (kw.nil? || (kw.elements.size == 1 && other))
      bad(n, "`data_path(\"name.json\")` takes one relative path, and optionally `app: \"other_app\"`") unless ok
      app = other ? "&#{typed(other.value, Ty.scalar(:string))}" : "APP_NAME"
      ["data_path(#{app}, &#{typed(rel[0], Ty.scalar(:string))})", :string, true]
    end

    def commands_matching_expr(n, args)
      return nil unless n.block.nil? && lookup("commands_matching").nil?

      bad(n, "`commands_matching(query)` takes one string") unless args.size == 1
      ["State::__commands_matching(&#{typed(args[0], Ty.scalar(:string))})", :string, true]
    end

    def box_expr(n, args)
      return nil unless @own && @host.box_call?(n, args)

      code, ty = @host.ref_box(self, n, args)
      [code, ty_to_sym(ty), true]
    end

    def window_expr(n, args)
      return nil unless args.empty? && n.block.nil? && @host.window_name?(n) && lookup(n.name.to_s).nil?

      code, ty = @host.window_size(self, n)
      [code, ty_to_sym(ty), true]
    end

    def field_read(n, recv, rty)
      bad(n.block, "`#{n.name}` does not take a block here") if n.block
      rec = @app.records[rty.name]
      f = rec.field(n.name.to_s)
      bad(n, "#{rec.name} has no field `#{n.name}`", word: n.name, from: rec.fields.map(&:name)) unless f
      r = n.receiver
      named = r.is_a?(Prism::LocalVariableReadNode) || (r.is_a?(Prism::CallNode) && r.receiver.nil?)
      l = named ? lookup(r.name.to_s) : nil
      if l&.own
        @deps.own << f.name
      elsif l&.item_of
        @deps.items[l.item_of] << f.name
      end
      code = "#{recv}.#{f.name}"
      code += ".clone()" if f.ty.kind == :string
      [code, ty_to_sym(f.ty), true]
    end

    def tuples_method(n, recv, rty, args)
      return tuple_block(n, recv, rty) if %i[count any? all?].include?(n.name) && n.block

      bad(n.block, "`#{n.name}` does not take a block here") if n.block
      case n.name
      when :size, :length, :count then ["(#{recv}.len() as i64)", :i64, true]
      when :empty? then ["#{recv}.is_empty()", :bool, true]
      else bad(n, "a tuple list has `size`, `empty?`, and `count`/`any?`/`all?` with a block", word: n.name, from: %w[size empty?])
      end
    end

    def list_method(n, recv, rty, args)
      return list_block_expr(n, recv, rty) if %i[count any? all?].include?(n.name) && n.block

      bad(n.block, "`#{n.name}` does not take a block here") if n.block
      if n.name == :key?
        rec = @app.records[rty.name]
        bad(n, "`key?` takes the key") unless args.size == 1
        return ["#{recv}.get(&#{typed(args[0], rec.key_ty)}).is_some()", :bool, true]
      end
      bad(n, "`#{n.name}` takes no arguments") unless args.empty?
      case n.name
      when :size, :length, :count then ["(#{recv}.len() as i64)", :i64, true]
      when :empty? then ["#{recv}.is_empty()", :bool, true]
      when :[] then bad(n, "read one field by key: `@list[key].field`")
      else bad(n, "lists have no `#{n.name}` here", word: n.name, from: %w[size length count empty? count any? all? key?])
      end
    end

    def gpui_string_method(n, recv, args)
      r = wrap(recv)
      case n.name
      when :to_s then args.empty? ? [recv[0], :string, recv[2]] : nil
      when :hex
        bad(n, "`hex` takes no arguments") unless args.empty?
        ["rb_hex(&#{r})", :i64, true]
      when :to_i
        bad(n, "`to_i` takes no arguments") unless args.empty?
        ["rb_to_i(&#{r})", :i64, true]
      when :delete_prefix
        bad(n, "`delete_prefix` takes one string") unless args.size == 1
        ["rb_delete_prefix(&#{r}, &#{typed(args[0], Ty.scalar(:string))})", :string, true]
      when :rjust
        bad(n, "`rjust(width, pad)` takes a width and a pad string") unless args.size == 2
        ["rb_rjust(&#{r}, #{typed(args[0], Ty.scalar(:i64))}, &#{typed(args[1], Ty.scalar(:string))})", :string, true]
      end
    end

    def gpui_num_method(n, recv, rty, args)
      r = wrap(recv)
      if n.name == :to_s && args.size == 1 && rty.kind == :i64
        return ["rb_to_s_radix(#{r}, #{typed(args[0], Ty.scalar(:i64))})", :string, true]
      end
      if %i[max min].include?(n.name) && args.size == 1 && rty.num?
        return ["#{r}.#{n.name}(#{typed(args[0], rty)})", rty.kind, true]
      end
      if n.name == :clamp && args.size == 2 && rty.num?
        return ["#{r}.clamp(#{typed(args[0], rty)}, #{typed(args[1], rty)})", rty.kind, true]
      end
      if n.name == :round && args.size == 1 && rty.kind == :f64
        return ["rb_round(#{r}, #{typed(args[0], Ty.scalar(:i64))})", :f64, true]
      end
      return nil unless args.empty?

      case [n.name, rty.kind]
      in [:to_s, :f64] then ["#{r}.to_string()", :string, true]
      in [:to_f, :i64] then ["(#{r} as f64)", :f64, true]
      in [:to_i, :f64] then ["(#{r} as i64)", :i64, true]
      in [:abs, :i64] then ["rb_abs(#{r})", :i64, true]
      in [:abs, :f64] then ["#{r}.abs()", :f64, true]
      in [:round, :f64] then ["(#{r}.round() as i64)", :i64, true]
      else nil
      end
    end

    # ---- statements (init and action bodies; `@acc` is `self`, changes go to `__ch`) ----

    # With 2 args: R2rCore::Body#stmts (used by R2rCore::Body#branch for `if` expression branches).
    # With 1 arg: gpui statement list (actions, init, component handlers, paint blocks).
    def stmts(node, env = nil)
      return super(node, env) if env

      (node&.body || []).map { |s| stmt(s) }.join("\n")
    end

    def stmt(s)
      case s
      when Prism::InstanceVariableWriteNode then write_slot(s)
      when Prism::LocalVariableWriteNode then write_local(s)
      when Prism::IfNode, Prism::UnlessNode then if_stmt(s)
      when Prism::CaseNode then case_stmt(s)
      when Prism::CallNode then call_stmt(s)
      else bad(s, "#{nodename(s)} is not supported as a statement")
      end
    end

    def write_local(s)
      name = s.name.to_s
      code, ty = scalar(s.value)
      if (l = lookup(name))
        bad(s, "`#{name}` is #{l.ty}, not #{ty}") unless l.ty == ty
        bad(s, "`#{name}` is not a local this body declared, so it cannot be reassigned") unless l.var
        "#{name} = #{code};"
      else
        bind(name, Local.new(ty, name, nil, false, true))
        "let mut #{name} = #{code};"
      end
    end

    # `after(ms, :action)`: runs a no-argument action once, `ms` milliseconds later (a toast that hides itself).
    # The state only records it; the store starts the timer when the action that scheduled it returns.
    def after_stmt(s, args)
      usage = "`after(milliseconds, :action)`"
      bad(s, usage) unless args.size == 2 && args[1].is_a?(Prism::SymbolNode)
      bad(s, "`after` starts a timer, so it runs only in an action") unless @effects == true
      name = args[1].unescaped
      a = @app.actions[name]
      bad(args[1], "unknown action `#{name}`", word: name, from: @app.actions.keys) unless a
      bad(args[1], "`after` runs an action with no arguments; `#{name}` takes #{a.params.size}") unless a.params.empty?
      ms = typed(args[0], Ty.scalar(:i64))
      "self.__after.push(((#{ms}).max(0) as u64, AfterAction::#{name.split('_').map(&:capitalize).join}));"
    end

    def run_command_stmt(s, args)
      bad(s, "`run_command(name)` takes one command name") unless args.size == 1
      bad(s, "`run_command` runs only in an action or `init`") unless @effects && @acc == "self"
      "self.__run_command(&#{typed(args[0], Ty.scalar(:string))}, &mut __ch);"
    end

    def emit_stmt(s, args)
      return nil unless s.block.nil? && @own

      bad(s, "this component emits nothing; declare `emits :type`") unless @emits
      bad(s, "`emit value` takes one value") unless args.size == 1
      ["(self.__emit)(#{typed(args[0], @emits)}, window, cx);"]
    end

    def paint_draw_stmt(s, args)
      code = @host.paint_stmt(self, s, args)
      code ? [code] : nil
    end

    private

    # ---- R2rCore::Body hooks -------------------------------------------------------------------------------------

    def literal_int(n) = ["#{n.value}i64", :i64, true]
    def literal_float(n) = ["#{n.value}f64", :f64, true]
    def literal_str(n) = ["String::from(#{GpuiDsl.rstr(n.unescaped)})", :string, true]
    def literal_nil(n) = bad(n, "there is no nil: every field has a value (use a default)")

    def read_local(n, _env) = local_val(n, n.name.to_s)

    def read_ivar(n, _env)
      name = n.name.to_s.delete_prefix("@")
      if @own
        ty = @own[name]
        bad(n, "a component reads its props and its own state; `@#{name}` is not its state", word: name, from: @own.keys) unless ty
        return [ty.kind == :string ? "#{@acc}.#{name}.clone()" : "#{@acc}.#{name}", ty_to_sym(ty), true]
      end
      slot = @app.slot(name)
      bad(n, "unknown state `@#{name}`", word: name, from: @app.slots.map(&:name)) unless slot
      if @upto && slot.kind == :derive && @app.derives.index(slot) >= @app.derives.index(@upto)
        bad(n, "derive `#{@upto.name}` reads `@#{name}`, which is not declared before it")
      end
      @deps.fields << name
      code = "#{@acc}.#{name}"
      code += ".clone()" if slot.ty.kind == :string
      [code, ty_to_sym(slot.ty), true]
    end

    # `:primary`: the value of the theme token `primary` (a read of its field).
    def read_symbol(n, _want)
      name = n.unescaped
      slot = @app.slot(name)
      bad(n, "`:#{name}` is not a theme token", word: name, from: @app.slots.select(&:token).map(&:name)) unless slot&.token
      @deps.fields << name
      code = "#{@acc}.#{name}"
      code += ".clone()" if slot.ty.kind == :string
      [code, ty_to_sym(slot.ty), true]
    end

    def local_val(n, name)
      l = lookup(name)
      bad(n, "unknown name `#{name}`", word: name, from: @scopes.flat_map(&:keys)) unless l
      code = l.rust
      code += ".clone()" if %i[string record].include?(l.ty.kind)
      [code, ty_to_sym(l.ty), true]
    end

    def kept(_node, r) = r
    def cond_test(c) = wrap(c)
    def orderable?(t) = %i[i64 f64 string].include?(t)

    def interp_value(part, v)
      ty = sym_to_ty(v[1])
      bad(part, "expected a value, got #{ty}") unless ty.scalar?
      wrap(v)
    end

    def unify(n, a, b)
      return a if a == b

      bad(n, "needs both sides the same type, got #{sym_to_ty(a)} and #{sym_to_ty(b)} (convert with .to_f or .to_i)")
    end

    # Integers: checked (an overflow stops the app with a message, debug and release alike), and `/` and `%`
    # floor as in Ruby; Rust's truncate.
    def checked_op(_node, op, l, r, _t, _rust)
      fn = { :+ => "rb_add", :- => "rb_sub", :* => "rb_mul", :/ => "rb_div", :% => "rb_mod" }.fetch(op)
      ["#{fn}(#{wrap(l)}, #{wrap(r)})", :i64, true]
    end

    def checked_neg(_node, recv) = ["rb_neg(#{wrap(recv)})", :i64, true]

    def send_expr(n, env)
      r = n.receiver
      return keyed_read(n, r) if r.is_a?(Prism::CallNode) && r.name == :[] && list_slot(r.receiver)

      super
    end

    def statement_handler(n)
      return nil unless n.is_a?(Prism::CallNode) && n.receiver.nil? && n.block.nil?
      return nil if %i[rect circle triangle line].include?(n.name) && !@host.paint?
      return nil if n.name == :emit && !@own
      return nil if n.name == :after && lookup("after")

      @surface.statements[n.name]
    end

    def const_call(n, args, _env)
      if (file = @app.bindings[n.receiver.name.to_s])
        return gpui_binding_call(n, file, args)
      end
      return record_new(n) if n.name == :new

      bad(n.receiver, "unknown constant `#{n.receiver.name}`", word: n.receiver.name, from: @app.bindings.keys + @app.records.keys)
    end

    def bare_call_fallback(n, name, args, _env)
      bad(n, "unknown call `#{name}`") unless args.empty? && n.block.nil?
      local_val(n, name.to_s)
    end

    def call_receiver_expr(n, env, keep_enum: false)
      r = n.receiver
      if r.is_a?(Prism::LocalVariableReadNode) || (r.is_a?(Prism::CallNode) && r.receiver.nil? && r.arguments.nil? && r.block.nil?)
        l = lookup(r.name.to_s)
        return [l.rust, ty_to_sym(l.ty), true] if l&.ty&.kind == :record
      end
      super
    end

    def value_handler(tag)
      s = tag.to_s
      return @surface.values[:gpui_record] if s.start_with?("gpui_record:")
      return @surface.values[:gpui_list] if s.start_with?("gpui_list:")
      return @surface.values[:gpui_tuples] if s.start_with?("gpui_tuples:")

      super
    end

    # ---- gpui-specific helpers -----------------------------------------------------------------------------------

    # `Hex.byte(v)`: a binding's function (`use_bindings :hex`), checked against its sig here; its wrapper in the
    # state crate (Emitter#bindings_rs) is checked by rustc against the same sig. A string argument is lent.
    def gpui_binding_call(n, file, args)
      bad(n.block, "a binding's function takes no block") if n.block
      fn = binding_fn(n, file, args)
      list_only(n, file, fn)
      if fn.effect
        bad(n, "#{file.module_name}.#{fn.name} is an effect: it runs when the action returns, so call it as a statement in an action or `init`")
      end
      parts = args.zip(fn.params).map do |a, (_, ty)|
        code = typed(a, ty)
        ty.kind == :string ? "&#{code}" : code
      end
      ["#{file.wrapper(fn)}(#{parts.join(', ')})", ty_to_sym(fn.returns), true]
    end

    def binding_fn(n, file, args)
      fn = file.fns[n.name.to_s]
      bad(n, "#{file.module_name} has no method `#{n.name}`", word: n.name, from: file.fns.keys) unless fn
      usage = "#{file.module_name}.#{fn.name}(#{fn.params.map(&:first).join(', ')})"
      bad(n, "`#{usage}` takes #{fn.params.size} argument(s), got #{args.size}") unless args.size == fn.params.size
      fn
    end

    # `Midi.send_cc(1, 14, v)` as a statement: an effect, queued for the store to run when the action (or `init`)
    # returns. An effect that returns a value names the action that gets it: `Midi.connect(@port, then: :set_connected)`.
    def effect_stmt(s, file, args)
      args, then_node, fail_node = split_then(args)
      fn = binding_fn(s, file, args)
      list_only(s, file, fn)
      bad(s, "#{file.module_name}.#{fn.name} returns a value: use it in an expression") unless fn.effect
      bad(s, "#{file.module_name}.#{fn.name} is an effect, so it runs only in an action or `init`") unless @effects
      "self.__effects.push(#{effect_value(s, file, fn, args, then_node, fail_node)});"
    end

    # A list a binding reads from the outside world (`Midi.outputs`) is read only by a select, each time it opens.
    def list_only(n, file, fn)
      return unless fn.returns&.kind == :strings

      bad(n, "#{file.module_name}.#{fn.name} lists what is there when a select opens: use it as `select bind: :field, options: #{file.module_name}.#{fn.name}`")
    end

    # The trailing `then: :action` of an effect call (and `fail: :action`, which only a connected part's operation
    # takes), split off its arguments. -> [arguments, then node or nil, fail node or nil]
    def split_then(args)
      kw = args.last
      return [args, nil, nil] unless kw.is_a?(Prism::KeywordHashNode)

      ok = kw.elements.all? do |el|
        el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && %w[then fail].include?(el.key.unescaped) && el.value.is_a?(Prism::SymbolNode)
      end
      ok &&= kw.elements.map { |el| el.key.unescaped }.uniq.size == kw.elements.size
      bad(kw, "an effect call takes only `then: :action`, the action its result goes to (and, for a connected part, `fail: :action`, the action a failure's message goes to)") unless ok
      by = kw.elements.to_h { |el| [el.key.unescaped, el.value] }
      [args[0...-1], by["then"], by["fail"]]
    end

    def effect_value(s, file, fn, args, then_node, fail_node = nil)
      vals = args.zip(fn.params).map { |a, (_, ty)| typed(a, ty) }
      call = "#{file.module_name}.#{fn.name}"
      if fn.returns
        bad(s, "#{call} returns a #{fn.returns.kind}: name the action that gets it, `#{call}(...), then: :action`") unless then_node
        vals << "#{file.variant(fn)}Then::#{effect_taker(fn, then_node, 'then')}"
      elsif then_node
        bad(then_node, "#{call} returns nothing, so there is nothing for `then:` to hand on")
      end
      if fn.fallible
        vals << (fail_node ? "Some(#{file.variant(fn)}Then::#{effect_taker(fn, fail_node, 'fail')})" : "None")
      elsif fail_node
        bad(fail_node, "#{call} cannot fail, so there is nothing for `fail:` to hand on (only a connected part's operation can)")
      end
      "Effect::#{file.variant(fn)}#{vals.empty? ? '' : "(#{vals.join(', ')})"}"
    end

    # The action a `then:` or `fail:` names, as its variant: it takes exactly one value of the effect's type.
    def effect_taker(fn, node, key)
      name = node.unescaped
      a = @app.actions[name]
      bad(node, "unknown action `#{name}`", word: name, from: @app.actions.keys) unless a
      ok = a.params.size == 1 && a.params.first.last == fn.returns
      bad(node, "`#{key}: :#{name}` hands it one #{fn.returns.kind}, so `#{name}` takes one #{fn.returns.kind} argument") unless ok
      name.split("_").map(&:capitalize).join
    end

    # `against.all? { |color, min, name| ... }` over a tuple-list prop: the block names the tuple's parts in order.
    def tuple_block(n, recv, rty)
      names = (n.block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
      bad(n.block, "the block names the parts: `{ |#{rty.elems.each_index.map { |i| "a#{i}" }.join(', ')}| ... }`") if names.size > rty.elems.size
      body = nil
      scoped do
        names.each_with_index { |nm, i| bind(nm, Local.new(rty.elems[i], "__t.#{i}", nil, false)) }
        body = bool(body_expr(n.block.body, "the block"))
      end
      case n.name
      when :count then ["(#{recv}.iter().filter(|__t| #{body}).count() as i64)", :i64, true]
      when :any? then ["#{recv}.iter().any(|__t| #{body})", :bool, true]
      when :all? then ["#{recv}.iter().all(|__t| #{body})", :bool, true]
      end
    end

    # `@list[key].field`: that item's field, or the field type's empty value ("", 0, 0.0, false) when no item has
    # the key, as a write to a missing key writes nothing. `@list.key?(key)` tells the two apart. A reader depends
    # on the list's keys and on that field of every item.
    def keyed_read(n, index)
      slot = list_slot(index.receiver)
      rec = @app.records[slot.ty.name]
      kargs = index.arguments&.arguments || []
      bad(index, "`[]` takes the key") unless kargs.size == 1 && index.block.nil?
      bad(n, "`#{n.name}` takes no arguments") if n.arguments
      f = rec.field(n.name.to_s)
      bad(n, "#{rec.name} has no field `#{n.name}`", word: n.name, from: rec.fields.map(&:name)) unless f
      k = typed(kargs[0], rec.key_ty)
      @deps.fields << slot.name
      @deps.items[slot.name] << f.name
      ["#{@acc}.#{slot.name}.get(&#{k}).map(|__r| __r.#{f.name}.clone()).unwrap_or_default()", ty_to_sym(f.ty), true]
    end

    def list_block_expr(n, recv, rty)
      param = gpui_block_param(n.block)
      list_name = n.receiver.is_a?(Prism::InstanceVariableReadNode) ? n.receiver.name.to_s.delete_prefix("@") : nil
      body = nil
      scoped do
        bind(param, Local.new(Ty.new(kind: :record, name: rty.name), param, list_name, false))
        body = bool(body_expr(n.block.body, "the block"))
      end
      case n.name
      when :count then ["(#{recv}.iter().filter(|#{param}| #{body}).count() as i64)", :i64, true]
      when :any? then ["#{recv}.iter().any(|#{param}| #{body})", :bool, true]
      when :all? then ["#{recv}.iter().all(|#{param}| #{body})", :bool, true]
      end
    end

    def gpui_block_param(block)
      ps = block.parameters&.parameters&.requireds || []
      bad(block, "the block takes one parameter: `{ |t| ... }`") unless ps.size == 1 && ps[0].is_a?(Prism::RequiredParameterNode)
      ps[0].name.to_s
    end

    def record_new(n)
      rec = @app.records[n.receiver.name.to_s]
      bad(n.receiver, "unknown record `#{n.receiver.name}`", word: n.receiver.name, from: @app.records.keys) unless rec
      kw = {}
      (n.arguments&.arguments || []).each do |a|
        bad(a, "`#{rec.name}.new` takes `field: value` pairs") unless a.is_a?(Prism::KeywordHashNode)
        a.elements.each { |el| kw[el.key.unescaped] = el.value }
      end
      kw.each_key { |k| bad(n, "#{rec.name} has no field `#{k}`", word: k, from: rec.fields.map(&:name)) unless rec.field(k) }
      missing = rec.fields.map(&:name) - kw.keys
      bad(n, "#{rec.name}.new is missing #{missing.map { |m| "`#{m}:`" }.join(', ')}") unless missing.empty?
      parts = rec.fields.map { |f| "#{f.name}: #{typed(kw[f.name], f.ty)}" }
      ["#{rec.name} { #{parts.join(', ')} }", ty_to_sym(Ty.new(kind: :record, name: rec.name)), true]
    end

    def write_slot(s)
      name = s.name.to_s.delete_prefix("@")
      if @own
        ty = @own[name]
        bad(s, "a component writes its own state; `@#{name}` is not its state", word: name, from: @own.keys) unless ty
        bad(s, "`paint` draws; it does not change state (do that in a handler)") if @host.paint?
        return "self.#{name} = #{typed(s.value, ty)};"
      end
      slot = @app.slot(name)
      bad(s, "unknown state `@#{name}`", word: name, from: @app.slots.map(&:name)) unless slot
      bad(s, "`@#{name}` is a derive: it is computed, not written") if slot.kind == :derive
      bad(s, "a list is changed with `<<`, `delete` and `clear`, not replaced") if slot.kind == :list
      v = typed(s.value, slot.ty)
      # The equality guard every write gets: an equal value changes nothing and notifies no one.
      "{\n    let __v = #{v};\n    if self.#{name} != __v {\n        self.#{name} = __v;\n        __ch.fields |= #{slot.const};\n    }\n}"
    end

    def if_stmt(s)
      c = bool(s.predicate)
      c = "!#{c}" if s.is_a?(Prism::UnlessNode)
      out = "if #{c} {\n#{GpuiDsl.indent(scoped { stmts(s.statements) }, 4)}\n}"
      els = s.is_a?(Prism::UnlessNode) ? s.else_clause : s.subsequent
      case els
      when nil then out
      when Prism::ElseNode then "#{out} else {\n#{GpuiDsl.indent(scoped { stmts(els.statements) }, 4)}\n}"
      when Prism::IfNode then "#{out} else #{if_stmt(els)}"
      end
    end

    def case_stmt(s)
      bad(s, "`case` needs at least one `when` branch") if s.conditions.empty?
      if s.predicate
        subj, sty = scalar(s.predicate)
        var = fresh("__case")
        branches = s.conditions.map do |w|
          conds = w.conditions.map { |c| "#{var} == (#{typed(c, sty)})" }
          "if #{conds.join(' || ')} {\n#{GpuiDsl.indent(scoped { stmts(w.statements) }, 4)}\n}"
        end
        body = branches.join(" else ")
        if s.else_clause
          body = "#{body} else {\n#{GpuiDsl.indent(scoped { stmts(s.else_clause.statements) }, 4)}\n}"
        end
        "{\n    let #{var} = #{subj};\n#{GpuiDsl.indent(body, 4)}\n}"
      else
        branches = s.conditions.map do |w|
          conds = w.conditions.map { |c| bool(c) }
          "if #{conds.join(' || ')} {\n#{GpuiDsl.indent(scoped { stmts(w.statements) }, 4)}\n}"
        end
        body = branches.join(" else ")
        if s.else_clause
          body = "#{body} else {\n#{GpuiDsl.indent(scoped { stmts(s.else_clause.statements) }, 4)}\n}"
        end
        body
      end
    end

    def list_slot(node)
      return nil unless node.is_a?(Prism::InstanceVariableReadNode)

      slot = @app.slot(node.name.to_s.delete_prefix("@"))
      slot&.kind == :list ? slot : nil
    end

    def call_stmt(s)
      args = call_args(s)
      if (handler = statement_handler(s)) && (lines = handler.call(self, s, {}))
        return lines.join("\n")
      end
      if s.receiver.is_a?(Prism::ConstantReadNode) && s.block.nil? && (file = @app.bindings[s.receiver.name.to_s])
        return effect_stmt(s, file, args)
      end
      if s.receiver.is_a?(Prism::ConstantReadNode) && s.block.nil? && s.name != :new && !@app.records[s.receiver.name.to_s]
        mod = s.receiver.name.to_s
        bad(s.receiver, "unknown module `#{mod}`: it is not a binding of this app (`use_bindings :#{GpuiDsl.snake(mod)}` loads bindings/#{GpuiDsl.snake(mod)}.rb). " \
                        "If `#{GpuiDsl.snake(mod)}` is another part of the binary, the composition file beside this app connects them " \
                        "(`connect :#{@app.name}, to: :#{GpuiDsl.snake(mod)}, over: ...`)", word: mod, from: @app.bindings.keys)
      end
      if s.receiver.nil? && s.block.nil? && @effects && @acc == "self" && (act = @app.actions[s.name.to_s])
        # Another action, run now (`list_presets`): this one's changes settle first, so it reads derives as they now are
        # (`@slot` after `@pedal` changed), and its changes join this one's. The analyzer refuses a cycle.
        bad(s, "`#{act.name}` takes #{act.params.size} argument(s), got #{args.size}") unless args.size == act.params.size
        bad(s, "an action cannot run itself") if act.name.to_s == @action.to_s
        code = args.each_with_index.map { |a, i| typed(a, act.params[i][1]) }
        return "self.settle(&mut __ch);\n__ch.merge(self.#{act.name}(#{code.join(', ')}));"
      end
      if s.receiver.nil? && s.block.nil? && @calls && (params = @calls[s.name.to_s])
        # Another of the component's named handlers (`on :pick do |x, y| ... end`), run now.
        bad(s, "`#{s.name}` takes #{params.size} argument(s), got #{args.size}") unless args.size == params.size
        return "self.__h_#{s.name}(#{(args.each_with_index.map { |a, i| typed(a, params[i]) } + %w[window cx]).join(', ')});"
      end
      if s.name.end_with?("=") && s.receiver.is_a?(Prism::CallNode) && s.receiver.name == :[]
        return write_item(s, args)
      end
      if (slot = list_slot(s.receiver))
        rec = @app.records[slot.ty.name]
        case s.name
        when :<<, :push
          bad(s, "`#{s.name}` takes one #{rec.name}") unless args.size == 1
          v = typed(args[0], Ty.new(kind: :record, name: rec.name))
          return "{\n    let __v = #{v};\n    let __k = __v.key();\n    match self.#{slot.name}.insert(__v) {\n" \
                 "        Insert::New => __ch.fields |= #{slot.const},\n        Insert::Replaced(0) => {}\n" \
                 "        Insert::Replaced(__m) => __ch.#{slot.name}.push((__k, __m)),\n    }\n}"
        when :delete
          bad(s, "`delete` takes the key") unless args.size == 1
          k = typed(args[0], rec.key_ty)
          return "if self.#{slot.name}.remove(&#{k}) {\n    __ch.fields |= #{slot.const};\n}"
        when :clear
          return "if self.#{slot.name}.clear() {\n    __ch.fields |= #{slot.const};\n}"
        when :each
          param = gpui_block_param(s.block)
          inner = scoped do
            bind(param, Local.new(Ty.new(kind: :record, name: rec.name), param, slot.name, false))
            stmts(s.block.body)
          end
          # Iterate a snapshot: the body may write the list.
          return "for #{param} in self.#{slot.name}.iter().cloned().collect::<Vec<_>>() {\n#{GpuiDsl.indent(inner, 4)}\n}"
        end
      end
      if s.name == :each && s.block
        r = s.receiver
        r = r.body.body[0] if r.is_a?(Prism::ParenthesesNode) && r.body&.body&.size == 1
        if r.is_a?(Prism::RangeNode)
          a = typed(r.left, Ty.scalar(:i64))
          b = typed(r.right, Ty.scalar(:i64))
          return loop_over("(#{a})#{r.exclude_end? ? '..' : '..='}(#{b})", s.block)
        end
      end
      if s.name == :times && s.block
        n = typed(s.receiver, Ty.scalar(:i64))
        return loop_over("0..(#{n})", s.block)
      end
      bad(s, "this call is not a statement: write state with `@x = ...`, `@list[key].field = ...`, `@list << Record.new(...)`, " \
             "`@list.delete(key)` or `@list.clear`")
    end

    def loop_over(range, block)
      param = gpui_block_param(block)
      inner = scoped do
        bind(param, Local.new(Ty.scalar(:i64), param, nil, false))
        stmts(block.body)
      end
      "for #{param} in #{range} {\n#{GpuiDsl.indent(inner, 4)}\n}"
    end

    def write_item(s, args)
      index = s.receiver
      slot = list_slot(index.receiver)
      bad(index, "only a state list is written by key: `@list[key].field = value`") unless slot
      rec = @app.records[slot.ty.name]
      fname = s.name.to_s.delete_suffix("=")
      f = rec.field(fname)
      bad(s, "#{rec.name} has no field `#{fname}`", word: fname, from: rec.fields.map(&:name)) unless f
      bad(s, "`#{fname}` is the key of #{rec.name}: delete the item and add a new one") if fname == rec.key
      kargs = index.arguments&.arguments || []
      bad(index, "`[]` takes the key") unless kargs.size == 1 && args.size == 1
      k = typed(kargs[0], rec.key_ty)
      v = typed(args[0], f.ty)
      # A missing key writes nothing. An equal value writes nothing and reports nothing.
      "{\n    let __k = #{k};\n    let __v = #{v};\n    if let Some(__r) = self.#{slot.name}.get_mut(&__k) {\n" \
        "        if __r.#{fname} != __v {\n            __r.#{fname} = __v;\n" \
        "            __ch.#{slot.name}.push((__k, #{rec.mask_const(fname)}));\n        }\n    }\n}"
    end
  end
end
