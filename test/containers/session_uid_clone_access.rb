# frozen_string_literal: true

# Runs inside the throwaway container session_uid_clone_access_test.rb starts, as uid 1000
# holding the capabilities bin/docker-entrypoint grants the app. It loads the app's own
# SessionUid code and drives it against clones that belong to other uids, with those uids
# rearranging the clone underneath it.
#
# Prints one "ok <check>" or "FAIL <check>: <why>" per check; the test reads those lines.
# There is no Rails here, only Active Support and stand-ins for the four constants the
# code asks for paths, rows and a logger.

require "active_support"
require "active_support/core_ext"
require "fileutils"
require "logger"
require "open3"
require "timeout"

CLONES = "/srv/clones"
HOMES = "/srv/homes"
APP_HOME = "/home/rails"
SECRET = File.join(APP_HOME, "secret")
APP_DIR = File.join(APP_HOME, "app-dir")
FIRST = 20_001
SECOND = 20_002

module Rails
  def self.logger = @logger ||= Logger.new($stderr)
end

Session = Struct.new(:id, :agent_uid) do
  def self.find_by(agent_uid:) = new(agent_uid - 20_000, agent_uid)
end

module SessionHomeDirectory
  def self.path_for(id) = File.join(HOMES, id.to_s)
end

module McpJsonConfigFormat
  MCP_CONFIG_FILENAME = ".mcp.json"
  SERVERS_KEY = "mcpServers"
end

%w[
  session_temp_directory session_uid bounded_subprocess subprocess_status file_system_adapter real_file_system_adapter
  session_uid/lockdown session_uid/path_guard session_uid/sandbox session_uid/clone_copy
  session_uid/staged_file_system session_uid/prepare_stage
].each { |name| require File.join("/app/app/services", name) }

module SessionUid
  module Lockdown
    def self.ensure_applied! = nil
    def self.per_session_bases = [ CLONES, HOMES, SessionTempDirectory.base ]
  end

  module PathGuard
    def self.link_bases = []
  end
end

Guard = SessionUid::PathGuard

def check(name)
  result = yield
  puts(result == true ? "ok #{name}" : "FAIL #{name}: #{result.inspect}")
rescue StandardError => e
  puts "FAIL #{name}: raised #{e.class}: #{e.message}"
end

# What the block raised, so a check can say "refused" without caring how.
def refused
  yield
  false
rescue SystemCallError, SessionUid::PrepareStage::Error
  true
end

def as_session(uid, script)
  system(*SessionUid.wrap([ "/bin/sh", "-c", script ], uid: uid, env: {}), chdir: "/") || raise("session script failed: #{script}")
end

# Run `script` as the session, over and over, while the block runs.
def while_session_repeats(uid, script)
  pid = Process.spawn(*SessionUid.wrap([ "/bin/sh", "-c", "while :; do #{script}; done" ], uid: uid, env: {}), chdir: "/", err: File::NULL)
  yield
ensure
  Process.kill("KILL", pid)
  Process.wait(pid)
end

def clone(name, uid)
  path = File.join(CLONES, name)
  FileUtils.mkdir_p(path)
  File.write(File.join(path, "README"), "hello\n")
  hand_over(path, uid)
  path
end

def hand_over(path, uid)
  system(*SessionUid::Sandbox.chown_command(uid, path)) || raise("chown failed")
  File.chmod(0o700, path)
end

def owner(path) = File.lstat(path).uid

def app_untouched
  return "the secret changed" unless File.read(SECRET) == "APP-SECRET\n" && File.stat(SECRET).mode & 0o777 == 0o600
  return "the app's directory changed: #{Dir.children(APP_DIR)}" unless Dir.children(APP_DIR) == [ "keep" ]

  true
end

def regular_files(root)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: root).map { |path| File.join(root, path) }
     .select { |path| File.lstat(path).file? }
end

def leaked?(root) = regular_files(root).any? { |path| File.read(path).include?("APP-SECRET") }

File.umask(0o077)
File.write(SECRET, "APP-SECRET\n")
FileUtils.mkdir_p(APP_DIR)
File.write(File.join(APP_DIR, "keep"), "keep\n")

