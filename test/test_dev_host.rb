# frozen_string_literal: true

require "test_helper"

# `--dev` copies the dev host's interpreter (dev_host.rs) into the store crate; without it the workspace has none.
class TestDevHost < Minitest::Test
  include GpuiTest

  HOST = File.expand_path("../lib/gpui_dsl/dev_host.rs", __dir__)
  COMP = File.expand_path("../lib/gpui_dsl/dev_comp.rs", __dir__)

  def emitter(dev)
    GpuiDsl::Emitter.new(GpuiDsl.compile(INBOX), INBOX, dev: dev)
  end

  def test_dev_emit_includes_the_interpreter
    f = emitter(true).files
    assert_equal File.read(HOST), f["store/src/dev_host.rs"]
    assert_equal File.read(COMP), f["store/src/dev_comp.rs"], "the interpreted components, a child module of dev_host"
    assert_includes f["store/src/dev_host.rs"], "#[path = \"dev_comp.rs\"]\nmod dev_comp;"
    assert_includes f["store/src/lib.rs"], "pub mod dev_host;\npub use dev_host::DevRoot;"
    assert_includes f["store/Cargo.toml"], "serde_json.workspace = true"
    assert_includes f["Cargo.toml"], "serde_json = \"1\""
    assert_includes f["app/src/main.rs"], "DevRoot::new(store.clone(), cx)"
    refute_includes f["store/src/dev.rs"], "pub struct DevRoot"
  end

  def test_non_dev_emit_has_no_interpreter
    f = emitter(false).files
    refute f.key?("store/src/dev_host.rs")
    refute f.key?("store/src/dev_comp.rs")
    refute_includes f["store/src/lib.rs"], "dev_host"
    refute_includes f["store/Cargo.toml"], "serde_json"
    refute_includes f["Cargo.toml"], "serde_json"
  end
end
