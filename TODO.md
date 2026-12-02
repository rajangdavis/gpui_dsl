# TODO

## Status (2026-11-09, first session)

Written in one session without a Ruby or cargo toolchain in Claude's container, so nothing had run before the
first hook runs. Check the lines below against the latest `dsl-check` / `dsl-golden` / `dsl-build` runs with
`project=gpui_dsl`.

- [x] `make test-fast`: dsl-check run 47, 24 tests green before goldens existed
- [x] `make golden`: dsl-golden run 48 wrote test/golden/inbox (14 files); Claude read the view crates through
- [x] `make test-cargo` 1: `cargo test -p inbox_state` passed (dsl-build run 53: the headless reactivity tests)
- [x] `make test-cargo` 2: the workspace builds against gpui 0.2.2, app binary included (dsl-build run 2,
      2026-11-09, after libxkbcommon landed in raj-dev). The emitter pins `libc = "=0.2.189"` (`APP_PINS`)
      because xattr 0.2.3 reads `libc::ENOATTR`, gone in libc 0.2.191
- [x] `make test-cargo` 3: editing one view recompiles exactly `inbox_view_thread_row` and `inbox`
      (dsl-build run 2: 3 runs, 6 assertions, 0 failures)
- [x] Run the example on a machine with a display (`ruby exe/gpui_dsl run examples/inbox.rbst`): owner ran it
      2026-11-09 on macOS; rows showed after `flex_shrink_0`, and the virtual list fixed the "Mark all read" lag
- [x] Cached views collapsed: gpui lays a cached view out from its root style with no children, and every view
      was cached. Now only views whose root sizes both axes are cached; row views must give a height.

gpui APIs the emitter relies on, taken from docs.rs for 0.2.2 and not yet compiled: `Context::subscribe`,
`Context::listener`, `App::notify(EntityId)`, `AnyView::cached(StyleRefinement)`, `AnyView::entity_id`,
`Styled::style`, `ElementId::Name`, `TitlebarOptions`, `Bounds::centered`. A compile error in a view crate
most likely sits in one of these.

## Reactivity
- [x] Virtualized lists: `@list.each virtual: true do ... end` emits `uniform_list`; rows are made as they
      scroll into view. Without it, gpui re-renders every ancestor of a notified view, so a parent of N cached
      rows walks N children ("Mark all read" lagged on 3,000 rows even in --release).
- [x] Rows that also read state (not just their item) no longer subscribe one by one: each row view exports
      `DEPS` and the list's owner, the only subscriber, notifies every row it has made when a change touches it.
      Still N notifies for such a change (fewer with `virtual: true`, which only makes rows in view).
- [x] Props that read the enclosing row's item (the closure looks the item up by the row's key).
- [x] Filtered and sorted `each`: `@threads.select { ... }.reject { ... }.sort_by { ... }.each`, with deps on
      the filter's inputs (the example's "Unread only" toggle). The owner recomputes the shown keys in O(n) on
      each of its renders; incremental filtering is not done.
- [x] Hover styles: `hover: { bg: 0x45475a }` takes any plain styles; gpui re-renders only the hovered view.
- [x] Keyboard actions: `key "secondary-shift-r", :mark_all_read` binds a no-argument action; the window's view
      is focused when the window opens and handles every bound action.
- [x] Text input with focus: `text_input placeholder: "...", on_submit: :action` (the action takes one :string).
      The field is gpui 0.2.2's input example adapted (lib/gpui_dsl/text_input.rs, shipped into the store crate
      only when used): click to focus, Enter submits and clears. The example's "add thread" box uses it.
- [x] A `text_input` bound to a state field (`bind: :draft`), for text other views read while it is typed.
- [x] A benchmark harness like the article's: `bench` blocks, `gpui_dsl bench FILE` (state level and a headless gpui
      window with a render count); the inbox has one_label, equal_write, every_row and hover.
