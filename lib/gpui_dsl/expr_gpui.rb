# frozen_string_literal: true

module GpuiDsl
  # The gpui-only parts of an expression body, which `Expr` asks through its `host:`: the measured boxes of a
  # component's elements (`width(:square)`), the window's size and clock (`window_width`, `frame_ms`), and a
  # `paint` block's draws (`rect ...`). `window`: the body is a view's render. `paint`: the body is a component's
  # `paint` block, which draws and reads but writes nothing. A host with neither refuses the window and the draws.
  class ExprGpui
    BOX = %i[left top width height].freeze
    WINDOW = %i[window_width window_height frame_ms].freeze

    # In a component: [[ref name, node], ...] read with `width(:name)` and friends, checked against its `ref:`s.
    def refs_used = @refs_used ||= []

    def initialize(window: false, paint: false)
      @window = window
      @paint = paint
    end

    def paint? = @paint

    def box_call?(n, args) = BOX.include?(n.name) && args.size == 1 && n.block.nil?

    def window_name?(n) = WINDOW.include?(n.name)

    # `width(:square)`: a measured element's box (`ref: :square`), relative to the component.
    def ref_box(expr, n, args)
      expr.bad(args[0], "`#{n.name}(:name)` reads an element with `ref: :name`") unless args[0].is_a?(Prism::SymbolNode)
      expr.bad(n, "`paint` cannot read an element's box; read it in the component and pass it in state") if @paint
      ref = args[0].unescaped
      refs_used << [ref, args[0]]
      ["self.__rel(&self.__ref_#{ref}).#{BOX.index(n.name)}", Ty.scalar(:f64)]
    end

    # `window_width` / `window_height`: the window's content size in pixels, in a view's body (a responsive
    # layout). Not a state read: gpui re-renders every view, cached ones included, when the window is resized.
    # `frame_ms`: the wall clock in milliseconds, for an animation drawn from time (leaves falling). A view that reads
    # it asks for the next frame each time it renders (gpui then re-renders only that view), so it moves while shown.
    def window_size(expr, n)
      what = n.name == :frame_ms ? "the clock" : "the window's size"
      expr.bad(n, "`#{n.name}` is #{what}, read only in a view's body (not in props, actions, derives or laws)") unless @window
      if n.name == :frame_ms
        return ["{ _window.request_animation_frame(); std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)" \
                ".map(|d| d.as_millis() as i64).unwrap_or(0) }", Ty.scalar(:i64)]
      end
      axis = n.name == :window_width ? "width" : "height"
      ["(f32::from(_window.viewport_size().#{axis}) as i64)", Ty.scalar(:i64)]
    end

    # A draw statement in a paint block -> its Rust, or nil when `s` is not one (or this is not a paint block).
    def paint_stmt(expr, s, args)
      return nil unless @paint && s.receiver.nil? && s.block.nil?

      f64 = Ty.scalar(:f64)
      i64 = Ty.scalar(:i64)
      case s.name
      when :rect
        # `rect x, y, w, h, color, alpha`: a filled rectangle in the paint area (pixels from its top-left; alpha 0-100).
        expr.bad(s, "`rect x, y, width, height, color, alpha`") unless args.size == 6
        nums = args[0, 4].map { |a| expr.typed(a, f64) }
        "__rect(window, __b, #{nums.join(', ')}, #{expr.typed(args[4], i64)}, #{expr.typed(args[5], i64)});"
      when :circle
        # `circle cx, cy, r, color, alpha`: a filled circle (pixels from the paint area's top-left; alpha 0-100).
        expr.bad(s, "`circle cx, cy, radius, color, alpha`") unless args.size == 5
        nums = args[0, 3].map { |a| expr.typed(a, f64) }
        "__circle(window, __b, #{nums.join(', ')}, #{expr.typed(args[3], i64)}, #{expr.typed(args[4], i64)});"
      when :triangle
        # `triangle x1, y1, x2, y2, x3, y3, color, alpha`: a filled triangle (one shape, where strokes would be several).
        expr.bad(s, "`triangle x1, y1, x2, y2, x3, y3, color, alpha`") unless args.size == 8
        nums = args[0, 6].map { |a| expr.typed(a, f64) }
        "__triangle(window, __b, #{nums.join(', ')}, #{expr.typed(args[6], i64)}, #{expr.typed(args[7], i64)});"
      when :line
        # `line x1, y1, x2, y2, width, color, alpha`: a straight stroke.
        expr.bad(s, "`line x1, y1, x2, y2, width, color, alpha`") unless args.size == 7
        nums = args[0, 5].map { |a| expr.typed(a, f64) }
        "__line(window, __b, #{nums.join(', ')}, #{expr.typed(args[5], i64)}, #{expr.typed(args[6], i64)});"
      end
    end
  end
end
