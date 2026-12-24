# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"

# Ready-made installs of the catalog's npx MCP servers, so a session's first turn
# does not wait for npm to download one.
#
# == Why
#
# Every clone has its own npm cache (NpxCacheIsolator), so a server's first launch in
# a clone installs it from scratch: 14s for the Playwright server, against 3s with
# the install already there. Claude Code sends no first request until every MCP server
# has connected, so the slowest install is added to the session's first response.
#
# == Layout and the claim
#
#   <clones base>/.npx-installs/<hash>/template-<epoch>/     what copies are made from
#   <clones base>/.npx-installs/<hash>/ready-<epoch>-<hex>/  a copy waiting for a session
#   <clones base>/.npx-installs/<hash>/refused | failed      no template; try again later
#   <clones base>/.npx-installs/<hash>/too-new               ReleaseCutoff leaves nothing to install
#
# `<hash>` is npx's own directory name for a package spec, so a claim is one rename
# onto `<npm cache>/_npx/<hash>`. Each session gets a copy of its own rather than a
# link to a shared tree, because an agent can write to its npm cache and would change what
# another session runs. (An agent running as the app's own user can reach this directory
# too, as it can every clone; SessionUid is what closes that.)
#
# npx still asks the registry what `@latest` is on every launch, up to ReleaseCutoff's date,
# and reinstalls when the copy is behind, so an old copy costs time and never pins a version.
#
# == What it will not install
#
# The refill runs in Zimmer's own worker, so npm gets a bare environment and
# `--ignore-scripts`: no package's code runs, and none could read the app's secrets. A
# tree that has install scripts would be incomplete without them, so it is refused and
# its servers install in the clone, as every server does when the pool has nothing.
module NpxInstallPool
  DIRNAME = ".npx-installs"
  SIZE_VARIABLE = "NPX_INSTALL_POOL_SIZE"
  DEFAULT_SIZE = 2
  MAX_SIZE = 5
  DEPLOYED_ENVIRONMENTS = %w[production staging].freeze

  # How long a template of a floating spec (`@latest`) is copied before it is rebuilt.
  TEMPLATE_AGE = 6.hours
  # How long a package with install scripts is left alone, and one npm failed on.
  REFUSAL_AGE = 6.hours
  FAILURE_AGE = 10.minutes
  # A half-made directory this old belongs to a worker that died.
  ABANDONED_AGE = 30.minutes

  INSTALL_TIMEOUT_SECONDS = 120
  COPY_TIMEOUT_SECONDS = 60

  module_function

  # Copies kept ready per package. 0 turns the pool off.
  def size
    configured = ENV[SIZE_VARIABLE].to_s.strip
    return DEPLOYED_ENVIRONMENTS.include?(Rails.env.to_s) ? DEFAULT_SIZE : 0 if configured.empty?

    Integer(configured, 10).clamp(0, MAX_SIZE)
  rescue ArgumentError
    0
  end

  def enabled? = size.positive?

  def root_dir = File.join(ClonesDirectory.base, DIRNAME)

  # The directory npx installs a command's packages into, under `_npx`.
  # @param cache_key [String] NpxCacheIsolator.cache_key
  def install_hash(cache_key) = Digest::SHA512.hexdigest(cache_key)[0, 16]

  # Give each server's npm cache a ready install, where the pool has one and the cache
  # does not. Never raises: without one, npx installs the server itself.
  #
  # @param installs [Array<Array(String, String)>] [npm cache directory, cache key] pairs
  # @return [Integer] how many were placed
  def place!(installs)
    return 0 unless enabled?

    installs.uniq.count { |cache_dir, cache_key| place_one(cache_dir, install_hash(cache_key)) }
  end

  # Bring every catalog package up to `size` ready copies. Builds at most one template a
  # pass, so npm installs never pile up on a busy worker.
  #
  # @return [Hash] what the pass did, for the job's log line
  def replenish!
    result = { attempted: 0, installed: 0, copied: 0, removed: 0 }
    return result.merge(removed: remove_all!) unless enabled?

    wanted = wanted_specs
    # An unreadable catalog names nothing; it is no reason to empty the pool.
    return result if wanted.empty?

    result[:removed] += remove_unwanted!(wanted.keys)
    wanted.each do |hash, package|
      specs = package[:specs]
      dir = File.join(root_dir, hash)
      FileUtils.mkdir_p(dir)
      result[:removed] += prune!(dir)

      next unless room_to_build?

      if result[:attempted].zero? && install_due?(dir, specs)
        result[:attempted] += 1
        result[:installed] += 1 if install_template!(dir, hash, specs, package[:before])
      end
      result[:copied] += fill!(dir)
    end
    result
  end

  # { npx directory name => { specs:, before: } } for every npx server in the catalog.
  def wanted_specs
    ServersConfig.config.values.each_with_object({}) do |entry, wanted|
      cache_key = NpxCacheIsolator.cache_key(entry)
      # A spec with a variable in it is only known once a session resolves it.
      next if cache_key.nil? || cache_key.include?("${")

      hash = install_hash(cache_key)
      before = ReleaseCutoff.before(entry.dig("env", ReleaseCutoff::NPM_VARIABLE))
      # Entries that share a package share its copies, so they are made for the strictest.
      wanted[hash] = { specs: cache_key.split("\n"), before: [ wanted.dig(hash, :before), before ].compact.min }
    end
  end

  def place_one(cache_dir, hash)
    destination = File.join(cache_dir, NpxCacheLayout::NPX_DIRNAME, hash)
    return false if File.exist?(destination)

    entries(File.join(root_dir, hash), "ready-").reverse_each do |ready|
      FileUtils.mkdir_p(File.dirname(destination))
      File.rename(ready, destination)
      return true
    rescue Errno::ENOENT
      next # Another session took this one first.
    end
    false
  rescue SystemCallError => e
    Rails.logger.warn "[NpxInstallPool] Could not place a ready install; npx will install it: #{e.class}"
    false
  end

  # Whether an entry that installs up to `before` has nothing to install, going by the last
  # try at its package. That try may have used an earlier date, which says nothing about an
  # entry with an exception of its own; the default cutoff moving on since is not one.
  # @param cache_key [String, nil] NpxCacheIsolator.cache_key
  # @param before [String] ISO 8601
  def too_new?(cache_key, before)
    return false if cache_key.blank? || !enabled? || ReleaseCutoff.days.zero?

    tried = Time.zone.parse(File.read(File.join(root_dir, install_hash(cache_key), "too-new")))
    Time.zone.parse(before) <= [ tried, ReleaseCutoff.days.days.ago ].max
  rescue Errno::ENOENT, ArgumentError, NoMethodError
    false
  end

  # Whether the clones volume can spare the space. Sessions' own clones come first.
  def room_to_build?
    stats = CloneDiskGuard.volume_stats(ClonesDirectory.base)
    stats.nil? || stats[:available] >= CloneDiskGuard::MAXIMUM_REQUIRED_BYTES
  end

  def install_due?(dir, specs)
    return false if { "refused" => REFUSAL_AGE, "failed" => FAILURE_AGE, "too-new" => FAILURE_AGE }.any? do |marker, wait|
      path = File.join(dir, marker)
      File.exist?(path) && age_of(path) < wait
    end

    template = entries(dir, "template-").last
    template.nil? || (floating?(specs) && age_of(template) >= TEMPLATE_AGE)
  end

  # Whether what the spec installs can change: anything but `name@1.2.3`.
  def floating?(specs) = specs.any? { |spec| !spec.match?(/.@\d+\.\d+\.\d+[^\s]*\z/) }

  def install_template!(dir, hash, specs, before)
    building = File.join(dir, ".building-#{SecureRandom.hex(4)}")
    command = [ "npm", "exec", "--yes", "--ignore-scripts", *specs.map { |spec| "--package=#{spec}" }, "--", "true" ]
    _out, err, status = BoundedSubprocess.run(command, env: install_env(building, before), cwd: dir, timeout: INSTALL_TIMEOUT_SECONDS)
    tree = File.join(building, NpxCacheLayout::NPX_DIRNAME, hash)

    unless SubprocessStatus.success?(status)
      if ReleaseCutoff.too_new?(err)
        skip!(dir, specs, "too-new", "nothing was published before #{before}")
        File.write(File.join(dir, "too-new"), before)
        return false
      end

      FileUtils.rm_f(File.join(dir, "too-new"))
      return skip!(dir, specs, "failed", "npm failed: #{err.to_s.lines.first.to_s.strip.truncate(200)}")
    end
    scripted = packages_with_install_scripts(tree)
    return skip!(dir, specs, "refused", "install scripts in #{scripted.first(3).join(', ')}") if scripted.any?

    older = entries(dir, "template-") + entries(dir, "ready-")
    FileUtils.touch(tree)
    File.rename(tree, File.join(dir, "template-#{Time.now.to_i}"))
    older.each { |path| discard!(path) }
    %w[refused failed too-new].each { |marker| FileUtils.rm_f(File.join(dir, marker)) }
    true
  rescue BoundedSubprocess::TimeoutError, SystemCallError, JSON::ParserError => e
    skip!(dir, specs, "failed", e.class.name)
  ensure
    FileUtils.rm_rf(building) if building
  end

  def skip!(dir, specs, marker, problem)
    FileUtils.touch(File.join(dir, marker))
    Rails.logger.info "[NpxInstallPool] No ready install of #{specs.join(' ')}: #{problem}"
    false
  end

  # Take a directory out of reach of a claim, then delete it. Deleting it under a
  # claimable name would let a session take a half-deleted install.
  def discard!(path)
    doomed = File.join(File.dirname(path), ".building-#{SecureRandom.hex(4)}")
    File.rename(path, doomed)
    FileUtils.rm_rf(doomed)
    true
  rescue Errno::ENOENT
    false # A session claimed it first.
  end

  # Everything the worker holds is unset, so npm and whatever it starts see none of it.
  def install_env(cache_dir, before)
    ENV.keys.index_with { nil }.merge(
      "PATH" => ENV["PATH"], "HOME" => ENV["HOME"], NpxCacheIsolator::NPM_CACHE_VAR => cache_dir,
      ReleaseCutoff::NPM_VARIABLE => before
    )
  end

  def packages_with_install_scripts(tree)
    lock = JSON.parse(File.read(File.join(tree, "node_modules", ".package-lock.json")))
    lock.fetch("packages", {}).select { |_, package| package["hasInstallScript"] }.keys
  end

  def fill!(dir)
    template = entries(dir, "template-").last
    return 0 if template.nil?

    missing = (size - entries(dir, "ready-").size).clamp(0, MAX_SIZE)
    missing.times.take_while { copy_template(dir, template) }.size
  end

  def copy_template(dir, template)
    copying = File.join(dir, ".building-#{SecureRandom.hex(4)}")
    _out, err, status = BoundedSubprocess.run([ "cp", "-a", template, copying ], timeout: COPY_TIMEOUT_SECONDS)
    raise SystemCallError, err.to_s.truncate(200) unless SubprocessStatus.success?(status)

    File.rename(copying, File.join(dir, "ready-#{Time.now.to_i}-#{SecureRandom.hex(4)}"))
    true
  rescue BoundedSubprocess::TimeoutError, SystemCallError => e
    FileUtils.rm_rf(copying)
    Rails.logger.warn "[NpxInstallPool] Could not copy an install: #{e.class}: #{e.message}"
    false
  end

  # Copies past `size`, and what a dead worker left half-made.
  def prune!(dir)
    abandoned = entries(dir, ".building-").select { |path| age_of(path) >= ABANDONED_AGE }
    surplus = entries(dir, "ready-").reverse.drop(size)
    (abandoned + surplus).count { |path| discard!(path) }
  end

  def remove_unwanted!(hashes)
    unwanted = NpxCacheLayout.children(root_dir) - hashes
    unwanted.each { |name| empty!(File.join(root_dir, name)) }
    unwanted.size
  end

  def remove_all!
    return 0 unless File.directory?(root_dir)

    NpxCacheLayout.children(root_dir).each { |name| empty!(File.join(root_dir, name)) }
    FileUtils.rm_rf(root_dir)
    1
  end

  def empty!(dir)
    entries(dir, "ready-").each { |path| discard!(path) }
    FileUtils.rm_rf(dir)
  end

  # Oldest first: the names carry the time they were made.
  def entries(dir, prefix)
    NpxCacheLayout.children(dir).select { |name| name.start_with?(prefix) }.sort.map { |name| File.join(dir, name) }
  end

  def age_of(path)
    Time.now - File.mtime(path)
  rescue Errno::ENOENT
    0
  end
end