- [x] Selectable text (`text ..., selectable: true`, a read-only text_area) and `min_w:`/`max_w:`/`min_h:`/`max_h:`.
- [x] Contrast guides in the theme editor: `contrast(a, b)`, `color_picker ..., contrast: { other: 4.5 }` (dimmed failing
      region, ratio readout), `text_input value:` (values shown in place). A compile-time contrast lint (warnings,
      never refusals) is not done.
- [x] Transitions (`transition:`) and the themes example's Motion tab.
- [ ] Rich text: highlighted ranges and spans (`StyledText::with_highlights`). Drag and drop.
- [x] Images (2026-11-10, for macrocosm_gpui): `image "path"` or any string expression, relative to the app file, drawn by
      gpui's `img` (SVG, PNG, ...); a literal path is checked at compile time; works in components.
- [x] `with: { ring: @on_body }` on a container (2026-11-10): props for every component inside it (in that view) that
      declares them; explicit props and nearer containers win. Compile-time; nothing at run time.
- [x] `partial :cc_knob do |cc, label, big: true| element end` (2026-11-10): one element with parameters, expanded at each
      use (`cc_knob 22, "Mix"`) by substituting the arguments into its source, so a parameter can stand where a literal is
      required (`on_change: [:turn, cc]`); errors name the partial's file and line. The owner asked for both after
      finding macrocosm_gpui's pages "a bit complicated".
