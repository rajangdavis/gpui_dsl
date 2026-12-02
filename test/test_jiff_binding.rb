# frozen_string_literal: true

require "test_helper"

# Shared vetted UI-safe jiff binding (r2r-core/lib/r2r_core/bindings/jiff_ui.rb) via `use_bindings :jiff`.
class TestJiffBinding < Minitest::Test
  include GpuiTest

  def test_use_bindings_jiff_resolves_shared_kernel_binding_without_local_bindings_dir
    Dir.mktmpdir do |dir|
      main = File.join(dir, "clock.rbst")
      File.write(main, <<~'RUBY')
        ui "clock" do
          use_bindings :jiff

          state do
            field :fixed_ms, :i64, default: 1704067200000
            field :stamp, :string, default: ""
            field :zoned, :string, default: ""
            field :next_day, :string, default: ""
            field :tz_ok, :bool, default: false
          end

          action :refresh do
            ms = Jiff.clock_ms(@fixed_ms)
            @stamp = Jiff.format_timestamp_rfc3339(ms)
            @zoned = Jiff.zoned_iso(ms, "UTC")
            @next_day = Jiff.date_add_days("2024-02-28", 1)
            @tz_ok = Jiff.valid_timezone("UTC")
          end

          view :Main do
            text @stamp
          end

          window :Main
        end
      RUBY

      program = GpuiDsl.compile(main)
      files = GpuiDsl::Emitter.new(program, main).files

      assert_includes files["Cargo.toml"], 'jiff = "0.2"'
      assert_includes files["state/Cargo.toml"], "jiff.workspace = true"

      state_rs = files["state/src/lib.rs"]
      assert_includes state_rs, "pub fn jiff_clock_ms(fixed_ms: i64) -> i64"
      assert_includes state_rs, "pub fn jiff_format_timestamp_rfc3339(ms: i64) -> String"
      assert_includes state_rs, "pub fn jiff_zoned_iso(ms: i64, tz: &str) -> String"
      assert_includes state_rs, "pub fn jiff_date_add_days(iso_date: &str, days: i64) -> String"
      assert_includes state_rs, "pub fn jiff_valid_timezone(name: &str) -> bool"
      assert_includes state_rs, "mod binding_examples {"
      assert_includes state_rs, "fn jiff_clock_ms_example_1()"
      assert_includes state_rs, "fn jiff_format_timestamp_rfc3339_example_"
    end
  end

  def test_law_calling_jiff_clock_ms_and_format_timestamp_rfc3339_emits_cleanly
    Dir.mktmpdir do |dir|
      main = File.join(dir, "clock_law.rbst")
      File.write(main, <<~'RUBY')
        ui "clock_law" do
          use_bindings :jiff

          state do
            field :label, :string, default: ""
          end

          action :stamp_epoch do
            @label = Jiff.format_timestamp_rfc3339(Jiff.clock_ms(1704067200000))
          end

          law :deterministic_clock do
            stamp_epoch
            ms = Jiff.clock_ms(1704067200000)
            @label == Jiff.format_timestamp_rfc3339(ms)
          end

          view :Main do
            text @label
          end

          window :Main
        end
      RUBY

      program = GpuiDsl.compile(main)
      state_rs = GpuiDsl::Emitter.new(program, main).files["state/src/lib.rs"]
      assert_includes state_rs, "jiff_clock_ms(1704067200000i64)"
      assert_includes state_rs, "jiff_format_timestamp_rfc3339("
      assert_includes state_rs, "fn deterministic_clock("
    end
  end

  def test_local_bindings_jiff_rb_overrides_shared_kernel_binding
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "bindings"))
      File.write(File.join(dir, "bindings", "jiff.rb"), <<~'RUBY')
        module Jiff
          extend T::Sig
          extend GpuiDsl::BindingDsl

          rust 'String::from("LOCAL_OVERRIDE")'
          sig { params(ms: I64).returns(String) }
          def self.custom_stamp(ms) = "LOCAL_OVERRIDE"

          example :custom_stamp, 0, expect: "LOCAL_OVERRIDE"
        end
      RUBY

      main = File.join(dir, "override.rbst")
      File.write(main, <<~'RUBY')
        ui "override" do
          use_bindings :jiff

          state do
            field :label, :string, default: ""
          end

          action :mark do
            @label = Jiff.custom_stamp(0)
          end

          view :Main do
            text @label
          end

          window :Main
        end
      RUBY

      program = GpuiDsl.compile(main)
      files = GpuiDsl::Emitter.new(program, main).files
      state_rs = files["state/src/lib.rs"]

      assert_includes state_rs, "pub fn jiff_custom_stamp(ms: i64) -> String"
      refute_includes state_rs, "pub fn jiff_clock_ms("
      refute_includes files["Cargo.toml"], 'jiff = "0.2"'
    end
  end
end