check("the scenario holds what the app holds") { Process.uid == 1000 && SessionUid.capable? && SessionUid.ambient_capabilities? }

# --- Writes ---------------------------------------------------------------------------

fs = RealFileSystemAdapter.new
first = clone("first", FIRST)

check("a command run as the owner has its uid and no capability") do
  out, = SessionUid.run_as_owner(first, [ "/bin/sh", "-c", "id -u; grep CapEff /proc/self/status" ])
  out.split == [ FIRST.to_s, "CapEff:", "0" * 16 ] || out
end

check("what the app writes in a clone belongs to the session at once") do
  fs.mkdir_p(File.join(first, "a/b"))
  fs.write(File.join(first, "a/b/file"), "one", perm: 0o600)
  fs.binwrite(File.join(first, "a/b/file"), "2")
  as_session(FIRST, "test \"$(cat #{first}/a/b/file)\" = 2 && echo more >> #{first}/a/b/file")
  [ "a", "a/b", "a/b/file" ].map { |path| owner(File.join(first, path)) }.uniq == [ FIRST ]
end

as_session(FIRST, <<~SH)
  cd #{first}
  ln -s #{SECRET} link-file
  ln -s #{APP_DIR} link-dir
  mkdir -p real deep/er && echo inside > real/file && ln -s real inside
  ln -s #{APP_DIR} deep/er/link-dir
SH

{
  "write" => ->(path) { fs.write(path, "x") },
  "binwrite" => ->(path) { fs.binwrite(path, "x") },
  "chmod" => ->(path) { fs.chmod(0o666, path) },
  "open_for_write" => ->(path) { Guard.open_for_write(path, File::WRONLY | File::CREAT | File::TRUNC) { |f| f.write("x") } }
}.each do |name, operation|
  check("#{name} does not follow a link out of the clone, at any depth") do
    targets = %w[link-file link-dir/keep deep/er/link-dir/keep].map { |path| File.join(first, path) }
    targets.all? { |path| refused { operation.call(path) } } && app_untouched
  end
end

check("mkdir_p does not follow a link out of the clone") do
  refused { fs.mkdir_p(File.join(first, "link-dir/new")) } && refused { fs.mkdir_p(File.join(first, "deep/er/link-dir/new/er")) } && app_untouched
end

check("deleting removes the link, never what it names") do
  fs.rm_rf(File.join(first, "link-dir/keep"))
  fs.rm_rf(File.join(first, "deep"))
  Guard.delete(File.join(first, "link-file"))
  !File.symlink?(File.join(first, "link-file")) && !File.exist?(File.join(first, "deep")) && app_untouched
end

check("a link the repository ships that stays in the clone still works") do
  fs.write(File.join(first, "inside/file"), "through")
  File.read(File.join(first, "real/file")) == "through"
end

check("a directory being swapped for a link never takes the app's writes out of the clone") do
  as_session(FIRST, "cd #{first} && mkdir swap-a && ln -s #{APP_DIR} swap-b")
  while_session_repeats(FIRST, "cd #{first}; mv -T swap-a swap; mv -T swap swap-a; mv -T swap-b swap; mv -T swap swap-b") do
    4_000.times do |i|
      fs.write(File.join(first, "swap/w#{i % 5}"), "x")
    rescue SystemCallError
      nil
    end
    300.times do |i|
      fs.mkdir_p(File.join(first, "swap/d#{i % 5}"))
    rescue SystemCallError
      nil
    end
  end
  app_untouched
end

check("mkdir_p of a directory that exists never makes one outside the clone") do
  as_session(FIRST, "cd #{first} && mkdir -p there-a/new && ln -s #{APP_DIR} there-b")
  while_session_repeats(FIRST, "cd #{first}; mv -T there-a there; mv -T there there-a; mv -T there-b there; mv -T there there-b") do
    6_000.times do
      fs.mkdir_p(File.join(first, "there/new"))
    rescue SystemCallError
      nil
    end
  end
  app_untouched
end

