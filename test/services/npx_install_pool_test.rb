# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# NpxInstallPool against a real directory tree. Only npm is stood in for: a fake
# install writes what `npm exec` leaves behind.
class NpxInstallPoolTest < ActiveSupport::TestCase
  KEY = "playwright-stealth-mcp-server@latest"
  # What npm 10 names the directory for KEY, read off a real install.
  HASH = "a4bcc792b5155234"

  setup do
    @base = Dir.mktmpdir("npx-pool")
    ClonesDirectory.stubs(:base).returns(@base)
    @previous_size = ENV[NpxInstallPool::SIZE_VARIABLE]
    ENV[NpxInstallPool::SIZE_VARIABLE] = "2"
    @cache = File.join(@base, "clone", ".npm-cache")
    @npm_calls = []
    @npm = { success: true, packages: {} }
    @real_run = BoundedSubprocess.method(:run)
    CloneDiskGuard.stubs(:volume_stats).returns(nil)
    stub_catalog("browser" => npx(KEY))
    stub_npm
  end

  teardown do
    BoundedSubprocess.define_singleton_method(:run, @real_run)
    ENV[NpxInstallPool::SIZE_VARIABLE] = @previous_size
    FileUtils.rm_rf(@base)
  end

  test "names an install the way npx does" do
    assert_equal HASH, NpxInstallPool.install_hash(KEY)
  end

  test "is off outside deployed environments unless configured, and a garbage size is off" do
    ENV[NpxInstallPool::SIZE_VARIABLE] = nil
    assert_not NpxInstallPool.enabled?
    Rails.stubs(:env).returns(ActiveSupport::EnvironmentInquirer.new("production"))
    assert_equal 2, NpxInstallPool.size

    ENV[NpxInstallPool::SIZE_VARIABLE] = "lots"
    assert_equal 0, NpxInstallPool.size
    ENV[NpxInstallPool::SIZE_VARIABLE] = "40"
    assert_equal NpxInstallPool::MAX_SIZE, NpxInstallPool.size
  end

  test "fills once, then a full pool does nothing" do
    assert_equal({ attempted: 1, installed: 1, copied: 2, removed: 0 }, NpxInstallPool.replenish!)
    assert_equal({ attempted: 0, installed: 0, copied: 0, removed: 0 }, NpxInstallPool.replenish!)
    assert_equal 1, @npm_calls.size
  end

  test "each session gets a copy of its own, and the third finds none" do
    NpxInstallPool.replenish!
    caches = 3.times.map { |i| File.join(@base, "clone#{i}", ".npm-cache") }

    assert_equal [ 1, 1, 0 ], caches.map { |cache| NpxInstallPool.place!([ [ cache, KEY ] ]) }

    first, second = caches.first(2).map { |cache| File.join(cache, "_npx", HASH, "node_modules", "server.js") }
    File.write(first, "tampered")
    assert_equal "server", File.read(second)
    assert_equal 2, NpxInstallPool.replenish![:copied]
    assert_equal [ "server" ], Dir.glob(File.join(@base, ".npx-installs", HASH, "ready-*", "node_modules", "server.js")).map { |f| File.read(f) }.uniq
  end

  test "leaves an install the session already has alone" do
    NpxInstallPool.replenish!
    own = File.join(@cache, "_npx", HASH)
    FileUtils.mkdir_p(own)

    assert_equal 0, NpxInstallPool.place!([ [ @cache, KEY ] ])
    assert_empty Dir.children(own)
  end

  test "npm runs no package scripts and sees none of the worker's environment" do
    ENV["NPX_POOL_TEST_SECRET"] = "s3cret"
    NpxInstallPool.replenish!

    command, env = @npm_calls.first
    assert_includes command, "--ignore-scripts"
    assert_includes command, "--package=#{KEY}"
    assert env.key?("NPX_POOL_TEST_SECRET")
    assert_nil env["NPX_POOL_TEST_SECRET"]
    assert_equal %w[HOME NPM_CONFIG_BEFORE NPM_CONFIG_CACHE PATH], env.compact.keys.sort
  ensure
    ENV.delete("NPX_POOL_TEST_SECRET")
  end

  test "a tree with install scripts is refused, and not tried again until the refusal ages" do
    @npm[:packages] = { "node_modules/ssh2" => { "hasInstallScript" => true } }
    2.times { assert_equal 0, NpxInstallPool.replenish![:copied] }
    assert_equal 1, @npm_calls.size

    long_ago = Time.now - NpxInstallPool::REFUSAL_AGE - 60
    File.utime(long_ago, long_ago, File.join(@base, ".npx-installs", HASH, "refused"))
    NpxInstallPool.replenish!
    assert_equal 2, @npm_calls.size
  end

  test "a failed install leaves nothing half-made and is tried again soon" do
    @npm[:success] = false
    assert_equal({ attempted: 1, installed: 0, copied: 0, removed: 0 }, NpxInstallPool.replenish!)
    dir = File.join(@base, ".npx-installs", HASH)
    assert_equal [ "failed" ], Dir.children(dir)

    NpxInstallPool.replenish!
    assert_equal 1, @npm_calls.size

    long_ago = Time.now - NpxInstallPool::FAILURE_AGE - 60
    File.utime(long_ago, long_ago, File.join(dir, "failed"))
    @npm[:success] = true
    assert_equal 2, NpxInstallPool.replenish![:copied]
    assert_not File.exist?(File.join(dir, "failed"))
  end

  test "a pass runs one npm install even when it fails" do
    stub_catalog("a" => npx(KEY), "b" => npx("chrome-devtools-mcp@0.16.0"))
    @npm[:success] = false
    NpxInstallPool.replenish!
    assert_equal 1, @npm_calls.size
  end

  test "a copy that fails is logged, cleaned up and does not fail the pass" do
    @npm[:copy_fails] = true
    assert_equal 0, NpxInstallPool.replenish![:copied]
    assert_empty Dir.glob(File.join(@base, ".npx-installs", HASH, "{.building,ready}-*"))
  end

  test "an install is never deleted under a name a session can claim" do
    NpxInstallPool.replenish!
    FileUtils.expects(:rm_rf).with { |path| Array(path).none? { |one| File.basename(one).start_with?("ready-") } }.at_least_once
    ENV[NpxInstallPool::SIZE_VARIABLE] = "1"
    assert_equal 1, NpxInstallPool.replenish![:removed]
  ensure
    FileUtils.unstub(:rm_rf)
  end

  test "builds nothing when the clones volume is short of space" do
    CloneDiskGuard.stubs(:volume_stats).returns({ available: 1, total: 100 })
    assert_equal({ attempted: 0, installed: 0, copied: 0, removed: 0 }, NpxInstallPool.replenish!)
  end

  test "a floating spec is reinstalled when its template ages; a pinned one never is" do
    pinned = "chrome-devtools-mcp@0.16.0"
    stub_catalog("a" => npx(KEY), "b" => npx(pinned))
    2.times { NpxInstallPool.replenish! }
    assert_equal 2, @npm_calls.size, "one install per pass"

    old = Time.now - NpxInstallPool::TEMPLATE_AGE - 60
    Dir.glob(File.join(@base, ".npx-installs", "*", "template-*")).each { |path| File.utime(old, old, path) }
    2.times { NpxInstallPool.replenish! }

    assert_equal 3, @npm_calls.size
    assert_includes @npm_calls.last.first, "--package=#{KEY}"
  end

  test "drops a package the catalog no longer names, but not when the catalog is unreadable" do
    NpxInstallPool.replenish!
    stub_catalog({})
    NpxInstallPool.replenish!
    assert Dir.exist?(File.join(@base, ".npx-installs", HASH))

    stub_catalog("other" => npx("chrome-devtools-mcp@0.16.0"))
    NpxInstallPool.replenish!
    assert_not Dir.exist?(File.join(@base, ".npx-installs", HASH))
  end

  test "ignores a spec that holds a variable, and servers that are not npx" do
    stub_catalog("a" => npx("${PACKAGE}@latest"), "b" => { "type" => "http", "url" => "https://example.com" })
    assert_empty NpxInstallPool.wanted_specs
  end

  test "turning the pool off empties it" do
    NpxInstallPool.replenish!
    ENV[NpxInstallPool::SIZE_VARIABLE] = "0"
    NpxInstallPool.replenish!
    assert_not Dir.exist?(File.join(@base, ".npx-installs"))
    assert_equal 0, NpxInstallPool.place!([ [ @cache, KEY ] ])
  end

  test "a cache that cannot be written to costs the session nothing" do
    NpxInstallPool.replenish!
    FileUtils.mkdir_p(File.dirname(@cache))
    File.write(@cache, "a file where the directory should be")
    assert_equal 0, NpxInstallPool.place!([ [ @cache, KEY ] ])
  end

  test "installs up to the release cutoff, and to the strictest date where entries share a package" do
    freeze_time
    stub_catalog("a" => npx(KEY), "b" => npx(KEY).merge("env" => { "NPM_CONFIG_BEFORE" => 1.day.ago.iso8601 }))
    NpxInstallPool.replenish!
    assert_equal ReleaseCutoff.before, @npm_calls.first.last["NPM_CONFIG_BEFORE"]
  end

  test "remembers that nothing was old enough, until an install works" do
    @npm.merge!(success: false, error: "npm error notarget No matching version found for x@latest with a date before 12/16/2026")
    NpxInstallPool.replenish!
    assert NpxInstallPool.too_new?(KEY, ReleaseCutoff.before)
    travel(1.hour) { assert NpxInstallPool.too_new?(KEY, ReleaseCutoff.before), "the cutoff moving on is not an exception" }
    assert_not NpxInstallPool.too_new?(KEY, 1.day.ago.utc.iso8601), "an entry with a later date of its own may well start"
    assert_not NpxInstallPool.too_new?("other@latest", ReleaseCutoff.before)
    assert_not NpxInstallPool.too_new?(nil, ReleaseCutoff.before)
    ReleaseCutoff.stubs(:days).returns(0)
    assert_not NpxInstallPool.too_new?(KEY, ReleaseCutoff.before), "turning the cutoff off clears it"
    ReleaseCutoff.unstub(:days)

    long_ago = Time.now - NpxInstallPool::FAILURE_AGE - 60
    File.utime(long_ago, long_ago, File.join(@base, ".npx-installs", HASH, "too-new"))
    @npm[:success] = true
    NpxInstallPool.replenish!
    assert_not NpxInstallPool.too_new?(KEY, ReleaseCutoff.before)
  end

  private

  def npx(spec) = { "command" => "npx", "args" => [ "-y", spec ] }

  def stub_catalog(entries) = ServersConfig.stubs(:config).returns(entries)

  # Stands in for npm alone: `cp` runs for real.
  def stub_npm
    result = Struct.new(:success?, :exitstatus, :signaled?, :termsig)
    calls = @npm_calls
    npm = @npm
    BoundedSubprocess.define_singleton_method(:run) do |command, env: {}, **|
      unless command.first == "npm"
        raise BoundedSubprocess::TimeoutError, "timed out" if npm[:copy_fails]
        next [ "", "", result.new(system(*command), 0, false, nil) ]
      end

      calls << [ command, env ]
      next [ "", npm[:error] || "npm error", result.new(false, 1, false, nil) ] unless npm[:success]

      specs = command.grep(/\A--package=/).map { |arg| arg.delete_prefix("--package=") }
      modules = File.join(env["NPM_CONFIG_CACHE"], "_npx", NpxInstallPool.install_hash(specs.sort.join("\n")), "node_modules")
      FileUtils.mkdir_p(modules)
      File.write(File.join(modules, "server.js"), "server")
      File.write(File.join(modules, ".package-lock.json"), { packages: npm[:packages] }.to_json)
      [ "", "", result.new(true, 0, false, nil) ]
    end
  end
end
