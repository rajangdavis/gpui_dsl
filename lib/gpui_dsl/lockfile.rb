# frozen_string_literal: true

require "fileutils"
require "open3"

module GpuiDsl
  # The vetted dependency set: one Cargo.lock that resolves every crate the emitter can declare (`make vet-lock`
  # makes it from the inbox example, which uses all of them). A workspace is pinned to a copy of it: cargo drops
  # what this app does not use and adds the app's own path crates, keeping every locked version; a registry
  # package the vetted set lacks is refused. cargo then runs with --locked, so a build uses exactly the versions
  # this compiler was tested and audited with. Adapted from clap_dsl's lib/clap_dsl/lockfile.rb.
  module Lockfile
    KEYS = %w[name version source checksum dependencies].freeze

    module_function

    # Pins the workspace in `dir` to `vetted`. Needs cargo; nothing is fetched while the vetted set covers the app.
    # An unchanged lock keeps its mtime.
    def pin(dir, vetted)
      lock = File.join(dir, "Cargo.lock")
      before = File.exist?(lock) ? [File.binread(lock), File.mtime(lock)] : nil
      FileUtils.cp(vetted, lock)
      _, err, st = Open3.capture3("cargo", "metadata", "--format-version", "1", "--manifest-path", File.join(dir, "Cargo.toml"))
      raise CompileError, "cargo metadata failed in #{dir}:\n#{err}" unless st.success?

      File.utime(before[1], before[1], lock) if before && before[0] == File.binread(lock)
      extra = outside(File.read(lock), File.read(vetted))
      return if extra.empty?

      raise CompileError, "#{lock} needs #{extra.join(', ')}, which the vetted set (#{vetted}) does not have; rerun make vet-lock"
    end

    # The registry packages in `lock` that are not in `vetted` (same name, version, source and checksum), as
    # "name version". The workspace's own crates are path packages, with no source, and are not counted.
    def outside(lock, vetted)
      id = ->(p) { p.values_at("name", "version", "source", "checksum") }
      have = parse(vetted).map(&id)
      parse(lock).select { |p| p["source"] && !have.include?(id.call(p)) }.map { |p| "#{p['name']} #{p['version']}" }
    end

    # The packages of a Cargo.lock: each its keys as strings, `dependencies` a list of labels ("name",
    # "name version" or "name version (source)").
    def parse(text)
      text.split(/^\[\[package\]\]\n/).drop(1).map do |b|
        pkg = { "dependencies" => [] }
        b.scan(/^(\w+) = (?:"([^"]*)"|\[\n((?: "[^"]*",\n)*)\])\n/) do |key, str, list|
          raise CompileError, "Cargo.lock: unexpected key #{key}" unless KEYS.include?(key)

          pkg[key] = list ? list.scan(/"([^"]*)"/).flatten : str
        end
        raise CompileError, "Cargo.lock: unreadable package block:\n#{b}" unless b.gsub(/^\s*$\n?/, "").lines.size == expected_lines(pkg)

        pkg
      end
    end

    def expected_lines(pkg) = pkg.size - 1 + (pkg["dependencies"].empty? ? 0 : pkg["dependencies"].size + 2)
  end
end