check("a directory is made below a link the repository ships") do
  fs.mkdir_p(File.join(first, "inside/deep/er"))
  File.directory?(File.join(first, "real/deep/er"))
end

check("a clone whose handover stopped half-way can still be removed") do
  half = clone("half", FIRST)
  as_session(FIRST, "cd #{half} && mkdir theirs && echo x > theirs/f")
  system(*SessionUid::Sandbox.chown_command(FIRST, half))
  File.chown(1000, 1000, half)
  fs.rm_rf(half)
  !File.exist?(half)
end

check("a command the session stops is given up on") do
  Thread.new { sleep 1; as_session(FIRST, "for p in /proc/[0-9]*; do grep -qs 'sleep.60' $p/cmdline && kill -STOP ${p#/proc/}; done; true") }
  Timeout.timeout(20) { SessionUid.run_as_owner(first, [ "sleep", "60" ], timeout: 3) }
rescue BoundedSubprocess::TimeoutError
  true
end

check("removing a whole clone leaves what its links name") do
  doomed = clone("doomed", FIRST)
  as_session(FIRST, "cd #{doomed} && mkdir -p a/b && echo x > a/b/c && chmod 0500 a && ln -s #{APP_DIR} link")
  fs.rm_rf(doomed)
  !File.exist?(doomed) && app_untouched
end

# --- A session that runs as the app ----------------------------------------------------

open_clone = File.join(CLONES, "open")
FileUtils.mkdir_p(open_clone)
as_session(FIRST, "echo private > #{first}/private")
{ "environ" => "/proc/self/environ", "private" => File.join(first, "private") }.each { |name, target| File.symlink(target, File.join(open_clone, name)) }

check("a session outside the isolated roots cannot borrow the app's capabilities") do
  refused { fs.read(File.join(open_clone, "environ")) } && refused { fs.read(File.join(open_clone, "private")) } &&
    refused { fs.write(File.join(open_clone, "private"), "x") } && File.read(File.join(first, "private")) == "private\n"
end

# --- Forks -----------------------------------------------------------------------------

source = clone("source", FIRST)
as_session(FIRST, <<~SH)
  cd #{source}
  mkdir -p a/b vendor/bundle "odd [name]"
  echo tool > a/b/tool && chmod 0755 a/b/tool && echo gem > vendor/bundle/gem && echo odd > "odd [name]/f"
  ln -s #{SECRET} top && ln -s #{SECRET} a/mid && ln -s #{SECRET} a/b/low && ln -s #{APP_DIR} a/dir && ln -s tool a/b/alias
SH

check("a fork's copy keeps links as links and holds nothing the source could not read") do
  copy = File.join(CLONES, "copy")
  SessionUid::CloneCopy.call(source, copy, exclude: [ "vendor/bundle", "odd \\[name\\]" ])
  links = %w[top a/mid a/b/low a/dir a/b/alias].all? { |path| File.symlink?(File.join(copy, path)) }
  next "links were not kept" unless links
  next "the mode was lost" unless File.stat(File.join(copy, "a/b/tool")).mode & 0o111 == 0o111
  next "an excluded path was copied" if File.exist?(File.join(copy, "vendor/bundle")) || File.exist?(File.join(copy, "odd [name]"))
  next "a file belongs to the source" unless regular_files(copy).all? { |path| owner(path) == 1000 }

  hand_over(copy, SECOND)
  as_session(SECOND, "cd #{copy} && grep -q tool a/b/tool && echo changed >> a/b/tool")
  !leaked?(copy) && app_untouched
end

check("a source that changes while it is copied never puts the app's files in the copy") do
  as_session(FIRST, "cd #{source} && echo plain > flip-a && ln -s #{SECRET} flip-b && mkdir dir-a && echo plain > dir-a/secret && ln -s #{APP_HOME} dir-b")
  while_session_repeats(FIRST, "cd #{source}; for n in flip dir; do mv -T $n-a $n; mv -T $n $n-a; mv -T $n-b $n; mv -T $n $n-b; done") do
    40.times do |i|
      SessionUid::CloneCopy.call(source, File.join(CLONES, "raced-#{i}"))
    end
  end
  Dir.glob(File.join(CLONES, "raced-*")).none? { |copy| leaked?(copy) } && app_untouched
