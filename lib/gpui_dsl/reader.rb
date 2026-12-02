# frozen_string_literal: true

module GpuiDsl
  # Reads a .rbst file with Prism into an App. The file is never executed. This pass checks shape only
  # (which calls, which arguments); bodies are compiled and type-checked by the Analyzer.
  class Reader
    include Diag

    # The absolute paths of the app file and every part it `require_relative`s, once read.
    attr_reader :included

    TOP = %w[record state theme init action view component window key typed held law bench use_bindings connected clipboard].freeze
    # The components shipped with gpui_dsl, each a .rbst file of `component` calls. An app's own component of
    # the same name replaces one.
    LIBRARY = File.expand_path("components", __dir__)
    # `on_drag`: once the component is pressed, every mouse move until the button is released, wherever the mouse is
    # (it captures the drag; other components do not see it).
    HANDLERS = %w[mouse_down mouse_move mouse_up drag].freeze
    # `theme` declarations: the token kind and its field type.
    TOKENS = { "color" => :i64, "size" => :i64, "font" => :string }.freeze
    # A size token named like a style keyword (`rounded: :lg`, `w: :full`) would be ambiguous.
    KEYWORDS = %w[xs sm md lg xl xxl base full].freeze
    MODIFIERS = %w[ctrl alt shift fn secondary cmd super win].freeze

    # `cache`: a DevCache, which keeps the parsed statements of a file until its mtime or size changes.
    # `connect`: the parts a composed binary connects this app to (Bindings.connected), each a module the actions call,
    # and its language servers ({ provider:, over: :lsp, command: }), each named by a `connected` block. An app read
    # alone (check, test, dev, its own language server) has the connections of the composition file beside it.
    def initialize(path, text: nil, cache: nil, connect: nil)
      @path = path
      @cache = cache
      @connect = connect || links_beside(path)

      @text = text || (cache ? nil : File.read(path))
    end

    def read
      stmts = @text ? parse(@text, @path) : parse_file(@path)
      @included = { File.expand_path(@path) => true }
      call = stmts.first
      unless stmts.size == 1 && call.is_a?(Prism::CallNode) && call.name == :ui && call.block
        bad(stmts.first || result.value, "a .rbst file is one `ui \"name\" do ... end` block")
      end
      read_app(call)
    end

    # Parses one file of the app (never runs it) and registers it, so errors in it name it. -> its statements.
    def parse(text, path)
      result = Prism.parse(text, filepath: path)
      unless result.errors.empty?
        e = result.errors.first
        raise CompileError, "#{path}:#{e.location.start_line}:#{e.location.start_column + 1}: syntax error: #{e.message}"
      end
      GpuiDsl.register(result, path)
      result.value.statements.body
    end

    # The statements of a file of the app: parsed again only when the cache has not seen its current mtime and size.
    def parse_file(file)
      return parse(File.read(file), file) unless @cache

      @cache.statements(file) { |text| parse(text, file) }
    end

    # The `ui` body's calls, with each `require_relative "part"` replaced by the calls in that file (recursively).
    # A part is one block, `fragment dsl: :ui do ... end`, that holds what a `ui` body holds. `"tabs/*"` takes
    # every part in a folder, in name order. A path names `part.rbst` (or `part.rb`, or the exact file).
    def app_calls(calls, from)
      calls.flat_map do |c|
        next [c] unless c.name == :require_relative

        pos, kw = args(c)
        bad(c, "`require_relative \"part\"` takes one path, a string literal") unless pos.size == 1 && kw.empty? && c.block.nil?
        rel = str(pos[0], "the path")
        part_files(c, rel, File.dirname(from)).flat_map do |file|
          key = File.expand_path(file)
          bad(c, "#{rel} (#{file}) is already part of the app") if @included[key]
          @included[key] = true
          app_calls(fragment_calls(parse_file(file), c), file)
        end
      end
    end

    # The calls of a part file, required by `from`: the file's one top-level call is `fragment dsl: :ui do ... end`
    # (the DSL it belongs to is named as rmcp_dsl's `fragment dsl: :mcp` names its own), and its block holds them.
    def fragment_calls(stmts, from)
      f = stmts[0]
      unless stmts.size == 1 && f.is_a?(Prism::CallNode) && f.receiver.nil? && f.name == :fragment && f.block.is_a?(Prism::BlockNode)
        bad(f || from, "a part of an app is one block: `fragment dsl: :ui do ... end`, which holds what a `ui` body holds")
      end
      pos, kw = args(f)
      unless pos.empty? && kw.keys == ["dsl"] && kw["dsl"].is_a?(Prism::SymbolNode) && kw["dsl"].unescaped == "ui"
        bad(f, "a part of an app says `fragment dsl: :ui do`")
      end
      body_calls(f.block).each { |s| bad(s, "a fragment holds what a `ui` body holds, without `ui`") if s.name == :ui }
    end

    def part_files(call, rel, dir)
      base = File.expand_path(rel, dir)
      if rel.include?("*")
        found = Dir.glob(base.end_with?(".rbst", ".rb") ? base : "#{base}.rbst").sort
        bad(call, "`#{rel}` matches no .rbst file in #{dir}") if found.empty?
        return found
      end
      file = ["#{base}.rbst", "#{base}.rb", base].find { |f| File.file?(f) }
      bad(call, "no part `#{rel}`: looked for #{rel}.rbst and #{rel}.rb in #{dir}") unless file
      [file]
    end

    # [positionals, {keyword => node}] of a call.

    def args(call)
      pos = []
      kw = {}
      (call.arguments&.arguments || []).each do |a|
        if a.is_a?(Prism::KeywordHashNode)
          a.elements.each do |el|
            bad(el, "expected `key: value`") unless el.is_a?(Prism::AssocNode) && el.key.is_a?(Prism::SymbolNode)
            kw[el.key.unescaped] = el.value
          end
        else
          pos << a
        end
      end
      [pos, kw]
    end

    def sym(node, what)
      bad(node, "#{what} must be a symbol like `:name`") unless node.is_a?(Prism::SymbolNode)
      node.unescaped
    end

    def str(node, what)
      bad(node, "#{what} must be a string literal") unless node.is_a?(Prism::StringNode)
      node.unescaped
    end

    def int(node, what)
      bad(node, "#{what} must be an integer literal") unless node.is_a?(Prism::IntegerNode)
      node.value
    end

    def only_keys(call, kw, allowed)
      kw.each { |k, v| bad(v, "`#{call.name}` takes no `#{k}:`", word: k, from: allowed) unless allowed.include?(k) }
    end

    def body_calls(block)
      (block.body&.body || []).each do |s|
        bad(s, "expected a DSL call here, got #{s.class.name.split('::').last}") unless s.is_a?(Prism::CallNode) && s.receiver.nil?
      end
    end

    def scalar_ty(node, what)
      name = sym(node, what)
      bad(node, "unknown type `:#{name}`", word: name, from: SCALARS) unless SCALARS.include?(name.to_sym)
      Ty.scalar(name.to_sym)
    end

    def links_beside(path)
      return [] unless R2rCore::Compose.outline_beside(path)

      R2rCore::Dialects.load_all
      R2rCore::Compose.links_of(path)
    rescue R2rCore::Dialects::Error => e
      raise CompileError, e.message
    end

    def read_app(call)

      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`ui` takes one name: `ui \"inbox\" do`") unless pos.size == 1
      name = str(pos[0], "the app name")
      bad(pos[0], "the app name must be snake_case (it prefixes every crate)") unless name.match?(/\A[a-z][a-z0-9_]*\z/)
      app = App.new(name, nil, {}, [], nil, {}, {}, nil, call, [], [], [], {}, {}, {}, [], nil, [])
      @connect.each do |link|
        next if link[:over] == :lsp

        file = Bindings.connected(link)
        app.bindings[file.module_name] = file
      end
      app_calls(body_calls(call.block), @path).each do |c|
        case c.name.to_s
        when "record" then read_record(app, c)
        when "state" then read_state(app, c)
        when "theme"
          bad(c, "only one `theme` block") if app.slots.any?(&:token)
          read_theme(app, c)
        when "init"
          bad(c, "only one `init` block") if app.init
          bad(c, "`init` takes a block") unless c.block && c.arguments.nil?
          app.init = c.block.body
        when "action" then read_action(app, c)
        when "view" then read_view(app, c)
        when "window"
          bad(c, "only one `window`") if app.window
          read_window(app, c)
        when "key" then read_key(app, c)
        when "typed" then read_typed(app, c)
        when "held" then read_held(app, c)
        when "law" then app.laws << c
        when "bench" then app.benches << c
        when "component" then read_component(app, c, library: false)
        when "partial" then read_partial(app, c)
        when "use_bindings" then read_bindings(app, c)
        when "connected" then read_connected(app, c)
        when "clipboard"
          # `clipboard`: the app copies and pastes (Bindings.clipboard).
          bad(c, "`clipboard` takes nothing, once") if c.arguments || c.block || app.bindings["Clipboard"]
          bad(c, "Clipboard is a record's name too") if app.records["Clipboard"]
          app.bindings["Clipboard"] = Bindings.clipboard
        else
          bad(c, "unknown `#{c.name}` in `ui`", word: c.name, from: TOP)
        end
      end
      bad(call, "the app needs a `window :View`") unless app.window
      check_servers(app)
      read_library(app)
      app
    end

    # `use_bindings :hex`: loads bindings/hex.rb from the folder of the file that says it (the app file or a part).
    # `partial :cc_knob do |cc, label, dial: ""| knob ... end`: one element with parameters, written once and used in any
    # view as `cc_knob 22, "Scale Type"` (or `dial: "key.svg"`). The view compiler expands each use at compile time, so
    # a partial costs nothing at run time and its parameters can stand where literals are required (`on_change:`).
    def read_partial(app, call)
      pos, kw = args(call)
      usage = "`partial :name do |param, ..., option: default| element end`"
      bad(call, usage) unless pos.size == 1 && pos[0].is_a?(Prism::SymbolNode) && kw.empty? && call.block
      name = pos[0].unescaped
      bad(pos[0], "a partial's name is snake_case, as it is called: `#{name}`") unless name.match?(/\A[a-z][a-z0-9_]*\z/)
      bad(pos[0], "partial `#{name}` is defined twice") if app.partials.key?(name)
      body = call.block.body&.body || []
      bad(call.block, "a partial holds exactly one element (wrap several in a `column` or `row`)") unless body.size == 1
      params = call.block.parameters&.parameters
      if params
        extra = [params.optionals, params.posts].any? { |x| !x.empty? } || params.rest || params.keyword_rest || params.block
        bad(params, "a partial takes plain parameters and keyword options with defaults: |cc, label, dial: \"\"|") if extra
      end
      app.partials[name] = call
    end

    def read_bindings(app, call)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`use_bindings :name` loads bindings/name.rb") unless pos.size == 1 && call.block.nil?
      name = sym(pos[0], "the binding name")
      bad(pos[0], "a binding name is snake_case, as its file is") unless name.match?(Bindings::NAME)
      from = SOURCES[call.location.send(:source)] || @path
      file = Bindings.load(name, root: Bindings.dir_for(from))
      bad(pos[0], "module #{file.module_name} is already loaded") if app.bindings[file.module_name]
      bad(pos[0], "#{file.module_name} is a record's name too") if app.records[file.module_name]
      file.crates.each do |c, v|
        other = app.bindings.values.flat_map(&:crates).find { |c2, v2| c2 == c && v2 != v }
        bad(pos[0], "#{file.module_name} wants crate #{c} #{v}, and another binding wants #{other[1]}") if other
      end
      app.bindings[file.module_name] = file
    end

    # connected :language
    # The app uses a language server it is connected to. The composition file names the server and its command
    # (`part :language, external: true, command: "r2r lsp"`) and connects the app to it
    # (`connect :editor, to: :language, over: :lsp`). The app starts it, and has a module named after it: an action
    # tells it of a file's text with `Language.opened(path, text)`, an effect. What the server says goes to the lists
    # of the state that are named for it, each one the app declares:
    #   problems   what the server finds in the file in front (this one the app must have)
    #   hint       the lines of its answer to `Language.hover(path, line, col)`
    #   paint      the tokens of the text told last, one record for each line that has any, which a `text` draws in
    #              colors (`tokens:`); with it, each telling of a file's text asks for its tokens too
    #   choices    what it offers in answer to `Language.complete(path, line, col)`
    def read_connected(app, call)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`connected :name`: the server's answers go to the lists `problems`, `hint`, `paint` and `choices` of the state") unless pos.size == 1 && call.block.nil?
      name = sym(pos[0], "the server name")
      link = @connect.find { |l| l[:over] == :lsp && l[:provider].to_s == name }
      unless link
        bad(pos[0], "no language server `#{name}` is connected to this app: the composition file beside it names the server, " \
                    "`part :#{name}, external: true, command: \"r2r lsp\"`, and connects the app to it in `output`, " \
                    "`connect :PART, to: :#{name}, over: :lsp` (PART is this app's part)",
            word: name, from: @connect.select { |l| l[:over] == :lsp }.map { |l| l[:provider] })
      end
      bad(call, "an app has one language server: its answers go to the lists `problems`, `hint`, `paint` and `choices`") unless app.servers.empty?
      server = LanguageServer.new(name, link[:command], nil, nil, call)
      file = Bindings.server(server, 0)
      bad(pos[0], "module #{file.module_name} is already loaded") if app.bindings[file.module_name]
      bad(pos[0], "#{file.module_name} is a record's name too") if app.records[file.module_name]
      app.servers << server
      app.bindings[file.module_name] = file
    end

    # Once the whole app is read: the server's lists are the lists of the state named `problems`, `hint`, `paint` and
    # `choices`, and its module has the calls that go with those the app has. `problems` is a list of a record whose
    # key is `id` and whose fields are fields of a diagnostic (DIAGNOSTIC_FIELDS). `hint` is of a record that is `id`
    # and `text`: one line of the answer each. `paint` is of a record that is `id` (the line) and `tokens`. `choices`
    # is of a record that is `id`, `text` (what is offered) and `detail` (a line about it).
    def check_servers(app)
      app.servers.each do |server|
        list = ->(name) { name if app.slot(name)&.kind == :list }
        server.into, server.hover, server.tokens, server.completion = %w[problems hint paint choices].map(&list)
        server.into_node = server.hover_node = server.tokens_node = server.completion_node = server.node
        unless server.into
          bad(server.node, "`connected :#{server.name}` puts what the server finds into the list `problems`, and the state has none: " \
                           "`list :problems, of: :Problem` in `state`")
        end
        file = Bindings.server(server, 0)
        app.bindings[file.module_name] = file
      end
      filled = app.servers.flat_map { |s| [s.into, s.hover, s.tokens, s.completion].compact }
      app.servers.each do |server|
        [[server.hover, server.hover_node, %w[text], "hover lines is a number and a line"],
         [server.tokens, server.tokens_node, %w[tokens], "tokens is a line's number and its tokens"],
         [server.completion, server.completion_node, %w[text detail], "what is offered is a number, a text and a line about it"]].each do |into, node, fields, what|
          next unless into

          slot = app.slot(into)
          unless slot&.kind == :list
            bad(node, "into: names a list of the state, and there is no list `#{into}`", word: into, from: app.lists.map(&:name))
          end
          bad(node, "a language server fills `#{into}` already") if filled.count(into) > 1
          rec = app.records[slot.ty.name]
          unless rec.key == "id" && rec.fields.map { |f| [f.name, f.ty.kind] }.sort == ([["id", :i64]] + fields.map { |f| [f, :string] }).sort
            bad(rec.node, "a record of #{what}: `record :#{rec.name}, key: :id` with `field :id, :i64`#{fields.map { |f| " and `field :#{f}, :string`" }.join}")
          end
        end
      end
      app.servers.each do |server|
        slot = app.slot(server.into)
        unless slot&.kind == :list
          bad(server.into_node, "into: names a list of the state, and there is no list `#{server.into}`", word: server.into, from: app.lists.map(&:name))
        end
        bad(server.into_node, "another language server fills `#{server.into}` already") if app.servers.count { |s| s.into == server.into } > 1
        rec = app.records[slot.ty.name]
        bad(rec.node, "a record of diagnostics is numbered by the compiler: `record :#{rec.name}, key: :id`") unless rec.key == "id"
        rec.fields.each do |f|
          want = DIAGNOSTIC_FIELDS[f.name]
          bad(f.node, "a diagnostic has no `#{f.name}`", word: f.name, from: DIAGNOSTIC_FIELDS.keys) unless want
          bad(f.node, "a diagnostic's `#{f.name}` is :#{want}") unless f.ty.kind == want
        end
      end
    end

    def read_library(app)
      Dir.glob(File.join(LIBRARY, "*.rbst")).sort.each do |file|
        parse_file(file).each do |c|
          bad(c, "a library file holds `component` calls") unless c.is_a?(Prism::CallNode) && c.name == :component
          read_component(app, c, library: true)
        end
      end
    end

    # component :Name do
    #   prop :value, :i64            (default: literal) set by the use site on every render; a bare name inside
    #   state :dragging, :bool       (default: literal) its own, `@dragging` inside
    #   emits :i64                   what `emit v` reports; at the use site `bind: :field` or `on_change: :action`
    #   on_mouse_down do |x, y| ... end   (mouse_move adds `pressed`; x and y are relative to the component)
    #   row ... do ... end           its one root element (it reads `width` and `height`: its laid-out size)
    # end
    def read_component(app, call, library:)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`component :Name do ... end`") unless pos.size == 1 && call.block
      name = sym(pos[0], "the component name")
      bad(pos[0], "component names are CamelCase") unless name.match?(/\A[A-Z][A-Za-z0-9]*\z/)
      return if library && app.components[name] # the app's own replaces the library's
      bad(pos[0], "component `#{name}` is declared twice") if app.components[name]
      comp = Component.new(name, [], [], nil, {}, nil, call, library, {}, [], nil)
      body_calls(call.block).each do |c|
        cpos, ckw = args(c)
        case c.name.to_s
        when "prop", "state"
          only_keys(c, ckw, %w[default])
          bad(c, "`#{c.name} :name, :type, default: value`") unless cpos.size == 2
          n = sym(cpos[0], "the #{c.name} name")
          bad(cpos[0], "`#{n}` is declared twice in #{name}") if comp.prop(n) || comp.states.any? { |s, _, _| s == n }
          ty = if c.name == :prop && cpos[1].is_a?(Prism::ArrayNode)
                 # A list of tuples: `prop :against, [:i64, :f64, :string]`.
                 kinds = cpos[1].elements.map { |e| scalar_ty(e, "a tuple element type").kind }
                 bad(cpos[1], "a tuple list prop names its element types, such as `[:i64, :f64]`") if kinds.empty?
                 Ty.tuples(kinds)
               else
                 scalar_ty(cpos[1], "the #{c.name} type")
               end
          (c.name == :prop ? comp.props : comp.states) << [n, ty, ckw["default"]]
        when "emits"
          bad(c, "`emits :type`, once") unless cpos.size == 1 && ckw.empty? && comp.emits.nil?
          comp.emits = scalar_ty(cpos[0], "the emitted type")
        when "role"
          bad(c, "`role :name`, once") unless cpos.size == 1 && ckw.empty? && comp.role.nil?
          r = sym(cpos[0], "the role")
          bad(cpos[0], "unknown role `#{r}`", word: r, from: ROLES) unless ROLES.include?(r.to_s)
          comp.role = r
        when "computed"
          # A value of props and state, named: `computed :hue_shown, :f64 do expression end`.
          bad(c, "`computed :name, :type do expression end`") unless cpos.size == 2 && ckw.empty? && c.block
          cn = sym(cpos[0], "the computed name")
          bad(cpos[0], "`#{cn}` is declared twice in #{name}") if comp.prop(cn) || comp.computed.any? { |x, _, _| x == cn }
          comp.computed << [cn, scalar_ty(cpos[1], "the computed type"), c.block.body]
        when "on"
          bad(c, "`on :name do |x, y, pressed| ... end`") unless cpos.size == 1 && ckw.empty? && c.block
          hn = sym(cpos[0], "the handler name")
          bad(cpos[0], "handler `#{hn}` is declared twice") if comp.named[hn]
          comp.named[hn] = c.block
        when /\Aon_(.+)\z/
          kind = Regexp.last_match(1)
          bad(c, "unknown handler `#{c.name}`", word: c.name, from: HANDLERS.map { |h| "on_#{h}" }) unless HANDLERS.include?(kind)
          bad(c, "`#{c.name} do |x, y| ... end`") unless c.block && cpos.empty?
          bad(c, "`#{c.name}` is declared twice") if comp.handlers[kind]
          comp.handlers[kind] = c.block
        else
          bad(c, "#{name} has one root element") if comp.root
          comp.root = c
        end
      end
      bad(call, "#{name} needs a root element, such as `row do ... end`") unless comp.root
      app.components[name] = comp
    end

    def read_record(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[key])
      bad(call, "`record :Name, key: :field do ... end`") unless pos.size == 1 && call.block && kw["key"]
      name = sym(pos[0], "the record name")
      bad(pos[0], "record names are CamelCase") unless name.match?(/\A[A-Z][A-Za-z0-9]*\z/)
      bad(pos[0], "record `#{name}` is declared twice") if app.records[name]
      rec = Record.new(name, sym(kw["key"], "key:"), [], call)
      body_calls(call.block).each do |f|
        bad(f, "a record holds `field :name, :type` lines") unless f.name == :field
        fpos, fkw = args(f)
        only_keys(f, fkw, [])
        bad(f, "`field :name, :type`") unless fpos.size == 2
        fname = sym(fpos[0], "the field name")
        bad(fpos[0], "field `#{fname}` is declared twice") if rec.field(fname)
        rec.fields << Field.new(fname, scalar_ty(fpos[1], "the field type"), f)
      end
      bad(kw["key"], "key `#{rec.key}` is not a field of #{name}", word: rec.key, from: rec.fields.map(&:name)) unless rec.field(rec.key)
      bad(kw["key"], "the key must be :i64 or :string") unless %i[i64 string].include?(rec.key_ty.kind)
      app.records[name] = rec
    end

    def read_state(app, call)
      bad(call, "`state do ... end`") unless call.block && call.arguments.nil?
      body_calls(call.block).each do |c|
        pos, kw = args(c)
        name = pos[0] && sym(pos[0], "the state name")
        bad(c, "`#{name}` is declared twice in state") if name && app.slot(name)
        case c.name
        when :field
          only_keys(c, kw, %w[default stored])
          bad(c, "`field :name, :type, default: value, stored: true`") unless pos.size == 2
          stored = kw["stored"]
          bad(stored, "stored: takes true or false") if stored && !stored.is_a?(Prism::TrueNode) && !stored.is_a?(Prism::FalseNode)
          app.slots << Slot.new(name, :field, scalar_ty(pos[1], "the field type"), kw["default"], nil, c, nil,
                                stored.is_a?(Prism::TrueNode))
        when :list
          only_keys(c, kw, %w[of])
          bad(c, "`list :name, of: :Record`") unless pos.size == 1 && kw["of"]
          rec = sym(kw["of"], "of:")
          bad(kw["of"], "unknown record `#{rec}`", word: rec, from: app.records.keys) unless app.records[rec]
          app.slots << Slot.new(name, :list, Ty.new(kind: :list, name: rec), nil, nil, c)
        when :derive
          only_keys(c, kw, [])
          bad(c, "`derive :name, :type do expression end`") unless pos.size == 2 && c.block
          app.slots << Slot.new(name, :derive, scalar_ty(pos[1], "the derive type"), nil, c.block.body, c)
        else
          bad(c, "unknown `#{c.name}` in `state`", word: c.name, from: %w[field list derive])
        end
      end
    end

    # `theme do color :primary, 0xe5e5e5; size :radius, 4; font :sans, "Inter" end`: design tokens. Each is a
    # state field (so actions write it and `bind:` edits it) that views name by symbol: `bg: :primary`,
    # `rounded: :radius`, `font: :sans`. `theme stored: true do` stores every token.
    def read_theme(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[stored])
      bad(call, "`theme do color :name, 0xffffff ... end`") unless call.block && pos.empty?
      stored = kw["stored"]
      bad(stored, "stored: takes true or false") if stored && !stored.is_a?(Prism::TrueNode) && !stored.is_a?(Prism::FalseNode)
      body_calls(call.block).each do |c|
        kind = c.name.to_s
        bad(c, "unknown `#{kind}` in `theme`", word: kind, from: TOKENS.keys) unless TOKENS.key?(kind)
        pos, kw2 = args(c)
        only_keys(c, kw2, [])
        bad(c, "`#{kind} :name, value`") unless pos.size == 2
        name = sym(pos[0], "the token name")
        bad(pos[0], "`#{name}` is declared twice in state") if app.slot(name)
        bad(pos[0], "a size token cannot be named `#{name}`: `:#{name}` is a style keyword") if kind == "size" && KEYWORDS.include?(name)
        if TOKENS[kind] == :i64
          bad(pos[1], "a #{kind} token's value is an integer literal, such as 0xe5e5e5 or 4") unless pos[1].is_a?(Prism::IntegerNode)
        else
          str(pos[1], "a font token's value")
        end
        app.slots << Slot.new(name, :field, Ty.scalar(TOKENS[kind]), pos[1], nil, c, nil, stored.is_a?(Prism::TrueNode), kind.to_sym)
      end
    end

    def read_action(app, call)
      pos, kw = args(call)
      bad(call, "`action :name, param: :type do ... end`") unless pos.size == 1 && call.block
      name = sym(pos[0], "the action name")
      bad(pos[0], "action `#{name}` is declared twice") if app.actions[name]
      cmd_node = kw.delete("command")
      command =
        if cmd_node.is_a?(Prism::TrueNode)
          name.tr("_", " ").capitalize
        elsif cmd_node.is_a?(Prism::StringNode)
          cmd_node.unescaped
        elsif cmd_node
          bad(cmd_node, "`command:` takes true or a string label")
        end
      params = kw.map { |k, v| [k, scalar_ty(v, "the type of `#{k}`")] }
      bad(cmd_node, "`command:` applies only to a no-argument action") if command && !params.empty?
      app.actions[name] = Action.new(name, params, call.block.body, call, command)
    end

    def read_view(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[props row])
      bad(call, "`view :Name do ... end`") unless pos.size == 1 && call.block
      name = sym(pos[0], "the view name")
      bad(pos[0], "view names are CamelCase") unless name.match?(/\A[A-Z][A-Za-z0-9]*\z/)
      bad(pos[0], "view `#{name}` is declared twice") if app.views[name]
      bad(call, "a view takes `props:` or `row:`, not both") if kw["props"] && kw["row"]
      params = call.block.parameters&.parameters&.requireds&.map(&:name)&.map(&:to_s) || []
      view = View.new(name, :plain, [], nil, nil, call.block.body, call)
      if kw["props"]
        bad(kw["props"], "props: takes a hash like `{ count: :i64 }`") unless kw["props"].is_a?(Prism::HashNode)
        view.kind = :props
        view.props = kw["props"].elements.map { |el| [sym(el.key, "a prop name"), scalar_ty(el.value, "a prop type")] }
      elsif kw["row"]
        view.kind = :row
        view.row_list = sym(kw["row"], "row:")
        bad(call.block, "a row view names its item: `view :#{name}, row: :#{view.row_list} do |item|`") unless params.size == 1
        view.item_var = params[0]
      end
      bad(call.block, "only a row view takes a block parameter") if view.kind != :row && !params.empty?
      app.views[name] = view
    end

    # gpui panics on a keystroke it cannot parse, so the shape is checked here: modifiers joined by `-`, then a key.
    def read_key(app, call)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`key \"secondary-r\", :action`") unless pos.size == 2
      stroke = str(pos[0], "the keystroke")
      *mods, last = stroke.split(/-(?=.)/)
      bad(pos[0], "a keystroke is modifiers and a key, such as \"secondary-shift-r\"") if last.nil? || last.empty? || stroke.include?(" ")
      mods.each { |m| bad(pos[0], "unknown modifier `#{m}`", word: m, from: MODIFIERS) unless MODIFIERS.include?(m) }
      bad(pos[0], "`#{stroke}` is bound twice") if app.keys.any? { |k| k.keystroke == stroke }
      app.keys << Key.new(stroke, sym(pos[1], "the action"), call)
    end

    def read_typed(app, call)
      pos, kw = args(call)
      only_keys(call, kw, [])
      bad(call, "`typed :action`") unless pos.size == 1
      bad(call, "only one `typed`") if app.typed
      app.typed = Typed.new(sym(pos[0], "the action"), call)
    end

    # `held "secondary", into: :cmd_down`: a modifier, as a keystroke names it, and the `:bool` field that says
    # whether it is down (the analyzer checks the field).
    def read_held(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[into])
      bad(call, "`held \"secondary\", into: :field`") unless pos.size == 1 && kw["into"]
      mod = str(pos[0], "the modifier")
      bad(pos[0], "unknown modifier `#{mod}`", word: mod, from: MODIFIERS) unless MODIFIERS.include?(mod)
      bad(pos[0], "`#{mod}` is held into a field twice") if app.held.any? { |h| h.modifier == mod }
      app.held << Held.new(mod, sym(kw["into"], "into:"), call)
    end

    def read_window(app, call)
      pos, kw = args(call)
      only_keys(call, kw, %w[title width height maximized])
      bad(call, "`window :View, title: \"...\", width: 800, height: 600`") unless pos.size == 1
      full = kw["maximized"]
      bad(full, "maximized: takes true or false") if full && !full.is_a?(Prism::TrueNode) && !full.is_a?(Prism::FalseNode)
      app.window = Window.new(sym(pos[0], "the window view"), kw["title"] ? str(kw["title"], "title:") : app.name,
                              kw["width"] ? int(kw["width"], "width:") : 800, kw["height"] ? int(kw["height"], "height:") : 600, call,
                              full.is_a?(Prism::TrueNode))
    end
  end
end
