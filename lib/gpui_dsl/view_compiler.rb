# frozen_string_literal: true

module GpuiDsl
  # Compiles one view's element tree to a gpui builder chain, and records what the view reads.
  #
  # The result is what the critique says GPUI makes you build by hand: the exact set of state slots and record
  # fields this view's own render reads (`deps`), the keyed child entities of each `@list.each` (`each_sites`),
  # and the child views it owns (`child_sites`, each with its props as a closure over the state).
  class ViewCompiler
    include Diag

    CONTAINERS = { "column" => ".flex()\n.flex_col()", "row" => ".flex()\n.flex_row()", "div" => "" }.freeze
    ELEMENTS = (CONTAINERS.keys + %w[text button text_input select overlay dialog spinner upload icon text_area popup paint image svg tree]).freeze
    # `icon :name`: marks drawn as paths on a 24-unit grid, from the SVGs Oat's CSS uses (stroke width, points).
    ICONS = {
      "check" => [4.0, [[[20, 6], [9, 17], [4, 12]]]],
      "x" => [2.0, [[[6, 6], [18, 18]], [[18, 6], [6, 18]]]],
      "chevron_down" => [2.0, [[[6, 9], [12, 15], [18, 9]]]],
      "dot" => [nil, []]
    }.freeze
    CORNERS = { "top_left" => "TopLeft", "top_right" => "TopRight", "bottom_left" => "BottomLeft",
                "bottom_right" => "BottomRight" }.freeze

    SPACE_KEYS = %w[p px py pt pb pl pr m mx my mt mb ml mr gap].freeze
    SPACING = { 0 => "0", 0.5 => "0p5", 1 => "1", 1.5 => "1p5", 2 => "2", 2.5 => "2p5", 3 => "3", 4 => "4", 5 => "5",
                6 => "6", 8 => "8", 10 => "10", 12 => "12", 16 => "16" }.freeze
    SIZING_FLAGS = %w[flex_1 flex_grow flex_none w_full h_full size_full].freeze
    SELECT_WRAP_KEYS = %w[w min_w max_w m mx my mt mr mb ml].freeze
    # `:occlude` (gpui's name): a box over others takes the mouse, so a press on it does not also reach what is under it.
    FLAGS = (SIZING_FLAGS + %w[flex_wrap items_center items_start items_end justify_center justify_between justify_start
                               justify_end overflow_hidden cursor_pointer border_1 border_2 shadow_sm shadow_md shadow_lg
                               text_xs text_sm text_base text_lg text_xl text_2xl rounded_sm rounded_md rounded_lg
                               rounded_full relative absolute text_center occlude]).freeze
    COLOR_KEYS = { "bg" => "bg", "color" => "text_color", "border_color" => "border_color" }.freeze
    DIM_KEYS = %w[w h size].freeze
    # Limits in pixels. `min_w: 0` lets a flex item shrink below its text: gpui measures unwrapped text as its
    # narrowest size, so without it a column beside another never narrows and its text runs off instead of wrapping.
    LIMIT_KEYS = %w[min_w min_h max_w max_h].freeze
    # Offsets in pixels for a `:absolute` element inside a `:relative` one (a slider's thumb).
    POS_KEYS = %w[top left right bottom].freeze
    ENUM_KEYS = { "text_size" => { "xs" => "text_xs", "sm" => "text_sm", "base" => "text_base", "lg" => "text_lg",
                                   "xl" => "text_xl", "xxl" => "text_2xl" },
                  "rounded" => { "sm" => "rounded_sm", "md" => "rounded_md", "lg" => "rounded_lg", "full" => "rounded_full" },
                  "shadow" => { "sm" => "shadow_sm", "md" => "shadow_md", "lg" => "shadow_lg" } }.freeze
    # Border widths in pixels, 0..8, per side: `border_l: 8` (an alert's accent), `border_b: 1` (a table header).
    BORDER_KEYS = %w[border border_t border_b border_l border_r].freeze
    WEIGHTS = { "normal" => "NORMAL", "medium" => "MEDIUM", "semibold" => "SEMIBOLD", "bold" => "BOLD" }.freeze
    # `bg_alpha: 20` / `border_alpha: 50`: that color at a percentage of its opacity (Oat's color-mix tints).
    ALPHA_KEYS = { "bg_alpha" => "bg", "border_alpha" => "border_color" }.freeze
    STYLE_KEYS = (SPACE_KEYS + COLOR_KEYS.keys + DIM_KEYS + LIMIT_KEYS + POS_KEYS + ENUM_KEYS.keys + BORDER_KEYS + ALPHA_KEYS.keys +
                  %w[scroll hover font ligatures line_height tooltip pulse appear weight gradient test_id opacity glow]).freeze
    # Keys whose value may also be an i64 expression, in pixels (a literal keeps the scale or keyword meaning).
    PX_KEYS = { "rounded" => "rounded", "text_size" => "text_size", "line_height" => "line_height" }.freeze

    # `keys_code`: a Rust block computing the shown keys from `st` when the list is filtered or sorted, else nil.
    # `keys_deps`: what the shown keys depend on (the list's keys and what its filters and sort read); the owner
    # recomputes them only after a change that touches these. nil when they are recomputed on every render (a row
    # view's list, or a filter or sort that reads the window's size).
    # `scroll_to`: Rust for the key of the row to jump to (`scroll_to:` on a virtual list), or nil.
    EachSite = Struct.new(:idx, :list, :row_view, :virtual, :keys_code, :keys_deps, :scroll_to)
    LIST_STEPS = %i[select reject sort_by].freeze
    # `keyed`: the props read the enclosing row's item, so their closure looks it up by the row's key.
    ChildSite = Struct.new(:idx, :view, :props_code, :props_deps, :keyed)
    # A `text_input`: its own entity (the store crate's TextInput), made when the view is; Enter runs `action`.
    # `field`: the string field it is bound to (`bind:`), or nil; `action` is nil for a bound field without `on_submit:`.
    # `value`: Rust for the String it shows (`text_input value: ...`), synced each render while it is not focused.
    InputSite = Struct.new(:idx, :placeholder, :action, :field, :value)
    # A `select`: a dropdown over `options` (Rust code for a Vec<String>) that sets the string field `field` (nil for
    # `value:`, which only shows). `on_change`: an action run with `args` (Rust for its literal arguments) and then the
    # picked value, after the field is set.
    SelectSite = Struct.new(:idx, :field, :options, :fonts, :on_change, :args) do
      # The store call a pick makes, with the picked value as `v`.
      def pick
        call = on_change && "s.#{on_change}(#{(args + ['v']).join(', ')}, cx)"
        return "{ #{call}; }" unless field
        call ? "{ s.__set_#{field}(v.clone(), cx); #{call}; }" : "s.__set_#{field}(v, cx)"
      end
    end
    # A `text_area`: its own entity (the store crate's TextArea), seeded from and writing to the string `field`.
    AreaSite = Struct.new(:idx, :field, :placeholder, :rows)
    # A component used in a view: its `codes` are Rust for each prop (the component's order) over `st`; `field` is
    # the bound field (`bind:`) and `action` the `on_change:` action, each nil when absent; `args` the Rust for the
    # literal arguments `on_change: [:turn, 18]` passes ahead of what the component emits.
    CompSite = Struct.new(:idx, :comp, :codes, :field, :action, :args)
    # `text ..., selectable: true`: a read-only TextArea (select and copy) showing `code`, a Rust String expression
    # over `st`, synced each render.
    SelSite = Struct.new(:idx, :code)
    # `transition:`: the store crate's Tween for one element, `ms` long with easing `ease` (a Tween:: function).
    TweenSite = Struct.new(:idx, :ms, :ease)
    EASES = { "linear" => "linear", "ease_in" => "ease_in", "ease_out" => "ease_out", "ease_in_out" => "ease_in_out" }.freeze
    # Styles a transition animates (when their value is an expression), by kind.
    # Styles in `hover:` that reach text, which gpui sets at layout: an element with any tracks the mouse (`hov_N`).
    HOVER_TEXT_KEYS = %w[color text_size weight font].freeze
    TWEEN_PX = (SPACE_KEYS + %w[w h size] + %w[min_w min_h max_w max_h] + %w[top left right bottom] + %w[rounded text_size]).freeze
    # `hovers`: how many elements track the mouse for a text style in `hover:` (each a `hov_N: bool` on the view).
    # `tooltips`: the view has a `tooltip:`, so the store crate carries the tooltip view.
    # `binds`: every field the view sets through a generated setter (`bind:`, `toggle:`, `set:`).
    # `dialogs`: how many dialogs, each with a focus handle so Escape reaches it.
    # `marks`: some `text` has `marks:`, so the store crate carries `text_marks`.
    # `width_sites`: how many `on_width:`s, each with the number of characters it told last.
    Result = Struct.new(:view, :render, :deps, :each_sites, :child_sites, :root_style, :children, :cached, :input_sites,
                        :select_sites, :refs, :tooltips, :area_sites, :comp_sites, :binds, :dialogs, :sel_sites,
                        :tween_sites, :root_tween, :hovers, :marks, :width_sites)

    # `component`: [props as locals, {state name => Ty}, emitted Ty] when compiling a component's root element. Its
    # expressions read `self` (props, own state, `width`/`height`), never the app's state.
    def initialize(app, path, view, component: nil)
      @app = app
      @path = path
      @view = view
      @component = component
      locals = {}
      case view.kind
      when :props
        view.props.each { |name, ty| locals[name] = Local.new(ty, "self.props.#{name}", nil, false) }
      when :row
        list = app.slot(view.row_list)
        bad(view.node, "row: names a state list, and `#{view.row_list}` is not one", word: view.row_list, from: app.lists.map(&:name)) unless list&.kind == :list
        locals[view.item_var] = Local.new(Ty.new(kind: :record, name: list.ty.name), view.item_var, view.row_list, true)
      end
      @locals = locals
      @expr = if component
                @locals = component[0]
                Expr.new(app, path, acc: "self", locals: component[0], own: component[1], host: ExprGpui.new(window: true))
              else
                Expr.new(app, path, acc: "st", locals: locals, host: ExprGpui.new(window: true))
              end
      @sites = 0
      @each_sites = []
      @child_sites = []
      @input_sites = []
      @select_sites = []
      @refs = []
      @tooltips = false
      @marks = false
      @area_sites = []
      @comp_sites = []
      @binds = []
      @dialogs = 0
      @sel_sites = []
      @tween_sites = []
      @hovers = 0
      @width_sites = 0
      # Inside a dialog or an overlay (already a deferred layer): a select's list must not defer again (gpui panics).
      @deferred = 0
      @in_dialog = 0
      @lifted_selects = 0
      @tweened = {}.compare_by_identity
      @root = nil
      @root_tween = nil
    end

    def run
      stmts = @view.body&.body || []
      root = stmts[0]
      unless stmts.size == 1 && element_call?(root)
        bad(stmts[0] || @view.node, "a view's body is one root element (`column`, `row`, `div`, `text` or `button`)")
      end
      @root = root if @component
      render = element(root)
      style, cached = cache_box(root)
      Result.new(@view, render, @expr.deps, @each_sites, @child_sites, style, @child_sites.map(&:view).uniq, cached, @input_sites,
                 @select_sites, @refs.uniq, @tooltips, @area_sites, @comp_sites, @binds.uniq, @dialogs, @sel_sites,
                 @tween_sites, @root_tween, @hovers, @marks, @width_sites)
    end

    def element_call?(n)
      n.is_a?(Prism::CallNode) && n.receiver.nil? &&
        (ELEMENTS.include?(n.name.to_s) || component_named(n.name.to_s) || @app.partials.key?(n.name.to_s))
    end

    def component_named(snake) = @app.components.values.find { |c| c.snake == snake }

    # Elements that act on the app's state: not in a component, which reaches its owner only through `emit`.
    STORE_ELEMENTS = %w[text_input select overlay dialog upload text_area tree].freeze
    def no_store!(n, what)
      bad(n, "a component cannot hold #{what}: it reaches its owner only through `emit`") if @component
    end

    def site(prefix) = "#{prefix}#{@sites += 1}"

    def id_code(id)
      return "ElementId::Name(format!(\"#{id}-{}\", self.key).into())" if @view.kind == :row

      GpuiDsl.rstr(id)
    end

    def split(call)
      flags = []
      kw = {}
      pos = []
      (call.arguments&.arguments || []).each do |a|
        if a.is_a?(Prism::KeywordHashNode)
          a.elements.each { |el| kw[el.key.unescaped] = el.value }
        elsif a.is_a?(Prism::SymbolNode)
          flags << a
        else
          pos << a
        end
      end
      [pos, flags, kw]
    end

    # A builder chain, its method calls indented under the `div()` they continue.
    def element(n)
      first, rest = element_lines(n).split("\n", 2)
      rest ? "#{first}\n#{GpuiDsl.indent(rest, 4)}" : first
    end

    # `pulse: true` on any element: its opacity breathes (a skeleton's shimmer). It wraps the finished element, so it
    # comes last in the chain.
    # `appear: true`: when the element first shows (a dialog, a toast, an opened accordion section) it fades in
    # and rises 8px over 300ms, as Oat's elements do. It also wraps the finished element.
    def element_lines(n)
      return element_lines(expand_partial(n)) if @app.partials.key?(n.name.to_s) && !ELEMENTS.include?(n.name.to_s)

      opts = (n.arguments&.arguments || []).grep(Prism::KeywordHashNode).flat_map(&:elements)
      pulse = opts.find { |el| el.key.unescaped == "pulse" }
      appear = opts.find { |el| el.key.unescaped == "appear" }
      trans = opts.find { |el| el.key.unescaped == "transition" }
      tween = trans ? transition(n, trans.value, opts) : nil
      body = element_body(n)
      if tween && n.equal?(@root)
        # A component adds its own methods (`.relative()`, handlers) to its root after the chain, and the animation
        # wraps all of it, so the emitter places the root's tween around the finished chain.
        @root_tween = tween
        tween = nil
      end
      body = "{\n#{GpuiDsl.indent(tween[0], 4)}\n#{GpuiDsl.indent("#{body}\n#{tween[1]}", 4)}\n}" if tween
      if pulse
        bad(pulse.value, "pulse: takes true") unless pulse.value.is_a?(Prism::TrueNode)
        body = "#{body}\n.with_animation(#{id_code(site('p'))}, Animation::new(std::time::Duration::from_millis(1400)).repeat(), " \
               "|el, t| el.opacity(0.4 + 0.6 * (1.0 - (t * 2.0 - 1.0).abs())))"
      end
      # A dialog or overlay is a deferred layer, which has no opacity of its own: they animate their box instead.
      body = appear_on(body, appear.value) if appear && !%w[dialog overlay].include?(n.name.to_s)
      body
    end

    # `transition: 300` or `transition: { ms: 300, ease: :ease_in_out }` on a container, `text` or `button`: its
    # size, spacing and color styles whose values are expressions (`w: @progress * 4`, `bg: (@on ? @success :
    # @muted)`) move to a new value over `ms` instead of jumping. The view keeps a Tween per element (the store
    # crate's), which restarts from the value shown at that moment when the target changes mid-way.
    # -> [Rust before the element (retarget), the `.with_animation(...)` that applies the in-between values].
    def transition(n, spec, opts)
      unless %w[column row div text button].include?(n.name.to_s)
        bad(spec, "transition: goes on a container, `text` or `button`")
      end
      usage = "transition: takes milliseconds, or `{ ms: 300, ease: :ease_out }` (ease: #{EASES.keys.map { |e| ":#{e}" }.join(', ')})"
      ms = 300
      ease = "ease_out"
      case spec
      when Prism::IntegerNode then ms = spec.value
      when Prism::HashNode
        spec.elements.each do |el|
          case el.key.unescaped
          when "ms"
            bad(el.value, usage) unless el.value.is_a?(Prism::IntegerNode)
            ms = el.value.value
          when "ease"
            name = el.value.is_a?(Prism::SymbolNode) ? el.value.unescaped : nil
            bad(el.value, usage, word: name, from: EASES.keys) unless EASES.key?(name)
            ease = name
          else bad(el, usage)
          end
        end
      else bad(spec, usage)
      end
      bad(spec, "transition: takes at least 1 millisecond") unless ms.positive?
      vals = []
      sets = []
      keys = []
      alpha = opts.map { |el| el.key.unescaped } & ALPHA_KEYS.keys
      opts.each do |el|
        k = el.key.unescaped
        v = el.value
        if TWEEN_PX.include?(k) && !style_literal?(v)
          sets << ".#{PX_KEYS.fetch(k, k)}(px(v(#{vals.size})))"
          vals << "(#{size_px(v)}) as f32"
        elsif COLOR_KEYS.key?(k) && !v.is_a?(Prism::IntegerNode) && !alpha.include?(ALPHA_KEYS.key(COLOR_KEYS[k]))
          i = vals.size
          c = color(v)
          vals.push("((#{c}) >> 16 & 255) as f32", "((#{c}) >> 8 & 255) as f32", "((#{c}) & 255) as f32")
          sets << ".#{COLOR_KEYS[k]}(gpui::Rgba { r: v(#{i}) / 255.0, g: v(#{i + 1}) / 255.0, b: v(#{i + 2}) / 255.0, a: 1.0 })"
        elsif k == "opacity" && !v.is_a?(Prism::IntegerNode)
          sets << ".opacity((v(#{vals.size}) / 100.0).clamp(0.0, 1.0))"
          vals << "(#{@expr.typed(v, Ty.scalar(:i64))}) as f32"
        else
          next
        end
        keys << k
      end
      if keys.empty?
        bad(spec, "transition: animates styles whose value is an expression, such as `w: @progress * 4` or " \
                  "`bg: (@on ? @success : @muted)`; this element has none")
      end
      @tweened[n] = keys
      site = TweenSite.new(@tween_sites.size, ms, EASES[ease])
      @tween_sites << site
      i = site.idx
      id = if @view.kind == :row
             "ElementId::Name(format!(\"tr#{i}-{}-{}\", self.key, __gen).into())"
           else
             "ElementId::Name(format!(\"tr#{i}-{}\", __gen).into())"
           end
      pre = "let (__gen, __from, __to) = self.tr_#{i}.retarget(&[#{vals.join(', ')}]);\nlet __anim = self.tr_#{i}.animation();"
      wrap = ".with_animation(#{id}, __anim, move |el, t| {\n    let v = |i: usize| __from[i] + (__to[i] - __from[i]) * t;\n" \
             "    el#{sets.join}\n})"
      [pre, wrap]
    end

    # ---- component elements ----

    # `on_mouse_down: :grab` (and `on_mouse_move:`, `on_mouse_up:`) on a component's element: runs that named
    # handler (`on :grab do |x, y, pressed| ... end`) with the mouse position relative to the component.
    EVENTS = { "on_mouse_down" => "MouseDownEvent", "on_mouse_move" => "MouseMoveEvent", "on_mouse_up" => "MouseUpEvent" }.freeze

    def element_events(kw)
      EVENTS.keys.filter_map do |k|
        v = kw.delete(k) or next
        bad(v, "#{k}: is for components; a view uses `on_click:`") unless @component
        bad(v, "#{k}: names a handler, such as `#{k}: :grab` with `on :grab do |x, y| ... end`") unless v.is_a?(Prism::SymbolNode)
        nparams = @component[3][v.unescaped]
        bad(v, "unknown handler `#{v.unescaped}`", word: v.unescaped, from: @component[3].keys) unless nparams
        c = @view.name
        pressed = k == "on_mouse_move" ? "e.pressed_button == Some(MouseButton::Left)" : "true"
        args = ["x", "y", "pressed"].first(nparams) + %w[window cx]
        body = "let (x, y) = this.__at(e.position);\nlet pressed = #{pressed};\nthis.__h_#{v.unescaped}(#{args.join(', ')});"
        lst = "cx.listener(|this: &mut #{c}, e: &#{EVENTS[k]}, window: &mut Window, cx: &mut Context<#{c}>| {\n" \
              "#{GpuiDsl.indent(body, 4)}\n})"
        k == "on_mouse_move" ? "\n.on_mouse_move(#{lst})" : "\n.#{k}(MouseButton::Left, #{lst})"
      end.join
    end

    # `ref: :square`: measures the element, so expressions read `left(:square)`, `top(:square)`, `width(:square)`
    # and `height(:square)` (relative to the component).
    def ref_child(ref)
      bad(ref, "ref: is for components") unless @component
      bad(ref, "ref: takes a name, such as `ref: :square`") unless ref.is_a?(Prism::SymbolNode)
      @refs << ref.unescaped
      "\n.child(\n    {\n        let __r = self.__ref_#{ref.unescaped}.clone();\n" \
        "        canvas(move |b, _, _| *__r.borrow_mut() = b, |_, _, _, _| {})\n    }\n    .absolute()\n    .size_full(),\n)"
    end

    # `on_width: :fit` or `on_width: [:fit, arg]` on a container: the action runs with the arguments written and then
    # how many characters fit across the container, each as wide as `0` in its font, at first and when that number
    # changes. So the action takes one :i64 more than is written here: how an editor learns where its lines wrap. A
    # canvas over the container measures it as it paints; the view keeps the number it told last.
    def width_child(width)
      bad(width, "on_width: is for views (a component reads `width`)") if @component
      name, *argn = width.is_a?(Prism::ArrayNode) ? width.elements : [width]
      bad(width, "on_width: takes `:action` or `[:action, arg, ...]`") unless name.is_a?(Prism::SymbolNode)
      name = name.unescaped
      action = @app.actions[name]
      bad(width, "unknown action `#{name}`", word: name, from: @app.actions.keys) unless action
      unless action.params.size == argn.size + 1 && action.params.last[1] == Ty.scalar(:i64)
        bad(width, "`#{name}` is run with the #{argn.size} argument(s) written here and then how many characters fit, an :i64")
      end
      i = @width_sites
      @width_sites += 1
      lets = argn.each_with_index.map { |a, j| "let __w#{j} = #{@expr.typed(a, action.params[j][1])};\n" }.join
      call_args = (argn.each_index.map { |j| "__w#{j}" } + %w[__fit cx]).join(", ")
      body = "#{lets}let (__last, __store) = (self.width_#{i}.clone(), self.store.clone());\n" \
             "canvas(|_, _, _| (), move |__b: gpui::Bounds<gpui::Pixels>, _: (), window: &mut Window, cx: &mut App| {\n" \
             "    let __style = window.text_style();\n" \
             "    let __size = __style.font_size.to_pixels(window.rem_size());\n" \
             "    let __line = window.text_system().shape_line(\"0\".repeat(100).into(), __size, &[__style.to_run(100)], None);\n" \
             "    let __one = f32::from(__line.width) / 100.0;\n" \
             "    let __fit = if __one > 0.0 { (f32::from(__b.size.width) / __one).floor() as i64 } else { 0 };\n" \
             "    if __last.replace(__fit) != __fit {\n" \
             "        cx.defer(move |cx| {\n            __store.update(cx, |s, cx| s.#{name}(#{call_args}));\n        });\n" \
             "    }\n})\n.absolute()\n.size_full()"
      "\n.child({\n#{GpuiDsl.indent(body, 4)}\n})"
    end

    # `popup close: :open do ... end`: a box that floats next to the component, over everything (the window keeps
    # it on screen); a mouse press outside it sets the bool state `close:` names to false. Show it with an `if`.
    def popup(n, pos, flags, kw)
      bad(n, "`popup` is for components (a view uses `dialog` or `overlay`)") unless @component
      bad(n, "`popup close: :open do ... end`") unless pos.empty? && n.block
      close = kw.delete("close")
      unless close.is_a?(Prism::SymbolNode) && @component[1][close.unescaped] == Ty.scalar(:bool)
        bad(close || n, "close: names the component's bool state that shows the popup, such as `close: :open`")
      end
      events = element_events(kw)
      c = @view.name
      out = "cx.listener(|this: &mut #{c}, _: &MouseDownEvent, _: &mut Window, cx: &mut Context<#{c}>| {\n" \
            "    this.#{close.unescaped} = false;\n    cx.notify();\n})"
      box = "div()\n.occlude()\n.flex()\n.flex_col()#{styles(n, flags, kw)}#{children(n.block)}#{events}\n.on_mouse_down_out(#{out})"
      "deferred(\n    anchored()\n        .snap_to_window_with_margin(px(8.0))\n        .child(\n#{GpuiDsl.indent(box, 12)}\n        ),\n)"
    end

    # `paint :absolute, :size_full do |w, h| ... rect x, y, w2, h2, color, alpha ... end`: draws, each frame,
    # with the component's props, state and computed values as they were when it rendered.
    def paint(n, pos, flags, kw)
      bad(n, "`paint` is for components") unless @component
      bad(n, "`paint do |width, height| ... end`") unless pos.empty? && n.block
      names = (n.block.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
      bad(n.block, "`paint` gives the area's width and height: `do |w, h|`") if names.size > 2
      locals = @component[0].transform_values do |l|
        Local.new(l.ty, l.rust.sub(/\Aself\.(__\w+)\(\)\z/, '__s.\1').sub(/\Aself\./, "__s."), nil, false)
      end
      names.each_with_index { |nm, i| locals[nm] = Local.new(Ty.scalar(:f64), %w[__pw __ph][i], nil, false) }
      e = Expr.new(@app, @path, acc: "__s", locals: locals, own: @component[1], host: ExprGpui.new(paint: true))
      body = e.stmts(n.block.body)
      "{\n    let __s = self.__snap();\n" \
        "    canvas(|_, _, _| (), move |__b: gpui::Bounds<gpui::Pixels>, _: (), window: &mut Window, _: &mut App| {\n" \
        "        let (__pw, __ph) = (f32::from(__b.size.width) as f64, f32::from(__b.size.height) as f64);\n" \
        "#{GpuiDsl.indent(body, 8)}\n    })\n}#{styles(n, flags, kw)}"
    end

    # A bare name that is a tuple-list prop (`against`), or nil.
    def tuple_local(r)
      return nil unless r.is_a?(Prism::CallNode) && r.receiver.nil? && r.arguments.nil? && r.block.nil?

      l = @expr.lookup(r.name.to_s)
      l&.ty&.kind == :tuples ? l : nil
    end

    # `against.each do |color, min, name| text ... end` in a component: the elements once per tuple.
    def tuple_each(s)
      l = tuple_local(s.receiver)
      names = (s.block&.parameters&.parameters&.requireds || []).map { |p| p.name.to_s }
      bad(s, "`#{s.receiver.name}.each do |#{l.ty.elems.each_index.map { |i| "a#{i}" }.join(', ')}| ... end`") unless s.block && names.size <= l.ty.elems.size
      parts = nil
      @expr.scoped do
        names.each_with_index { |nm, i| @expr.bind(nm, Local.new(l.ty.elems[i], "__t.#{i}", nil, false)) }
        # Elements, and `if`/`unless` around elements, in order.
        parts = (s.block.body&.body || []).map do |st|
          if st.is_a?(Prism::IfNode) || st.is_a?(Prism::UnlessNode)
            "__v.extend(#{cond_children(st)});"
          else
            "__v.extend(#{branch(Struct.new(:body).new([st]))});"
          end
        end
      end
      code = "{\n    let mut __v: Vec<gpui::AnyElement> = Vec::new();\n#{GpuiDsl.indent(parts.join("\n"), 4)}\n    __v\n}"
      "\n.children(#{l.rust}.iter().flat_map(|__t| #{code}).collect::<Vec<_>>())"
    end

    # `gradient: { angle: 90, from: 0xffffff, to: @primary, from_alpha: 0, to_alpha: 100 }`: a linear gradient
    # background (angle in degrees, 180 is top to bottom; alphas are percentages).
    def gradient_code(v)
      usage = "gradient: takes `{ angle: 90, from: 0xffffff, to: :primary }`, and from_alpha:/to_alpha: (0 to 100)"
      bad(v, usage) unless v.is_a?(Prism::HashNode)
      h = v.elements.to_h { |el| [el.key.unescaped, el.value] }
      (h.keys - %w[angle from to from_alpha to_alpha]).each { |k| bad(h[k], usage) }
      bad(v, usage) unless h["from"] && h["to"]
      angle = h["angle"] ? "(#{@expr.typed(h['angle'], Ty.scalar(:i64))}) as f32" : "180.0"
      stop = lambda do |c, a, at|
        alpha = a ? @expr.typed(a, Ty.scalar(:i64)) : "100i64"
        "gpui::linear_color_stop(\n    {\n        let mut c = gpui::Hsla::from(rgb((#{color(c)}) as u32));\n" \
          "        c.a = (#{alpha}) as f32 / 100.0;\n        c\n    },\n    #{at},\n)"
      end
      "gpui::linear_gradient(\n    #{angle},\n#{GpuiDsl.indent(stop.(h['from'], h['from_alpha'], '0.0'), 4)},\n" \
        "#{GpuiDsl.indent(stop.(h['to'], h['to_alpha'], '1.0'), 4)},\n)"
    end

    def appear_on(code, flag)

      bad(flag, "appear: takes true") unless flag.is_a?(Prism::TrueNode)
      "#{code}\n.with_animation(#{id_code(site('a'))}, Animation::new(std::time::Duration::from_millis(300)), |el, t| {\n" \
        "    let e = 1.0 - (1.0 - t).powi(3);\n    el.opacity(e).relative().top(px((1.0 - e) * 8.0))\n})"
    end

    # `label: "..."`: a name for the element, on a `button`, `text_input`, `select`, a clickable container, or a
    # component use (unless the component has a `label` prop of its own).
    def label_target?(name, kw)
      return true if %w[button text_input select tree].include?(name)
      return %w[on_click toggle set].any? { |k| kw.key?(k) } if CONTAINERS.key?(name)

      comp = !ELEMENTS.include?(name) && component_named(name)
      comp && !comp.prop("label")
    end

    # Parsed and type-checked on its own, so it records no deps; not drawn yet.
    def check_label(node)
      Expr.new(@app, @path, acc: @component ? "self" : "st", locals: @expr.visible_locals, own: @component&.[](1)).label(node)
    end

    def element_body(n)
      name = n.name.to_s
      pos, flags, kw = split(n)
      no_store!(n, "a `#{name}`") if STORE_ELEMENTS.include?(name)
      check_label(kw.delete("label")) if kw.key?("label") && label_target?(name, kw)
      return comp_site(n, component_named(name), pos, flags, kw) if !ELEMENTS.include?(name) && component_named(name)
      case name
      when "column", "row", "div"
        bad(pos[0], "`#{name}` takes styles and a block of children, not values") unless pos.empty?
        body = n.block&.body&.body || []
        if (ve = body.find { |s| virtual_each?(s) })
          bad(ve, "a `virtual: true` list fills its container, so it is the container's only child") unless body.size == 1
          bad(kw["scroll"], "a `virtual: true` list scrolls itself; drop `scroll:` from its container") if kw["scroll"]
        end
        # `on_click:` makes the whole container clickable (a switch, an accordion header, a sidebar item).
        click = kw.delete("on_click")
        flip = kw.delete("toggle")
        choose = kw.delete("set")
        bad(n, "a container takes one of `on_click:`, `toggle:` and `set:`") if [click, flip, choose].compact.size > 1
        handler = if click then listener(click)
                  elsif flip then toggle_listener(flip)
                  elsif choose then set_listener(choose)
                  end
        ref = kw.delete("ref")
        width = kw.delete("on_width")
        context = with_context(kw.delete("with"))
        events = element_events(kw)
        chain = "div()"
        chain += "\n.id(#{id_code(site('c'))})\n.cursor_pointer()" if handler
        chain += "\n#{CONTAINERS[name]}" unless CONTAINERS[name].empty?
        # gpui's uniform_list renders only the rows in view when its container clips: otherwise the container's
        # automatic minimum height is the whole list's, and it grows to hold every row.
        chain += "\n.overflow_hidden()" if ve
        chain += "\n.relative()" if ref || width
        chain += styles(n, flags, kw, has_id: !handler.nil?, can_child: true)
        if n.block
          (@with ||= []).push(context)
          begin
            chain += children(n.block)
          ensure
            @with.pop
          end
        end
        chain += ref_child(ref) if ref
        chain += width_child(width) if width
        chain += events
        chain += "\n.on_click(#{handler})" if handler
        chain
      when "text"
        bad(n, "`text` takes one value: `text \"hello\"` or `text \"#{'#{@count}'} items\"`") unless pos.size == 1
        bad(n.block, "`text` has no children") if n.block
        marks = kw.delete("marks")
        tokens = kw.delete("tokens")
        token_colors = kw.delete("token_colors")
        if (sel = kw.delete("selectable"))
          # Mouse-selectable and copyable (Cmd/Ctrl-C, Cmd/Ctrl-A), through a read-only text_area.
          bad(sel, "selectable: takes true") unless sel.is_a?(Prism::TrueNode)
          bad(marks || tokens, "selectable text takes no `marks:` or `tokens:`") if marks || tokens
          bad(n, "a row view cannot hold selectable text: put it in the list's owner") if @view.kind == :row
          site = SelSite.new(@sel_sites.size, text_code(pos[0]))
          @sel_sites << site
          return "div()#{styles(n, flags, kw)}\n.child(self.sel_#{site.idx}.clone())"
        end
        if (click_char = kw.delete("on_click_char"))
          return "{\n#{clicked_text(click_char, kw.delete("on_secondary_click_char"), pos[0], marks, tokens, token_colors, styles(n, flags, kw))}\n}"
        end
        return "div()#{styles(n, flags, kw)}\n.child(#{marked_code(pos[0], marks, tokens, token_colors)})" if marks || tokens || token_colors
        "div()#{styles(n, flags, kw, can_child: true)}\n.child(#{text_code(pos[0])})"
      when "button"
        bad(n, "`button \"Label\", on_click: :action`") unless pos.size == 1 && kw["on_click"]
        bad(n.block, "`button` has no children") if n.block
        click = kw.delete("on_click")
        "div()\n.id(#{id_code(site('b'))})\n.cursor_pointer()#{styles(n, flags, kw, has_id: true, can_child: true)}\n.child(#{text_code(pos[0])})\n" \
          ".on_click(#{listener(click)})"
      when "text_input" then text_input(n, pos, flags, kw)
      when "select" then select(n, pos, flags, kw)
      when "popup" then popup(n, pos, flags, kw)
      when "paint" then paint(n, pos, flags, kw)
      when "overlay" then overlay(n, pos, flags, kw)
      when "dialog" then dialog(n, pos, flags, kw)
      when "spinner" then spinner(n, pos, flags, kw)
      when "upload" then upload(n, pos, flags, kw)
      when "icon" then icon(n, pos, flags, kw)
      when "text_area" then text_area(n, pos, flags, kw)
      when "image" then image(n, pos, flags, kw)
      when "svg" then svg(n, pos, flags, kw)
      when "tree" then tree(n, pos, flags, kw)
      end
    end

    # `column with: { ring: @on_body, ink: @ink } do ... end`: props for every component inside the container (at any
    # depth, within this view) that declares them and is not given them: the panel's colors, set once. The nearest
    # container's value wins. Values are expressions over the state, compiled at each use like an explicit prop.
    def with_context(node)
      return {} unless node
      ok = node.is_a?(Prism::HashNode) && node.elements.all? { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) }
      bad(node, "with: takes props, such as `with: { ring: @on_body, ink: @ink }`") unless ok
      node.elements.to_h { |e| [e.key.unescaped, e.value] }
    end

    def with_value(prop)
      (@with || []).reverse_each { |h| return h[prop] if h.key?(prop) }
      nil
    end

    # `cc_knob 22, "Scale Type", dial: "key.svg"` with `partial :cc_knob do |cc, label, dial: ""| knob ... end`: the
    # partial's element with each parameter replaced, in its source, by the call's argument (as written; parenthesized
    # unless it is a literal), then parsed again in place, so an error still names the partial's file and line. A
    # parameter can then stand where a literal is required: `on_change: [:turn, cc]` reads `[:turn, 22]`.
    def expand_partial(call)
      name = call.name.to_s
      pnode = @app.partials[name]
      bad(call, "`#{name}` is both a partial and a component") if component_named(name)
      params = pnode.block.parameters&.parameters
      req = (params&.requireds || []).map { |p| p.name.to_s }
      opts = (params&.keywords || []).to_h { |k| [k.name.to_s, k.respond_to?(:value) ? k.value : nil] }
      args = (call.arguments&.arguments || []).dup
      kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop.elements : []
      bad(call.block, "a partial takes no block") if call.block
      usage = "#{name} #{(req + opts.map { |k, d| "#{k}: #{d ? d.slice : '...'}" }).join(', ')}"
      bad(call, "`#{usage}`: #{req.size} value(s) then options, got #{args.size}") unless args.size == req.size
      vals = req.zip(args).to_h
      kw.each do |e|
        key = e.key.is_a?(Prism::SymbolNode) ? e.key.unescaped : nil
        bad(e, "`#{name}` has no option `#{key}`", word: key, from: opts.keys) unless key && opts.key?(key)
        vals[key] = e.value
      end
      opts.each do |k, d|
        next if vals.key?(k)

        bad(call, "`#{name}` needs `#{k}:`") unless d
        vals[k] = d
      end
      literal = [Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::SymbolNode, Prism::TrueNode, Prism::FalseNode,
                 Prism::ArrayNode]
      edits = []
      walk = lambda do |node|
        if node.is_a?(Prism::LocalVariableReadNode) && vals.key?(node.name.to_s)
          v = vals[node.name.to_s]
          edits << [node.location.start_offset, node.location.end_offset, literal.any? { |k| v.is_a?(k) } ? v.slice : "(#{v.slice})"]
        else
          node.compact_child_nodes.each { |c| walk.call(c) }
        end
      end
      walk.call(pnode.block.body)
      source = pnode.location.send(:source)
      text = source.source.b
      edits.sort_by { |s, _, _| -s }.each { |s, e, t| text[s...e] = t.b }
      result = Prism.parse(text.force_encoding(Encoding::UTF_8))
      GpuiDsl.register(result, SOURCES[source] || @path)
      found = nil
      find = lambda do |node|
        return if found
        if node.is_a?(Prism::CallNode) && node.name == :partial && node.location.start_offset == pnode.location.start_offset
          found = node
        else
          node.compact_child_nodes.each { |c| find.call(c) }
        end
      end
      find.call(result.value)
      found.block.body.body[0]
    end

    # `image "logos/hedra.svg"`, or any string expression (`image(@on ? "on.svg" : "off.svg")`): a picture from a
    # file (SVG, PNG, JPEG, ...) drawn by gpui's `img`, its path relative to the app file's folder (the app file, not a
    # required part of it), at its natural size unless styled. A literal path is checked when the app compiles.
    def image(n, pos, flags, kw)
      bad(n, "`image \"path\"` takes one path, relative to the app file") unless pos.size == 1
      bad(n.block, "`image` has no children") if n.block
      dir = File.dirname(File.expand_path(@path))
      if pos[0].is_a?(Prism::StringNode)
        file = File.expand_path(pos[0].unescaped, dir)
        bad(pos[0], "no file #{file} (an image path is relative to the app file, #{File.basename(@path)})") unless File.file?(file)
      end
      code = @expr.typed(pos[0], Ty.scalar(:string))
      "gpui::img(std::path::Path::new(#{GpuiDsl.rstr(dir)}).join(#{code}))#{styles(n, flags, kw)}"
    end

    # `svg "art/pointer.svg", size: 14, color: 0xffffff, rotate: @degrees`: an SVG drawn by gpui's `svg`, its shapes in
    # one color (`color:`, the text color) and turned `rotate:` degrees clockwise about its center. gpui keeps the
    # drawn picture, so, unlike `paint` shapes, it costs next to nothing on each frame of an animation. Its path is as
    # `image`'s, and it needs a size.
    def svg(n, pos, flags, kw)
      bad(n, "`svg \"path\"` takes one path, relative to the app file") unless pos.size == 1
      bad(n.block, "`svg` has no children") if n.block
      dir = File.dirname(File.expand_path(@path))
      if pos[0].is_a?(Prism::StringNode)
        file = File.expand_path(pos[0].unescaped, dir)
        bad(pos[0], "no file #{file} (an svg path is relative to the app file, #{File.basename(@path)})") unless File.file?(file)
      end
      code = @expr.typed(pos[0], Ty.scalar(:string))
      kw = kw.dup
      rot = kw.delete("rotate")
      turn = rot ? "\n.with_transformation(gpui::Transformation::rotate(gpui::radians(((#{@expr.typed(rot, Ty.scalar(:f64))}) as f32).to_radians())))" : ""
      "gpui::svg().path(std::path::Path::new(#{GpuiDsl.rstr(dir)}).join(#{code}).to_string_lossy().into_owned())#{turn}#{styles(n, flags, kw)}"
    end

    # A field set by a click, through its generated setter.
    def click_field(node, what, kinds)
      no_store!(node, "`toggle:` or `set:`")
      bad(node, "#{what} names a state field") unless node.is_a?(Prism::SymbolNode)
      slot = @app.slot(node.unescaped)
      bad(node, "unknown state `#{node.unescaped}`", word: node.unescaped, from: @app.slots.map(&:name)) unless slot
      bad(node, "#{what} sets a field, and `#{slot.name}` is a #{slot.kind}") unless slot.kind == :field
      bad(node, "#{what} needs a #{kinds.join(' or ')} field; `#{slot.name}` is #{slot.ty}") unless kinds.include?(slot.ty.kind)
      @binds << slot.name
      slot
    end

    def setter_listener(slot, value_code)
      v = @view.name
      "cx.listener(|this: &mut #{v}, _: &ClickEvent, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
        "    let v = #{value_code};\n    this.store.update(cx, |s, cx| s.__set_#{slot.name}(v, cx));\n})"
    end

    # `toggle: :wifi`: a click flips a bool field (a checkbox, a switch).
    def toggle_listener(node)
      slot = click_field(node, "toggle:", %i[bool])
      setter_listener(slot, "!this.store.read(cx).state.#{slot.name}")
    end

    # `set: [:plan, "pro"]`: a click sets a field to a literal value (a radio button).
    def set_listener(node)
      unless node.is_a?(Prism::ArrayNode) && node.elements.size == 2
        bad(node, "set: takes a field and a value: `set: [:plan, \"pro\"]`")
      end
      slot = click_field(node.elements[0], "set:", %i[i64 f64 bool string])
      lit = Expr.new(@app, @path, acc: "st")
      code = lit.typed(node.elements[1], slot.ty)
      bad(node.elements[1], "set: takes a literal value") if lit.deps.state?
      setter_listener(slot, code)
    end

    # `icon :check, size: 16, color: @primary_foreground`: a mark drawn as paths (check, x, chevron_down, dot).
    def icon(n, pos, flags, kw)
      # The name is a symbol, so `split` files it with the style flags.
      pos = [flags.shift] if pos.empty? && !flags.empty?
      name = pos[0].is_a?(Prism::SymbolNode) ? pos[0].unescaped : nil
      bad(pos[0] || n, "`icon :name` takes one of #{ICONS.keys.map { |k| ":#{k}" }.join(', ')}", word: name,
                                                                                                  from: ICONS.keys) unless ICONS.key?(name)
      bad(n.block, "`icon` has no children") if n.block
      size = kw.delete("size")
      sz = size ? "(#{size_px(size)}) as f32" : "16.0"
      color = kw.delete("color")
      c = color ? "(#{color(color)}) as u32" : "0xe5e5e5"
      width, strokes = ICONS[name]
      paths = if width.nil?
                # Oat's radio dot: r=4 in a 16-unit box, so r=6 on this grid.
                "    let mut p = gpui::PathBuilder::fill();\n    p.move_to(at(12.0, 6.0));\n" \
                  "    p.arc_to(point(px(6.0 * s), px(6.0 * s)), px(0.0), false, true, at(12.0, 18.0));\n" \
                  "    p.arc_to(point(px(6.0 * s), px(6.0 * s)), px(0.0), false, true, at(12.0, 6.0));\n    p.close();\n" \
                  "    if let Ok(path) = p.build() {\n        window.paint_path(path, gpui::Hsla::from(rgb(__color)));\n    }\n"
              else
                strokes.map do |pts|
                  first, *rest = pts
                  "    let mut p = gpui::PathBuilder::stroke(px(#{width} * s));\n    p.move_to(at(#{first[0]}.0, #{first[1]}.0));\n" +
                    rest.map { |x, y| "    p.line_to(at(#{x}.0, #{y}.0));\n" }.join +
                    "    if let Ok(path) = p.build() {\n        window.paint_path(path, gpui::Hsla::from(rgb(__color)));\n    }\n"
                end.join
              end
      paint = "move |b: gpui::Bounds<gpui::Pixels>, _: (), window: &mut Window, _: &mut App| {\n" \
              "    let s = f32::from(b.size.width) / 24.0;\n" \
              "    let at = |x: f32, y: f32| point(b.origin.x + px(x * s), b.origin.y + px(y * s));\n#{paths}}"
      "{\n    let (__size, __color): (f32, u32) = (#{sz}, #{c});\n" \
        "    div()\n        .flex_none()\n        .size(px(__size))#{GpuiDsl.indent(styles(n, flags, kw), 8)}\n" \
        "        .child(canvas(|_, _, _| (), #{GpuiDsl.indent(paint, 8).lstrip}).size_full())\n}"
    end

    # `text_area bind: :notes, placeholder: "...", rows: 4`: a multi-line field that grows with its text. Every
    # edit sets the field; the field seeds it, and a value set elsewhere replaces its text.
    def text_area(n, pos, flags, kw)
      bad(n, "`text_area bind: :field` takes no positional value") unless pos.empty?
      slot = bound_field(n, kw, "text_area", :string)
      ph = kw.delete("placeholder")
      bad(ph, "placeholder: takes a string literal") if ph && !ph.is_a?(Prism::StringNode)
      rows = kw.delete("rows")
      bad(rows, "rows: takes a whole number of lines") if rows && !rows.is_a?(Prism::IntegerNode)
      site = AreaSite.new(@area_sites.size, slot.name, ph ? ph.unescaped : "", rows ? rows.value : 3)
      @area_sites << site
      "div()#{styles(n, flags, kw)}\n.child(self.area_#{site.idx}.clone())"
    end

    # A component used in a view: `slider bind: :volume, min: 0, max: 100, track: :muted`. Its props are set from
    # these expressions on every render of this view; `bind: :field` also sets its `value` prop from the field and
    # writes what it emits back, `on_change: :action` runs an action with what it emits. Other keys are styles on a
    # box around it. In a row view each row has its own (the row is its own entity), and its props may read the item.
    def comp_site(n, comp, pos, flags, kw)
      bad(n, "a component holds elements, not other components") if @component
      bad(n, "`#{comp.snake}` takes props and styles, not values") unless pos.empty?
      change = kw.delete("on_change")
      bad(n, "`#{comp.snake}` takes `bind:` or `on_change:`, not both") if change && kw["bind"]
      codes = {}
      field = nil
      if kw["bind"]
        bad(n, "`#{comp.snake}` emits nothing, so it has nothing to bind") unless comp.emits
        v = comp.prop("value")
        unless v && v[1] == comp.emits
          bad(n, "`bind:` needs `#{comp.snake}` to have `prop :value, :#{comp.emits.kind}` (what it shows) as well as what it emits")
        end
        field = bound_field(n, kw, comp.snake, comp.emits.kind).name
        codes["value"] = comp.emits.kind == :string ? "st.#{field}.clone()" : "st.#{field}"
      else
        bad(n.block, "`#{comp.snake}` has no children") if n.block
      end
      action = nil
      args = []
      if change
        # `on_change: :action`, or `on_change: [:action, 18, "gain"]`: literal arguments first, then what it emits.
        name, *lits = change.is_a?(Prism::ArrayNode) ? change.elements : [change]
        bad(change, "on_change: takes `:action` or `[:action, literal, ...]`") unless name.is_a?(Prism::SymbolNode)
        action = @app.actions[name.unescaped]
        bad(name, "unknown action `#{name.unescaped}`", word: name.unescaped, from: @app.actions.keys) unless action
        unless comp.emits && action.params.size == lits.size + 1 && action.params[-1][1] == comp.emits
          bad(change, "on_change: runs an action taking #{lits.empty? ? '' : "its #{lits.size} literal argument(s), then "}" \
                      "what `#{comp.snake}` emits (one :#{comp.emits&.kind || 'nothing'}); `#{action.name}` takes #{action.params.size}")
        end
        literal = [Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::TrueNode, Prism::FalseNode]
        args = lits.zip(action.params).map do |l, (_, ty)|
          bad(l, "on_change: passes literal arguments (a number, a string, true or false)") unless literal.any? { |k| l.is_a?(k) }
          @expr.typed(l, ty)
        end
      end
      comp.props.each do |pn, ty, default|
        next if codes[pn]

        if (v = kw.delete(pn))
          codes[pn] = @expr.typed(v, ty)
        elsif (v = with_value(pn))
          codes[pn] = @expr.typed(v, ty)
        elsif default
          codes[pn] = Expr.new(@app, @path, acc: "st").typed(default, ty)
        else
          bad(n, "`#{comp.snake}` needs `#{pn}:`")
        end
      end
      site = CompSite.new(@comp_sites.size, comp, comp.props.map { |pn, _, _| codes[pn] }, field, action&.name, args)
      @comp_sites << site
      "div()#{styles(n, flags, kw)}\n.child(self.comp_#{site.idx}.clone())"
    end


    # `overlay at: :bottom_right do ... end`: its children float over the window, 16px from that corner (a toast).
    # Show it with an `if`.
    def overlay(n, pos, flags, kw)
      bad(n, "`overlay at: :bottom_right do ... end`") unless pos.empty? && n.block
      at = kw.delete("at")
      corner = at.is_a?(Prism::SymbolNode) && CORNERS[at.unescaped]
      bad(at || n, "at: takes #{CORNERS.keys.map { |c| ":#{c}" }.join(', ')}") unless corner
      x = corner.end_with?("Left") ? "px(16.0)" : "_window.viewport_size().width - px(16.0)"
      y = corner.start_with?("Top") ? "px(16.0)" : "_window.viewport_size().height - px(16.0)"
      body = "div()\n.flex()\n.flex_col()#{styles(n, flags, kw)}#{deferred_children(n.block)}"
      body = appear_on(body, kw["appear"]) if kw["appear"]
      "deferred(\n    anchored()\n        .position_mode(AnchoredPositionMode::Window)\n        .anchor(Corner::#{corner})\n" \
        "        .position(point(#{x}, #{y}))\n        .child(\n#{GpuiDsl.indent(body, 12)}\n        ),\n)\n.with_priority(2)"
    end

    # `dialog on_close: :close do ... end`: a modal box centered over a dimmed window; a click on the dim area runs
    # `on_close`. Show it with an `if`. Styles go on the box.
    # The box takes focus when the dialog shows (unless something inside it already has it), so Escape reaches it
    # and runs `on_close`.
    # The children of a dialog or an overlay, which gpui already draws deferred.
    def deferred_children(block)
      @deferred += 1
      children(block)
    ensure
      @deferred -= 1
    end

    def dialog(n, pos, flags, kw)
      bad(n, "`dialog on_close: :action do ... end`") unless pos.empty? && n.block && kw["on_close"]
      close_node = kw.delete("on_close")
      close = listener(close_node, "MouseDownEvent")
      escape = listener(close_node, "gpui::KeyDownEvent", guard: "__e.keystroke.key == \"escape\"")
      i = @dialogs
      @dialogs += 1
      lifted_before = @lifted_selects
      @in_dialog += 1
      begin
        body_children = deferred_children(n.block)
      ensure
        @in_dialog -= 1
      end
      has_lifted = @lifted_selects > lifted_before
      font_v = kw["font"]
      backdrop_font = has_lifted && font_v ? "\n.font_family(#{check_token(font_v, :font) || @expr.typed(font_v, Ty.scalar(:string))})" : ""
      box = "div()\n.flex()\n.flex_col()\n.track_focus(&self.dialog_focus_#{i})\n.on_key_down(#{escape})\n" \
            ".on_mouse_down(MouseButton::Left, |_: &MouseDownEvent, _: &mut Window, cx: &mut App| {\n" \
            "    cx.stop_propagation();\n})#{styles(n, flags, kw)}#{body_children}"
      box = appear_on(box, kw["appear"]) if kw["appear"]
      # `occlude`: the window under the dim takes no hover or press while the dialog shows.
      # Lifted select popups sit on the backdrop after `box` so `box`'s border never paints across an overflowing menu.
      backdrop = "div()\n.occlude()#{backdrop_font}\n.w(_window.viewport_size().width)\n.h(_window.viewport_size().height)\n.flex()\n.items_center()\n" \
                 ".justify_center()\n.bg(gpui::hsla(0.0, 0.0, 0.0, 0.55))\n.on_mouse_down(MouseButton::Left, #{close})\n" \
                 ".child(\n#{GpuiDsl.indent(box, 4)}\n)#{has_lifted ? "\n.children(__lifted)" : ""}"
      layer = "deferred(\n    anchored()\n        .position_mode(AnchoredPositionMode::Window)\n        .position(point(px(0.0), px(0.0)))\n" \
              "        .child(\n#{GpuiDsl.indent(backdrop, 12)}\n        ),\n)\n.with_priority(3)"
      lift_decl = has_lifted ? "    let mut __lifted: Vec<gpui::AnyElement> = Vec::new();\n" : ""
      "{\n    if !self.dialog_focus_#{i}.contains_focused(_window, cx) {\n        _window.focus(&self.dialog_focus_#{i});\n    }\n#{lift_decl}" \
        "#{GpuiDsl.indent(layer, 4)}\n}"
    end

    # `spinner size: 24, color: @primary, track: @muted`: Oat's spinner, a 2px ring in the track color with a
    # quarter of it in `color`, turning once a second. Drawn as paths on a canvas, since gpui rotates only SVGs.
    def spinner(n, pos, flags, kw)
      bad(n, "`spinner size: 24, color: @primary, track: @muted`") unless pos.empty?
      bad(n.block, "`spinner` has no children") if n.block
      size = kw.delete("size")
      sz = size ? "(#{size_px(size)}) as f32" : "24.0"
      color = kw.delete("color")
      c = color ? "(#{color(color)}) as u32" : "0xe5e5e5"
      track = kw.delete("track")
      tr = track ? "(#{color(track)}) as u32" : "0x27272a"
      paint = "move |b: gpui::Bounds<gpui::Pixels>, _: (), window: &mut Window, _: &mut App| {\n" \
              "    let r = f32::from(b.size.width).min(f32::from(b.size.height)) / 2.0 - 1.0;\n" \
              "    let (cx, cy) = (f32::from(b.origin.x) + f32::from(b.size.width) / 2.0, f32::from(b.origin.y) + f32::from(b.size.height) / 2.0);\n" \
              "    let at = |a: f32| point(px(cx + r * a.sin()), px(cy - r * a.cos()));\n" \
              "    let tau = std::f32::consts::TAU;\n" \
              "    let mut ring = gpui::PathBuilder::stroke(px(2.0));\n    ring.move_to(at(0.0));\n" \
              "    ring.arc_to(point(px(r), px(r)), px(0.0), false, true, at(tau / 2.0));\n" \
              "    ring.arc_to(point(px(r), px(r)), px(0.0), false, true, at(tau));\n" \
              "    if let Ok(p) = ring.build() {\n        window.paint_path(p, gpui::Hsla::from(rgb(__track)));\n    }\n" \
              "    let a0 = t * tau;\n    let mut arc = gpui::PathBuilder::stroke(px(2.0));\n    arc.move_to(at(a0));\n" \
              "    arc.arc_to(point(px(r), px(r)), px(0.0), false, true, at(a0 + tau / 4.0));\n" \
              "    if let Ok(p) = arc.build() {\n        window.paint_path(p, gpui::Hsla::from(rgb(__color)));\n    }\n}"
      "{\n    let (__size, __color, __track): (f32, u32, u32) = (#{sz}, #{c}, #{tr});\n" \
        "    div()\n        .size(px(__size))#{GpuiDsl.indent(styles(n, flags, kw), 8)}\n" \
        "        .with_animation(#{id_code(site('spin'))}, Animation::new(std::time::Duration::from_millis(1000)).repeat(), move |el, t| {\n" \
        "            el.child(canvas(|_, _, _| (), #{GpuiDsl.indent(paint, 12).lstrip}).size_full())\n        })\n}"
    end

    # `upload "Import…", on_pick: :action`: a button that opens the system's file dialog; the action takes the
    # chosen file's path (one :string).
    def upload(n, pos, flags, kw)
      bad(n, "`upload \"Label\", on_pick: :action`") unless pos.size == 1 && kw["on_pick"]
      bad(n.block, "`upload` has no children") if n.block
      pick = kw.delete("on_pick")
      bad(pick, "on_pick: takes `:action`") unless pick.is_a?(Prism::SymbolNode)
      action = @app.actions[pick.unescaped]
      bad(pick, "unknown action `#{pick.unescaped}`", word: pick.unescaped, from: @app.actions.keys) unless action
      unless action.params.size == 1 && action.params[0][1] == Ty.scalar(:string)
        bad(pick, "on_pick: runs an action taking the path, one `:string`; `#{action.name}` takes #{action.params.size} argument(s)")
      end
      v = @view.name
      body = "let paths = cx.prompt_for_paths(PathPromptOptions { files: true, directories: false, multiple: false, prompt: None });\n" \
             "cx.spawn(async move |this: WeakEntity<#{v}>, cx: &mut AsyncApp| {\n" \
             "    if let Ok(Ok(Some(paths))) = paths.await {\n        if let Some(p) = paths.into_iter().next() {\n" \
             "            let path = p.to_string_lossy().into_owned();\n" \
             "            let _ = this.update(cx, |this, cx| this.store.update(cx, |s, cx| s.#{action.name}(path, cx)));\n" \
             "        }\n    }\n})\n.detach();"
      "div()\n.id(#{id_code(site('u'))})\n.cursor_pointer()#{styles(n, flags, kw, has_id: true, can_child: true)}\n.child(#{text_code(pos[0])})\n" \
        ".on_click(cx.listener(|this: &mut #{v}, _: &ClickEvent, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
        "#{GpuiDsl.indent(body, 4)}\n}))"
    end

    # `bind: :field`: the state field a select or color picker shows and sets (through a generated setter).
    def bound_field(n, kw, what, ty)
      no_store!(n, "`bind:`")
      b = kw.delete("bind")
      bad(n, "`#{what}` takes `bind: :field`") unless b.is_a?(Prism::SymbolNode)
      slot = @app.slot(b.unescaped)
      bad(b, "unknown state `#{b.unescaped}`", word: b.unescaped, from: @app.slots.map(&:name)) unless slot
      bad(b, "`#{what}` binds a field, and `#{slot.name}` is a #{slot.kind}") unless slot.kind == :field
      bad(b, "`#{what}` binds a #{ty} field; `#{slot.name}` is #{slot.ty}") unless slot.ty == Ty.scalar(ty)
      bad(n, "a row view cannot hold a `#{what}`: put it in the list's owner") if @view.kind == :row
      bad(n.block, "`#{what}` has no children") if n.block
      @expr.deps.fields << slot.name
      @binds << slot.name
      slot
    end

    # `select bind: :font, options: :system_fonts` (the installed font families, each shown in its own font) or
    # `options: ["a", "b"]`. Styles go on the closed box; picking an option sets the field and closes the list.
    # The open list has a search box, focused on open: typing filters (case-insensitive), Enter picks the first.
    # `options: data_files("themes", ".json")`: the names (without the extension) of the files in that folder of the
    # app's data folder, read again each time the list opens (saved themes). `options: Midi.outputs`: what a binding's
    # outside-world function lists (a `T::Array[String]` effect, run in the store crate), also read on each open.
    # `on_change: :action` runs an action taking the picked value (one :string) after the field is set.
    # `select value: expr, options: ..., on_change: [:action, literal, ...]`: shows `value` (a string expression) in
    # place of a bound field; a pick only runs the action, with the literals then the picked value (a preset per pedal:
    # `on_change: [:macro_preset, 1]`).
    def select(n, pos, flags, kw)
      bad(n, "`select bind: :field, options: [...]` takes no positional value") unless pos.empty?
      if (value = kw.delete("value"))
        no_store!(n, "`select`")
        bad(n, "a select takes `value:` or `bind:`, not both") if kw["bind"]
        bad(n, "`select value: ...` needs `on_change:` to apply what is picked") unless kw["on_change"]
        bad(n, "a row view cannot hold a `select`: put it in the list's owner") if @view.kind == :row
        bad(n.block, "`select` has no children") if n.block
        shown = text_code(value)
      else
        slot = bound_field(n, kw, "select", :string)
        shown = "st.#{slot.name}.clone()"
      end
      opts = kw.delete("options")
      fonts = opts.is_a?(Prism::SymbolNode) && opts.unescaped == "system_fonts"
      files = opts.is_a?(Prism::CallNode) && opts.receiver.nil? && opts.name == :data_files
      lister = binding_list(opts)
      code = if fonts
               "cx.text_system().all_font_names()"
             elsif files
               dir, ext = opts.arguments&.arguments
               unless opts.arguments&.arguments&.size == 2 && [dir, ext].all?(Prism::StringNode) && opts.block.nil?
                 bad(opts, "`data_files(\"folder\", \".ext\")` takes a folder and an extension, both string literals")
               end
               "data_files(APP_NAME, #{GpuiDsl.rstr(dir.unescaped)}, #{GpuiDsl.rstr(ext.unescaped)})"
             elsif lister
               lister
             elsif opts.is_a?(Prism::ArrayNode) && !opts.elements.empty? && opts.elements.all?(Prism::StringNode)
               "vec![#{opts.elements.map { |e| "String::from(#{GpuiDsl.rstr(e.unescaped)})" }.join(', ')}]"
             else
               bad(opts || n, "options: takes :system_fonts, `data_files(\"folder\", \".ext\")`, a binding's list (`Midi.outputs`) " \
                              "or a list of strings, such as `options: [\"a\", \"b\"]`")
             end
      change = kw.delete("on_change")
      args = []
      if change
        name, *lits = change.is_a?(Prism::ArrayNode) ? change.elements : [change]
        bad(change, "on_change: takes `:action` or `[:action, literal, ...]`") unless name.is_a?(Prism::SymbolNode)
        action = @app.actions[name.unescaped]
        bad(name, "unknown action `#{name.unescaped}`", word: name.unescaped, from: @app.actions.keys) unless action
        unless action.params.size == lits.size + 1 && action.params.last[1] == Ty.scalar(:string)
          want = lits.empty? ? "the picked value, one `:string`" : "#{lits.size} literal(s) then the picked value (a `:string`)"
          bad(change, "on_change: runs an action taking #{want}; `#{action.name}` takes #{action.params.size} argument(s)")
        end
        literal = [Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::TrueNode, Prism::FalseNode]
        args = lits.zip(action.params).map do |l, (_, ty)|
          bad(l, "on_change: passes literal arguments (a number, a string, true or false)") unless literal.any? { |k| l.is_a?(k) }
          @expr.typed(l, ty)
        end
        change = name
      end
      # `menu: { bg:, color:, border_color:, rounded:, item_hover: }` themes the open list; without it the list
      # uses fixed dark colors. `item_hover` colors the hovered option and the search box.
      menu = kw.delete("menu")
      bad(menu, "menu: takes styles, such as `menu: { bg: @card, item_hover: @secondary }`") if menu && !menu.is_a?(Prism::HashNode)
      mkw = menu ? menu.elements.to_h { |el| [el.key.unescaped, el.value] } : {}
      ih = mkw.delete("item_hover")
      hover = ih ? "rgb((#{color(ih)}) as u32)" : "rgb(0x27272a)"
      item_rounded = menu && mkw.key?("rounded") ? "" : "\n.rounded_sm()"
      border_default = menu && mkw.key?("border") ? "" : "\n.border_1()"
      look = menu ? styles(menu, [], mkw, in_hover: true) : "\n.bg(rgb(0x18181b))\n.text_color(rgb(0xe5e5e5))\n.border_color(rgb(0x3f3f46))\n.rounded_md()"
      # Outer sizing/margin styles belong on the select's wrapper so :flex_1, :w_full, w:, min_w:, max_w: work inside
      # rows and centered columns; trigger fills the wrapper width.
      wrap_flags = flags.select { |f| SIZING_FLAGS.include?(f.unescaped) }
      trig_flags = flags.reject { |f| SIZING_FLAGS.include?(f.unescaped) }
      wrap_kw = {}
      SELECT_WRAP_KEYS.each { |k| wrap_kw[k] = kw.delete(k) if kw.key?(k) }
      wrap_min_w = wrap_flags.any? { |f| f.unescaped == "flex_1" } && !wrap_kw.key?("min_w") ? "\n.min_w_0()" : ""
      # A binding's list is read when the list opens (it is only seen open), so it starts empty.
      site = SelectSite.new(@select_sites.size, slot&.name, lister ? "Vec::new()" : code, fonts, change&.unescaped, args)
      @select_sites << site
      i = site.idx
      v = @view.name
      refresh = if lister then "        this.select_options_#{i} = {\n            let st = &this.store.read(cx).state;\n            #{code}\n        };\n"
                elsif files then "        this.select_options_#{i} = #{code};\n"
                else ""
                end
      id = id_code(site("sel"))
      font = fonts ? "\n.font_family(name.clone())" : ""
      # Fixed 32px single-line rows so gpui's uniform_list never inflates row height by word-wrapping item 0 at MinContent.
      item = "div()\n.id(ix)\n.w_full()\n.h(px(32.0))\n.flex()\n.items_center()\n.px_2()\n.overflow_hidden()\n.whitespace_nowrap()#{item_rounded}\n" \
             ".cursor_pointer()\n.hover(move |s| s.bg(__hover))#{font}\n" \
             ".child(name)\n.on_click(cx.listener(move |this: &mut #{v}, _: &ClickEvent, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
             "    this.close_selects(cx);\n    let v = pick.clone();\n" \
             "    this.store.update(cx, |s, cx| #{site.pick});\n    cx.notify();\n}))"
      # The rows are built in a 'static closure, so the hover color is computed here and moved in.
      rows = "uniform_list(\"#{v}-select-#{i}\", self.select_shown_#{i}.len(), cx.processor(\n" \
             "    move |this: &mut #{v}, range: std::ops::Range<usize>, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
             "        range\n            .map(|ix| {\n                let name = this.select_shown_#{i}[ix].clone();\n" \
             "                let pick = name.clone();\n#{GpuiDsl.indent(item, 16)}\n            })\n            .collect::<Vec<_>>()\n    },\n))\n.size_full()"
      list = "{\n    let __hover = #{hover};\n    if self.select_shown_#{i}.is_empty() {\n" \
             "        div().w_full().h(px(32.0)).flex().items_center().px_2().opacity(0.6).child(\"No matches\").into_any_element()\n" \
             "    } else {\n        let __list_h = ((self.select_shown_#{i}.len() as f32) * 32.0).min(256.0);\n" \
             "        div().w_full().h(px(__list_h)).overflow_hidden().child(\n#{GpuiDsl.indent(rows, 12)}\n        ).into_any_element()\n    }\n}"
      popup = "div()\n.occlude()\n.w(px(self.select_at_#{i}.get()[2].max(220.0)))\n.flex()\n.flex_col()\n.p_1()#{border_default}#{look}\n.shadow_lg()\n" \
              ".on_mouse_down(MouseButton::Left, |_: &MouseDownEvent, _: &mut Window, cx: &mut App| {\n    cx.stop_propagation();\n})\n" \
              ".on_mouse_down_out(cx.listener(|this: &mut #{v}, ev: &MouseDownEvent, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
              "    let [__x, __y, __w, __h] = this.select_at_#{i}.get();\n" \
              "    let (__px, __py) = (f32::from(ev.position.x), f32::from(ev.position.y));\n" \
              "    if __px >= __x && __px <= __x + __w && __py >= __y && __py <= __y + __h {\n        return;\n    }\n" \
              "    this.close_selects(cx);\n    cx.notify();\n}))\n" \
              ".on_key_down(cx.listener(|this: &mut #{v}, ev: &gpui::KeyDownEvent, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
              "    if ev.keystroke.key == \"escape\" {\n        this.close_selects(cx);\n        cx.stop_propagation();\n        cx.notify();\n    }\n}))\n" \
              ".child(div().mb_1().px_2().py_1()#{item_rounded}.bg(#{hover}).child(self.select_search_#{i}.clone()))\n" \
              ".child(\n#{GpuiDsl.indent(list, 4)}\n)"
      measure = "{\n    let __at = self.select_at_#{i}.clone();\n    gpui::canvas(\n        move |b: gpui::Bounds<gpui::Pixels>, _, _| {\n" \
                "            __at.set([f32::from(b.origin.x), f32::from(b.origin.y), f32::from(b.size.width), f32::from(b.size.height)]);\n" \
                "        },\n        |_, _, _, _| {},\n    )\n    .absolute()\n    .left_0()\n    .top_0()\n    .size_full()\n}"
      trigger = "div()\n.id(#{id})\n.relative()\n.w_full()\n.flex()\n.items_center()\n.justify_between()\n.gap_2()\n.cursor_pointer()#{styles(n, trig_flags, kw, has_id: true)}\n" \
                ".child(\n#{GpuiDsl.indent(measure, 4)}\n)\n" \
                ".child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().child(#{shown}))\n" \
                ".child(div().flex_none().child(\"▾\"))\n" \
                ".on_click(cx.listener(|this: &mut #{v}, _: &ClickEvent, window: &mut Window, cx: &mut Context<#{v}>| {\n" \
                "    let __open = !this.select_open_#{i};\n    this.close_selects(cx);\n    if __open {\n" \
                "        this.select_open_#{i} = true;\n#{refresh}        window.focus(&this.select_search_#{i}.focus_handle(cx));\n    }\n    cx.notify();\n}))"
      wrap = "div()\n.flex()\n.flex_col()#{wrap_min_w}#{styles(n, wrap_flags, wrap_kw)}\n.child(\n#{GpuiDsl.indent(trigger, 4)}\n)"
      if @in_dialog.positive?
        @lifted_selects += 1
        "{\n    if self.select_open_#{i} {\n        let [__x, __y, _, __h] = self.select_at_#{i}.get();\n" \
          "        __lifted.push(\n            anchored()\n                .position_mode(AnchoredPositionMode::Window)\n" \
          "                .position(point(px(__x), px(__y + __h)))\n                .snap_to_window_with_margin(px(8.0))\n" \
          "                .child(\n#{GpuiDsl.indent(popup, 20)}\n                )\n                .into_any_element(),\n        );\n    }\n" \
          "#{GpuiDsl.indent(wrap, 4)}\n}"
      else
        "#{wrap}\n.when(self.select_open_#{i}, |d| {\n    let [__x, __y, _, __h] = self.select_at_#{i}.get();\n" \
          "    d.child(#{@deferred.positive? ? "" : "deferred("}anchored()\n" \
          "        .position_mode(AnchoredPositionMode::Window)\n" \
          "        .position(point(px(__x), px(__y + __h)))\n" \
          "        .snap_to_window_with_margin(px(8.0))\n" \
          "        .child(\n#{GpuiDsl.indent(popup, 12)}\n        )#{@deferred.positive? ? "" : ")"})\n})"
      end
    end

    # `options: Midi.outputs` or `options: Pedals.names(@slot)`: the Rust call for a binding's list function (a
    # `T::Array[String]`; its arguments are expressions over the state, read as `st`), or nil when `opts` is not a
    # binding call at all.
    def binding_list(opts)
      return nil unless opts.is_a?(Prism::CallNode) && opts.receiver.is_a?(Prism::ConstantReadNode)
      file = @app.bindings[opts.receiver.name.to_s] or return nil
      fn = file.fns[opts.name.to_s]
      bad(opts, "#{file.module_name} has no method `#{opts.name}`", word: opts.name, from: file.fns.keys) unless fn
      bad(opts, "options: takes a binding function that lists strings (`sig { ...returns(T::Array[String]) }`); " \
                "#{file.module_name}.#{fn.name} does not") unless fn.returns&.kind == :strings && opts.block.nil?
      args = opts.arguments&.arguments || []
      usage = "#{file.module_name}.#{fn.name}(#{fn.params.map(&:first).join(', ')})"
      bad(opts, "`#{usage}` takes #{fn.params.size} argument(s), got #{args.size}") unless args.size == fn.params.size
      parts = args.zip(fn.params).map { |a, (_, ty)| ty.kind == :string ? "&#{@expr.typed(a, ty)}" : @expr.typed(a, ty) }
      "#{file.wrapper(fn)}(#{parts.join(', ')})"
    end

    # `text_input placeholder: "New thread", on_submit: :add_thread, <styles>`: one line of text. Enter runs the
    # action with the text (an action taking one :string) and clears the field. The styles go on a box around it,
    # which centers the line in its height.
    # `text_input bind: :draft`: the field is the state field's text, set on every edit and following it when
    # something else sets it, so other views read it while it is typed. `on_submit:` is then optional; Enter runs it
    # with the text and empties the state field.
    def text_input(n, pos, flags, kw)
      usage = "`text_input placeholder: \"...\", on_submit: :action` or `text_input bind: :field`"
      bad(n, usage) unless pos.empty? && (kw["on_submit"] || kw["bind"] || kw["value"])
      bad(n, "a row view cannot hold a `text_input`: put it in the list's owner") if @view.kind == :row
      slot = kw["bind"] ? bound_field(n, kw, "text_input", :string) : nil
      bad(n.block, "`text_input` has no children") if n.block
      # `value: "#" + @primary.to_s(16)`: shows the value in place and follows it (not while focused); Enter runs
      # `on_submit` with the text and leaves it.
      if (val = kw.delete("value"))
        bad(val, "a text_input takes `value:` or `bind:`, not both") if slot
        bad(n, "`text_input value: ...` needs `on_submit: :action` to apply what is typed") unless kw["on_submit"]
        value_code = text_code(val)
      end
      ph = kw.delete("placeholder")
      bad(ph, "placeholder: takes a string literal") if ph && !ph.is_a?(Prism::StringNode)
      sub = kw.delete("on_submit")
      if sub.nil?
        site = InputSite.new(@input_sites.size, ph ? ph.unescaped : "", nil, slot.name)
        @input_sites << site
        return "div()\n.flex()\n.items_center()\n.overflow_hidden()#{styles(n, flags, kw)}\n.child(div().flex_1().min_w_0().overflow_hidden().child(self.input_#{site.idx}.clone()))"
      end
      bad(sub, "on_submit: takes `:action`") unless sub.is_a?(Prism::SymbolNode)
      action = @app.actions[sub.unescaped]
      bad(sub, "unknown action `#{sub.unescaped}`", word: sub.unescaped, from: @app.actions.keys) unless action
      unless action.params.size == 1 && action.params[0][1] == Ty.scalar(:string)
        bad(sub, "on_submit: runs an action taking the text, one `:string`; `#{action.name}` takes #{action.params.map { |p, t| "#{p}: #{t}" }.join(', ').then { |s| s.empty? ? 'nothing' : s }}")
      end
      site = InputSite.new(@input_sites.size, ph ? ph.unescaped : "", action.name, slot&.name, value_code)
      @input_sites << site
      "div()\n.flex()\n.items_center()\n.overflow_hidden()#{styles(n, flags, kw)}\n.child(div().flex_1().min_w_0().overflow_hidden().child(self.input_#{site.idx}.clone()))"
    end

    # `tree @nodes, on_pick: :open_node, <styles>`: a state list drawn as a tree (gpui-component's Tree). The list's
    # record has a :string key, a `label` and a `parent`, both :string: `parent` is the key of the node it is under,
    # "" at the top. A click on a node that has nodes under it opens or shuts it, and a click on any node runs the
    # action with the node's key (an action taking one :string). Which nodes are open is the tree's own, not state.
    # Only `gpui_dsl dev` draws it yet: the compiled view shows a line saying so.
    def tree(n, pos, flags, kw)
      root = pos[0]
      bad(n, "`tree @list, on_pick: :action`") unless pos.size == 1 && root.is_a?(Prism::InstanceVariableReadNode) && kw["on_pick"]
      no_store!(n, "a `tree`")
      bad(n, "a row view cannot hold a `tree`: put it in the list's owner") if @view.kind == :row
      bad(n.block, "`tree` has no children") if n.block
      name = root.name.to_s.delete_prefix("@")
      list = @app.slot(name)
      bad(root, "`tree` shows a state list, and `#{name}` is not one", word: name, from: @app.lists.map(&:name)) unless list&.kind == :list
      record = @app.records[list.ty.name]
      string = Ty.scalar(:string)
      bad(root, "a `tree` needs a list keyed by a :string; `#{record.name}` is keyed by #{record.key_ty}") unless record.key_ty == string
      %w[label parent].each do |f|
        bad(root, "a `tree` needs `field :#{f}, :string` in `#{record.name}`") unless record.field(f)&.ty == string
      end
      pick = kw.delete("on_pick")
      bad(pick, "on_pick: takes `:action`") unless pick.is_a?(Prism::SymbolNode)
      action = @app.actions[pick.unescaped]
      bad(pick, "unknown action `#{pick.unescaped}`", word: pick.unescaped, from: @app.actions.keys) unless action
      bad(pick, "on_pick: runs an action taking the node's key, one `:string`") unless action.params.size == 1 && action.params[0][1] == string
      "div()#{styles(n, flags, kw)}\n.child(\"tree: only `gpui_dsl dev` draws it yet\")"
    end

    def text_code(node)
      code, ty = @expr.scalar(node)
      ty.kind == :string ? code : "#{code}.to_string()"
    end

    # `marks: [{ from: 2, count: 3, bg: :raised }, { from: @col - 1, count: 1, color: :background }]` on a `text`:
    # those characters (`from` counts from 0) on another background or in another color, the text still drawn as
    # one piece, so marking part of a line does not move the rest of it. Where two marks meet the later one is
    # drawn; a count of 0 or less marks nothing. `underline: true` (or a :bool expression) draws a line under them.
    # `tokens: @paint[line.id].tokens, token_colors: { comment: :muted, string: :folder }` on a `text`: the line's
    # tokens as a language server's `paint` list holds them, each in the color named for its kind
    # (TOKEN_KINDS; a kind with no color is drawn as the rest of the text). Marks are drawn over them.
    def marked_code(value, marks, tokens, token_colors, with_text: false)
      shape = "marks: takes a list such as `[{ from: 0, count: 3, bg: :raised }]`"
      some = marks || tokens || token_colors
      bad(some, "a component's text takes no `marks:` or `tokens:` yet") if @component
      bad(marks, shape) unless marks.nil? || (marks.is_a?(Prism::ArrayNode) && !marks.elements.empty?)
      list = (marks&.elements || []).map do |m|
        bad(m, shape) unless m.is_a?(Prism::HashNode)
        parts = m.elements.to_h { |el| [el.key.unescaped, el.value] }
        whole = (parts.keys - %w[from count bg color underline]).empty? && parts["from"] && parts["count"] &&
                (parts["bg"] || parts["color"] || parts["underline"])
        bad(m, "a mark takes `from:`, `count:` and a `bg:`, a `color:` or `underline: true`") unless whole
        under = parts["underline"] ? @expr.typed(parts["underline"], Ty.scalar(:bool)) : "false"
        tone = ->(k) { parts[k] ? "Some((#{color(parts[k])}) as i64)" : "None" }
        "(#{@expr.typed(parts['from'], Ty.scalar(:i64))}, #{@expr.typed(parts['count'], Ty.scalar(:i64))}, #{tone.('bg')}, #{tone.('color')}, #{under})"
      end
      colors = token_colors_of(some, tokens, token_colors).map { |c| c ? "Some((#{color(c)}) as i64)" : "None" }
      tokens_code = tokens ? "(#{@expr.typed(tokens, Ty.scalar(:string))}).to_string()" : "String::new()"
      @marks = true
      "{\n    let text = (#{text_code(value)}).to_string();\n    let tokens = #{tokens_code};\n" \
        "    let marks = text_marks(&text, &[#{list.join(', ')}], &tokens, &[#{colors.join(', ')}]);\n" \
        "    #{with_text ? '(gpui::StyledText::new(text.clone()).with_highlights(marks), text)' : 'gpui::StyledText::new(text).with_highlights(marks)'}\n}"
    end

    # `text line.text, on_click_char: [:click_at, line.id]`: a press on the text runs the action with the arguments
    # given and then the character pressed on, counted from 0 as a mark's `from:` is (a press past the last
    # character gives how many there are). So the action takes one :i64 more than is written here. The text is laid
    # out as one piece (as with `marks:`, which it may have too), and gpui's layout of it says which character is
    # under the mouse. The statements of a block whose value is the element; `look` is the element's styles.
    # `on_secondary_click_char: [:define_at, line.id]` beside it, of the same shape: its action runs in place of the
    # other when the press comes with the secondary key held (cmd on a Mac, as `secondary-` in a keystroke).
    def clicked_text(click, second, value, marks, tokens, token_colors, look)
      bad(click, "a component's text takes no `on_click_char:` (it reaches its owner only through `emit`)") if @component
      lets, inner, run = click_call(click, "a")
      if second
        more = click_call(second, "b")
        lets += more[0]
        inner += more[1]
        run = "if __e.modifiers.secondary() {\n    #{more[2]}\n} else {\n    #{run}\n}"
      end
      v = @view.name
      body = "#{inner}let __i = match __layout.index_for_position(__e.position) {\n    Ok(i) | Err(i) => i,\n};\n" \
             "let __char = __text.get(..__i).map_or(0, |t| t.chars().count()) as i64;\n#{run}"
      GpuiDsl.indent("#{lets}let (__styled, __text) = #{marked_code(value, marks, tokens, token_colors, with_text: true)};\n" \
                     "let __layout = __styled.layout().clone();\n" \
                     "div()#{look}\n.on_mouse_down(MouseButton::Left, cx.listener(move |this: &mut #{v}, __e: &MouseDownEvent, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
                     "#{GpuiDsl.indent(body, 4)}\n}))\n.child(__styled)", 4)
    end

    # One such action: [its arguments, evaluated at render; their copies in the listener; the call]. `p` keeps the
    # names of the two actions' arguments apart.
    def click_call(click, p)
      name, *argn = click.is_a?(Prism::ArrayNode) ? click.elements : [click]
      bad(click, "on_click_char: takes `:action` or `[:action, arg, ...]`") unless name.is_a?(Prism::SymbolNode)
      name = name.unescaped
      action = @app.actions[name]
      bad(click, "unknown action `#{name}`", word: name, from: @app.actions.keys) unless action
      unless action.params.size == argn.size + 1 && action.params.last[1] == Ty.scalar(:i64)
        bad(click, "`#{name}` is run with the #{argn.size} argument(s) written here and then the character pressed on, an :i64")
      end
      lets = argn.each_with_index.map { |a, i| "let __#{p}#{i} = #{@expr.typed(a, action.params[i][1])};\n" }.join
      inner = argn.each_index.map { |i| "let __#{p}#{i} = __#{p}#{i}.clone();\n" }.join
      call_args = (argn.each_index.map { |i| "__#{p}#{i}" } + %w[__char cx]).join(", ")
      [lets, inner, "this.store.update(cx, |s, cx| s.#{name}(#{call_args}));"]
    end

    # The color node of each token kind, in TOKEN_KINDS' order (nil: no color), from `token_colors:`; none when the
    # text has no `tokens:`. The two go together.
    def token_colors_of(text, tokens, token_colors)
      return [] unless tokens || token_colors

      usage = "`tokens: @paint[line.id].tokens, token_colors: { comment: :muted }`: a line's tokens and a color for each kind to be colored"
      bad(text, usage) unless tokens && token_colors.is_a?(Prism::HashNode) && !token_colors.elements.empty?
      parts = token_colors.elements.to_h do |el|
        bad(el, usage) unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
        kind = el.key.unescaped
        bad(el.key, "a token is no `#{kind}`", word: kind, from: TOKEN_KINDS) unless TOKEN_KINDS.include?(kind)
        [kind, el.value]
      end
      TOKEN_KINDS.map { |k| parts[k] }
    end

    def styles(call, flags, kw, has_id: false, in_hover: false, can_child: false)
      out = +""
      if in_hover && (inner = kw["scroll"] || kw["hover"] || kw["tooltip"] || kw["pulse"])
        bad(inner, "a `hover:` style takes plain styles, not `scroll:`, `hover:`, `tooltip:` or `pulse:`")
      end
      if (scroll = kw["scroll"])
        axis = scroll.is_a?(Prism::SymbolNode) ? scroll.unescaped : nil
        bad(scroll, "scroll: takes :y or :x") unless %w[x y].include?(axis)
        out << "\n.id(#{id_code(site('s'))})" unless has_id
        has_id = true
        out << "\n.overflow_#{axis}_scroll()"
      end
      if (tip = kw["tooltip"])
        out << "\n.id(#{id_code(site('t'))})" unless has_id
        out << "\n.tooltip(#{tooltip_code(tip)})"
      end
      flags.each do |f|
        bad(f, "unknown style `:#{f.unescaped}`", word: f.unescaped, from: FLAGS) unless FLAGS.include?(f.unescaped)
        bad(f, "`:occlude` is for the element itself, not its `hover:` style") if in_hover && f.unescaped == "occlude"
        out << "\n.#{f.unescaped}()"
      end
      kw.each do |k, v|
        next if %w[scroll tooltip pulse appear transition].include?(k) || ALPHA_KEYS.key?(k)
        next if !in_hover && @tweened[call]&.include?(k)

        if BORDER_KEYS.include?(k)
          w = v.is_a?(Prism::IntegerNode) ? v.value : nil
          bad(v, "#{k}: takes a width in pixels, 0 to 8") unless w && (0..8).cover?(w)
          out << "\n.#{k}_#{w}()"
          next
        end
        if k == "test_id"
          # Names the element for window laws (`press :gain`); gpui records it only in test builds.
          bad(v, "test_id: takes a name, such as `test_id: :gain`") unless v.is_a?(Prism::SymbolNode)
          out << "\n.debug_selector(|| String::from(#{GpuiDsl.rstr(v.unescaped)}))"
          next
        end
        if k == "gradient"
          out << "\n.bg(#{gradient_code(v)})"
          next
        end
        if k == "weight"
          w = v.is_a?(Prism::SymbolNode) && WEIGHTS[v.unescaped]
          bad(v, "weight: takes #{WEIGHTS.keys.map { |x| ":#{x}" }.join(', ')}") unless w
          out << "\n.font_weight(gpui::FontWeight::#{w})"
          next
        end
        if k == "opacity"
          # A percentage, 0 (unseen) to 100: gpui fades the element and everything in it.
          out << "\n.opacity(((#{@expr.typed(v, Ty.scalar(:i64))}) as f32 / 100.0).clamp(0.0, 1.0))"
          next
        end
        if k == "glow"
          # A halo of that color around the element's box (a terminal cursor's glow): a soft shadow with no offset.
          out << "\n.shadow(vec![gpui::BoxShadow { color: rgb((#{color(v)}) as u32).into(), offset: gpui::point(px(0.0), px(0.0)), " \
                 "blur_radius: px(8.0), spread_radius: px(0.0) }])"
          next
        end
        if (a = ALPHA_KEYS.key(COLOR_KEYS[k])) && kw[a]
          # A color with an opacity: Rgba's alpha set from the percentage.
          c = v.is_a?(Prism::IntegerNode) ? "0x#{v.value.to_s(16).rjust(6, '0')}" : "#{color(v)} as u32"
          pct = @expr.typed(kw[a], Ty.scalar(:i64))
          out << "\n.#{COLOR_KEYS[k]}({\n    let mut c = rgb(#{c});\n    c.a = ((#{pct}) as f32 / 100.0).clamp(0.0, 1.0);\n    c\n})"
          next
        end
        if k == "hover"
          # gpui applies these while the mouse is over the element, and re-renders only the view that holds it.
          bad(v, "hover: takes styles: `hover: { bg: 0x45475a }`") unless v.is_a?(Prism::HashNode)
          hk = v.elements.to_h { |el| [el.key.unescaped, el.value] }
          out << "\n.hover(|s| s#{GpuiDsl.indent(styles(call, [], hk, has_id: true, in_hover: true), 4)})"
          text = hk.select { |hkey, _| HOVER_TEXT_KEYS.include?(hkey) }
          unless in_hover || text.empty?
            # gpui lays text out before it knows where the mouse is, so a text style in `hover:` never reaches the
            # text inside: the element tracks the mouse itself (`on_hover`) and renders again with those styles.
            i = @hovers
            @hovers += 1
            unless has_id
              out << "\n.id(#{id_code(site('h'))})"
              has_id = true
            end
            c = @view.name
            out << "\n.on_hover(cx.listener(|this: &mut #{c}, __h: &bool, _: &mut Window, cx: &mut Context<#{c}>| {\n" \
                   "    if this.hov_#{i} != *__h {\n        this.hov_#{i} = *__h;\n        cx.notify();\n    }\n}))"
            out << "\n.when(self.hov_#{i}, |__s| __s#{GpuiDsl.indent(styles(call, [], text, has_id: true, in_hover: true), 4)})"
            if can_child
              # `on_hover` never fires `false` when an element is unmounted (CLOSE closing a dialog) or occluded by a
              # modal backdrop (MAIN MENU behind a dialog); this paint-time hitbox probe reconciles `hov_#{i}` only when
              # it disagrees with gpui's real hit test (zero deferrals in steady state).
              out << "\n.relative()" unless flags.any? { |f| f.unescaped == "absolute" }
              out << "\n.child({\n    let __hov = self.hov_#{i};\n    let __weak = cx.weak_entity();\n" \
                     "    gpui::canvas(\n        |bounds, window, _| window.insert_hitbox(bounds, gpui::HitboxBehavior::Normal),\n" \
                     "        move |_, hitbox, window, cx| {\n            let inside = hitbox.is_hovered(window);\n" \
                     "            if inside != __hov {\n                let __weak = __weak.clone();\n" \
                     "                cx.defer(move |cx| {\n                    let _ = __weak.update(cx, |this: &mut #{c}, cx| {\n" \
                     "                        if this.hov_#{i} != inside {\n                            this.hov_#{i} = inside;\n" \
                     "                            cx.notify();\n                        }\n                    });\n                });\n" \
                     "            }\n        },\n    )\n    .absolute()\n    .left_0()\n    .top_0()\n    .size_full()\n})"
            end
          end
          next
        end
        if v.is_a?(Prism::TrueNode) && FLAGS.include?(k)
          out << "\n.#{k}()"
        elsif k == "font"
          out << "\n.font_family(#{check_token(v, :font) || @expr.typed(v, Ty.scalar(:string))})"
        elsif k == "ligatures"
          bad(v, "ligatures: is for the element itself, not its `hover:` style") if in_hover
          on = @expr.typed(v, Ty.scalar(:bool))
          out << "\n.map(|mut el| { el.text_style().get_or_insert_default().font_features = Some(if #{on} { gpui::FontFeatures::default() } else { gpui::FontFeatures(std::sync::Arc::new(vec![(\"calt\".to_string(), 0), (\"liga\".to_string(), 0), (\"dlig\".to_string(), 0)])) }); el })"
        elsif (DIM_KEYS.include?(k) || LIMIT_KEYS.include?(k)) && (frac = fraction(v))
          # A fraction of the parent: `w: 0.7`, `w: @done.to_f / @total.to_f`.
          out << "\n.#{k}(gpui::relative(#{frac}))"
        elsif LIMIT_KEYS.include?(k) || POS_KEYS.include?(k) || k == "line_height"
          px = v.is_a?(Prism::IntegerNode) ? "#{v.value}.0" : "(#{size_px(v)}) as f32"
          out << "\n.#{k}(px(#{px}))"
        elsif (SPACE_KEYS.include?(k) || DIM_KEYS.include?(k) || PX_KEYS.key?(k)) && !style_literal?(v)
          # An expression is pixels: `p: @space * 4`, `rounded: @radius`, `text_size: @text_size`.
          out << "\n.#{PX_KEYS.fetch(k, k)}(px((#{size_px(v)}) as f32))"
        elsif SPACE_KEYS.include?(k)
          n = v.is_a?(Prism::IntegerNode) ? v.value : (v.is_a?(Prism::FloatNode) ? v.value : nil)
          bad(v, "#{k}: takes one of #{SPACING.keys.join(', ')}") unless n && SPACING.key?(n)
          out << "\n.#{k}_#{SPACING[n]}()"
        elsif COLOR_KEYS.key?(k)
          if v.is_a?(Prism::IntegerNode)
            out << "\n.#{COLOR_KEYS[k]}(rgb(0x#{v.value.to_s(16).rjust(6, '0')}))"
          else
            code = color(v)
            out << "\n.#{COLOR_KEYS[k]}(rgb(#{code} as u32))"
          end
        elsif DIM_KEYS.include?(k)
          out << "\n.#{dim(k, v)}"
        elsif ENUM_KEYS.key?(k)
          val = v.is_a?(Prism::SymbolNode) ? v.unescaped : nil
          bad(v, "#{k}: takes #{ENUM_KEYS[k].keys.map { |x| ":#{x}" }.join(', ')}") unless ENUM_KEYS[k].key?(val)
          out << "\n.#{ENUM_KEYS[k][val]}()"
        else
          bad(v, "unknown style `#{k}:`", word: k, from: STYLE_KEYS + FLAGS)
        end
      end
      out
    end

    # A theme token is a symbol too, but it reads state: `rounded: :radius` is pixels, `rounded: :lg` the scale.
    def style_literal?(v)
      v.is_a?(Prism::IntegerNode) || v.is_a?(Prism::FloatNode) || (v.is_a?(Prism::SymbolNode) && !token?(v))
    end

    # The kind of theme token `v` names (:color, :size or :font), or nil.
    def token?(v) = v.is_a?(Prism::SymbolNode) ? @app.slot(v.unescaped)&.token : nil

    # A token named where a color, size or font goes must be that kind: `bg: :radius` is refused. Always nil.
    def check_token(v, kind)
      t = token?(v)
      bad(v, "`:#{v.unescaped}` is a #{t} token, and this takes a #{kind}") if t && t != kind
      nil
    end

    # Rust for an i64 color (`0x3f3f46`, `@card`, `:primary`) or a size in pixels (`@space * 4`, `:radius`).
    def color(v) = check_token(v, :color) || @expr.typed(v, Ty.scalar(:i64))
    def size_px(v) = check_token(v, :size) || @expr.typed(v, Ty.scalar(:i64))

    # `tooltip: "text"` or `tooltip: { text: ..., bg: ..., color: ... }`: shown after the mouse rests on the
    # element. The values are computed when the view renders; the tooltip itself is the store crate's TooltipView.
    def tooltip_code(tip)
      @tooltips = true
      parts = tip.is_a?(Prism::HashNode) ? tip.elements.to_h { |el| [el.key.unescaped, el.value] } : { "text" => tip }
      (parts.keys - %w[text bg color]).each { |k| bad(parts[k], "tooltip: takes text:, bg: and color:", word: k, from: %w[text bg color]) }
      bad(tip, "tooltip: takes a string, or `{ text: ..., bg: ..., color: ... }`") unless parts["text"]
      text = text_code(parts["text"])
      bg = parts["bg"] ? "(#{color(parts["bg"])}) as u32" : "0x27272a"
      fg = parts["color"] ? "(#{color(parts["color"])}) as u32" : "0xfafafa"
      "{\n    let (__t, __bg, __fg): (String, u32, u32) = (#{text}, #{bg}, #{fg});\n" \
        "    move |_: &mut Window, cx: &mut App| TooltipView::build(__t.clone(), __bg, __fg, cx)\n}"
    end

    # Rust for a size given as a fraction of the parent (a float literal or an f64 expression), else nil.
    def fraction(v)
      return "#{v.value}" if v.is_a?(Prism::FloatNode)
      return nil if style_literal?(v)

      code, ty = Expr.new(@app, @path, acc: "st", locals: @expr.visible_locals, host: ExprGpui.new(window: true)).scalar(v)
      return nil unless ty.kind == :f64

      # Compiled again with the view's own Expr, so its reads are the view's deps.
      "(#{@expr.typed(v, Ty.scalar(:f64))}) as f32"
    end

    def dim(key, v)
      return "#{key}_full()" if v.is_a?(Prism::SymbolNode) && v.unescaped == "full"
      return "#{key}(gpui::relative(#{v.value}))" if v.is_a?(Prism::FloatNode)

      bad(v, "#{key}: takes pixels (an integer), a fraction of the parent (a float, 0.5) or :full") unless v.is_a?(Prism::IntegerNode)
      "#{key}(px(#{v.value}.0))"
    end

    # The style the cached boundary lays the view out with: only the root's sizing, since the cached box wraps the
    # root element (padding or color here would apply twice). gpui lays a cached view out from this style alone,
    # with no children (`AnyView::request_layout` in gpui 0.2.2), so a box without a definite width and height
    # collapses. Returns [style, cached]: a view is cached only when its root sizes both axes. A row view must
    # give a height and fills its list's width; other views without both render uncached.
    # A row also never shrinks. Its layout node has no children, so its automatic minimum height is 0, and gpui's
    # default `flex_shrink` is 1: in a scrolling column shorter than its rows, every row shrank toward zero
    # (3,000 rows of 32px in a 750px window: a quarter pixel each), and the list did not show.
    def cache_box(root)
      _pos, flags, kw = split(root)
      flag_names = flags.map(&:unescaped)
      # An absolutely positioned root (overlay, background layer) cannot be wrapped in a normal-flow cached
      # box: the wrapper would take up flow space (e.g. size_full pushing sibling content off-screen), and
      # copying offsets onto both wrapper and root would double-offset.
      absolute = flag_names.include?("absolute") || kw["absolute"].is_a?(Prism::TrueNode)
      sizing = flag_names.select { |f| SIZING_FLAGS.include?(f) }
      sizing += kw.select { |k, v| v.is_a?(Prism::TrueNode) && SIZING_FLAGS.include?(k) }.keys
      # Only a literal size can be the cached box: `root_style` has no state to read.
      dims = kw.select { |k, v| DIM_KEYS.include?(k) && style_literal?(v) }
      height = dims.key?("h") || dims.key?("size") || sizing.intersect?(%w[h_full size_full])
      dynamic_height = kw.key?("h") || kw.key?("size")
      width = dims.key?("w") || dims.key?("size") || sizing.intersect?(%w[w_full size_full])
      if @view.kind == :row && !height && !dynamic_height
        bad(root, "a row view's root needs a height, such as `h: 32`: rows are cached views, and gpui lays a " \
                  "cached view out from its root style before it renders")
      end
      out = +""
      sizing.each { |f| out << "\n.#{f}()" }
      dims.each { |k, v| out << "\n.#{dim(k, v)}" }
      if @view.kind == :row && !width && !sizing.include?("flex_none")
        out << "\n.w_full()"
        width = true
      end
      out << "\n.flex_shrink_0()" if @view.kind == :row
      ["div()#{GpuiDsl.indent(out, 4)}", !absolute && height && width]
    end

    def children(block)
      bad(block, "a container's block takes no parameters") if block.parameters
      (block.body&.body || []).map { |s| child(s) }.join
    end

    def child(s)
      case s
      when Prism::IfNode, Prism::UnlessNode
        "\n.children(#{cond_children(s)})"
      when Prism::CallNode
        if s.name == :each && s.receiver
          return tuple_each(s) if @component && tuple_local(s.receiver)
          each_site(s)
        elsif s.name == :times && s.receiver && s.block
          times_children(s)
        elsif element_call?(s)
          "\n.child(\n#{GpuiDsl.indent(element(s), 4)}\n)"
        elsif s.receiver.nil? && (v = view_named(s.name.to_s))
          child_site(s, v)
        else
          bad(s, "unknown element `#{s.name}`", word: s.name, from: ELEMENTS + @app.views.values.map(&:snake))
        end
      else
        bad(s, "#{s.class.name.split('::').last} cannot be a child element")
      end
    end

    def view_named(snake) = @app.views.values.find { |v| v.snake == snake }

    # `count.times do |i| leaf i end`: the block's elements once for each i from 0 to count - 1 (none when count is 0
    # or less), `i` an i64 the elements' expressions read (falling leaves drawn from their number). The block holds
    # elements, partials or views; the elements are made afresh each render, with no state of their own (no hover,
    # clicks or scrolling), as a picture drawn from numbers needs.
    def times_children(s)
      params = s.block.parameters&.parameters
      names = (params&.requireds || []).map { |p| p.name.to_s }
      plain = params.nil? || (params.optionals.empty? && params.rest.nil? && params.posts.empty? && params.keywords.empty?)
      bad(s, "`count.times do |i| ... end` takes one parameter, the index") unless names.size == 1 && plain
      count = @expr.typed(s.receiver, Ty.scalar(:i64))
      var = names[0]
      rust = "__times_#{var}"
      body = @expr.scoped do
        @expr.bind(var, Local.new(Ty.scalar(:i64), rust, nil, false))
        branch(s.block.body)
      end
      "\n.children((0..(#{count}).max(0)).flat_map(|#{rust}: i64| #{body}).collect::<Vec<_>>())"
    end

    def cond_children(s)
      c = @expr.bool(s.predicate)
      c = "!#{c}" if s.is_a?(Prism::UnlessNode)
      els = s.is_a?(Prism::UnlessNode) ? s.else_clause : s.subsequent
      bad(els, "use `else`, not `elsif`, in a view") if els.is_a?(Prism::IfNode)
      yes = branch(s.statements)
      no = els ? branch(els.statements) : "vec![]"
      "if #{c} {\n#{GpuiDsl.indent(yes, 4)}\n} else {\n#{GpuiDsl.indent(no, 4)}\n}"
    end

    def branch(stmts)
      items = (stmts&.body || []).map do |s|
        bad(s, "each branch holds elements") unless s.is_a?(Prism::CallNode) && s.receiver.nil?
        if element_call?(s)
          "#{element(s)}\n.into_any_element()"
        elsif (v = view_named(s.name.to_s))
          "#{child_site(s, v).delete_prefix("\n.child(").delete_suffix(')')}\n.into_any_element()"
        else
          bad(s, "unknown element `#{s.name}`", word: s.name, from: ELEMENTS + @app.views.values.map(&:snake))
        end
      end
      "vec![\n#{GpuiDsl.indent(items.join(",\n"), 4)}\n]"
    end

    def virtual_each?(s)
      return false unless s.is_a?(Prism::CallNode) && s.name == :each && s.receiver

      split(s)[2]["virtual"].is_a?(Prism::TrueNode)
    end

    # `@list.each do |item| row item end` keeps one cached row entity per key. With `virtual: true` it becomes a
    # gpui `uniform_list`: only the rows in view are laid out and painted, and a row's entity is made the first
    # time it scrolls into view. Rows have a literal height (`cache_box`), which is what uniform_list needs.
    # `@list.select { }.reject { }.sort_by { }` in front of `each`: -> [the `@list` node, [[step, block], ...]].
    def list_chain(r)
      steps = []
      while r.is_a?(Prism::CallNode) && LIST_STEPS.include?(r.name)
        bad(r, "`#{r.name}` takes a block: `.#{r.name} { |t| ... }`") unless r.block.is_a?(Prism::BlockNode) && r.arguments.nil?
        steps.unshift([r.name, r.block])
        r = r.receiver
      end
      [r, steps]
    end

    # The shown keys of a filtered or sorted list, in the owner's render: filters in order, then one stable sort.
    # The blocks compile with their own Expr (`ke`), whose reads are both the owner's deps and the keys' deps,
    # so the owner re-renders and recomputes the keys when any of them changes.
    def keys_code(list, steps, ke)
      return nil if steps.empty?

      rec = list.ty.name
      sorts = steps.select { |k, _| k == :sort_by }
      bad(sorts[1][1], "sort by one key: put it in one `sort_by` (a key can be any value)") if sorts.size > 1
      code = +"let mut __v: Vec<&#{rec}> = st.#{list.name}.iter()"
      steps.each do |kind, block|
        next if kind == :sort_by

        p, c, = ke.item_block(block, list.name, rec, want: Ty.scalar(:bool))
        code << "\n    .filter(|#{p}| #{kind == :reject ? "!(#{c})" : c})"
      end
      code << "\n    .collect();\n"
      if (sort = sorts[0])
        p, c, = ke.item_block(sort[1], list.name, rec)
        code << "let __key = |#{p}: &#{rec}| #{c};\n"
        code << "__v.sort_by(|__a, __b| __key(*__a).partial_cmp(&__key(*__b)).unwrap_or(std::cmp::Ordering::Equal));\n"
      end
      code << "__v.into_iter().map(|__r| __r.key()).collect()"
    end

    def each_site(s)
      no_store!(s, "a list of the app's state")
      root, steps = list_chain(s.receiver)
      list = root.is_a?(Prism::InstanceVariableReadNode) ? @app.slot(root.name.to_s.delete_prefix("@")) : nil
      unless list&.kind == :list
        bad(root, "`each` runs over a state list, optionally through `.select { }`, `.reject { }` and `.sort_by { }`")
      end
      bad(s, "`@#{list.name}.each do |item| row_view item end`") unless s.block
      to_node = nil
      if s.arguments
        _pos, _flags, kw = split(s)
        flag = kw["virtual"]
        to_node = kw["scroll_to"]
        bad(to_node, "`scroll_to:` is for a `virtual: true` list") if to_node && !flag.is_a?(Prism::TrueNode)
        unless s.arguments.arguments.size == 1 && (kw.keys - ["scroll_to"]) == ["virtual"] &&
               (flag.is_a?(Prism::TrueNode) || flag.is_a?(Prism::FalseNode))
          bad(s, "`each` takes only `virtual: true` (and `scroll_to:`): `@#{list.name}.each virtual: true do |item| row_view item end`")
        end
      end
      virt = virtual_each?(s)
      param = @expr.block_param(s.block)
      body = s.block.body&.body || []
      call = body[0]
      is_call = call.is_a?(Prism::CallNode) && call.receiver.nil?
      row = is_call ? view_named(call.name.to_s) : nil
      arg = is_call ? (call.arguments&.arguments || []) : []
      unless body.size == 1 && row && arg.size == 1 && arg[0].is_a?(Prism::LocalVariableReadNode) && arg[0].name.to_s == param
        bad(s.block, "an `each` body is one row view given the item: `@#{list.name}.each do |#{param}| some_row #{param} end`")
      end
      unless row.kind == :row && row.row_list == list.name
        bad(call, "`#{row.snake}` is not a row view of `#{list.name}`; declare it `view :#{row.name}, row: :#{list.name} do |item|`")
      end
      ke = Expr.new(@app, @path, acc: "st", locals: @locals, host: ExprGpui.new(window: true))
      kc = keys_code(list, steps, ke)
      ke.deps.fields << list.name
      @expr.deps.fields.merge(ke.deps.fields)
      ke.deps.items.each { |l, fs| @expr.deps.items[l].merge(fs) }
      @expr.deps.own.merge(ke.deps.own)
      cached = @view.kind != :row && !kc.to_s.include?("_window")
      # `scroll_to: @new_id`: a key of the list; when it changes to a shown row's key, the list jumps to that row.
      if to_node
        te = Expr.new(@app, @path, acc: "st", locals: @locals, host: ExprGpui.new(window: true))
        to_code = te.typed(to_node, @app.records[list.ty.name].key_ty)
        @expr.deps.fields.merge(te.deps.fields)
        te.deps.items.each { |l, fs| @expr.deps.items[l].merge(fs) }
        @expr.deps.own.merge(te.deps.own)
      end
      site = EachSite.new(@each_sites.size, list, row, virt, kc, cached ? ke.deps : nil, to_code)
      @each_sites << site
      return "\n.children(self.keys_#{site.idx}.iter().map(|k| self.rows_#{site.idx}[k].clone()))" unless virt

      v = @view.name
      list_code = "uniform_list(#{id_code(site('v'))}, self.keys_#{site.idx}.len(), cx.processor(\n" \
                  "    |this: &mut #{v}, range: std::ops::Range<usize>, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
                  "        range.map(|ix| this.row_#{site.idx}(ix, cx)).collect::<Vec<_>>()\n    },\n))\n.size_full()"
      list_code += "\n.track_scroll(self.scroll_#{site.idx}.clone())" if to_code
      "\n.child(\n#{GpuiDsl.indent(list_code, 4)}\n)"
    end

    def child_site(s, v)
      no_store!(s, "another view")
      bad(s, "`#{v.snake}` is a row view: it is used as `@#{v.row_list}.each do |item| #{v.snake} item end`") if v.kind == :row
      bad(s.block, "a view call takes no block") if s.block
      bad(s, "a view cannot contain itself") if v == @view
      _pos, _flags, kw = split(s)
      bad(s, "`#{v.snake}` takes only props: #{v.props.map { |n, _| "`#{n}:`" }.join(', ')}") unless (s.arguments&.arguments || []).all?(Prism::KeywordHashNode)
      props_code = nil
      props_deps = nil
      if v.kind == :props
        kw.each_key { |k| bad(s, "`#{v.snake}` has no prop `#{k}`", word: k, from: v.props.map(&:first)) unless v.props.any? { |n, _| n == k } }
        missing = v.props.map(&:first) - kw.keys
        bad(s, "`#{v.snake}` is missing #{missing.map { |m| "`#{m}:`" }.join(', ')}") unless missing.empty?
        # Props are re-evaluated by the child from the state, so they read the state, literals and, inside a row
        # view, the row's item: the closure looks it up by the row's key (an item being removed reads as empty).
        locals = {}
        if @view.kind == :row
          rec = @app.slot(@view.row_list).ty.name
          locals[@view.item_var] = Local.new(Ty.new(kind: :record, name: rec), "__item", @view.row_list, false)
        end
        pe = Expr.new(@app, @path, acc: "st", locals: locals)
        fields = v.props.map { |n, ty| "#{n}: #{pe.typed(kw[n], ty)}" }
        props_code = "#{v.props_struct} { #{fields.join(', ')} }"
        keyed = @view.kind == :row && props_code.include?("__item")
        if keyed
          list = @view.row_list
          props_code = "{\n    let __none = #{rec}::default();\n    let __item = st.#{list}.get(&__key).unwrap_or(&__none);\n" \
                       "    #{props_code}\n}"
        end
        props_deps = pe.deps
      else
        bad(s, "`#{v.snake}` takes no props") unless kw.empty?
      end
      site = ChildSite.new(@child_sites.size, v, props_code, props_deps, keyed)

      @child_sites << site
      "\n.child(self.child_#{site.idx}.clone())"
    end

    # `guard`: Rust that must hold for the action to run (it can read the event as `__e`).
    def listener(click, event = "ClickEvent", guard: nil)
      no_store!(click, "`on_click:` and other actions (use `on_mouse_down` and `emit`)")
      if click.is_a?(Prism::SymbolNode)
        name = click.unescaped
        argn = []
      elsif click.is_a?(Prism::ArrayNode) && click.elements[0].is_a?(Prism::SymbolNode)
        name = click.elements[0].unescaped
        argn = click.elements.drop(1)
      else
        bad(click, "on_click: takes `:action` or `[:action, arg, ...]`")
      end
      action = @app.actions[name]
      bad(click, "unknown action `#{name}`", word: name, from: @app.actions.keys) unless action
      bad(click, "`#{name}` takes #{action.params.size} argument(s), got #{argn.size}") unless argn.size == action.params.size
      lets = argn.each_with_index.map { |a, i| "let __a#{i} = #{@expr.typed(a, action.params[i][1])};\n" }.join
      inner = argn.each_index.map { |i| "let __a#{i} = __a#{i}.clone();\n" }.join
      inner = "if !(#{guard}) {\n    return;\n}\n#{inner}" if guard
      call_args = (argn.each_index.map { |i| "__a#{i}" } + ["cx"]).join(", ")
      v = @view.name
      "{\n#{GpuiDsl.indent("#{lets}cx.listener(move |this: &mut #{v}, __e: &#{event}, _: &mut Window, cx: &mut Context<#{v}>| {\n" \
                           "#{GpuiDsl.indent("#{inner}this.store.update(cx, |s, cx| s.#{name}(#{call_args}));", 4)}\n})", 4)}\n}"
    end
  end
end