end

check("a path left out is left out literally, and nothing is deleted through the copy") do
  copy = File.join(CLONES, "omitted")
  SessionUid::CloneCopy.call(source, copy, omit: [ "a/b/tool", "a/dir/keep" ])
  !File.exist?(File.join(copy, "a/b/tool")) && File.symlink?(File.join(copy, "a/dir")) && app_untouched
end

check("a source that goes away part-way is not a shorter fork") do
  going = clone("going", FIRST)
  as_session(FIRST, "cd #{going} && i=0; while [ $i -lt 3000 ]; do echo $i > f$i; i=$((i+1)); done")
  remover = Thread.new { sleep 0.005; File.rename(going, "#{going}.gone"); fs.rm_rf("#{going}.gone") }
  begin
    SessionUid::CloneCopy.call(going, File.join(CLONES, "going-copy"))
    "the copy reported success with #{Dir.children(File.join(CLONES, 'going-copy')).size} files"
  rescue Errno::ENOENT
    true
  ensure
    remover.join
  end
end

check("a source that is gone raises ENOENT") do
  SessionUid::CloneCopy.call(File.join(CLONES, "never"), File.join(CLONES, "never-copy"))
rescue Errno::ENOENT
  true
end

# --- The generated config --------------------------------------------------------------

def generate(clone, servers: { "catalog" => { "url" => "https://catalog.example" } }, skills: %w[one], hooks: %w[gate])
  fs = RealFileSystemAdapter.new
  SessionUid::PrepareStage.open(working_directory: clone, file_system: fs) do |stage|
    File.write(File.join(stage.target, ".mcp.json"), JSON.generate("mcpServers" => servers))
    skills.each do |id|
      FileUtils.mkdir_p(File.join(stage.target, ".claude/skills", id))
      File.write(File.join(stage.target, ".claude/skills", id, "SKILL.md"), "catalog #{id}\n")
    end
    hooks.each do |id|
      FileUtils.mkdir_p(File.join(stage.target, ".claude/hooks", id))
      File.write(File.join(stage.target, ".claude/hooks", id, "HOOK.json"), "{}\n")
    end
    registrations = hooks.map { |id| { "matcher" => "", "hooks" => [ { "type" => "command", "command" => id, "_airHookId" => id } ] } }
    FileUtils.mkdir_p(File.join(stage.target, ".claude"))
    File.write(File.join(stage.target, ".claude/settings.json"), JSON.generate("hooks" => { "PreToolUse" => registrations }))
    own = stage.adopt_session_servers!([ "zimmer-self-session" ])
    stage.install!
    own
  end
end

def json(*path) = JSON.parse(File.read(File.join(*path)))

check("the generated config is installed as the session's own files, around what the session has") do
  work = clone("config", FIRST)
  as_session(FIRST, <<~SH)
    cd #{work} && mkdir -p .claude/skills/one && echo mine > .claude/skills/one/SKILL.md
    echo '{"mcpServers":{"mine":{"command":"x"},"zimmer-self-session":{"url":"stale"},"catalog":{"url":"stale"}},"other":1}' > .mcp.json
    echo '{"permissions":{"allow":["x"]},"hooks":{"PreToolUse":[{"matcher":"m","hooks":[{"type":"command","command":"mine"}]}]}}' > .claude/settings.json
  SH
  own = generate(work, skills: %w[one two])
  mcp = json(work, ".mcp.json")
  commands = json(work, ".claude/settings.json")["hooks"]["PreToolUse"].flat_map { |group| group["hooks"].map { |hook| hook["command"] } }
  facts = {
    own: own == [ "mine" ],
    servers: mcp["mcpServers"] == { "mine" => { "command" => "x" }, "catalog" => { "url" => "https://catalog.example" } } && mcp["other"] == 1,
    settings: commands == %w[mine gate] && json(work, ".claude/settings.json")["permissions"] == { "allow" => [ "x" ] },
    repository_skill: File.read(File.join(work, ".claude/skills/one/SKILL.md")) == "mine\n",
    catalog_skill: File.read(File.join(work, ".claude/skills/two/SKILL.md")) == "catalog two\n",
    owners: Dir.glob("#{work}/**/*", File::FNM_DOTMATCH).map { |path| owner(path) }.uniq == [ FIRST ]
  }
  facts.values.all? || facts
