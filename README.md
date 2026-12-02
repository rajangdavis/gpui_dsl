# gpui_dsl

Write [gpui](https://crates.io/crates/gpui) apps as strict Ruby and compile them to a Rust cargo workspace. The
design answers [A critique of GPUI](https://blog.zortax.de/posts/a-critique-of-gpui): the precise version of a
GPUI app (row entities, keyed maps, stored copies, subscriptions, equality guards) is the version nobody writes
by hand, so the compiler writes it from what each view reads.

`gpui_dsl` reads a `.rbst` file with Prism (it is never executed), like rmcp_dsl, axum_dsl and clap_dsl.
Status: proof of concept. Ruby 3.3+ with `prism ~> 1.9`; the generated workspace pins gpui `=0.2.2`.

## Example

```ruby
# examples/inbox.rbst (abridged): the article's sidebar, 3,000 threads
ui "inbox" do
  record :Thread, key: :id do
    field :id, :i64
    field :title, :string
    field :unread, :bool
  end

  state do
    list :threads, of: :Thread
    derive :unread_count, :i64 do
      @threads.count { |t| t.unread }
    end
  end

  action :mark_read, id: :i64 do
    @threads[id].unread = false
  end

  view :Sidebar do
    column :size_full do
      unread_badge count: @unread_count
      column :flex_1, scroll: :y do
        @threads.each do |t|
          thread_row t
        end
      end
    end
  end

  view :UnreadBadge, props: { count: :i64 } do
    text "#{count} unread", text_size: :xl
  end

  view :ThreadRow, row: :threads do |thread|
    row :items_center, h: 32, bg: (thread.unread ? 0x313244 : 0x1e1e2e) do
      text thread.title
      if thread.unread
        button "Mark read", on_click: [:mark_read, thread.id]
      end
    end
  end

  window :Sidebar, title: "Inbox", width: 420, height: 800
end
```

```sh
ruby exe/gpui_dsl check examples/inbox.rbst   # validate only
ruby exe/gpui_dsl emit  examples/inbox.rbst   # write build/inbox (unchanged files are left alone)
ruby exe/gpui_dsl run   examples/inbox.rbst   # emit, cargo run
```

`build`, `run` and `test` pin the workspace to the vetted dependency set (`lib/gpui_dsl/vetted/Cargo.lock`, made by
`make vet-lock` and audited by `make audit`) and run cargo with `--locked`. Emitting removes the crates of views the
source no longer has (only folders whose Cargo.toml gpui_dsl generated).

## How the critique maps onto the compiler

| Critique | What gpui_dsl does |
| --- | --- |
| `notify` says only "this entity changed", never which field | The store never calls `notify`. Each action returns a `Changes`: one bit per state slot, plus per list the keys and fields of the items that changed. Views subscribe and compare it with their own `Deps`. |
| Equality guards must be found at every call site | Every write the compiler emits is guarded: an equal value changes nothing and emits nothing. Derives are recomputed only when their inputs change, and report a change only when their value differs. |
| The smallest reusable unit is a view, so one label needs an entity, a subscription, a stored copy, a guard and an owner | A `view` is the unit, and it takes `props:`. Props are a closure over the state, re-run when what they read changes and compared before notifying, so the child stores its copy and has its guard without anyone writing them. |
| List rows are closures, so row views need a hand-managed keyed map of entities | `@list.each do \|t\| some_row t end` gives each key one cached row entity. The list's owner keeps the map, creates and drops rows as keys come and go, and notifies only the rows whose fields that row reads changed. |
| A missed edge fails silently | Edges are not written: the compiler reads each body's state reads. A view cannot read state it does not subscribe to. |

What it does not change: gpui marks every ancestor of a notified view dirty
(`Window::mark_view_dirty` walks the view path), so an update re-renders the path from the root to the changed
view. Off-path siblings are cached and reuse their last frame, but a parent of 3,000 cached rows still walks
3,000 children when it re-renders. Virtualized lists (`uniform_list`, exposed via `virtual: true` below) are the gpui-native fix.

A cached view is laid out from its root's sizing alone, before it renders (gpui 0.2.2, `AnyView::request_layout`
passes no children), so it needs a definite width and height. A view is cached only when its root gives both;
a row view must give a height (`h: 32`) and fills its list's width. Other views render uncached and re-render with
their parent.

## Crate granularity and compile times

The emitted workspace is split so that an edit rebuilds as little as cargo allows:

```
build/inbox/
  state/            records, State, Changes, actions, derives. No gpui: `cargo test -p inbox_state` is headless.
  store/            the State as a gpui entity, props structs, the `Views` constructor table
  views/<name>/     one crate per view, depending on store only
  app/              the binary: fills `Views`, opens the window
```

- **No view crate depends on another.** A parent makes its children through the `Views` table (function
  pointers the app crate fills in), so the crate graph is a star. Editing one view's body rebuilds that view's
  crate and relinks the app. Cargo has no early cutoff, so a chain of view crates would rebuild everything
  downstream of the edit.
- **Unchanged files are not rewritten.** `emit` compares bytes before writing, so cargo's mtime fingerprints
  stay fresh for every crate an edit did not touch.
- **Action bodies live in `state`.** Changing what an action does rebuilds the state crate, and everything above
  it, because every crate depends on it. Changing a signature does too.

`test/test_granularity.rb` checks which files an edit rewrites. `test/test_e2e.rb` checks with cargo itself that
editing one view recompiles exactly two crates (`--message-format=json`, `fresh: false`). None of this makes
gpui's own first build faster; the Makefile shares one target dir so it happens once.

## The DSL

| Call | Inside | Meaning |
| --- | --- | --- |
| `ui "name" do ... end` | top | One per file; `name` prefixes every crate |
| `record :Name, key: :field do field :x, :type end` | `ui` | A keyed record (key `:i64` or `:string`) |
| `state do ... end` | `ui` | `field :x, :type, default:`, `list :xs, of: :Record`, `derive :x, :type do expr end` |
| `theme do color :primary, 0xe5e5e5; size :radius, 4; font :sans, "Inter" end` | `ui` | Design tokens. Each is a state field (actions write it, `bind:` edits it) that styles name by symbol: `bg: :primary`, `rounded: :radius`, `p: :radius`, `font: :sans`; a token of the wrong kind (`bg: :radius`) is refused. In arithmetic read it as a field, `@radius * 2`. `theme stored: true do` stores every token |
| `require_relative "part"` | `ui` | Splices in another file's calls (`part.rbst`, relative to this file; `"tabs/*"` takes a folder in name order). A part is one block, `fragment dsl: :ui do ... end`, that holds what a `ui` body holds; errors name the part's file. The themes example is split this way (examples/themes/) |
| `component :Name do ... end` | `ui` | A custom element with its own entity: `prop :x, :type, default:` (set by the use site on every render; a bare name inside), `state :y, :type` (`@y` inside), `emits :type` (`emit v`), `on_mouse_down`/`on_mouse_move`/`on_mouse_up`/`on_drag do \|x, y(, pressed)\| ... end` (x and y relative to it), and one root element, which reads `width` and `height` (its laid-out size) and may use `:relative`/`:absolute` and `top:`/`left:`. It reads only its props and state. Used by its snake_case name: `knob bind: :level` (shows the field as `value` and writes what it emits) or `on_change: :action`. Also: `computed :name, :type do expr end`, `on :name do |x, y, pressed| ... end` run by element events (`on_mouse_down: :name`) or by another handler (`name x, y`), `ref: :name` with `left/top/width/height(:name)`, `popup close: :open do ... end`, `paint do |w, h| ... end` (with `rect x, y, w, h, color, alpha`, `circle cx, cy, r, color, alpha`, `line x1, y1, x2, y2, width, color, alpha`, `triangle x1, y1, x2, y2, x3, y3, color, alpha`, and `sin`/`cos`/`sqrt`; gpui redraws every shape on every frame of any animation, so draw few, and use a `rounded: :full` box for a plain disc), and tuple-list props (`prop :against, [:i64, :f64, :string]`, iterated with `against.each do |a, b, c| ... end`). The built-in `slider` and `color_picker` are components (lib/gpui_dsl/components/); an app's own component of the same name replaces it |
| `init do ... end` | `ui` | Runs once when the store is made |
| `action :name, param: :type do ... end` | `ui` | A state change: `@x = v`, `@list[k].f = v`, `@list << R.new(...)`, `@list.delete(k)`, `@list.clear`, another action by name (`list_presets`, `set 3`; never itself, directly or through others), `if`, locals, `(a..b).each`, `n.times`, `@list.each` |
| `view :Name do ... end` | `ui` | One root element. `props: { x: :type }` makes `x` a name in the body; `row: :list do \|item\|` makes a row view, whose root needs a height (`h: 32`) |
| `window :View, title:, width:, height:, maximized:` | `ui` | The window's root view (no props, not a row); `maximized: true` opens it filling the screen |
| `law :name do ... end`, `law :name, forall: :Record, cases: 64 do \|f, ...\| ... end` | `ui` | A property of the state: from `State::new()` it runs actions and sets locals, then ends in a bool. `forall:` generates the parameters from the record's fields. `gpui_dsl test FILE` checks them (proptest, in the headless state crate; `GPUI_DSL_SEED=<u64>` explores other inputs). `lib/laws/` is the copy shared with clap_dsl and axum_dsl |
| `bench :name, times: 50 do mark_read 3; hover 380, 200 end` | `ui` | An interaction to measure. `gpui_dsl bench FILE` builds a `bench` crate (release) and reports, per bench, the actions alone on a new state (time; slots and items changed) and the same steps in a headless gpui window of the app's size (time with the re-render; views rendered). `hover x, y` moves the mouse (window level only). The window is gpui's test platform: layout and paint, no GPU, so it measures the CPU side of a frame. The crate is not a default workspace member, so `cargo build` and the app never see it |
| `law :name, window: true do press :gain; move_to 2000, 160; release; @gain == 127 end` | `ui` | A window law: the app in a headless gpui window of its size, driven with the mouse (`press :id`, `click :id`, `move_to x, y`, `release`; ids are elements' `test_id: :gain`) and actions, ending in a bool over the state. `gpui_dsl test FILE` runs them (the bench crate's tests, on gpui's test platform). `on_drag do \|x, y\|` in a component captures the drag: once pressed, it gets every move until release, wherever the mouse goes, and other components do not |
| `typed :action` | `ui` | The characters of a key press that no `key` took run the action, which takes them as its one `:string`. A press with cmd or ctrl held, or one with no printable character (enter, tab, the arrows), runs nothing. It reads the key press itself, so composed input (dead keys, an input method) does not arrive |
| `key "secondary-shift-r", :action` | `ui` |
 A key binding for an action with no arguments (`secondary` is cmd on macOS, ctrl elsewhere); the window's view is focused at start and handles it |

Elements: `column`, `row`, `div` (with a block of children), `text value`, `button "Label", on_click: :action`
or `on_click: [:action, arg, ...]`, `if`/`unless` around children, `@list.each do |x| row_view x end` (add
`virtual: true` for a long list: only the rows in view are laid out, and it must be its container's only child,
with no `scroll:` on the container; `scroll_to: @key` jumps the list to the row with that key each time it changes; filter and sort it first with `.select { |x| ... }`, `.reject { ... }` and one
`.sort_by { |x| ... }`, whose reads become the owner's deps), and
other views by their snake_case name. Styles: flags as symbols (`:items_center`, `:flex_1`, `:w_full`, `:text_center` for each line of a text, ...),
spacing `p: px: py: m: gap: ...` on gpui's scale, `w: h: size:` in pixels or `:full`, colors `bg: color:
border_color:` (a hex literal or an i64 expression), `text_size:`, `rounded:`, `shadow:`, `scroll: :y`,
`hover: { bg: 0x45475a }` (any of these styles, applied while the mouse is over the element; a text style there,
`color:`, `text_size:`, `weight:` or `font:`, makes the element track the mouse and render again, since gpui lays text
out before it knows where the mouse is).
`text_input placeholder: "New thread", on_submit: :add_thread` is a one-line text field (styles go on a box around
it): click to focus, Enter runs the action, which takes one `:string`, with the text and clears the field.
Sizes (`w:`, `h:`, `size:`, `min_w:`...) take pixels (an integer or i64 expression), `:full`, or a fraction of the
parent (a float or f64 expression): `w: 0.7`, `w: @done.to_f / @total.to_f`, `w: :full, max_w: 560` for a block that
fills its column up to 560px.
Contrast: `contrast(fg, bg)` is the WCAG 2 ratio of two colors (1.0 to 21.0; text needs 4.5, large text and borders
3.0), and `color_picker bind: :foreground, against: [[:background, 4.5, "background"], [:card, 4.5, "card"]]` guides a choice: the picker's
square dims the colors that miss a pair, its popup reads out each ratio, and its swatch is outlined while one is
missed. Nothing is refused; the themes example's editor shows a ratio beside each color. `text_input value: expr,
on_submit: :action` shows a value in place and follows it whenever it is not being typed in (the editor's hex and
size fields). Floats have `round` and `round(digits)`, strings `to_i`. `invert(color)` flips a color's lightness and keeps
its hue and saturation (dark <-> light), exactly, so applying it twice gives the color back (the editor's Invert
checkbox).
`transition: 300` (or `{ ms: 300, ease: :linear | :ease_in | :ease_out | :ease_in_out }`) on a container, `text` or
`button` moves its size, spacing and color styles whose values are expressions to each new value instead of jumping
(`w: @progress * 4`, `bg: (@on ? @success : @muted)`); a change mid-way turns around from the value shown. The
themes example's Motion tab shows it with `appear:`, `pulse:` and `spinner`. `opacity: 40` (a percentage, 0 to 100)
fades an element and everything in it (`glow: 0x33ff66` or `glow: :primary` puts a soft halo of that color around
an element's box, a terminal cursor's glow), and moves with `transition:` too (`opacity: (@on ? 100 : 0)` cross-fades two
stacked pictures, as macrocosm_gpui's pedal tiles do). `text line, marks: [{ from: 2, count: 3, bg: :raised }]` draws
those characters (`from` counts from 0) on another background, or in another `color:`, while the text stays one piece:
a selection or a text cursor drawn this way does not move the rest of the line. Where two marks meet the later one is
drawn; a count of 0 or less marks nothing. `text line, on_click_char: [:click_at, n]` runs the action on a press on the
text, with the character pressed on (counted from 0; past the end, how many there are) after the arguments written, so
`action :click_at, row: :i64, char: :i64`: how an editor puts its text cursor where the mouse is. `column on_width: :fit do ... end` (or a `row` or `div`, in a
view) runs the action with how many characters fit across the box, each as wide as `0` in its font, at first and when
that number changes (after the arguments written, so `action :fit, chars: :i64`): how an editor learns where its lines
wrap. `text line, tokens: @paint[n].tokens, token_colors: { comment: :muted }`
draws the tokens a language server told for the line (below) in the color named for their kind (comment, string,
number, keyword, type, variable, property, symbol, function; a kind with no color is drawn as the rest), under the
marks. `svg "art/pointer.svg", size: 14, color: 0xffffff, rotate: deg`
draws an SVG's shapes in one color, turned `rotate:` degrees clockwise about its center (path relative to the app file);
gpui keeps the drawn picture, so it is the cheap way to draw something that moves (macrocosm_gpui's knob pointers), where
`paint` shapes are drawn again on every frame.
`text value, selectable: true` can be selected with the mouse and copied (Cmd/Ctrl-C; Cmd/Ctrl-A selects all), through
a read-only `text_area`. `min_w:`, `max_w:`, `min_h:`, `max_h:` take pixels; `min_w: 0` lets a flex item narrow below
its text (gpui measures unwrapped text as its narrowest size, so without it a column beside another never narrows and
its text runs off instead of wrapping).
A view can read the window's size, `window_width` and `window_height` (pixels), for a responsive layout:
`w: window_width - 400`, `if window_width >= 1000 ... end`. gpui re-renders every view when the window is resized,
so this is not a state read; props, actions and derives cannot read it. The themes example's Layout tab uses it.
Sizes and fonts can read state: `p: @space * 4`, `rounded: @radius`, `text_size: @size`, `w: @width`, `font: @family`
(a literal keeps the scale or keyword meaning; an i64 expression is pixels). In actions, `save(path)` writes every
scalar state field as a flat JSON object and `load(path)` sets the fields a file has; both are true on success.
Strings have Ruby's `hex`, `delete_prefix` and `rjust`; integers have `to_s(16)`. `examples/themes.rbst` uses all
of it: a theme editor over Oat's design tokens.

Fields: `stored: true` restores a field at start and writes it on change (in the app's data folder; `data_path(...)`
names a file there). Inputs bound to a field: `select bind: :f, options: :system_fonts | [...]` (searchable; `menu:`
styles the open list; `options: data_files("themes", ".json")` lists the saved files in that data folder, read when it
opens; `on_change: :action` runs an action with the picked value) and `color_picker bind: :f`. Floating: `overlay at: :bottom_right do ... end`, `dialog
on_close: :action do ... end`, `tooltip: "text"` (or `{ text:, bg:, color: }`). Motion: `spinner size:, color:`, and
`pulse: true` on any element. `upload "Label", on_pick: :action` opens the file dialog; the action takes the path.
In actions, `after(ms, :action)` runs a no-argument action later. Containers take `on_click:`, `toggle: :bool_field`
or `set: [:field, value]`. Form items: `text_area bind: :f, rows: 3` (multi-line), `slider bind: :f, min:, max:,
track:, thumb:`, and `icon :check | :x | :chevron_down | :dot` for drawing checkboxes and radios. A `dialog` has the
keys while it shows, and what is under it gets none: Escape runs its `on_close`, Tab and Shift-Tab move a mark (a
ring) through the elements in it that have a click, in the order written (the arrows too: Right and Down on, Left and
Up back), and Return or Space presses the marked one;
the first is marked when it shows. (Under `gpui_dsl dev` today; the compiled app takes focus and Escape only.)

Types: `:i64 :f64 :bool :string`, records, and keyed lists of records. There is no nil. Integer `/` and `%`
floor as in Ruby, and integer `+ - * / %`, negation and `abs` are checked: a result outside i64 (or a division by
0) stops the app with a message, in release builds too, where Ruby would make a bignum. Expressions: arithmetic,
comparisons, `&&`/`||`/`!`, interpolation, ternaries, `size`/`count`/`empty?`, `count`/`any?`/`all?` with a block,
`@list[key].field` (a missing key reads the field type's empty value: `""`, `0`, `false`), `@list.key?(key)`, and
a few string methods.

Connected parts: in a binary the r2r kernel composes, the composition file can connect the app to another part,
`connect :editor, to: :daemon, over: :mcp`. The part is then a module in the app's actions, named after it, with one
effect per operation the part exposes (an MCP server's tools): `Daemon.text(@path, then: :set_text, fail: :set_status)`
calls the tool `text` when the action returns and hands its answer (a string) to `set_text`, or the message of a
failure to `set_status`; without `fail:` the message goes to standard error. The window waits for each answer. The
module exists only in the composition: `gpui_dsl check` of the app alone refuses the call and says so, and
`gpui_dsl dev` does not know connected parts yet. raj_gpui (the raj editor's window on raj-daemon) is built
this way.

The clipboard: an app that says `clipboard` has `Clipboard.write(text)`, which puts text on the system's clipboard, and
`Clipboard.read(then: :pasted)`, which answers that action with the text there ("" when it holds none). Both are
effects, as a binding's are: an action queues them and a law can ask `sent?(Clipboard.write("abc"))`.

Language servers: the composition file beside the app names a server and connects the app to it
(`part :language, external: true, command: "r2r lsp"`, then `connect :editor, to: :language, over: :lsp` in `output`),
and the app says it uses it: `connected :language`. What the server says goes to the lists of the state named
`problems` (the app must have it), `hint` (hover), `paint` (tokens) and `choices` (completion), each one the app declares. `gpui_dsl check`,
`test` and `dev` read those two lines of the composition file themselves. The server is a module in the app's actions, named after it, with one effect:
`Language.opened(path, text)` tells the server the text a file has now (`path` is absolute), and starts the server
the first time. `Language.start` starts it without a file (from `init`, so it is ready when the first file opens) and
`Language.stop` ends it. The file told of last is the file in front, and the list `problems` holds what the server found in
that file only, numbered from 1: the client keeps every file's, so a file that comes in front again has its own back
at once. Nothing waits for the server, a thread reads it and the window takes what is new every 50 ms. The
list's record has the key `id` and any of the fields of a diagnostic: `path` (string, the file in front), `line`,
`col`, `end_line`, `end_col` (i64, from 1; a column counts UTF-16 units), `severity`
(error, warning, info or hint), `message`, `source`, `code` (strings). The client is r2r-core's crate
(r2r-core/lib/r2r_core/lsp/client, with serde_json), a member of the app's workspace (`lsp_client/`), and speaks only
what diagnostics and hover need. raj_gpui's frame uses it.

Hover: a list `hint` in the state gives the module a second effect.
`Language.hover(path, line, col)` asks the server what it knows of a place in a file it was told of (line and column
from 1), and the lines of its answer replace the records of the list `hint`, numbered from 1: none when the server
knows nothing of the place. The list's record is `id` and `text`. Only the answer to the last hover asked is kept.

Tokens: a list `paint` in the state makes each `Language.opened` ask for the file's tokens too
(`textDocument/semanticTokens/full`). They replace the records of the list `paint`: one for each line that has any,
`id` the line's number (from 1) and `tokens` what a `text` takes as `tokens:`. The list holds the tokens of the file
the server was told of last.

Completion: a list `choices` in the state gives the module the effect `Language.complete(path, line, col)`, which asks
the server what may stand at a place in a file it was told of (`textDocument/completion`). What it offers replaces
the records of the list `choices`, numbered from 1: none when it offers nothing there. The list's record is `id`,
`text` (the item's label) and `detail` (a line about it, "" without one). Only the answer to the last asking is kept;
putting a choice into the text is the app's own action.

## Tests

```sh
make test-fast     # Ruby: refusals, dependency analysis, goldens, which files an edit rewrites
make test-cargo    # cargo: the state crate's reactivity tests (headless), the gpui build, the incremental rebuild
make test-compose  # cargo: compose the themes example with a clap command via the r2r kernel
make golden        # rewrite test/golden after an intended change
make vet-lock      # re-resolve lib/gpui_dsl/vetted/Cargo.lock, then audit it
make audit         # RustSec advisories against the vetted lockfile (needs cargo-audit)
make check         # test-fast, test-cargo, test-compose, and audit
```

On Linux the gpui build needs gpui's system libraries (xkbcommon, wayland, fontconfig, vulkan loader).

## r2r Ecosystem

- **Kernel & Guides:** [`r2r-core`](https://github.com/rajangdavis/r2r-core) ([Architecture](https://github.com/rajangdavis/r2r-core/blob/main/docs/architecture.md) · [Composition](https://github.com/rajangdavis/r2r-core/blob/main/docs/compose.md) · [Body & Bindings](https://github.com/rajangdavis/r2r-core/blob/main/docs/body-and-bindings.md) · [LSP & Dialects](https://github.com/rajangdavis/r2r-core/blob/main/docs/lsp-and-dialects.md))
- **Property Testing:** [`r2r-laws`](https://github.com/rajangdavis/r2r-laws)
- **Sibling Dialects:** [`axum_dsl` (`:web`)](https://github.com/rajangdavis/axum_dsl) · [`rmcp_dsl` (`:mcp`)](https://github.com/rajangdavis/rmcp_dsl) · [`clap_dsl` (`:cli`)](https://github.com/rajangdavis/clap_dsl) · [`ratatui_dsl` (`:tui`)](https://github.com/rajangdavis/ratatui_dsl) · [`jiff_dsl` (`:temporal`)](https://github.com/rajangdavis/jiff_dsl)

## License

The compiler is AGPL-3.0-only (`LICENSE`). `RUNTIME-EXCEPTION` adds a permission: the apps it generates, including
the runtime code it copies into them, may be used under any license. `text_input.rs` is adapted from gpui 0.2.2's
input example (Apache-2.0) and keeps that notice.
