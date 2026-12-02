# frozen_string_literal: true

module GpuiDsl
  # A binding is a trusted Ruby file in a bindings/ folder next to the app file that uses it (`use_bindings :hex`
  # loads bindings/hex.rb). It describes functions the app's bodies call as `Module.method(args)`: a `sig` (their
  # types), a `rust "..."` expression that does the work, and a Ruby body, the reference the binding's
  # `example`s are checked against. axum_dsl, rmcp_dsl and clap_dsl have the same files (their docs/bindings.md);
  # this dialect takes its four scalar types and no nil.
  #
  # The compiler only PARSES these files with Prism; it never runs them.
  module Bindings
    TYPES = { "String" => :string, "Float" => :f64, "I64" => :i64, "T::Boolean" => :bool }.freeze
    NAME = /\A[a-z][a-z0-9_]*\z/

    # `effect`: `rust "...", effect: true`. It does not run where it is called: an action (or `init`) queues it
    # (State#__effects) and the store runs it when the action returns, so the state crate stays pure and a law can
    # ask what was sent (`sent?(Midi.send_cc(1, 14, 72))`). A `.void` effect returns nothing (`returns` is nil); one
    # with `.returns(T)` answers an action: the call names it, `Midi.connect(@port, then: :set_connected)`, and the
    # store calls that action with the result.
    # `fallible`: an operation of a connected part (see Bindings.connected), which answers a string or fails with a
    # message: its call may also name the action that gets the message, `Daemon.open(path, then: :opened, fail: :failed)`.
    # `cx`: an effect that needs the app (the clipboard, or a binding's `rust "...", effect: true, cx: true`): its
    # Rust reads `cx`, a `&mut gpui::App`.
    # `background`: an effect that answers and takes long (`rust "...", effect: true, background: true`): it runs off
    # the window's thread, and its answer's action runs when the answer is back.
    Fn = Struct.new(:name, :params, :returns, :rust, :node, :effect, :fallible, :cx, :background, keyword_init: true)


    # `rust_files`: [[path, module]] from `rust_file "midi.rs", as: :midi_rt`, Rust copied next to the wrappers (into the
    # crate that wraps the binding's functions) as `pub mod midi_rt;`, so a `rust "..."` line can call into it.
    # `connected`: true for a part of the composed binary (no file: `path` is nil), false or nil for a bindings/ file.
    BindingFile = Struct.new(:name, :module_name, :path, :crates, :fns, :examples, :rust_files, :connected, keyword_init: true) do

      # hex_byte for Hex.byte: the Rust function the call becomes, in the state crate (an effect's, in the store crate).
      def wrapper(fn) = "#{GpuiDsl.snake(module_name)}_#{fn.name}"
      # MidiSendCc for Midi.send_cc: an effect's variant of the state crate's `Effect` enum.
      def variant(fn) = wrapper(fn).split("_").map(&:capitalize).join
    end

    # Where an app file's bindings live: a bindings/ folder in the same directory. Nothing is searched beyond that,
    # and the compiler ships no bindings of its own.
    def self.dir_for(app_path) = File.join(File.dirname(File.expand_path(app_path)), "bindings")

    # The kernel's field types (R2rCore::Exposed::FIELD_TYPES) this dialect takes, each as its own kind: all but
    # i32, which it has no kind for. The dialect's `types:` (r2r_dialect/gpui.rb) are these keys.
    CONNECTED_TYPES = { "string" => :string, "i64" => :i64, "f64" => :f64, "bool" => :bool,
                        "string_list" => :strings, "i64_list" => :i64s, "f64_list" => :f64s }.freeze

    # A part this app is connected to in a composed binary (the composition file's `connect APP, to: PART, over: ...`,
    # R2rCore::Compose): a module named after the part, `Daemon` for `daemon`, with one effect per operation. Each takes
    # the operation's fields in order and answers a string: `Daemon.text(@path, then: :set_text, fail: :set_status)`.
    # `link` is what the kernel hands a consumer's dialect: { provider:, client:, operations: [{ name:, operation:,
    # input: [{ name:, type:, optional: }], source: }] }. The kernel has already refused field types outside
    # CONNECTED_TYPES. An optional field is one the app always gives. A list field is a list written out in the call,
    # `Daemon.claim(key, [@path])` (Expr#typed): the app has no list of strings or integers to hold one in.
    def self.connected(link)
      part = link[:provider].to_s
      file = BindingFile.new(name: part, module_name: part.split("_").map(&:capitalize).join, path: nil, crates: [], fns: {},
                             examples: [], rust_files: [], connected: true)
      link[:operations].each do |op|
        params = op[:input].map { |f| [f[:name].to_s, Ty.new(kind: CONNECTED_TYPES.fetch(f[:type].to_s), name: nil)] }
        # `rust` is the call of the part's client, a module of the binary's crate: Emitter#main_rs writes it there.
        given = op[:input].map { |f| f[:optional] ? "Some(#{f[:name]})" : f[:name].to_s }
        file.fns[op[:name].to_s] = Fn.new(name: op[:name].to_s, params: params, returns: Ty.scalar(:string),
                                          rust: "crate::#{link[:client]}::#{op[:operation] || op[:name]}(#{given.join(', ')})",
                                          node: nil, effect: true, fallible: true)
      end
      file
    end

    # A language server of the app (`connected :language`, an IR LanguageServer): a module
    # named after it, `Language`, with one effect. `Language.opened(path, text)` tells the server the text a file has
    # now (the first time for a path it opens the file there, after that it changes it); `path` is absolute. The
    # server is started by the first call, and the file told of last is the one in front: the list `problems`
    # holds what the server found in it. `index` is the server's place among the app's, which the client
    # (R2rCore::Lsp::Client) knows it by. An app with a `hint` list has a second effect: `Language.hover(path, line, col)` asks
    # what the server knows of a place in a file it was told of, line and column counted from 1. For a server with
    # a `paint` list, each `opened` asks for the file's tokens too. An app with a `choices` list has the effect
    # `Language.complete(path, line, col)`: it asks what may stand at that place. Every server has
    # `Language.definition(path, line, col, then: :action)`: it asks where the name at that place is declared, and
    # the action gets one row, "line\tcol\tpath" (both from 1, the path absolute), or "" when the server knows none or
    # does not answer within a second. Unlike the others it waits for its answer, as a binding's effect does.
    # `Language.symbols(path, then: :action)` waits likewise: it asks what the app the file is part of declares, and
    # the action gets a row for each symbol, "id\tlabel\tparent\tkind\tline\tcol\tpath" (`parent` the id of the one it
    # is in, "" at the top; `kind` LSP's number, 3 for a namespace), or "".
    def self.server(server, index)
      file = BindingFile.new(name: server.name, module_name: server.name.split("_").map(&:capitalize).join, path: nil, crates: [],
                             fns: {}, examples: [], rust_files: [])
      argv = server.argv.map { |a| GpuiDsl.rstr(a) }.join(", ")
      file.fns["opened"] = Fn.new(name: "opened", params: [["path", Ty.scalar(:string)], ["text", Ty.scalar(:string)]], returns: nil,
                                  rust: "lsp::opened(#{index}, &[#{argv}], path, text, #{!server.tokens.nil?})", node: nil, effect: true)
      # `Language.start` starts the server without telling it of a file (an app that wants it ready from its `init`),
      # and `Language.stop` ends it: the next `start`, or the next telling of a file, starts another.
      file.fns["start"] = Fn.new(name: "start", params: [], returns: nil, rust: "lsp::wake(#{index}, &[#{argv}])", node: nil, effect: true)
      file.fns["stop"] = Fn.new(name: "stop", params: [], returns: nil, rust: "lsp::stop(#{index})", node: nil, effect: true)
      file.fns["saved"] = Fn.new(name: "saved", params: [["path", Ty.scalar(:string)]], returns: nil,
                                 rust: "lsp::saved(#{index}, &[#{argv}], path)", node: nil, effect: true)
      file.fns["closed"] = Fn.new(name: "closed", params: [["path", Ty.scalar(:string)]], returns: nil,
                                  rust: "lsp::closed(#{index}, path)", node: nil, effect: true)
      file.fns["focus"] = Fn.new(name: "focus", params: [["path", Ty.scalar(:string)]], returns: nil,
                                 rust: "lsp::focus(#{index}, path)", node: nil, effect: true)
      file.fns["configure"] = Fn.new(name: "configure", params: [["settings", Ty.scalar(:string)]], returns: nil,
                                     rust: "lsp::configure(#{index}, &[#{argv}], settings)", node: nil, effect: true)
      file.fns["definition"] = Fn.new(name: "definition", params: [["path", Ty.scalar(:string)], ["line", Ty.scalar(:i64)], ["col", Ty.scalar(:i64)]],
                                      returns: Ty.scalar(:string), rust: "lsp::definition(#{index}, &[#{argv}], path, line, col)", node: nil, effect: true)
      file.fns["symbols"] = Fn.new(name: "symbols", params: [["path", Ty.scalar(:string)]], returns: Ty.scalar(:string),
                                   rust: "lsp::symbols(#{index}, &[#{argv}], path)", node: nil, effect: true)
      file.fns["problem_files"] = Fn.new(name: "problem_files", params: [], returns: Ty.scalar(:string),
                                         rust: "lsp::problem_files(#{index})", node: nil, effect: true)
      if server.hover
        file.fns["hover"] = Fn.new(name: "hover", params: [["path", Ty.scalar(:string)], ["line", Ty.scalar(:i64)], ["col", Ty.scalar(:i64)]],
                                   returns: nil, rust: "lsp::hover(#{index}, &[#{argv}], path, line, col)", node: nil, effect: true)
      end
      if server.completion
        file.fns["complete"] = Fn.new(name: "complete", params: [["path", Ty.scalar(:string)], ["line", Ty.scalar(:i64)], ["col", Ty.scalar(:i64)]],
                                      returns: nil, rust: "lsp::complete(#{index}, &[#{argv}], path, line, col)", node: nil, effect: true)
      end
      file
    end

    # The clipboard of an app that says `clipboard`: a module `Clipboard` with two effects. `Clipboard.write(text)`
    # puts text on the system's clipboard; `Clipboard.read(then: :pasted)` answers the action named with the text
    # there ("" when it holds none).
    def self.clipboard
      file = BindingFile.new(name: "clipboard", module_name: "Clipboard", path: nil, crates: [], fns: {}, examples: [], rust_files: [])
      file.fns["write"] = Fn.new(name: "write", params: [["text", Ty.scalar(:string)]], returns: nil, effect: true, cx: true, node: nil,
                                 rust: "cx.write_to_clipboard(gpui::ClipboardItem::new_string(text.to_string()))")
      file.fns["read"] = Fn.new(name: "read", params: [], returns: Ty.scalar(:string), effect: true, cx: true, node: nil,
                                rust: "cx.read_from_clipboard().and_then(|item| item.text()).unwrap_or_default()")
      file
    end

    def self.load(name, root:)
      path = File.join(root, "#{name}.rb")
      path = R2rCore.shared_binding_path(name, ui: true) unless File.file?(path)
      unless path && File.file?(path)
        where = File.directory?(root) ? "#{root} has no #{name}.rb" : "there is no bindings/ folder next to the app file (expected #{root})"
        raise CompileError, "no binding named #{name}: #{where}; use_bindings :#{name} loads bindings/#{name}.rb from the same directory as the file that uses it"
      end
      Parser.new(name, path).parse
    end

    class Parser
      include Diag

      def initialize(name, path)
        @name = name
        @path = path
      end

      def parse
        result = Prism.parse(File.read(@path, encoding: "UTF-8"), filepath: @path)
        unless result.errors.empty?
          e = result.errors.first
          raise CompileError, "#{@path}:#{e.location.start_line}:#{e.location.start_column + 1}: syntax error: #{e.message}"
        end
        GpuiDsl.register(result, @path)
        top = result.value.statements.body
        mod = top.first
        bad(mod || result.value, "a binding file defines exactly one module and nothing else") unless top.size == 1 && mod.is_a?(Prism::ModuleNode)
        bad(mod.constant_path, "a binding's module is a plain name, such as `module Hex`") unless mod.constant_path.is_a?(Prism::ConstantReadNode)
        file = BindingFile.new(name: @name, module_name: mod.constant_path.name.to_s, path: @path, crates: [], fns: {}, examples: [],
                               rust_files: [])
        pending = {}
        (mod.body&.body || []).each { |n| statement(n, file, pending) }
        bad(mod, "a `sig` or `rust` line is not followed by a `def self.name`") unless pending.empty?
        bad(mod, "a binding defines at least one method") if file.fns.empty?
        file.examples.each do |ex|
          fn = file.fns[ex[:method]] or bad(ex[:node], "example for unknown method `#{ex[:method]}`", word: ex[:method], from: file.fns.keys)
          bad(ex[:node], "#{file.module_name}.#{fn.name} is an effect, which the store runs, not an example; a law checks what it sent") if fn.effect
          bad(ex[:node], "#{file.module_name}.#{fn.name} takes #{fn.params.size} argument(s); this example gives #{ex[:args].size}") unless ex[:args].size == fn.params.size
          ex[:args].zip(fn.params).each do |v, (pname, ty)|
            bad(ex[:node], "#{file.module_name}.#{fn.name}: argument `#{pname}` is #{ty}, but this example gives #{v.inspect}") unless fits?(v, ty)
          end
          bad(ex[:node], "#{file.module_name}.#{fn.name} returns #{fn.returns}, but this example expects #{ex[:expect].inspect}") unless fits?(ex[:expect], fn.returns)
        end
        file
      end

      private

      def statement(node, file, pending)
        case node
        when Prism::CallNode then call(node, file, pending)
        when Prism::DefNode then define(node, file, pending)
        else bad(node, "unsupported #{kind(node)} in a binding (allowed: extend, crate, rust_file, sig, rust, example, def self.name; a def with no sig and no rust is a Ruby-only helper)")
        end
      end

      def call(node, file, pending)
        bad(node, "`#{node.name}` takes no receiver here") if node.receiver
        args = node.arguments&.arguments || []
        case node.name
        when :extend
          ok = args.size == 1 && %w[T::Sig GpuiDsl::BindingDsl R2rCore::BindingDsl].include?(args[0].slice)
          bad(node, "only `extend T::Sig`, `extend GpuiDsl::BindingDsl` and `extend R2rCore::BindingDsl` are allowed") unless ok
        when :crate then file.crates << crate(node, args)
        when :rust_file then file.rust_files << rust_file(node, args, file)
        when :sig then pending[:sig] = sig(node)
        when :rust
          args = args.dup
          kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
          bad(node, "`rust \"expression\"` takes one string, then optionally `effect: true`") unless args.size == 1
          pending[:rust] = str(args[0])
          if kw
            flags = rust_flags(kw)
            pending[:effect] = flags[:effect] || false
            pending[:cx] = true if flags[:cx]
            pending[:background] = true if flags[:background]
          end
        when :example then file.examples << example(node, args)
        else bad(node, "unsupported call `#{node.name}` in a binding", word: node.name, from: %w[extend crate rust_file sig rust example])
        end
      end

      # crate "midir", "0.10", or crate "raj-text", path: "../../raj-text" for a crate on this machine, its folder
      # relative to the binding's. -> [name, the requirement as Cargo.toml writes it]
      def crate(node, args)
        usage = "`crate \"name\", \"version\"`, or `crate \"name\", path: \"folder\"` for a crate on this machine"
        bad(node, usage) unless args.size == 2
        kw = args[1].is_a?(Prism::KeywordHashNode) ? args[1] : nil
        return [str(args[0]), GpuiDsl.rstr(str(args[1]))] unless kw

        el = kw.elements.first
        ok = kw.elements.size == 1 && el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && el.key.unescaped == "path"
        bad(node, usage) unless ok
        dir = File.expand_path(str(el.value), File.dirname(@path))
        bad(el.value, "#{usage}; there is no #{File.join(dir, 'Cargo.toml')}") unless File.file?(File.join(dir, "Cargo.toml"))
        [str(args[0]), "{ path = #{GpuiDsl.rstr(dir)} }"]
      end

      # rust_file "midi.rs", as: :midi_rt: a file in the binding's folder, copied in as a module.
      def rust_file(node, args, file)
        usage = "`rust_file \"name.rs\", as: :module`: a Rust file in the bindings/ folder, copied in as that module"
        kw = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
        el = kw&.elements&.first
        ok = args.size == 2 && kw && kw.elements.size == 1 && el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) &&
             el.key.unescaped == "as" && el.value.is_a?(Prism::SymbolNode)
        bad(node, usage) unless ok
        rel = str(args[0])
        bad(args[0], "#{usage}; `#{rel}` is not a plain file name") unless rel.match?(/\A[a-z][a-z0-9_]*\.rs\z/)
        path = File.join(File.dirname(@path), rel)
        bad(args[0], "#{usage}; there is no #{path}") unless File.file?(path)
        mod = el.value.unescaped
        bad(el.value, "a module name is snake_case, such as `:midi_rt`") unless mod.match?(NAME)
        bad(el.value, "module `#{mod}` is named twice") if file.rust_files.any? { |_, m| m == mod }
        [path, mod]
      end

      # `effect: true`, and with it `cx: true` for an effect whose Rust reads the app as `cx`, or `background: true` for
      # one that runs off the window's thread. -> { effect:, cx:, background: }
      def rust_flags(kw)
        flags = {}
        kw.elements.each do |el|
          ok = el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode) && %w[effect cx background].include?(el.key.unescaped) &&
               !flags.key?(el.key.unescaped.to_sym) && (el.value.is_a?(Prism::TrueNode) || el.value.is_a?(Prism::FalseNode))
          bad(kw, "`rust` takes only `effect: true` and, with it, `cx: true` or `background: true` as keywords") unless ok
          flags[el.key.unescaped.to_sym] = el.value.is_a?(Prism::TrueNode)
        end
        bad(kw, "`cx: true` is for an effect: write `effect: true, cx: true`") if flags[:cx] && !flags[:effect]
        flags
      end

      def str(node)
        bad(node, "expected a plain string literal, got #{kind(node)}") unless node.is_a?(Prism::StringNode)
        node.unescaped
      end

      # sig { params(n: I64).returns(String) }
      def sig(node)
        blk = node.block
        ok = blk.is_a?(Prism::BlockNode) && blk.body.is_a?(Prism::StatementsNode) && blk.body.body.size == 1
        bad(node, "sig needs a { params(...).returns(Type) } block") unless ok
        returns = blk.body.body[0]
        ok = returns.is_a?(Prism::CallNode) && %i[returns void].include?(returns.name)
        bad(returns, "a sig is params(...).returns(Type), or params(...).void for an effect that answers nothing") unless ok
        ret = nil
        if returns.name == :returns
          ret = returns.arguments&.arguments&.first or bad(returns, "returns needs a type")
        end
        params = []
        if (recv = returns.receiver)
          bad(recv, "expected params(...) before .returns") unless recv.is_a?(Prism::CallNode) && recv.name == :params && recv.receiver.nil?
          kw = recv.arguments&.arguments&.first
          bad(recv, "params needs name: Type pairs") unless kw.is_a?(Prism::KeywordHashNode)
          kw.elements.each do |el|
            bad(el, "expected name: Type") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
            params << [el.key.unescaped, type(el.value)]
          end
        end
        { params: params, returns: ret && type(ret), node: returns }
      end

      def type(node)
        text = node.slice.gsub(/\s+/, "")
        return Ty.scalar(TYPES.fetch(text)) if TYPES.key?(text)
        return Ty.new(kind: :strings, name: nil) if text == "T::Array[String]"

        hint = text == "Integer" ? "; use I64 (the compiler must know the width)" : ""
        hint = "; there is no nil in gpui_dsl" if text.start_with?("T.nilable")
        bad(node, "unsupported type `#{node.slice}` (supported: #{TYPES.keys.join(', ')}, and T::Array[String] as an effect's result)#{hint}")
      end

      def define(node, file, pending)
        bad(node, "binding methods are written `def self.name(...)`") unless node.receiver.is_a?(Prism::SelfNode)
        # With neither a `sig` nor a `rust` line, it is a helper the Ruby reference bodies share (Palette's color
        # conversions): the app cannot call it, and nothing is emitted for it.
        return if pending.empty?

        name = node.name.to_s
        bad(node, "a binding method's name is snake_case, without ? or ! (it names a Rust function)") unless name.match?(NAME)
        sig = pending.delete(:sig) or bad(node, "`#{name}` has no sig; every binding method declares its types")
        rust = pending.delete(:rust) or bad(node, "`#{name}` has no `rust \"...\"` line: the Rust expression that does the work, its parameters by name")
        names = parameter_names(node)
        sig_names = sig[:params].map(&:first)
        bad(node, "the sig names #{sig_names.inspect} but `#{name}` takes #{names.inspect}") unless sig_names == names
        bad(node, "`#{name}` is defined twice") if file.fns.key?(name)
        effect = pending.delete(:effect) || false
        cx = pending.delete(:cx) || false
        background = pending.delete(:background) || false
        answers = effect && !cx && sig[:returns] && sig[:returns].kind != :strings
        bad(node, "`background: true` is for an effect that answers and does not read `cx`") if background && !answers
        sig[:params].each { |pn, t| bad(sig[:node], "`#{name}`: argument `#{pn}` cannot be a list") if t.kind == :strings }
        unless effect
          bad(sig[:node], "`#{name}` returns nothing, so it is an effect: write `rust \"...\", effect: true`") unless sig[:returns]
          bad(node, "`#{name}` needs a Ruby body: the reference its examples check") if node.body.nil?
        end
        file.fns[name] = Fn.new(name: name, params: sig[:params], returns: sig[:returns], rust: rust, node: node, effect: effect, cx: cx,
                                background: background)
      end

      def parameter_names(node)
        ps = node.parameters
        return [] unless ps

        extra = [ps.optionals, ps.posts, ps.keywords].any? { |x| !x.empty? } || ps.rest || ps.keyword_rest || ps.block
        bad(ps, "binding methods take only plain required parameters") if extra
        ps.requireds.map(&:name).map(&:to_s)
      end

      # example :byte, 72, expect: "48"
      def example(node, args)
        args = args.dup
        kw = args.last.is_a?(Prism::KeywordHashNode) ? args.pop : nil
        meth = args.shift
        bad(node, "an example starts with the method name as a symbol") unless meth.is_a?(Prism::SymbolNode)
        expect = kw&.elements&.find { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) && e.key.unescaped == "expect" }
        bad(node, "an example needs expect: value") unless expect && kw.elements.size == 1
        { method: meth.unescaped, args: args.map { |a| literal(a) }, expect: literal(expect.value), node: node }
      end

      def literal(node)
        case node
        when Prism::StringNode then node.unescaped
        when Prism::IntegerNode, Prism::FloatNode then node.value
        when Prism::TrueNode then true
        when Prism::FalseNode then false
        else bad(node, "examples take string, number or boolean literals, got #{kind(node)}")
        end
      end

      def kind(node) = node.class.name.split("::").last

      def fits?(value, ty)
        case ty.kind
        when :string then value.is_a?(String)
        when :i64 then value.is_a?(Integer)
        when :f64 then value.is_a?(Numeric)
        when :bool then [true, false].include?(value)
        end
      end
    end
  end
end