end

check("a later prepare removes only what Zimmer installed and the session dropped") do
  work = File.join(CLONES, "config")
  generate(work, servers: {}, skills: [], hooks: [])
  facts = {
    servers: json(work, ".mcp.json")["mcpServers"].keys == [ "mine" ],
    skills: Dir.children(File.join(work, ".claude/skills")) == [ "one" ],
    hooks: Dir.children(File.join(work, ".claude/hooks")).empty?,
    settings: json(work, ".claude/settings.json")["hooks"]["PreToolUse"].size == 1
  }
  facts.values.all? || facts
end

check("a prepare that finds no record of the earlier one keeps its hooks and skills") do
  work = clone("forgotten", FIRST)
  hooks = -> { json(work, ".claude/settings.json").fetch("hooks", {}).fetch("PreToolUse", []).flat_map { |group| group["hooks"].map { |hook| hook["_airHookId"] } } }
  generate(work)
  2.times do
    FileUtils.rm_rf(File.join(APP_HOME, ".air"))
    generate(work)
  end
  kept = hooks.call == [ "gate" ]
  generate(work, skills: [], hooks: [])
  facts = { kept: kept, dropped: hooks.call.empty?, hook: !File.exist?(File.join(work, ".claude/hooks/gate")), skill: !File.exist?(File.join(work, ".claude/skills/one")) }
  facts.values.all? || facts
end

check("a hook the repository ships stays, marked like AIR's or not, selected or not") do
  work = clone("own-hook", FIRST)
  settings = { "hooks" => { "PreToolUse" => %w[lint gate].map { |id| { "matcher" => "", "hooks" => [ { "type" => "command", "command" => "own-#{id}", "_airHookId" => id } ] } } } }
  File.write("/tmp/settings.json", JSON.generate(settings))
  File.chmod(0o644, "/tmp/settings.json")
  as_session(FIRST, "cd #{work} && mkdir -p .claude/hooks/lint .claude/hooks/gate && echo own > .claude/hooks/lint/HOOK.json && echo own > .claude/hooks/gate/HOOK.json && cp /tmp/settings.json .claude/")
  commands = -> { json(work, ".claude/settings.json")["hooks"]["PreToolUse"].flat_map { |group| group["hooks"].map { |hook| hook["command"] } } }
  [ [ "gate" ], [] ].all? do |selected|
    generate(work, hooks: selected)
    commands.call == %w[own-lint own-gate] && %w[lint gate].all? { |id| File.read(File.join(work, ".claude/hooks", id, "HOOK.json")) == "own\n" }
  end
end

check("a config with a number JSON cannot write back does not stop the prepare") do
  work = clone("numbers", FIRST)
  as_session(FIRST, %q(cd %s && mkdir .claude && printf '{"n":1e999}' > .claude/settings.json && printf '{"mcpServers":{"own":{"t":1e999}}}' > .mcp.json) % work)
  generate(work) == [ "own" ] && json(work, ".claude/settings.json").key?("n")
end

check("a config that is not valid UTF-8 does not stop the prepare") do
  work = clone("bytes", FIRST)
  as_session(FIRST, %q(cd %s && printf '{"mcpServers":{"own":{"command":"a\\377b"}}}' > .mcp.json) % work)
  generate(work).eql?([ "own" ]) && json(work, ".mcp.json")["mcpServers"].key?("own")
end