- [x] Responsive views: `window_width` / `window_height` in view bodies (the themes example's Layout tab).

## Design system
- [x] A theme editor (examples/themes.rbst): Oat's tokens (https://oat.ink, MIT) as state fields, adjusted in
      place and saved/loaded as themes/<name>.json. Added for it: styles from state (`p: @space * 4`,
      `rounded: @radius`, `text_size:`, `w:`, `font:`; an expression is pixels), `String#hex`, `delete_prefix`,
      `rjust`, `Integer#to_s(radix)`, and `save(path)` / `load(path)` in actions.
- [x] `stored: true` fields (restored at start, written on change, in the app's data folder; `data_path(...)`),
      `color_picker bind:` (HSV square + hue strip), `select bind:, options: :system_fonts | [...]` with a search
      box, and `on_click:` on containers.
- [x] The preview covers all 25 of Oat's components on four tabs. Added for the last six: `select ..., menu: {...}`
      (a themed list), `dialog on_close: do ... end`, `overlay at: :corner do ... end` + `after(ms, :action)`
      (Toast), `tooltip:`, `spinner` and `pulse: true` (animation), `upload "...", on_pick:` (the file dialog).
- [x] Restyled to Oat's CSS (v1.1.0): its paddings, radii, type scale, weights, borders, tints and the ring spinner;
      `border_l:`/`border_b:`..., `weight:`, `bg_alpha:`/`border_alpha:`, `appear: true`; tokens muted, accent, input,
      ring, danger-foreground. Not matched: the selected tab's shadow (flags cannot depend on state), the tooltip's
      arrow, focus rings, hover transitions (they switch at once), the dialog's scale-in (it fades and rises).
- [x] Form elements: checkboxes and radios (from `icon :check | :dot` and container `toggle:` / `set:`), `text_area bind:`
      (a wrapping multi-line field, lib/gpui_dsl/text_area.rs), `slider bind:, min:, max:` (Oat's range input,
      lib/gpui_dsl/slider.rs); a dialog takes focus when shown and closes on Escape.
- [x] Tokens as a first-class `theme` block (`color`/`size`/`font`, `theme stored: true`): each token is a field, and styles
      name it by symbol (`bg: :primary`, `rounded: :radius`); the wrong kind is refused. The themes example uses it.
- [x] A list of saved themes to pick from: `select bind: :name, options: data_files("themes", ".json"), on_change:
      :load_theme` (the folder is read each time the list opens).
- [x] A select over a list per item, with no field of its own (2026-11-11, macrocosm's preset per pedal):
      `select value: expr, options: Pedals.all_names(@user_presets, 1), on_change: [:macro_preset, 1]`: shows `value`;
      a pick runs the action with the literals, then the picked value. Compiled and dev host.
- [x] Drawing from the clock and from numbers (2026-11-11, macrocosm's falling leaves): `frame_ms` in a view body
      (the wall clock in ms; a view reading it asks for the next frame, so it animates while shown) and
      `count.times do |i| ... end` (the block's elements once per index; no per-element state). Compiled and dev host.
- [ ] Google Fonts in the font dropdown (later).

## Files and components
- [x] An app across files: `require_relative "part"` in `app` (examples/themes.rbst + examples/themes/).
- [x] A `component` DSL for custom elements (props, own state, `emits`, mouse handlers, `width`/`height`,
      `:absolute` + `top:`/`left:`); the slider is now lib/gpui_dsl/components/slider.rbst (slider.rs deleted).
- [x] The color picker as a component (lib/gpui_dsl/components/color_picker.rbst; color_picker.rs deleted). Added
      for it: `popup close:`, `gradient:`, `hsv`/`hue`/`saturation`/`brightness`, tuple-list props (`against:`),
      `each` over them, `computed`, named handlers (`on :name`, element `on_mouse_*:`), `ref:` + `width(:ref)`, and
      `paint do |w, h| rect ... end`.
- [ ] Later: the text fields (text_input.rs, text_area.rs) in that DSL too. They stay Rust primitives for now
      (grapheme navigation, IME ranges, text hit-testing); the owner would like them in DSL form eventually.

- [x] examples/pedal.rbst: an app-defined `Knob` component (after the macrocosm_js pedal knob) firing an action on
      change, with the knobs shown as sysex bytes. Deliberately plain; the real model (state as the sysex message,
      a knob as one or more of its bytes) comes later. The knob turns like the original's range input (position along
      its slider), captures the drag (`on_drag`), and three window laws pin that down.

## MIDI and bindings (next track, planned 2026-11-10)

For macrocosm_v2 (/work/macrocosm_v2: pedals over MIDI, state as each pedal's sysex message). Done in this order,
each with its check:

1. **Done (2026-11-10): bindings** (lib/gpui_dsl/bindings.rb; examples/bindings/hex.rb, used by the pedal's sysex
   derive and its knob actions; test/test_bindings.rb; the pedal's state crate runs Hex's examples in Rust). Scalar
   types only, no opaque types yet, and a binding's crate is not in the vetted lock until `make vet-lock` covers
   binding crates (with midir, step 3). The plan was: **bindings, as axum_dsl and rmcp_dsl have them** (their docs/bindings.md): a project file `bindings/NAME.rb`
   next to the app, loaded with `use_bindings :name`; a module with `extend GpuiDsl::BindingDsl`, `sig` types,
   `crate "midir", "0.10"`, `rust "..."` per function (the Ruby body is the reference), `example ... expect:`,
   and opaque types (`class Port < GpuiDsl::Opaque; type_rust "..."; end`). The compiler parses bindings, never
   runs them. Check: a pure binding (like axum_dsl's heck example) called from a derive and an action, end to end.
2. **Done (2026-11-10): effects** (`rust "...", effect: true` with a `.void` sig; the state crate's `Effect` enum and
   `__effects` queue, drained by the store after each action; `sent?(Midi.send_cc(1, 14, 72))` in laws;
   examples/bindings/midi.rb prints for now; the pedal sends CC 14/15/16 and 4, with a law over gain). Window laws run
   through the store, so they run effects for real: step 3 needs a fake port there. The plan was: **effects from
   actions**: a binding function marked as an effect (`effect: true`) does not run in the state
   crate (which stays pure and headless). The action records the call in a queue, as `after` timers are, and
   the store crate runs it when the action returns. Laws see the queue: `sent?(:cc, 1, 14, 72)` or a list of the
   calls, so "turning gain sends CC 14 with its value" is a law. Check: a law over the pedal's sends.
3. **Done 2026-11-10: a MIDI binding** (dsl-check run 8, dsl-build run 10; the owner checked the pedal example's sends
   against a MIDI listener the same day). Owner's choices that day: ports by name (not an opaque
   `Port`: the state must stay Clone + PartialEq for `sent?`), send_cc + a connected status, send_sysex taking the hex
   string (bytes come with step 4), the lock re-vetted; incoming CCs (`on_midi_cc`) left for later. Built:
   `rust_file "midi.rs", as: :midi_rt` in bindings (copied into the crate that wraps the binding); an effect may answer,
   `Midi.connect(@port, then: :set_connected)` (the store calls the action with the result; `XThen` enums in the state
   crate); effects in `init`, run by `Store::start` (every `cx.new(Store::new)` site is now `cx.new(Store::start)`);
   a bench/window-law build drops effects instead of running them (the fake port); examples/bindings/midi.rs (midir,
   thread-local connections by name, exact name first, then contains); the pedal's stored `port` field, status line and
   "Send sysex" button, with three laws. Owner asked the same day for a dropdown of the outputs instead of typing the
   name: `select bind: :port, options: Midi.outputs, on_change: :connect_to`, where `Midi.outputs` is an outside-world
   binding function returning `T::Array[String]` (wrapped in the store crate, never queued, read each time the list
   opens, like `data_files`); `make vet-lock` now resolves from the pedal. Checked: dsl-check, the goldens re-pinned (main.rs
   calls `Store::start`), vet-lock (midir 0.10.4), dsl-build with ALSA in raj-dev, the owner with a MIDI listener.
   The plan was: midir for macOS (CoreMIDI),
   Windows (WinMM) and Linux (ALSA; raj-dev needs libasound2-dev), with `Midi.open_output(name)` (an opaque
   `Port`, opened at start; a status field says connected or not), `Midi.send_cc(port, channel, cc, value)`,
   `Midi.send_sysex(port, bytes)`, and incoming CCs to an action (`on_midi_cc`) for pedals that report back.
   The vetted lock is re-made with midir. Check: the pedal sends through a fake port in laws, builds with the
   real one, and the owner tries it with a pedal.
4. **A `bytes` field type** (a list of 0-255 values, shown as hex): the sysex as the state itself, a knob reading
   and writing its byte(s) (macrocosm_v2 keeps heel at `cc - 7` and toe at `cc + 10`), the knobs and the expression
   sweep computed from it. Check: the pedal example rebuilt on one `bytes` field with the same laws passing.

**Spike, started 2026-11-10: /work/macrocosm_gpui.** Owner: "we can do a spike on a macrocosm_gpui with the layout of
components from macrocosm_v2", the pedals styled per enclosure as macrocosm_js does, and "the ideal state is that the
ruby dsl code is stupid and we can do complex applications with GPUI". Hedra first: macrocosm_js's three rows, the
sysex kept as a hex string (Meris binding: byte/put/knob/turn), the factory presets (Hedra binding), two color levels
(app chrome tokens; the pedal panel derived from its enclosure color by a Palette binding in OKLab, with contrast
laws). Added to gpui_dsl for it: `on_change: [:action, literal, ...]` on components, and Ruby-only helper defs in
bindings (no sig, no rust). The same day the owner asked for "all of them at once": the five Meris pedals (Enzo, Hedra,
Polymoon, Mercury7, Ottobit Jr) as pages in pedals/, every pedal's message end to end in one hex field (Meris takes a
slot), a Pedals binding (slots, enclosure colors, v2's 80 factory presets), knob wells by `Palette.shade_to(seed, 3.5)`
(a fixed 45% shade failed the contrast law on Ottobit Jr's black). Green: dsl-build project=macrocosm_gpui run 17
(48 tests). Owed: the owner's run; Strymon Mobius (another protocol); a way for a panel to hand its colors to
the components inside it (every control repeats `well: @well, accent: @accent`).

Not in this track: iOS and Android MIDI (midir does not cover them: the `coremidi` crate on iOS, Android's AMidi
through the NDK), which would come with a mobile target; Web MIDI, which would come with a web target.

## Laws
- [x] `law` blocks over the state, emitted with the `r2r-laws` gem (`../r2r-laws`, shared with clap_dsl and axum_dsl) into the state crate's tests; the example has three. Not yet: laws over
      generated action sequences (a model-based `forall: :actions`), and per-field constraints (`min:`, `max:`).

## Compiler
- [x] Checked arithmetic: integer `+ - * / %`, negation and `abs` go through `rb_*` helpers that stop the app with a
      message on overflow (and on division by 0), in release builds too.
- [x] `@list[k].f` as an expression (a missing key reads the empty value, as a missing-key write writes nothing) and
      `@list.key?(k)`.
- [ ] `--format json` diagnostics, a language server and an RBI, as the other dialects have.
- [x] Remove the crates of deleted views from the output dir (only folders whose Cargo.toml gpui_dsl generated).
- [x] A vetted `Cargo.lock` (`make vet-lock` → `lib/gpui_dsl/vetted/Cargo.lock`) seeds every new workspace.
      Needed, not optional: an unpinned resolve took libc 0.2.191, which dropped the `ENOATTR` gpui's xattr 0.2
      uses, so libc is pinned to 0.2.189 (it still has it; the tree needs at least 0.2.18x).
- [x] `--locked` builds: `build`/`run`/`test` and test_e2e pin the workspace to the vetted lock (lib/gpui_dsl/lockfile.rb,
      adapted from clap_dsl's: `cargo metadata` trims it and adds the app's crates; a registry package outside the set
      is refused). The vetted lock must be re-made (`make vet-lock`) so it holds proptest for laws.
- [x] `make audit` (cargo audit on the vetted set); `make vet-lock` and `make check` run it.
- [ ] Profile settings for faster dev builds (e.g. `debug = "line-tables-only"`), measured rather than guessed.

## Defects
- [x] (fixed 2026-11-10, awaiting a build: the component declares and starts its `tr_N` tweens, and its root's animation wraps the finished chain; test_components) `transition:` inside a `component` is accepted but emits code that does not compile (macrocosm_gpui Pill/Toggle,
      dsl-build-projected run 20, 2026-11-10): `self.tr_0` is used but the component struct declares no `tr_N` field,
      and `.relative()` is applied to the `AnimationElement` instead of the div. Support it (declare the tweens on the
      component, as views do) or refuse it with a message; owner wants fades on pad and switch color changes.

## Dev host (track, proposed 2026-11-10)
Owner 2026-11-10: "let's focus on the dev-host for gpui so that we can have a tight dev loop", after the axum dev host
(cfhost: a save served in 26 ms against 2.67 s for `axum_dsl dev`, 2,093/2,093 requests identical to the compiled
binary). The same shape for gpui: the native part is built once, and the app's source arrives as data on each save.
Longer term the owner wants both raj built on the kernel and raj as the kernel's editor; this host is the first piece.

Proposed first cut (Claude's proposal, not yet agreed): **views are interpreted, everything else stays compiled.**
Almost all look-and-feel work edits views, partials and pages; state, actions, derives, components and bindings
change less often and keep today's rebuild.
- [ ] **Emitter, dev reflection** (core, serial): with `--dev`, the store crate also gets `get(name) -> Val` for
      every slot (and `@list[key].field`), `act(name, &[Val])` dispatching every action by name, `call(module.fn,
      &[Val])` for every binding function, and a `components` table that makes each component from props by name.
      The compiled views are unchanged; the app takes `GPUI_DSL_DEV=1` to mount the dev view instead of the window's.
- [ ] **Host crate `gpui_dsl_dev`** (Rust, no unsafe): reads `F0 <JSON> F7` frames on stdin (`view NAME TREE`,
      `delete NAME`); a `Val` (i64 f64 bool string list); an expression evaluator over the lowered tree (arithmetic,
      comparisons, interpolation, ternaries, `contrast`, `invert`, the string methods, binding calls); an element
      builder for what macrocosm uses first: `column row div text image button select slider`, components, `if`,
      `.each`, the style keys. A frame that fails keeps the last good tree on screen and shows the error in a strip.
      Interactive nodes also carry `"role"` (an ARIA name from `GpuiDsl::ROLES`: button, textbox, combobox, checkbox,
      slider, dialog, list, listitem, link, tab, tabpanel, menu, menuitem, group; an unknown one refuses the frame)
      and `"label"` (an expr, checked like any other). `{"k":"actions","actions":[{"name","label","keystroke"(null or
      string),"args":[...]}]}` lists the app's actions; the host stores it, nothing draws it yet.
      Re-renders the whole interpreted tree on any `Changes` (no per-field deps in dev). Step/depth budgets as cfhost.
- [ ] **Lowerer** (Ruby, like cflower): declarations from `GpuiDsl::Reader` (the compiler's check gates every patch),
      view bodies from Prism into the host's tree; partials expanded the way `ViewCompiler#expand_partial` does.
      Anything else is refused with "not supported in dev yet (line N)".
- [ ] **`gpui_dsl dev FILE`**: builds the host once (the app with `--dev`), starts it as a child, watches the app's
      files, sends only the views whose tree changed, respawns the host if it dies and resends the last good set.
      An edit outside views (state, actions, components, bindings) rebuilds and restarts, as today.
- [x] **Interpreted components** (owner 2026-11-10: component edits should patch like views; awaiting a build): the app's own
      `component`s are interpreted too (library ones, slider and color_picker, stay compiled), so editing a component
      (props and defaults, `state`, `computed`, `emits`/`emit`, `ref:` with `left/top/width/height(:ref)`, `on_mouse_*`,
      `on_drag`, `on :name`, `if`, `paint` with rect/circle/line, `image`, `text`, `hover:`, `transition:`) is a patch.
      Only bindings, records, state slots, actions, init, window, keys and theme still rebuild. Lowerer:
      lib/gpui_dsl/dev_lower_components.rb; host: lib/gpui_dsl/dev_comp.rs (a child module of dev_host.rs). Not
      supported in dev (the lowerer refuses with the line, as for a view): a component inside a component, `on_click:`
      `toggle:` `set:` in a component (it reaches its owner only through `emit`), `popup`, `tooltip:`, `bg_alpha:`, a
      `prop`/`state` that is a list of tuples, a root that is not a `column`/`row`/`div`.
- [ ] **Parity**: each view of examples/ and macrocosm_gpui rendered compiled and interpreted in gpui's headless test
      window (the window-law platform; runs in raj-dev), with every element's laid-out bounds and colors compared;
      a one-token mutation must be caught. Pixels only on the Mac (`render_to_image` is Metal-only in gpui).
- [ ] **Edit loop measured**: save-to-frame time, host vs `gpui_dsl run`, on the Mac. `gpui_dsl dev` prints each patch as
      `dev: patch views=N parse= check= lower= diff= write= total= rechecked=a/b relowered=c/b parsed=N` (total: change seen to
      frame written). Cached: parsed files by mtime+size, the analyzer's view pass and the lowering per view (only the views
      whose files changed; a change to laws, benches, a view header or any name set is a full check). Poll is 5 ms.
- [ ] **Profiling** (owner 2026-11-10): builds print `dev: build <ms> slowest: crate 3.1s, ... (path to cargo-timing.html)`
      from `cargo build --timings` (the `UNIT_DATA` line of TARGET/cargo-timings/cargo-timing.html); `gpui_dsl dev` always
      sets it, `gpui_dsl build/run` with `GPUI_DSL_TIMINGS=1`. The host prints `dev: frame <view> applied <ms>` per patch and
      every 5 s while rendering `dev: render p50= p95= n=` (element-tree build time, not gpui layout/paint) to stderr.
- [x] Components are lazy (owner, 2026-11-10: "if we can make this lazy, that might be ideal"): `--dev` compiles only
      the components some view uses; a saved view that uses one the running build lacks makes `gpui_dsl dev` rebuild
      once instead of patching.
- [ ] **Later** (owner's idea, 2026-11-10: "maybe we can leverage the axum_dsl for the dev host"): (a) the dev host's
      control channel as an axum_dsl app inside the running app (frames, shot, click/drag, timings over HTTP at
      host.docker.internal), replacing mac-loop's polling and docker cp; (b) one shared interpreter crate (evaluator,
      frame reader, budgets) for cfhost and this host, the first step toward the kernel.
- [ ] **Later** (raj overhaul, WAVE-PLAN Track PV)
: read the source from raj's buffers with proposals included
      (`--from-raj`), so an agent iterates on what it proposes without a save.
- [ ] **Later**: interpret actions and derives too (cfhost does routes), so only bindings rebuild (components are
      interpreted now, see above).

Frame format (the contract between the lowerer and the host; both sides test against it):
- Transport: the app's stdin, one message a frame, `F0 <JSON> F7`. The JSON is ASCII-only (`ascii_only: true`), so
  neither F0 nor F7 can occur inside it.
- Messages: `{"k":"view","name":"EnzoPage","props":["count"],"body":NODE}` puts or replaces a view;
  `{"k":"delete","name":"EnzoPage"}`; `{"k":"root","name":"Macrocosm"}` names the window's view;
  `{"k":"token","name":"primary","value":15066597}` sets a theme token that is not stored (a font's value is a string)
  through `Store::dev_set`, so a saved token value is a patch. The host answers
  nothing on stdin; it prints `dev: <view>: <error>` on stderr and keeps the last good tree of that view.
- NODE, one of:
  `{"el":"column"|"row"|"div","flags":["items_center"],"style":{"gap":EXPR,"bg":EXPR},"on":{"click":ACTION},"children":[NODE]}`
  Any container, `text` or component node may carry `"transition":{"ms":300,"ease":"linear"|"ease_in"|"ease_out"|"ease_in_out"}`
  (the lowerer writes `ease_out` when the source gives none): the host moves that node's color styles (`bg`, `color`,
  `border_color`, per channel) and pixel sizes between renders, keyed by the node's place in the tree.
  `{"el":"text","value":EXPR,"style":{...}}`, `{"el":"image","src":EXPR,"flags":[...],"style":{...}}`,
  `{"el":"if","cond":EXPR,"then":[NODE],"else":[NODE]}`, `{"el":"each","list":"threads","var":"t","body":[NODE]}`,
  `{"el":"view","name":"EnzoPage","props":{"count":EXPR}}` (another view, compiled or interpreted),
  `{"el":"component","name":"Knob","props":{"value":EXPR},"on_change":ACTION}` (the emitted value is appended to
  ACTION's args), `{"el":"select","bind":"port","options":EXPR,"on_change":ACTION,"style":{...}}`.
  Partials and `with:` are resolved by the lowerer: the host never sees either.
- ACTION: `{"action":"choose_pedal","args":[EXPR]}`.
- Components (an app `component`, lowered after the compiler checked it; a use site stays `{"el":"component",...}` and the host
  resolves it to an interpreted one if it has one, else the compiled one via `dev_component`; a use site names only the props
  it gives, the component's defaults fill the rest): `{"k":"component","name":"Knob","props":[{"name":"value"},{"name":"min","default":EXPR}],
  "states":[{"name":"held","default":EXPR}],"computed":[{"name":"disc","body":EXPR}],"refs":["track"],"handlers":{"mouse_down":HANDLER,
  "mouse_move":HANDLER,"mouse_up":HANDLER,"drag":HANDLER},"named":{"pick":HANDLER},"emits":"i64"|null,"body":NODE}` (computed is a
  list: each reads those before it) and `{"k":"delete_component","name":"Knob"}`. HANDLER: `{"params":["x","y"],"body":[STMT]}` (mouse
  handlers get x, y relative to the component, `mouse_move` also `pressed`). In its EXPRs a component reads its props by name,
  its state as `{"local":"@held"}`, `{"local":"width"}`/`{"local":"height"}` (its laid-out size), and
  `{"local":"left(:track)"}`, `top(:`, `width(:`, `height(:` of each ref (relative to the component, from the previous frame), plus
  the methods `sin`/`cos`/`sqrt` (recv null). STMT: `{"set":"held","value":EXPR}` (a state), `{"let":"v","value":EXPR}` (a local),
  `{"if":EXPR,"then":[STMT],"else":[STMT]}`, `{"emit":EXPR}` (the value is appended to the use site's `on_change` args and run through
  `dev_act`), `{"run":"pick","args":[EXPR]}` (a named handler), and only in `paint` `{"draw":"rect"|"circle"|"line","args":[EXPR]}`.
  Body NODEs add: the root carries `"root":true`; any container may carry `"ref":"track"` and `"events":{"mouse_down":"grab"}` (named
  handlers); `{"el":"paint","params":["w","h"],"flags":[...],"style":{...},"body":[STMT]}` draws with gpui `canvas`, each frame, over the
  props, state and computed values of the last render. A handler's state changes are kept only if it finishes; the root, once
  pressed with an `on_drag`, gets every move until the release.
- EXPR: `{"i":1}` `{"f":1.0}` `{"s":"x"}` `{"b":true}` (literals keep Ruby's integer/float distinction);
  `{"state":"slot"}`; `{"local":"t"}`; `{"item":"threads","key":EXPR,"field":"title"}`; `{"window":"width"}`;
  `{"call":"Meris.knob","args":[EXPR]}` (a binding); `{"op":"+","args":[EXPR,EXPR]}` for arithmetic, comparison,
  `&&` `||` `!` and unary minus, with the compiled app's semantics (checked i64, floor division);
  `{"cond":EXPR,"then":EXPR,"else":EXPR}`; `{"interp":[EXPR]}`; `{"method":"upcase","recv":EXPR,"args":[EXPR]}`
  for the string/number methods and `contrast`/`invert` (recv null).

Feeds macrocosm_gpui's `scripts/mac-loop.sh`, which rebuilds on save until this lands, then shoots what the host
shows; Claude drives clicks and shots through it.

## Kernel
The owner plans one shared kernel for the dialects later. gpui_dsl has its own small expression compiler
(`lib/gpui_dsl/expr.rb`), not a copy of the shared body core, because a view's expressions also have to report
what they read. When the kernel is extracted, the read tracking (`Deps`) is the piece this dialect adds.

## Mobile (a gpui fork: an idea for later, not started)
The owner's stance moved from "I don't want to fork gpui" (2026-11-09) to "considering a fork, but not yet", and then,
after the Exact spike, "I kind of want to stick with GPUI and maybe add a fork for the mobile stuff" (2026-11-10).
Nothing is started; it waits for the owner to say so.

Why a fork: gpui 0.2.2's platform traits (`Platform`, `PlatformWindow`, ...) are `pub(crate)`, so iOS and Android
cannot be added from outside the crate. A fork would add the platforms inside it.

To find out before deciding (none of it checked yet):
- What upstream gpui already has or plans for iOS/Android, so a fork tracks it rather than competes with it.
- What a new platform needs: the window and renderer (macOS already draws with Metal), touch input and gestures,
  the text system (CoreText is shared with macOS), the app lifecycle, the soft keyboard and text input, safe areas.
- How far the fork would drift from upstream with each gpui release, and who rebases it.
- MIDI on mobile: midir does not cover iOS or Android (the `coremidi` crate on iOS, AMidi through the NDK).

What the Exact spike showed (2026-11-10; /work/exact, /work/pedal-exact, /work/macrocosm-exact): Expo's Exact runs one
declarative UI on native web, macOS, iOS and Linux hosts, and the macrocosm port's first slice worked on the web
(MIDI to a real pedal, presets, Hedra's page, 6 tests). Points worth keeping for a gpui mobile target:
- A pedal as a table of controls over its 39 sysex bytes ported cleanly, with its rules as tests.
- Exact refuses SysEx; it had to go through the app's own module (Web MIDI with `sysex: true`, CoreMIDI). A gpui
  MIDI binding should send SysEx itself.
- A grouped list of native controls was the look that worked on every host; hand-drawn knobs were the weak part.
- The Mac build was the friction: Exact's Swift host timed out the type checker four times on the owner's Intel Mac
  (three patched in /work/exact; the fourth, ExactKit/Mac/ToolbarMac.swift:671, was not).
