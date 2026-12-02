# frozen_string_literal: true

module GpuiDsl
  # Hover documentation for DSL keywords: [syntax, description].
  # Read by lsp/server.rb. test/test_lsp.rb enforces that every word known to
  # Reader and ViewCompiler has an entry here. Keep lines <= 90 chars (rendered unwrapped).
  module Docs
    # word => [syntax, description]
    CALLS = {
      # App structure
      "ui" => ['ui "name" do ... end',
               "Root block of a UI app. \"name\" (snake_case) prefixes generated crates.\n" \
               "Contains all app declarations and requires a `window`."],
      "fragment" => ["fragment dsl: :ui do ... end",
                     "Reusable app fragment in a separate file; accepts any `ui` body declaration."],
      "require_relative" => ['require_relative "part"',
                             "Includes a sibling `part.rbst` or `part.rb` containing one `fragment dsl: :ui` block."],
      # Top-level `ui` declarations
      "record" => ["record :Name, key: :field do ... end",
                   "Row struct for a state `list`, declared with `field :name, :type`.\n" \
                   "`key:` must name an `:i64` or `:string` unique identifier field."],
      "state" => ["state do ... end",
                  "App state block (`field`, `list`, `derive`), read as `@name` in actions and views.\n" \
                  "In a component: `state :name, :type, default: value` declares local state."],
      "theme" => ["theme do color :name, 0xffffff ... end",
                  "Theme tokens (`color`, `size`, `font`). At most one block per app."],
      "init" => ["init do ... end",
                 "Startup block executed once at launch, using the same statement syntax as `action`."],
      "action" => ["action :name, param: :type do ... end",
                   "State mutator: assigns `@fields`, updates lists, and calls actions or bindings.\n" \
                   "Triggered by keybinds, UI events, or binding effect `then:` callbacks."],
      "view" => ["view :Name do ... end",
                 "Reactive UI element tree; re-renders when any state it reads changes.\n" \
                 "Use `props: { k: :type }` for child views or `row: :list do |item|` for list rows."],
      "window" => ['window :View, title: "...", width: 800, height: 600',
                   "Root window configuration and initial view. Required once per app."],
      "key" => ['key "secondary-r", :action',
                "Binds a keystroke (`mod-...-key`) to an action.\n" \
                "Modifiers: ctrl, alt, shift, fn, secondary (cmd on macOS), cmd, super, win."],
      "typed" => ["typed :action",
                  "Action receiving keyboard text input. At most one per app."],
      "held" => [%(held "secondary", into: :field),
                 "Tracks a modifier key press in a `:bool` state field.\n" \
                 "Modifiers: ctrl, alt, shift, fn, secondary, cmd, super, win."],
      "law" => ["law :name do ... end", "App invariant checked by `gpui_dsl test`."],
      "bench" => ["bench", "Declares a benchmark for the app."],
      "component" => ["component :Name do ... end",
                      "Custom UI element with `prop`, `state`, `computed`, `emits`, `role`, mouse handlers,\n" \
                      "and one root element. Invoked in views by its snake_case name."],
      "partial" => ['partial :name do |a, b, opt: ""| ... end',
                    "Parameterized reusable view snippet; invoked in views as `name a, b`."],
      "use_bindings" => ["use_bindings :name",
                         "Loads `bindings/<name>.rb` or a built-in `r2r-core` binding (e.g. `:jiff`).\n" \
                         "Exposes functions called as `Name.fn(...)`."],
      "connected" => ["connected :name",
                      "Connects to a language server declared in the compose file.\n" \
                      "Populates state lists `problems`, `hint`, `paint`, and `choices`."],
      "clipboard" => ["clipboard", "Enables the built-in `Clipboard` binding for system clipboard access."],
      # Inside `state` and `record`
      "field" => ["field :name, :type, default: value, stored: true",
                  "Declares a state or record field. Types: `:i64`, `:f64`, `:bool`, `:string`.\n" \
                  "`stored: true` persists a state field in `state.json` across restarts."],
      "list" => ["list :name, of: :Record",
                 "Keyed collection of records in state. Render rows in views with `@name.each`."],
      "derive" => ["derive :name, :type do expression end",
                   "Derived state value recomputed from other state fields."],
      # Inside `theme`
      "color" => ["color :name, 0xRRGGBB",
                  "Theme color token (hex integer). Used in styles (`bg: :name`) or read as `@name`."],
      "size" => ["size :name, 4", "Theme spacing/size token (integer literal)."],
      "font" => ['font :name, "Menlo"', "Theme font family token."],
      # Inside `component`
      "prop" => ["prop :name, :type, default: value",
                 "Input property passed to a component at its call site."],
      "computed" => ["computed :name, :type do expression end",
                     "Derived component value computed from its props and local state."],
      "emits" => ["emits :type",
                  "Payload type emitted to the parent via `emit`. At most one per component."],
      "role" => ["role :name",
                 "Accessibility role: button, textbox, combobox, checkbox, slider, dialog, list,\n" \
                 "listitem, link, tab, tabpanel, menu, menuitem, group."],
      "on" => ["on :name do |x, y, pressed| ... end", "Named pointer event handler inside a component."],
      "on_mouse_down" => ["on_mouse_down do |x, y| ... end", "Component handler invoked on mouse button press."],
      "on_mouse_move" => ["on_mouse_move do |x, y| ... end",
                          "Component handler invoked when the pointer moves over the element."],
      "on_mouse_up" => ["on_mouse_up do |x, y| ... end", "Component handler invoked on mouse button release."],
      "on_drag" => ["on_drag do |x, y| ... end",
                    "Component handler invoked on pointer movement while a button is held."],
      # View elements
      "column" => ["column :flag, key: value do ... end",
                   "Vertical flex container (children stacked top to bottom)."],
      "row" => ["row :flag, key: value do ... end",
                "Horizontal flex container (children arranged left to right)."],
      "div" => ["div :flag, key: value do ... end",
                "Generic layout container. On `column`, `row`, or `div`, `on_width: :action`\n" \
                "invokes the action with the container width in characters."],
      "text" => ['text "#{@count} items"',
                 "Text element. Supports `marks:`, `tokens:`/`token_colors:`, and\n" \
                 "`on_click_char: [:action, arg]` (passes clicked character offset)."],
      "button" => ['button "Label", on_click: :action', "Clickable button that dispatches an action."],
      "text_input" => ['text_input placeholder: "...", on_submit: :action   or   text_input bind: :field',
                       "Single-line text input."],
      "text_area" => ["text_area bind: :field", "Multi-line text input bound to a `:string` state field."],
      "tree" => ["tree @list, on_pick: :action",
                 "Tree view backed by a state list (records need `:string` key, `label`, and `parent`,\n" \
                 "with `\"\"` for roots). Clicking toggles nodes and dispatches `on_pick` with the key."],
      "select" => ["select bind: :field, options: [...]", "Dropdown selector bound to a state field."],
      "overlay" => ["overlay at: :bottom_right do ... end",
                    "Floating overlay anchored to a corner: top_left, top_right, bottom_left, bottom_right."],
      "dialog" => ["dialog on_close: :action do ... end",
                   "Centered modal dialog over a dimmed backdrop; clicking the backdrop runs `on_close`."],
      "popup" => ["popup close: :open do ... end",
                  "Component-scoped floating popup (views use `dialog` or `overlay`)."],
      "paint" => ["paint do |width, height| ... end",
                  "Custom canvas element inside a component for drawing shapes."],
      "spinner" => ["spinner size: 24, color: @primary, track: @muted", "Animated loading indicator."],
      "upload" => ['upload "Label", on_pick: :action',
                   "File picker button; dispatches `on_pick` with the selected path."],
      "icon" => ["icon :check", "Built-in vector icon: `check`, `x`, `chevron_down`, or `dot`."],
      "image" => ['image "path"', "Raster image loaded from a path relative to the app file."],
      "svg" => ['svg "path"', "SVG image loaded from a path relative to the app file."]
    }.freeze

    # Returns formatted hover text ("syntax\ndescription") for a DSL keyword, or nil.
    def self.of(word)
      how, what = CALLS[word]
      how && "#{how}\n#{what}"
    end
  end
end