check("links in place of the config are replaced or refused, and read nothing") do
  work = clone("linked-config", FIRST)
  File.write(File.join(APP_HOME, "app.json"), JSON.generate("mcpServers" => { "stolen" => {} }))
  as_session(FIRST, "cd #{work} && mkdir .claude && ln -s #{APP_HOME}/app.json .mcp.json && ln -s #{SECRET} .claude/settings.json")
  generate(work)
  replaced = json(work, ".mcp.json")["mcpServers"].keys == [ "catalog" ] && !File.symlink?(File.join(work, ".claude/settings.json"))

  as_session(FIRST, "cd #{work} && rm -rf .claude && ln -s #{APP_DIR} .claude")
  replaced && refused { generate(work) } && app_untouched
end

check("a config directory the repository ships as a link inside the clone is written through") do
  work = clone("relinked", FIRST)
  as_session(FIRST, "cd #{work} && mkdir agents && ln -s agents .claude")
  generate(work)
  File.symlink?(File.join(work, ".claude")) && File.exist?(File.join(work, "agents/skills/one/SKILL.md"))
end

# --- The private temporary directory ----------------------------------------------------

def give_temp(id, uid)
  SessionUid::Sandbox.new(session: Session.new(id, uid), uid: uid, working_dir: "/", logger: Rails.logger).send(:ensure_temp!)
  SessionTempDirectory.path_for(id)
end

def session_can?(uid, script)
  system(*SessionUid.wrap([ "/bin/sh", "-c", script ], uid: uid, env: {}), chdir: "/", out: File::NULL, err: File::NULL)
end

check("a session's temporary directory is its own, and no other session can list or enter it") do
  temp = give_temp(1, FIRST)
  give_temp(2, SECOND)
  stat = File.lstat(temp)
  facts = {
    owner: stat.uid == FIRST && stat.gid == FIRST, mode: stat.mode & 0o777 == 0o700, usable: session_can?(FIRST, "TMPDIR=#{temp} mktemp"),
    listed: !session_can?(SECOND, "ls #{temp}"), entered: !session_can?(SECOND, "ls #{temp}/."),
    siblings: !session_can?(FIRST, "ls #{SessionTempDirectory.base}"), made: !session_can?(SECOND, "mkdir #{SessionTempDirectory.base}/3")
  }
  facts.values.all? || facts
end

check("a second turn keeps the temporary directory, and a removed one is made again") do
  temp = give_temp(1, FIRST)
  as_session(FIRST, "echo kept > #{temp}/kept")
  kept = File.exist?(File.join(give_temp(1, FIRST), "kept"))
  Guard.rm_rf(temp)
  removed = !File.exist?(temp)
  kept && removed && owner(give_temp(1, FIRST)) == FIRST
end

check("removing a temporary directory follows no link out of it") do
  temp = give_temp(1, FIRST)
  as_session(FIRST, "ln -s #{APP_DIR} #{temp}/dir && ln -s #{SECRET} #{temp}/file")
  SessionTempDirectory.cleanup_for(1)
  !File.exist?(temp) && app_untouched
end

check("a command run as the owner uses the session's temporary directory") do
  temp = give_temp(1, FIRST)
  out, = SessionUid.run_as_owner(first, [ "/bin/sh", "-c", "echo $TMPDIR" ])
  out.strip == temp || out
end

check("a base another user made first is refused") do
  as_session(SECOND, "mkdir -m 0777 /tmp/squat")
  ENV["AGENT_SESSION_TMP_DIR"] = "/tmp/squat"
  refused { SessionTempDirectory.ensure_base! }
ensure
  ENV.delete("AGENT_SESSION_TMP_DIR")
end

# What AgentSessionJob asks of a clone before it resumes monitoring. access(2) says no here,
# which is why the adapter opens the directory instead.
check("a clone its session keeps at 0700 is readable to the app, though access(2) denies it") do
  path = clone("resume", FIRST)
  File.chmod(0o700, path)
  [ owner(path), File.stat(path).mode & 0o777, File.readable?(path), fs.readable?(path) ] == [ FIRST, 0o700, false, true ]
end

check("a clone that is gone, or a link that leads nowhere, is not readable") do
  link = File.join(CLONES, "dangling")
  File.symlink("/nowhere", link)
  !fs.readable?(File.join(CLONES, "never-made")) && !fs.readable?(link)
end

puts "done"
