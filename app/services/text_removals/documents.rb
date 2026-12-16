# frozen_string_literal: true

require "find"
require "zstd-ruby"

module TextRemovals
  # Every place one session's text is kept, one at a time, each readable and writable.
  #
  # A place this does not reach is named in docs/operate/removing-text.md and on the page
  # that previews a removal. Adding a table that stores what a session said means adding
  # it here.
  class Documents
    # +key+ finds the place again (a TextRemoval's locators hold it); +label+ is for people.
    Document = Struct.new(:key, :label, :json_lines, :reader, :writer, :loaded, keyword_init: true) do
      def text = @text ||= loaded || reader.call

      def write(text)
        writer.call(text)
        @text = self.loaded = nil
      end

      def main_transcript? = key == MAIN
    end

    MAIN = "transcript"

    # Rows that belong to a session, and their columns that can hold what was said in it.
    ROWS = {
      "Log" => %w[content],
      "EnqueuedMessage" => %w[content goal source_context],
      "HumanMessage" => %w[content provenance],
      "Elicitation" => %w[message context requested_schema meta response_content],
      "SessionStatusSummary" => %w[summary error],
      "SessionConversationText" => %w[content],
      "SessionEvent" => %w[data],
      "LiveBackgroundResult" => %w[message],
      "OutcomeAnalysis" => %w[root notes],
      "WorkflowRun" => %w[input resolved]
    }.freeze

    SESSION_COLUMNS = %w[title prompt goal session_notes custom_metadata source_context metadata].freeze

    # Where the session's files are and what runtime conversation it resumes. Rewriting
    # one would strand the session, so they are left alone.
    KEPT_METADATA = %w[clone_path working_directory session_id process_identity].freeze

    ROW_BATCH = 200

    # Larger than any transcript seen. Read whole, so it bounds memory.
    MAX_FILE_BYTES = 128.megabytes
    MAX_FILES = 4_000
    # Credentials, installed code, and version control, none of which is a record of
    # what was said.
    SKIPPED_NAMES = %w[.credentials.json .git node_modules vendor plugins skills].freeze

    attr_reader :unscanned

    def initialize(session)
      @session = session
      @unscanned = []
    end

    # The main transcript first: it is the place most likely to still be there later, so
    # it is where a locator should point.
    def each(&block)
      return enum_for(:each) unless block

      @unscanned = []
      yield transcript
      subagents(&block)
      session_columns(&block)
      rows(&block)
      browser_calls(&block)
      jobs(&block)
      files(&block)
    end

    def find(key)
      each { |document| return document if document.key == key }
      nil
    end

    # The pre-chunk copy of the transcript, which the chunk table replaced and which is
    # kept only until its backfill empties it. Emptied rather than edited.
    def drop_legacy_transcript!
      return unless Session.where(id: @session.id).where("transcript_byte_size > 0").exists?

      Session.where(id: @session.id).where.not(transcript: nil).update_all(transcript: nil)
    end

    private

    def transcript
      Document.new(key: MAIN, label: "Transcript", json_lines: true,
        reader: -> { self.class.text(Session.normalize_transcript(Session.find(@session.id).transcript)) },
        writer: ->(text) { Session.find(@session.id).update!(transcript: text) })
    end

    def subagents
      @session.subagent_transcripts.order(:id).pluck(:id).each do |id|
        rows = SubagentTranscript.where(id: id)
        # `updated_at` is what TranscriptCopier and the archive decide "changed" by.
        yield column(rows, "SubagentTranscript/#{id}", "transcript", "Subagent transcript", json_lines: true, touch: true)
        yield column(rows, "SubagentTranscript/#{id}", "description", "Subagent description", touch: true)
      end
    end

    def session_columns
      rows = Session.where(id: @session.id)
      SESSION_COLUMNS.each do |name|
        yield column(rows, "Session", name, "Session #{name.humanize(capitalize: false)}", keep: name == "metadata" ? KEPT_METADATA : [])
      end
      # Built from the title, and a URL, so a marker does not belong in it.
      yield Document.new(key: "Session.slug", label: "Session slug", json_lines: false,
        reader: -> { self.class.text(rows.pick(:slug)) },
        writer: ->(_text) { rows.update_all(slug: "session-#{@session.id}-#{SecureRandom.hex(3)}") })
    end

    def rows
      ROWS.each do |name, columns|
        model = name.constantize
        # Read in batches: a long session has thousands of log rows.
        model.where(session_id: @session.id).in_batches(of: ROW_BATCH) do |batch|
          batch.order(:id).pluck(:id, *columns).each do |id, *values|
            columns.zip(values) do |attribute, value|
              next if value.blank?

              document = column(model.where(id: id), "#{name}/#{id}", attribute, "#{name.underscore.humanize} #{attribute.humanize(capitalize: false)}")
              document.loaded = document.json_lines ? JSON.generate(value) : self.class.text(value)
              yield document
            end
          end
        end
      end
    end

    def browser_calls
      BrowserToolCall.where(browser_link_id: BrowserLink.where(session_id: @session.id).select(:id)).order(:id).pluck(:id).each do |id|
        %w[arguments result error].each { |name| yield column(BrowserToolCall.where(id: id), "BrowserToolCall/#{id}", name, "Browser tool call #{name}") }
      end
    end

    # A prompt travels to its turn as a job argument, and GoodJob keeps finished jobs.
    def jobs
      owned = GoodJob::Job.where("serialized_params -> 'arguments' ->> 0 = ?", @session.id.to_s)
      owned.pluck(:id).each do |id|
        %w[serialized_params error].each { |name| yield column(GoodJob::Job.where(id: id), "GoodJob::Job/#{id}", name, "Background job #{name.humanize(capitalize: false)}") }
        GoodJob::Execution.where(active_job_id: id).pluck(:id).each do |execution|
          %w[serialized_params error].each do |name|
            yield column(GoodJob::Execution.where(id: execution), "GoodJob::Execution/#{execution}", name, "Background job run #{name.humanize(capitalize: false)}")
          end
        end
      end
    end

    # Written with `update_all`: several of these rows are read-only to the app, and none
    # of their callbacks should read a removal as something that happened in the session.
    def column(rows, key, name, label, json_lines: false, touch: false, keep: [])
      json = %i[json jsonb].include?(rows.klass.type_for_attribute(name).type)
      Document.new(key: "#{key}.#{name}", label: label, json_lines: json || json_lines,
        reader: lambda {
          value = rows.pick(name)
          value = value.except(*keep) if json && keep.any? && value.is_a?(Hash)
          json ? (value.nil? ? "" : JSON.generate(value)) : self.class.text(value)
        },
        writer: lambda { |text|
          value = json ? JSON.parse(text) : text
          value = value.merge((rows.pick(name) || {}).slice(*keep)) if json && keep.any?
          changes = { name => value }
          changes["updated_at"] = Time.current if touch
          rows.update_all(changes)
        })
    end

    # --- Files -----------------------------------------------------------------------

    def files
      seen = Set.new
      file_roots.each do |label, root|
        paths = list(label, root)
        paths.each do |path|
          next unless seen.add?(path)

          document = file(label, path)
          yield document if document
        end
      end
    end

    def file_roots
      directory = @session.working_directory.presence
      source = TranscriptRuntime.source_for(@session)
      roots = []
      case source
      when ClaudeTranscriptSource
        roots << [ "Runtime transcript file", source.transcript_directory(working_directory: directory) ] if directory
        if @session.session_id.to_s.match?(/\A[\w-]+\z/)
          # A clone that was recreated elsewhere left its directory behind.
          own = File.join(ClaudeTranscriptSource.projects_root, "*", @session.session_id)
          Dir.glob([ "#{own}.jsonl", own ]).each { |path| roots << [ "Runtime transcript file", path ] }
        end
      when CodexTranscriptSource
        source.rollouts_of(@session).each { |path| roots << [ "Runtime transcript file", path ] }
      else
        roots << [ "Runtime transcript file", source.transcript_directory(working_directory: directory) ] if directory
      end
      if directory
        source.mcp_log_paths(working_directory: directory).each { |path| roots << [ "MCP server log file", path ] }
        roots << [ "Runtime output file", CodexRuntimeAdapter.event_log_path(directory) ]
        roots << [ "Runtime output file", File.join(directory, ClaudeCliAdapter::STDERR_LOG_FILENAME) ]
        roots << [ "Runtime output file", File.join(directory, PiRuntimeAdapter::STDERR_LOG_FILENAME) ]
      end
      roots << [ "Runtime state file", ClaudeSessionConfigDirectory.path_for(@session.id) ]
      roots << [ "Scratch file", SessionScratchDirectory.path_for(@session.id) ]
      roots << [ "Attached file", FileStorageService.new(session_id: @session.id).session_dir ]
      roots.reject { |_label, path| path.blank? }
    end

    # The regular files under +root+. No symlink below it is followed; the root itself may
    # be one, because that is how an isolated session's transcripts are linked in.
    def list(label, root)
      return [] unless File.exist?(root)
      return [ root ] if File.file?(root)

      found = []
      Find.find("#{root.chomp('/')}/") do |path|
        name = File.basename(path)
        stat = File.lstat(path)
        if stat.directory?
          Find.prune if SKIPPED_NAMES.include?(name)
        elsif stat.file? && !SKIPPED_NAMES.include?(name)
          found << path
        end
        if found.length > MAX_FILES
          @unscanned << "#{label}s: more than #{MAX_FILES} files, only the first #{MAX_FILES} were read"
          return found.first(MAX_FILES)
        end
      end
      found
    rescue SystemCallError => e
      @unscanned << "#{label}s could not be listed (#{e.class})"
      []
    end

    def file(label, path)
      compressed = path.end_with?(".zst")
      if File.size(path) > MAX_FILE_BYTES
        @unscanned << "#{label} larger than #{MAX_FILE_BYTES / 1.megabyte} MB"
        return
      end
      bytes = SessionUid::PathGuard.binread(path)
      # An image or a database. Text inside one is not found, and it must not be rewritten.
      return if !compressed && bytes.byteslice(0, 8192).include?("\0".b)

      Document.new(key: "file:#{path}", label: label, json_lines: path.match?(/\.jsonl(\.zst)?\z/),
        reader: lambda {
          raw = SessionUid::PathGuard.binread(path)
          self.class.text(compressed ? Zstd.decompress(raw) : raw)
        },
        writer: ->(text) { SessionUid::PathGuard.binwrite(path, compressed ? Zstd.compress(text) : text) })
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      @unscanned << "#{label} could not be read (#{e.class})"
      nil
    end

    class << self
      def text(value)
        text = value.to_s.dup.force_encoding(Encoding::UTF_8)
        text.valid_encoding? ? text : text.scrub("?")
      end
    end
  end
end
