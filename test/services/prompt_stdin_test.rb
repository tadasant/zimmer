# frozen_string_literal: true

require "test_helper"

class PromptStdinTest < ActiveSupport::TestCase
  def spawn_reading(content)
    reader, writer = IO.pipe
    pid = PromptStdin.feed(content) { |stdin| Process.spawn("cat", in: stdin, out: writer) }
    writer.close
    reader.read.tap { Process.wait(pid) }
  ensure
    reader&.close
  end

  test "a real child reads the whole prompt, past the pipe's buffer, without blocking the caller" do
    prompt = "é" * 150_000
    assert_equal prompt.b, Timeout.timeout(10) { spawn_reading(prompt) }.b
  end

  test "no prompt is an empty stdin" do
    assert_equal "", spawn_reading(nil)
  end

  test "closes the read end when the spawn fails" do
    held = nil
    assert_raises(RuntimeError) do
      PromptStdin.feed("x") do |stdin|
        held = stdin
        raise "spawn failed"
      end
    end
    assert held.closed?
  end
end
