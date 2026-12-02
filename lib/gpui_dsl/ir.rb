# frozen_string_literal: true

module GpuiDsl
  # A value type. kind is :i64 :f64 :bool :string, :record (name = record), :list (name = record), :tuples (name
  # = the element kinds, such as [:i64, :f64, :string]): a component prop that is a list of tuples, or :strings: what a
  # binding's outside-world function lists for a `select`'s options (`Midi.outputs`). :strings, :i64s and :f64s are the
  # list fields of a connected part's operation, written out in the call (`Daemon.claim(key, [@path])`).
  Ty = Data.define(:kind, :name) do
    def self.scalar(kind) = new(kind: kind, name: nil)
    def self.tuples(kinds) = new(kind: :tuples, name: kinds)
    def elems = name.map { |k| Ty.scalar(k) }
    def scalar? = %i[i64 f64 bool string].include?(kind)
    def num? = %i[i64 f64].include?(kind)
    def to_s = name ? "#{kind}(#{name})" : kind.to_s

    def rust
      case kind
      when :i64, :f64, :bool then kind.to_s
      when :string then "String"
      when :record then name
      when :list then "KeyedList<#{name}>"
      when :tuples then "Vec<(#{elems.map(&:rust).join(', ')})>"
      when :strings then "Vec<String>"
      when :i64s then "Vec<i64>"
      when :f64s then "Vec<f64>"
      end
    end
  end

  SCALARS = %i[i64 f64 bool string].freeze

  Field = Struct.new(:name, :ty, :node)
  Record = Struct.new(:name, :key, :fields, :node) do
    def field(name) = fields.find { |f| f.name == name }
    def key_ty = field(key).ty
    def mask_const(fname) = "#{name.upcase}_#{fname.upcase}"
  end

  # One reactive slot of the state: a scalar field, a keyed list or a derive. Each owns one bit.
  # `stored`: a field (`stored: true`) restored when the app starts and written whenever an action changes it.
  # `token`: a field declared in the `theme` block (:color, :size or :font); views name it as a symbol, `bg: :primary`.
  Slot = Struct.new(:name, :kind, :ty, :default, :body, :node, :bit, :stored, :token) do
    def const = "F_#{name.upcase}"
  end

  Action = Struct.new(:name, :params, :body, :node, :command)

  # kind: :plain (no inputs), :props (props: {name: type}) or :row (row: :list, one block param naming the item).
  View = Struct.new(:name, :kind, :props, :row_list, :item_var, :body, :node) do
    def snake = GpuiDsl.snake(name)
    def props_struct = "#{name}Props"
  end

  # `maximized: true` opens it filling the screen (on the current desktop, unlike full screen); width and height are
  # then its size when it is restored.
  Window = Struct.new(:view, :title, :width, :height, :node, :maximized)

  # `key "secondary-r", :action`: a gpui key binding that runs a no-argument action. `struct_name` is the gpui
  # action type the store crate declares for it.
  Key = Struct.new(:keystroke, :action, :node) do
    def struct_name = action.split("_").map(&:capitalize).join
  end

  # `typed :action`: the characters of a key press that no `key` took run this action, which takes them as its one
  # `:string`. A press with cmd or ctrl held, or one that carries no printable character, runs nothing.
  Typed = Struct.new(:action, :node)

  # `held "secondary", into: :field`: the `:bool` field is true while that modifier key is down, and false again
  # once it is let go.
  Held = Struct.new(:modifier, :field, :node)

  # `component :Slider do ... end`: a custom element with its own entity. `props`: [[name, Ty, default node]],
  # inputs set by the use site on every render; `states`: [[name, Ty, default node]], its own state (`@x`);
  # `emits`: the Ty of the value it reports (`emit v`), or nil; `handlers`: {"mouse_down" => block, ...};
  # `root`: its one root element. `library`: shipped with gpui_dsl (lib/gpui_dsl/components), not the app's.
  # `named`: {"pick" => block} from `on :pick do |x, y| ... end`, run by element events (`on_mouse_down: :pick`) or
  # by another handler (`pick x, y`).
  # `computed`: [[name, Ty, expression node]] from `computed :hue_shown, :f64 do ... end`, read as bare names.
  Component = Struct.new(:name, :props, :states, :emits, :handlers, :root, :node, :library, :named, :computed, :role) do
    def snake = GpuiDsl.snake(name)
    def prop(n) = props.find { |p, _, _| p == n }
  end

  # The accessibility roles a component may declare (`role :slider`); the names of state_core focus.rs `Role::as_str`.
  ROLES = %w[button textbox combobox checkbox slider dialog list listitem link tab tabpanel menu menuitem group].freeze

  # One declared action as the generated ACTIONS table lists it. `keystroke`: the `key` bound to it, or nil; `params`:
  # the parameter names as strings.
  ActionEntry = Struct.new(:name, :label, :keystroke, :params)

  def self.action_entries(app)
    keys = app.keys.to_h { |k| [k.action, k.keystroke] }
    app.actions.each_value.map do |a|
      ActionEntry.new(a.name, a.name.to_s.tr("_", " ").capitalize, keys[a.name], a.params.map { |n, _| n.to_s })
    end
  end

  # `connected :language`: a language server the app is connected to, which it
  # starts when it first tells it of a file (`Language.opened(path, text)`). `argv`: its command, from the composition;
  # `into`: the list its diagnostics go to, and `into_node` where the file names it. `hover`: the list the lines of its
  # answer to `Language.hover(path, line, col)` go to (the list `hint`), or nil, and `hover_node` likewise.
  # `tokens`: the list the tokens of the file it was last told of go to, by line (the list `paint`), or nil, and
  # `tokens_node` likewise. `completion`: the list what it offers at a place goes to, in answer to
  # `Language.complete(path, line, col)` (the list `choices`), or nil, and `completion_node` likewise.
  LanguageServer = Struct.new(:name, :argv, :into, :into_node, :node, :hover, :hover_node, :tokens, :tokens_node,
                              :completion, :completion_node)

  # What a list of diagnostics may hold: the fields of its record, each filled from the server's Diagnostic. Lines and
  # columns count from 1 (a column in UTF-16 units, as the server counts); `severity` is error, warning, info or hint.
  DIAGNOSTIC_FIELDS = { "id" => :i64, "path" => :string, "line" => :i64, "col" => :i64, "end_line" => :i64, "end_col" => :i64,
                        "severity" => :string, "message" => :string, "source" => :string, "code" => :string }.freeze

  # The kinds of token the `paint` list tells apart, which `token_colors:` on a `text` names: the token types
  # of LSP that the client (R2rCore::Lsp::Client, KINDS) keeps, in the order it numbers them.
  TOKEN_KINDS = %w[comment string number keyword type variable property symbol function].freeze

  # `laws`: the `law` calls, compiled by the analyzer once every action and slot is known. `benches`: the `bench` calls.
  # `bindings`: {module name => Bindings::BindingFile} from `use_bindings :name`, called as `Module.method(args)`.
  # `partials`: {name => the `partial` call}, expanded where a view uses one (ViewCompiler#expand_partial).
  # `servers`: the `connected` calls, in order; each is a module of `bindings` too.
  # `typed`: the `typed :action` call (a Typed), or nil.
  # `held`: the `held` calls (Held), in order.
  App = Struct.new(:name, :title, :records, :slots, :init, :actions, :views, :window, :node, :keys, :laws, :benches,
                   :components, :bindings, :partials, :servers, :typed, :held) do
    def slot(name) = slots.find { |s| s.name == name }
    def lists = slots.select { |s| s.kind == :list }
    def derives = slots.select { |s| s.kind == :derive }
  end
end
