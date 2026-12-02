# frozen_string_literal: true

# gpui_dsl in the kernel's table of dialects: `r2r build FILE.rbst` builds a gpui app. Its files start with `ui`; a
# composition places one as a part of its domain, `:ui`, naming the crate: `part :editor, "themes.rbst", dsl: :ui,
# crate: :gpui`. As a part the app keeps the main thread (gpui's event loop needs it); the binary's servers run beside
# it. The sibling r2r-core checkout wins over an installed gem, as in axum_dsl.

unless defined?(R2rCore)
  r2r_core_sibling = File.expand_path("../../../r2r-core/lib", __dir__)
  $LOAD_PATH.unshift(r2r_core_sibling) if File.directory?(r2r_core_sibling)
end
require "r2r_core"
require "gpui_dsl"

R2rCore::Dialects.register(
  root: :ui, name: "gpui", domain: :ui,
  entry: R2rCore::Dialects::Entry.new(fn: "run", async: false, attribute: nil, serves: false, from: "run_from", main_thread: true),
  # A composition may connect an app to another part (`connect :editor, to: :daemon, over: :mcp`): the part's
  # operations are then a module of effects in the app's actions, `Daemon.text(@path, then: :set_text)`. The app
  # declares no operations of its own, so nothing of it can clash with theirs.
  # `lsp: true`: it can also be connected to a language server (`connect :editor, to: :language, over: :lsp`), which the
  # app's `connected :language do ... end` block puts to use.
  schema: { "ui" => { takes: :operation, ir: { list: "operations", line: "line" }, types: GpuiDsl::Bindings::CONNECTED_TYPES.keys.map(&:to_sym), lsp: true } },
  read: ->(_file) { { "operations" => [] } },
  part: lambda do |file, connect: nil|
    piece = GpuiDsl::Emitter.new(GpuiDsl.compile(file, connect: connect), file, composed: true).part
    R2rCore::Dialects::Part.new(files: {}, dev_deps: {}, **piece)
  rescue GpuiDsl::CompileError => e
    raise R2rCore::Dialects::Error, e.message
  end,
  # As `gpui_dsl build FILE`: write the workspace (default build/NAME), pin the vetted lock, cargo build --locked.
  build: lambda do |file, out:, emit_only:, release:|
    program = GpuiDsl.compile(file)
    out ||= File.join("build", program.app.name)
    emitter = GpuiDsl::Emitter.new(program, file)
    emitter.write(out)
    emitter.pin(out)
    emit_only || system("cargo", "build", "-q", "--locked", *("--release" if release), "--manifest-path", File.join(out, "Cargo.toml"))
  rescue GpuiDsl::CompileError => e
    warn e.message
    false
  end
)

# The editor server `r2r lsp` forwards a file to: `ui "name"` files, and the `fragment dsl: :ui` files they splice in
# (a fragment is routed by the DSL it names).
R2rCore::Dialects.register_lsp(roots: %i[ui],
                               command: [RbConfig.ruby, File.expand_path("../../exe/gpui_dsl", __dir__), "lsp"])
