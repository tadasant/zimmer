# frozen_string_literal: true

require "digest"
require "json"
require "open3"
require "set"
require "tmpdir"

module SessionUid
  # Where an isolated session's runtime config is generated: a private directory of the
  # app's, never the clone.
  #
  # `air prepare` and the post-processor need things no session may hold: the catalog's
  # checkout and the credentials that fetch it, and the deployment's MCP secrets. So they
  # run as the app, and must not read, write or resolve what the session chooses:
  #
  # 1. The app generates into this directory, which starts empty and which no session can
  #    reach. Nothing the session wrote is an input to `air prepare`.
  # 2. What the session's own files contribute is brought in as data: the entries of its
  #    `.mcp.json` that Zimmer did not write (#adopt_session_servers!), named so the
  #    post-processor leaves their `${VAR}` references alone, and its
  #    `.claude/settings.json`, merged at install. Both are read through PathGuard.
  # 3. The result is installed into the clone by commands running AS THE SESSION, fed over
  #    a pipe. Whatever the paths in the clone lead to, they can write only where the
  #    session already could.
  #
  # What AIR's Claude adapter does when it merges into a target is kept: a skill or hook
  # directory the repository ships wins over a catalog one of the same name, what an
  # earlier prepare installed and the session no longer selects is removed, and everything
  # else in the session's files stays. The record of what was installed is AIR's own
  # manifest for the working directory, in AIR's format, so a deployment that turns the
  # flag off hands AIR a true one. A new container, the other role and a fork start
  # without that record, so a directory holding the catalog's own text counts as installed
  # too (#installed_before?).
  #
  # Claude Code only, like isolation itself (SessionUid::ISOLATED_RUNTIMES).
  class PrepareStage
    class Error < StandardError; end

    MCP_CONFIG = McpJsonConfigFormat::MCP_CONFIG_FILENAME
    SERVERS_KEY = McpJsonConfigFormat::SERVERS_KEY
    CLAUDE_DIR = ".claude"
    SETTINGS = File.join(CLAUDE_DIR, "settings.json")
    SKILLS = File.join(CLAUDE_DIR, "skills")
    HOOKS = File.join(CLAUDE_DIR, "hooks")
    AIR_ADAPTER = "claude"
    MANIFEST_VERSION = 1

    # A name AIR would accept as one path segment.
    SAFE_ID = %r{\A(?!\.{1,2}\z)[^/\\\0]+\z}

    # Whether `working_directory` is in a clone an isolated session owns.
    def self.needed?(working_directory)
      !SessionUid.owner_uid_for(working_directory).nil?
    end

    # Yield a stage for `working_directory`, and delete it afterwards: it holds resolved
    # secrets wherever the clone's config would.
    def self.open(working_directory:, file_system:)
      Dir.mktmpdir("zimmer-prepare") do |dir|
        yield new(dir: dir, working_directory: working_directory, file_system: file_system)
      end
    end

    # @return [String] the directory standing in for the working directory
    attr_reader :target

    def initialize(dir:, working_directory:, file_system:, logger: Rails.logger)
      @working_directory = File.expand_path(working_directory)
      @file_system = file_system
      @logger = logger
      @target = File.join(dir, "target")
      @air_home = File.join(dir, "air-home")
      @generated_servers = []
      FileUtils.mkdir_p([ @target, @air_home ])
    end

    # AIR keeps its manifests here, so the one it writes for the stage goes with it.
    def air_env = { "AIR_HOME" => @air_home }

    # The file system the config steps use: the generated files are the stage's, and
    # everything else in the working directory is the clone's.
    def config_file_system
      StagedFileSystem.new(clone: @file_system, working_directory: @working_directory, stage: @target)
    end

    # Bring the session's own MCP servers, and whatever else its `.mcp.json` holds, into
    # the generated config, leaving out every entry Zimmer wrote or is about to.
    #
    # @param zimmer_servers [Array<String>] entry names Zimmer owns besides the ones AIR
    #   generated or an earlier prepare installed
    # @return [Array<String>] the names of the entries that are the session's
    def adopt_session_servers!(zimmer_servers)
      generated = read_staged_json(MCP_CONFIG)
      @generated_servers = servers_in(generated).keys
      session_config = read_session_json(MCP_CONFIG)
      return [] if session_config.empty?

      own = servers_in(session_config).except(*@generated_servers, *installed["mcpServers"], *zimmer_servers)
      merged = session_config.merge(generated).merge(SERVERS_KEY => own.merge(servers_in(generated)))
      File.write(File.join(@target, MCP_CONFIG), JSON.pretty_generate(merged))
      own.keys
    end

    # Put what was generated into the clone, as the session.
    def install!
      skills = staged_names(SKILLS)
      hooks = staged_names(HOOKS)
      present = present_in_clone(skills.map { |id| File.join(SKILLS, id) } + hooks.map { |id| File.join(HOOKS, id) })

      # Like AIR: an existing skill directory is left as it is, and so is a hook directory
      # Zimmer did not install.
      new_skills = skills.reject { |id| present.include?(File.join(SKILLS, id)) }
      our_hooks = hooks.select { |id| !present.include?(File.join(HOOKS, id)) || installed_before?("hooks", File.join(HOOKS, id), "HOOK.json") }
      our_skills = skills.select { |id| new_skills.include?(id) || installed_before?("skills", File.join(SKILLS, id), "SKILL.md") }

      (skills - new_skills).each { |id| FileUtils.rm_rf(File.join(@target, SKILLS, id)) }
      (hooks - our_hooks).each { |id| FileUtils.rm_rf(File.join(@target, HOOKS, id)) }

      merge_settings!(our_hooks)
      remove_from_clone!((installed["skills"] - skills).map { |id| File.join(SKILLS, id) } +
                         (installed["hooks"] - hooks).map { |id| File.join(HOOKS, id) })
      copy_into_clone!
      record_installed!(skills: our_skills, hooks: our_hooks)
    end

    private

    # --- The session's files, as data ---------------------------------------------------

    def read_session_json(relative)
      path = File.join(@working_directory, relative)
      @file_system.exists?(path) ? parse_json(@file_system.read(path)) : {}
    rescue SystemCallError => e
      # Not a file of the session's. It is replaced, not followed.
      @logger.warn "[SessionUid::PrepareStage] Ignoring #{path}: #{e.message}"
      {}
    end

    def read_staged_json(relative)
      path = File.join(@target, relative)
      File.exist?(path) ? parse_json(File.read(path)) : {}
    end

    # Like AIR, a file that does not parse counts as an empty one.
    def parse_json(raw)
      parsed = JSON.parse(raw.dup.force_encoding(Encoding::UTF_8).scrub)
      parsed.is_a?(Hash) ? without_infinities(parsed) : {}
    rescue JSON::ParserError, EncodingError
      {}
    end

    # `1e999` parses to a number JSON cannot write back. As in Node, it becomes null.
    def without_infinities(node)
      case node
      when Hash then node.transform_values { |value| without_infinities(value) }
      when Array then node.map { |value| without_infinities(value) }
      when Float then node.finite? ? node : nil
      else node
      end
    end

    def servers_in(config)
      config[SERVERS_KEY].is_a?(Hash) ? config[SERVERS_KEY] : {}
    end

    # The session's settings with Zimmer's hook registrations replaced by this prepare's.
    # AIR marks the ones it writes with `_airHookId`.
    def merge_settings!(our_hooks)
      generated = read_staged_json(SETTINGS)["hooks"] || {}
      generated_ids = generated.values.flatten.flat_map { |group| group["hooks"].map { |hook| hook["_airHookId"] } }
      settings = session_settings.deep_dup
      before = session_settings

      # A hook the repository owns was never Zimmer's to register, so neither list names it.
      registered = settings["hooks"].is_a?(Hash) ? settings["hooks"] : {}
      registered = registered.transform_values { |groups| without_hooks(groups, our_hooks | installed["hooks"]) }
      generated.each do |event, groups|
        registered[event] = Array(registered[event]) + without_hooks(groups, generated_ids - our_hooks)
      end
      registered.reject! { |_event, groups| groups == [] }
      registered.empty? ? settings.delete("hooks") : settings["hooks"] = registered

      path = File.join(@target, SETTINGS)
      return FileUtils.rm_f(path) if settings == before

      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "#{JSON.pretty_generate(settings)}\n")
    end

    def session_settings = @session_settings ||= read_session_json(SETTINGS)

    # Whether an artifact directory already in the clone is one an earlier prepare put
    # there: the record names it, or its main file is the catalog's own text. Anything else
    # is the repository's, whatever it says about itself.
    def installed_before?(kind, relative, main_file)
      id = File.basename(relative)
      return true if installed[kind].include?(id)

      staged, existing = [ @target, @working_directory ].map { |dir| File.join(dir, relative, main_file) }
      File.exist?(staged) && @file_system.exists?(existing) && @file_system.binread(existing) == File.binread(staged)
    rescue SystemCallError
      false
    end

    # `groups` without the entries registered for `ids`, and without a group that leaves
    # empty. Anything not shaped like a registration is the session's, and stays.
    def without_hooks(groups, ids)
      return groups unless groups.is_a?(Array)

      groups.filter_map do |group|
        next group unless group.is_a?(Hash) && group["hooks"].is_a?(Array)

        kept = group["hooks"].reject { |hook| hook.is_a?(Hash) && ids.include?(hook["_airHookId"]) }
        group.merge("hooks" => kept) if kept.any? || group["hooks"].empty?
      end
    end

    # --- What is done in the clone, as the session ---------------------------------------

    def staged_names(relative)
      dir = File.join(@target, relative)
      File.directory?(dir) ? Dir.children(dir).sort : []
    end

    # @return [Set<String>] which of these paths exist in the working directory
    def present_in_clone(relatives)
      return Set.new if relatives.empty?

      # A dangling symlink counts as present.
      script = 'cd "$1" && shift && for p; do if [ -e "$p" ] || [ -L "$p" ]; then printf "%s\0" "$p"; fi; done'
      as_session([ "/bin/sh", "-c", script, "sh", @working_directory, *relatives ], "look for installed artifacts")
        .force_encoding(Encoding::UTF_8).split("\0").to_set
    end

    def remove_from_clone!(relatives)
      return if relatives.empty?

      as_session([ "rm", "-rf", "--", *relatives.map { |path| File.join(@working_directory, path) } ], "remove stale artifacts")
    end

    # An existing directory keeps its mode, and one the repository ships as a symlink is
    # written through, with the session's rights.
    def copy_into_clone!
      entries = Dir.children(@target)
      return if entries.empty?

      archive, err, status = Open3.capture3("tar", "-C", @target, "-cf", "-", "--", *entries, binmode: true)
      raise Error, "could not read the generated config: #{err.strip}" unless SubprocessStatus.success?(status)

      as_session([ "tar", "-C", @working_directory, "-xf", "-", "--no-same-owner", "--no-overwrite-dir", "--keep-directory-symlink" ],
        "install the generated config", stdin: archive)
    end

    def as_session(command, purpose, stdin: nil)
      raise Error, "#{@working_directory} no longer belongs to a session" unless self.class.needed?(@working_directory)

      out, err, status = SessionUid.run_as_owner(@working_directory, command, stdin: stdin)
      raise Error, "could not #{purpose} in #{@working_directory}: #{err.strip}" unless SubprocessStatus.success?(status)

      out
    rescue BoundedSubprocess::TimeoutError
      raise Error, "could not #{purpose} in #{@working_directory}: it did not finish in time"
    end

    # --- The record of what was installed -------------------------------------------------

    def installed
      @installed ||= begin
        manifest = File.exist?(manifest_path) ? parse_json(File.read(manifest_path)) : {}
        %w[skills hooks mcpServers].index_with do |kind|
          Array(manifest[kind]).select { |id| safe_id?(id) }
        end
      end
    end

    def safe_id?(id) = id.is_a?(String) && id.match?(SAFE_ID)

    def record_installed!(skills:, hooks:)
      manifest = { "version" => MANIFEST_VERSION, "target" => @working_directory, "adapter" => AIR_ADAPTER,
                   "skills" => skills, "hooks" => hooks, "mcpServers" => @generated_servers }
      FileUtils.mkdir_p(File.dirname(manifest_path))
      staging = "#{manifest_path}.#{Process.pid}.#{SecureRandom.hex(4)}"
      File.write(staging, "#{JSON.pretty_generate(manifest)}\n")
      File.rename(staging, manifest_path)
    end

    # Where AIR itself would keep the manifest for the working directory.
    def manifest_path
      home = ENV["AIR_HOME"].presence || File.join(Dir.home, ".air")
      File.join(home, "manifests", "#{Digest::SHA256.hexdigest(@working_directory)}.json")
    end
  end
end
