# frozen_string_literal: true

require "test_helper"

# `--dev`: the compiled app also exposes its state, actions, bindings and components by name (the dev host interprets
# view bodies against them). Without it the workspace is what it was (test_golden pins the bytes).
class TestDevReflection < Minitest::Test
  include GpuiTest

  MACROCOSM = File.expand_path("../../macrocosm_gpui/macrocosm.rbst", ROOT)

  # What `dev: true` adds or changes: the reflection files and the three files that mount or list them.
  DEV_NEW = %w[state/src/dev_val.rs state/src/dev.rs store/src/dev.rs store/src/dev_host.rs store/src/dev_comp.rs].freeze
  DEV_EDITED = %w[state/src/lib.rs store/src/lib.rs app/src/main.rs Cargo.toml store/Cargo.toml].freeze

  def emitters(path)
    program = GpuiDsl.compile(path)
    [GpuiDsl::Emitter.new(program, path), GpuiDsl::Emitter.new(program, path, dev: true), program.app]
  end

  def sample_apps = [INBOX, MACROCOSM].select { |p| File.file?(p) }

  def test_the_sample_apps_exist
    assert_includes sample_apps, INBOX
    # The sibling project is absent from a tree holding gpui_dsl alone (a projected hook run).
    skip "no macrocosm_gpui beside gpui_dsl" unless File.file?(MACROCOSM)
    assert_includes sample_apps, MACROCOSM, "macrocosm_gpui/macrocosm.rbst is the dev host's first target"
  end

  def test_reflection_names_every_slot_action_binding_and_component
    sample_apps.each do |path|
      _, on, app = emitters(path)
      f = on.files
      state = f["state/src/dev.rs"]
      store = f["store/src/dev.rs"]
      assert_includes state, "pub fn dev_get(&self, name: &str) -> Option<Val> {", path
      assert_includes state, "pub fn dev_keys(&self, list: &str) -> Vec<Val> {", path
      assert_includes state, "pub fn dev_item(&self, list: &str, key: &Val, field: &str) -> Option<Val> {", path
      app.slots.reject { |s| s.kind == :list }.each { |s| assert_includes state, "\"#{s.name}\" => Some(", "#{path}: slot #{s.name}" }
      app.lists.each do |l|
        assert_includes state, "\"#{l.name}\" => self.#{l.name}.keys()", "#{path}: keys of #{l.name}"
        app.records[l.ty.name].fields.each { |fl| assert_includes state, "\"#{fl.name}\" => Some(", "#{path}: #{l.name}.#{fl.name}" }
      end
      assert_includes store, "pub fn dev_act(&mut self, name: &str, args: &[Val], cx: &mut Context<Self>) -> Result<(), String> {", path
      app.actions.each_value do |a|
        assert_includes store, "\"#{a.name}\" => {", "#{path}: action #{a.name}"
        assert_includes store, "self.#{a.name}(#{a.params.each_index.map { |i| "a#{i}, " }.join}cx);", "#{path}: runs #{a.name} through the Store"
        assert_includes store, "action `#{a.name}` takes #{a.params.size} argument(s), got {}"
      end
      assert_includes store, "pub fn dev_call(name: &str, args: &[Val]) -> Result<Val, String> {", path
      app.bindings.each_value do |b|
        b.fns.each_value do |fn|
          assert_includes store, "\"#{b.module_name}.#{fn.name}\" => {", "#{path}: binding #{b.module_name}.#{fn.name}"
          assert_includes store, "#{b.wrapper(fn)}(", "#{path}: calls the wrapper the views call"
        end
      end
      assert_includes store, "pub fn dev_component(name: &str,", path
      on.used_components.each do |c|
        assert_includes store, "\"#{c.snake}\" => {", "#{path}: component #{c.snake}"
        assert_includes store, "#{c.name}::new(emit, cx)", "#{path}: made the way a view site makes it"
        assert_includes f["store/src/#{c.snake}.rs"], "pub fn dev_sync(&mut self, __props: &[(String, Val)], cx: &mut Context<Self>)", path
        c.props.each { |pn, _, _| assert_includes f["store/src/#{c.snake}.rs"], "\"#{pn}\" => {", "#{path}: #{c.snake} prop #{pn}" }
      end
      assert_includes f["store/src/dev_host.rs"], "dev host: waiting for views"
      assert_includes store, "pub const DEV_APP_DIR: &str ="
      assert_includes f["state/src/dev_val.rs"], "pub enum Val {\n    I(i64),\n    F(f64),\n    B(bool),\n    S(String),\n    L(Vec<Val>),\n}"
      assert_includes f["app/src/main.rs"], "std::env::var(\"GPUI_DSL_DEV\").as_deref() == Ok(\"1\")"
    end
  end

  def test_dev_set_reaches_every_scalar_field_through_the_bound_setter
    sample_apps.each do |path|
      off, on, app = emitters(path)
      store = on.files["store/src/dev.rs"]
      assert_includes store, "pub fn dev_set(&mut self, field: &str, v: Val, cx: &mut Context<Self>) -> Result<(), String> {", path
      fields = app.slots.select { |s| s.kind == :field }
      refute_empty fields, path
      fields.each do |s|
        assert_includes store, "\"#{s.name}\" => {\n                let a = ", "#{path}: dev_set arm for #{s.name}"
        assert_includes store, "self.__set_#{s.name}(a, cx);", "#{path}: #{s.name} goes through the bound setter"
        assert_includes on.files["state/src/lib.rs"], "pub fn __set_#{s.name}(&mut self, v: ", "#{path}: state setter for #{s.name}"
        assert_includes on.files["store/src/lib.rs"], "pub fn __set_#{s.name}(&mut self, v: ", "#{path}: store setter for #{s.name}"
      end
      app.slots.select { |s| s.kind != :field }.each { |s| refute_includes store, "self.__set_#{s.name}(a, cx);", "#{path}: #{s.name} is not a scalar field" }
      refute_includes off.files["store/src/lib.rs"], "dev_set", path
    end
  end

  def test_without_dev_only_the_bound_fields_have_setters
    sample_apps.each do |path|
      off, _, app = emitters(path)
      program = GpuiDsl.compile(path)
      app.slots.select { |s| s.kind == :field }.each do |s|
        has = off.files["state/src/lib.rs"].include?("pub fn __set_#{s.name}(")
        assert_equal program.setters.include?(s), has, "#{path}: __set_#{s.name}"
      end
    end
  end

  def test_macrocosm_binding_and_component_reflect
    skip "no macrocosm_gpui here" unless File.file?(MACROCOSM)
    _, on, app = emitters(MACROCOSM)
    refute_empty app.bindings, "macrocosm declares bindings"
    refute_empty on.used_components, "macrocosm uses components"
    assert_includes on.files["store/src/dev.rs"], "\"Meris.knob\" => {"
    assert_includes on.files["store/src/dev.rs"], "\"knob\" => {"
  end

  def test_without_dev_the_workspace_is_unchanged
    sample_apps.each do |path|
      off, on, = emitters(path)
      plain = off.files
      DEV_NEW.each { |k| refute plain.key?(k), "#{path}: #{k} only with --dev" }
      refute_includes plain["app/src/main.rs"], "GPUI_DSL_DEV"
      refute_includes plain["state/src/lib.rs"], "mod dev"
      refute_includes plain["store/src/lib.rs"], "pub mod dev;"
      assert_equal plain, GpuiDsl::Emitter.new(GpuiDsl.compile(path), path, dev: false).files
      # With dev on, only the reflection files, the three that mount them and the components' modules differ.
      dev = on.files
      changed = (dev.keys | plain.keys).select { |k| plain[k] != dev[k] } - DEV_NEW
      comps = on.used_components.map { |c| "store/src/#{c.snake}.rs" }
      assert_equal (DEV_EDITED + comps).sort, changed.sort, path
    end
  end
end
