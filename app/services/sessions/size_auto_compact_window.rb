# frozen_string_literal: true

module Sessions
  # Gives a Claude Code session a larger auto-compact window when its instruction files
  # would take too much of the default one.
  #
  # Claude Code re-sends the instruction files after every compaction. When they are a
  # large share of the window, little is left to work in, the context refills within a few
  # turns, and the CLI ends the turn with "Autocompact is thrashing"
  # (ProcessLifecycleManager#handle_compaction_thrashing recovers that turn). The size is
  # readable before the process starts, so the window is set to match it: the default,
  # plus whatever the files take beyond ALLOWANCE_TOKENS.
  #
  # ProcessLifecycleManager#spawn calls this before every new turn's process, so an
  # existing session is sized at its next turn.
  #
  # It leaves alone:
  # - a session whose window is not Session::DEFAULT_AUTO_COMPACT_WINDOW;
  # - a session whose window was already set once, here, by a person or agent through
  #   Sessions::UpdateAutoCompactWindow, or by thrash recovery (SET_BY_KEY says which), so
  #   putting one back to the default sticks;
  # - Codex and Pi, which ignore the value.
  #
  # A window of exactly the default passed when a session is created looks the same as one
  # nobody passed, so it is sized too.
  class SizeAutoCompactWindow
    # Session metadata: what last set the window.
    SET_BY_KEY = "auto_compact_window_set_by"

    # Claude's tokenizer is not available offline. Four bytes a token is close for English
    # prose and Markdown.
    BYTES_PER_TOKEN = 4

    # Instruction tokens the default window has room for.
    ALLOWANCE_TOKENS = 25_000

    # Windows are rounded up to a multiple of this.
    STEP_TOKENS = 50_000

    # The window a session needs in a working directory. Never raises: a directory that
    # cannot be read gets the default.
    #
    # @param working_directory [String]
    # @return [Integer] tokens, from the default up to Session::MAX_AUTO_COMPACT_WINDOW
    def self.window_for(working_directory)
      window_for_tokens(instruction_tokens(working_directory))
    rescue StandardError => e
      Rails.logger.warn("[SizeAutoCompactWindow] Could not measure instruction files: #{e.class}: #{e.message}")
      Session::DEFAULT_AUTO_COMPACT_WINDOW
    end

    def self.instruction_tokens(working_directory)
      ClaudeInstructionFiles.bytes(working_directory) / BYTES_PER_TOKEN
    end

    def self.window_for_tokens(tokens)
      extra = [ tokens - ALLOWANCE_TOKENS, 0 ].max
      steps = (extra / STEP_TOKENS.to_f).ceil
      [ Session::DEFAULT_AUTO_COMPACT_WINDOW + steps * STEP_TOKENS, Session::MAX_AUTO_COMPACT_WINDOW ].min
    end

    # Whether this session's window is still the default nobody chose.
    def self.applies_to?(session)
      session.agent_runtime == RuntimeRegistry::CLAUDE_CODE_BUNDLE.runtime &&
        session.auto_compact_window == Session::DEFAULT_AUTO_COMPACT_WINDOW &&
        session.metadata&.dig(SET_BY_KEY).blank?
    end

    # Best effort: sizing must never cost a session its turn, so any failure is logged and
    # the session keeps its window. That includes a lost database connection: if it is
    # still down, the caller's own next write finds out.
    #
    # @param session [Session]
    # @param working_directory [String]
    # @return [Integer] the session's window
    def self.call(session:, working_directory:)
      return session.auto_compact_window unless applies_to?(session)

      tokens = instruction_tokens(working_directory)
      window = window_for_tokens(tokens)
      raise_window(session, window, tokens) if window > session.auto_compact_window
      session.auto_compact_window
    rescue StandardError => e
      # A write that rolled back can leave the new window on the record. Only the default
      # is ever raised, so that is what is stored.
      session.auto_compact_window = Session::DEFAULT_AUTO_COMPACT_WINDOW
      session.clear_attribute_changes([ "auto_compact_window" ])
      Rails.logger.warn("[SizeAutoCompactWindow] Session #{session.id} keeps its window: #{e.class}: #{e.message}")
      session.auto_compact_window
    end

    def self.raise_window(session, window, tokens)
      session.with_lock do
        # Read again under the lock: a person may have just set it.
        next unless applies_to?(session)

        old_window = session.auto_compact_window
        session.update!(auto_compact_window: window)
        session.merge_metadata!(SET_BY_KEY => "instruction_files")
        session.logs.create!(
          content: "Context window raised (#{old_window} → #{window}): this session's instruction files are about " \
            "#{tokens.to_fs(:delimited)} tokens, and Claude Code loads them again after every compaction",
          level: "info"
        )
      end
    end
    private_class_method :raise_window
  end
end
