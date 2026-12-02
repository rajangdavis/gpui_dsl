# frozen_string_literal: true

require "test_helper"
require "fileutils"

# Every emitted file of each example, byte for byte. `make golden` rewrites them after an intended change.
class TestGolden < Minitest::Test
  include GpuiTest

  def test_inbox
    files = GpuiDsl::Emitter.new(GpuiDsl.compile(INBOX), INBOX).files
    dir = File.join(ROOT, "test/golden/inbox")
    if ENV["GOLDEN"] == "update"
      FileUtils.rm_rf(dir)
      files.each do |rel, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
        File.binwrite(File.join(dir, rel), text)
      end
      return
    end
    on_disk = Dir.glob("**/*", base: dir).select { |f| File.file?(File.join(dir, f)) }.sort
    assert_equal on_disk, files.keys.sort, "the emitted file set differs from test/golden/inbox (make golden)"
    files.each { |rel, text| assert_equal File.binread(File.join(dir, rel)), text, "#{rel} differs from its golden (make golden)" }
  end
end
