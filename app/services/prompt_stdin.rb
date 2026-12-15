# frozen_string_literal: true

# Hands a prompt to a CLI on its stdin instead of in its argv.
#
# An argv is public inside a container: any process can read another's with `ps`, whatever
# uid it runs as. A prompt can hold anything a person or an agent wrote, so it goes
# through a pipe only the child can read.
#
# A pipe rather than a file, because Claude Code's stream-json reader takes nothing from a
# regular file and exits 0. The write happens on a thread: a payload larger than the pipe's
# buffer (~64KB) would otherwise block the caller until the child drains it.
module PromptStdin
  module_function

  # @param content [String, nil] nil gives the child an empty stdin
  # @yieldparam stdin [IO, String] what to pass as Process.spawn's `in:`
  # @return whatever the block returns
  def feed(content)
    return yield(File::NULL) if content.nil?

    reader, writer = IO.pipe
    result = yield(reader)
    Thread.new(writer) do |pipe|
      pipe.write(content)
    rescue Errno::EPIPE, IOError
      # The child exited or closed stdin before reading it all.
    ensure
      pipe.close unless pipe.closed?
    end
    result
  rescue StandardError
    writer&.close unless writer&.closed?
    raise
  ensure
    # The child holds its own copy of the read end.
    reader&.close unless reader&.closed?
  end
end
