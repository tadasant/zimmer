# Executes all registered transcript hooks for a session
# Used by TranscriptPollerService to run hooks after polling transcripts
#
# Usage:
#   executor = TranscriptHooks::Executor.new(
#     session: session,
#     transcript_content: content,
#     new_messages: messages
#   )
#   executor.run_all
#
class TranscriptHooks::Executor
  attr_reader :session, :transcript_content, :new_messages

  # @param parsed_transcript [Array<Hash>, nil] `transcript_content` already parsed, handed
  #   to every hook so that none parses it again
  # @param own_events_only [Boolean] true when `transcript_content` is not the whole
  #   transcript but the end of it, with nothing a fork copied from its source
  def initialize(session:, transcript_content:, new_messages:, parsed_transcript: nil, own_events_only: false)
    @session = session
    @transcript_content = transcript_content
    @new_messages = new_messages
    @parsed_transcript = parsed_transcript
    @own_events_only = own_events_only
  end

  # Run all registered hooks
  # Hooks are run sequentially and errors are logged but don't stop other hooks
  # @return [Array<Hash>] Results with hook name and success/error status
  def run_all
    results = []

    TranscriptHooks::Registry.hooks.each do |hook_class|
      result = run_hook(hook_class)
      results << result
    end

    results
  end

  private

  def run_hook(hook_class)
    hook = hook_class.new(
      session: session,
      transcript_content: transcript_content,
      new_messages: new_messages,
      parsed_transcript: @parsed_transcript,
      own_events_only: @own_events_only
    )

    hook.call
    { hook: hook_class.name, success: true }
  rescue => e
    Rails.logger.error "[TranscriptHooks] Error running #{hook_class.name}: #{e.message}"
    Rails.logger.error e.backtrace&.first(5)&.join("\n")
    { hook: hook_class.name, success: false, error: e.message }
  end
end
