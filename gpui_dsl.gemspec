# frozen_string_literal: true

require_relative "lib/gpui_dsl/version"

Gem::Specification.new do |spec|
  spec.name = "gpui_dsl"
  spec.version = GpuiDsl::VERSION
  spec.authors = ["rajangdavis"]
  spec.summary = "Write gpui apps as strict Ruby; the compiler derives the entities, subscriptions and guards."
  # The compiler is AGPL-3.0-only; RUNTIME-EXCEPTION lets the apps it generates use any license.
  spec.license = "AGPL-3.0-only"
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["{exe,lib}/**/*", "README.md", "LICENSE*", "RUNTIME-EXCEPTION"].select { |f| File.file?(f) }
  spec.bindir = "exe"
  spec.executables = ["gpui_dsl"]
  spec.require_paths = ["lib"]
  spec.add_dependency "prism", "~> 1.9"
  spec.add_dependency "r2r-core", "~> 0.1"
  spec.add_dependency "r2r-laws", "~> 0.1"
end
