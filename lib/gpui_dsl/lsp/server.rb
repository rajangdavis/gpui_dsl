# frozen_string_literal: true

require "r2r_core"
require_relative "../../gpui_dsl"
require_relative "../docs"

module GpuiDsl
  module Lsp
    # `gpui_dsl lsp`: stdio language server for `ui` files and `fragment dsl: :ui` parts
    # (built on R2rCore::Lsp::Server with full-text sync).
    #
    # On each edit it re-checks the enclosing app using open editor buffers and on-disk
    # siblings, publishing the first compiler diagnostic in the file where it occurred.
    # Hover, completion, go-to-definition, and document symbols are served from the last
    # clean parse (state fields, theme tokens, actions, views, components, records, and
    # binding functions). Unsupported requests return nil.
    class Server < R2rCore::Lsp::Server
      def initialize(input, output)
        super
        @roots = {}   # file path => enclosing `ui` root file
        @found = {}   # `ui` root file => current Diagnostic, or nil
        @shown = []   # URIs that last received diagnostics
        @names = {}   # `ui` root file => symbol name => hover/detail string (last clean parse)
        @places = {}  # `ui` root file => symbol name => [file, line, col] (last clean parse)
        @symbols = {} # `ui` root file => SymbolInformation outline (last clean parse)
      end

      # Reader `cache:` hook: yields the open buffer text when available, else reads from disk.
      def statements(path) = yield text_of(File.expand_path(path))

      private

      def respond(method, params)
        case method
        when "initialize"
          super.tap { |answer| answer[:capabilities].merge!(hoverProvider: true, definitionProvider: true, documentSymbolProvider: true,
                                                                completionProvider: { triggerCharacters: ["@", "."] }) }
        when "textDocument/hover" then hover(params)
        when "textDocument/completion" then completion(params)
        when "textDocument/definition" then definition(params)
        when "textDocument/documentSymbol" then @symbols[@roots[uri_to_path(params.dig("textDocument", "uri").to_s)]]
        else super
        end
      end

      # Returns hover info for an app symbol (`@lines.key?` -> `@lines`, `:bump` -> `bump`)
      # or a DSL keyword (`Docs`), or nil.
      def hover(params)
        known, line, col = place(params)
        found = (known && named(known, line, col)) || word_doc(params)
        found && { contents: { kind: "plaintext", value: found } }
      end

      # Looks up DSL keyword docs for a bare call word under the cursor (excluding symbols,
      # `@names`, method calls, and keyword labels). Works without a clean parse.
      def word_doc(params)
        path = uri_to_path(params.dig("textDocument", "uri").to_s)
        line = text_of(path).lines[params.dig("position", "line").to_i].to_s.chomp
        byte = R2rCore::Lsp::Position.from_lsp(line, params.dig("position", "character").to_i)
        col = line.byteslice(0, byte - 1).to_s.scrub.size
        word = line.enum_for(:scan, /[a-z_]+/).map { Regexp.last_match }.find { |m| m.begin(0) <= col && col <= m.end(0) }
        return nil if word.nil? || word.pre_match.match?(/[:@.\w]\z/) || word.post_match.start_with?(":")

        Docs.of(word.to_s)
      end

      # Resolves go-to-definition for app symbols and relative file strings (e.g. `require_relative`).
      def definition(params)
        if (file = file_at(params))
          top = { line: 0, character: 0 }
          return { uri: "file://#{file}", range: { start: top, end: top } }
        end
        _, line, col = place(params)
        file, row, at = line && named(@places[@roots[uri_to_path(params.dig("textDocument", "uri").to_s)]] || {}, line, col)
        return nil unless file

        start = { line: row - 1, character: at }
        { uri: "file://#{file}", range: { start: start, end: start } }
      end

      # Resolves a quoted string under the cursor to an existing sibling file (exact, `.rbst`, or `.rb`).
      def file_at(params)
        path = uri_to_path(params.dig("textDocument", "uri").to_s)
        line = text_of(path).lines[params.dig("position", "line").to_i].to_s.chomp
        byte = R2rCore::Lsp::Position.from_lsp(line, params.dig("position", "character").to_i)
        col = line.byteslice(0, byte - 1).to_s.scrub.size
        name = line.enum_for(:scan, /"([^"]+)"/).map { Regexp.last_match }.find { |m| m.begin(0) <= col && col <= m.end(0) }&.[](1)
        name && [name, "#{name}.rbst", "#{name}.rb"].map { |n| File.expand_path(n, File.dirname(path)) }.find { |f| File.file?(f) }
      end

      # Looks up the identifier at character column `col` of `line` in `table`.
      def named(table, line, col)
        word = line.enum_for(:scan, WORD).map { Regexp.last_match }.find { |m| m.begin(0) <= col && col <= m.end(0) }&.to_s
        word && [word, word.delete_prefix(":"), word[/\A[^.]+/]].filter_map { |w| table[w] }.first
      end

      # Returns completion candidates matching the prefix before the cursor.
      def completion(params)
        known, line, col = place(params)
        return [] unless known

        typed = line[0, col][/[@:]?[\w.]*\z/]
        typed = typed.delete_prefix(":") unless known.keys.any? { |name| name.start_with?(typed) }
        known.select { |name, _| name.start_with?(typed) && name != typed }.map { |name, what| { label: name, detail: what } }
      end

      WORD = /[@:]?[A-Za-z_][\w.]*[?!]?/

      # Returns [known_names, line_text, char_col] for the request position, or nil.
      def place(params)
        path = uri_to_path(params.dig("textDocument", "uri").to_s)
        known = @names[@roots[path]] or return nil
        line = text_of(path).lines[params.dig("position", "line").to_i].to_s.chomp
        byte = R2rCore::Lsp::Position.from_lsp(line, params.dig("position", "character").to_i)
        [known, line, line.byteslice(0, byte - 1).to_s.scrub.size]
      end

      # Builds name => hover/detail string for all declarations in `app`.
      def names(app)
        list = ->(params) { params.map { |name, ty, _| "#{name}: #{ty}" }.join(", ") }
        out = {}
        app.slots.each do |s|
          out["@#{s.name}"] = "#{s.token ? "theme #{s.token}" : s.kind} #{s.name}: #{s.ty}"
          out[":#{s.name}"] = out["@#{s.name}"] if s.token
        end
        app.actions.each_value { |a| out[a.name.to_s] = "action #{a.name}(#{list.(a.params)})" }
        app.views.each_value { |v| out[v.name.to_s] = "view #{v.name}#{" (row: #{v.row_list})" if v.kind == :row}" }
        app.components.each_value { |c| out[c.snake] = "component #{c.name}(#{list.(c.props)})" }
        app.records.each_value { |r| out[r.name.to_s] = "record #{r.name}(#{list.(r.fields.map { |f| [f.name, f.ty] })})" }
        app.bindings.each_value do |b|
          out[b.module_name] = "bindings #{b.module_name}: #{b.fns.keys.join(", ")}"
          b.fns.each_value { |f| out["#{b.module_name}.#{f.name}"] = "#{b.module_name}.#{f.name}(#{list.(f.params)})#{" -> #{f.returns}" if f.returns}" }
        end
        out
      end

      # Builds name => [file, line (1-based), column (0-based)] for all app and binding declarations.
      def places(app, root)
        at = lambda do |node|
          loc = node.location
          [File.expand_path(SOURCES[loc.send(:source)] || root), loc.start_line, loc.start_column]
        end
        out = {}
        app.slots.each do |s|
          next unless s.node

          out["@#{s.name}"] = at.(s.node)
          out[":#{s.name}"] = out["@#{s.name}"] if s.token
        end
        app.actions.each_value { |a| out[a.name.to_s] = at.(a.node) }
        app.views.each_value { |v| out[v.name.to_s] = at.(v.node) }
        app.components.each_value { |c| out[c.snake] = at.(c.node) unless c.library }
        app.records.each_value { |r| out[r.name.to_s] = at.(r.node) }
        app.bindings.each_value do |b|
          next unless b.path

          out[b.module_name] = [File.expand_path(b.path), 1, 0]
          b.fns.each_value { |f| out["#{b.module_name}.#{f.name}"] = at.(f.node) }
        end
        out
      end

      # Builds the full app symbol outline as a flat pre-order list of SymbolInformation entries
      # grouped by file-path namespaces (`containerName` joined by `/`, `""` at the root).
      # When a sibling compose file includes this app (R2rCore::Compose.outline_beside), the
      # composition is the root namespace and other parts appear as module entries (kind 2).
      def symbols(app, root, files)
        spot = ->(file, row, col) { { uri: "file://#{file}", range: { start: { line: row - 1, character: col }, end: { line: row - 1, character: col } } } }
        dir = File.dirname(root)
        whole = R2rCore::Compose.outline_beside(root)
        base = whole ? whole[:name] : ""
        mine = whole ? whole[:parts].find { |_, file, _| file == root }[0] : app.name.to_s
        top = whole ? "#{base}/#{mine}" : mine
        out = [{ name: mine, kind: 3, location: spot.(root, 1, 0), containerName: base }]
        space = { root => top }
        (files - [root]).each do |file|
          rel = file.start_with?("#{dir}/") ? file.delete_prefix("#{dir}/") : File.basename(file)
          parts = rel.sub(/\.\w+\z/, "").split("/")
          space[file] = parts.each_with_index.reduce(top) do |full, (part, i)|
            known = out.find { |s| s[:kind] == 3 && s[:containerName] == full && s[:name] == part }
            out << (known = { name: part, kind: 3, location: spot.(file, 1, 0), containerName: full }) unless known
            known[:location] = spot.(file, 1, 0) if i == parts.size - 1
            "#{full}/#{part}"
          end
        end
        declared = app.slots.select(&:node).map { |s| [(s.token || s.kind).to_s, s.name, s.token ? 14 : 8, s.node] } +
                   app.records.each_value.map { |r| ["record", r.name, 23, r.node] } +
                   app.actions.each_value.map { |a| ["action", a.name, 12, a.node] } +
                   app.held.to_a.map { |h| ["held", h.modifier, 20, h.node] } +
                   app.keys.map { |k| ["key", "#{k.keystroke} #{k.action}", 20, k.node] } +
                   (app.typed ? [["typed", app.typed.action, 20, app.typed.node]] : []) +
                   app.views.each_value.map { |v| ["view", v.name, 5, v.node] } +
                   app.components.each_value.reject(&:library).map { |c| ["component", c.name, 5, c.node] } +
                   app.laws.map { |l| ["law", l.arguments&.arguments&.first.then { |n| n.respond_to?(:unescaped) ? n.unescaped : "" }, 12, l] }
        placed = declared.map do |word, name, kind, node|
          loc = node.location
          [File.expand_path(SOURCES[loc.send(:source)] || root), loc.start_line, loc.start_column, word, name, kind]
        end
        own = placed.sort_by { |file, row, col, *| [files.index(file) || files.size, row, col] }.map do |file, row, col, word, name, kind|
          { name: "#{word} #{name}", kind: kind, location: spot.(file, row, col), containerName: space[file] || top }
        end
        inner, own = out.drop(1).group_by { |s| s[:containerName] }, own.group_by { |s| s[:containerName] }
        walk = ->(s, full) { [s] + inner[full].to_a.flat_map { |k| walk.(k, "#{full}/#{k[:name]}") } + own[full].to_a }
        tree = walk.(out[0], top)
        return tree unless whole

        rows = whole[:parts].flat_map do |part, file, line|
          next tree if file == root

          [{ name: part, kind: 2, location: file ? spot.(file, 1, 0) : spot.(whole[:path], line, 0), containerName: base }]
        end
        [{ name: base, kind: 3, location: spot.(whole[:path], 1, 0), containerName: "" }] + rows
      end

      # Re-checks the enclosing app on any document change and republishes diagnostics.
      def check(uri, text)
        return if text.nil?

        @documents[uri] = text
        path = uri_to_path(uri)
        root = @roots[path] ||= root_of(path)
        @found[root] = problem(root) if root
        publish_all
      end

      # No quick fixes yet.
      def analyse(_uri, _text) = nil

      def publish_all
        by_path = @found.values.compact.group_by(&:path)
        open = @documents.to_h { |uri, _| [uri_to_path(uri), uri] }
        told = by_path.keys.map { |path| open[path] || "file://#{path}" }
        (@documents.keys | @shown | told).each do |uri|
          path = uri_to_path(uri)
          publish(uri, by_path[path].to_a.map { |diagnostic| diagnostic.to_lsp(text_of(path)) })
        end
        @shown = told
      end

      def text_of(path)
        open = @documents.find { |uri, _| uri_to_path(uri) == path }
        open ? open[1] : File.read(path, encoding: "UTF-8")
      end

      def ui?(path) = R2rCore::Dialects.root_of(text_of(path)) == :ui

      # Finds the enclosing `ui` root file for `path` (itself, or the nearest ancestor `ui` file requiring it).
      def root_of(path)
        return path if ui?(path)

        dir = File.dirname(path)
        loop do
          found = Dir.glob(File.join(dir, "*.rbst")).sort.find { |file| ui?(file) && parts(file)[path] }
          return found if found

          up = File.dirname(dir)
          return nil if up == dir

          dir = up
        end
      end

      # Returns the map of files included by `root`, up to the first parse error.
      def parts(root)
        reader = Reader.new(root, cache: self)
        reader.read
        reader.included
      rescue CompileError
        reader.included || {}
      end

      # Checks `root` and refreshes symbol tables on success, or returns a Diagnostic for the
      # first CompileError ("FILE:LINE:COL: message", column in bytes, spanned to line end).
      def problem(root)
        SOURCES.clear
        reader = Reader.new(root, cache: self)
        app = reader.read
        Analyzer.new(app, root).run
        @names[root] = names(app)
        @places[root] = places(app, root)
        @symbols[root] = symbols(app, root, reader.included.keys)
        nil
      rescue CompileError => e
        file, line, col, message = e.message.match(/\A(.+?):(\d+):(\d+): (.*)\z/m)&.captures
        return R2rCore::Diagnostic.new(path: root, message: e.message) unless file

        file = File.expand_path(file)
        text = text_of(file).lines[line.to_i - 1].to_s.chomp
        col = text.byteslice(0, col.to_i - 1).to_s.scrub.size + 1
        R2rCore::Diagnostic.new(path: file, line: line.to_i, col: col, end_line: line.to_i, end_col: [text.size + 1, col + 1].max,
                                message: message)
      end
    end
  end
end
