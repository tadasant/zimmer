#!/usr/bin/env ruby
# frozen_string_literal: true

# GHCR retention selector for ghcr.io/tadasant/zimmer.
#
# Keeps at most RETENTION_LIMIT (default 50) container versions, choosing which
# to KEEP with this priority order (higher tiers are protected first, so when the
# cap forces a trade-off the lower tiers are pruned first):
#
#   Tier 1  latest version within each MAJOR
#   Tier 2  latest version within each MINOR (major.minor)
#   Tier 3  latest 20 PATCH releases within the latest major.minor line
#   Tier 4  a ~modulo-10 cadence across the remaining older versions,
#           favoring more recent ones (fills whatever slots remain up to the cap)
#
# Versions listed in scripts/ghcr_protected_versions.txt (by tag or digest), and
# the child manifests of those that are an index, are kept on top of the cap.
#
# Everything not selected to keep is pruned. The selection logic is pure and unit
# tested (see scripts/ghcr_retention_test.rb); the GitHub API glue at the bottom
# is only exercised when run as a CLI with a token.
#
# Usage (dry run):   ruby scripts/ghcr_retention.rb --dry-run
# Usage (prune):     GITHUB_TOKEN=... ruby scripts/ghcr_retention.rb --prune
# Usage (restore):   GITHUB_TOKEN=... ruby scripts/ghcr_retention.rb --restore ID [ID...]
#   Undeletes package versions by id, within GitHub's 30 days. The ids are in the
#   log of the run that deleted them.
#
# Env:
#   GITHUB_TOKEN         token with delete:packages (and read:packages) scope
#   GHCR_OWNER           default "tadasant"
#   GHCR_PACKAGE         default "zimmer"
#   GHCR_OWNER_TYPE      "users" (default) or "orgs"
#   RETENTION_LIMIT      default 50

module GhcrRetention
  DEFAULT_LIMIT = 50
  LATEST_PATCHES_IN_LEAD_LINE = 20
  CADENCE = 10

  Version = Struct.new(:raw, :major, :minor, :patch, :id) do
    def line = [ major, minor ]
    def <=>(other) = [ major, minor, patch ] <=> [ other.major, other.minor, other.patch ]
    include Comparable
  end

  module_function

  # Parse "v1.2.3" / "1.2.3" / "1.2.3-rc1" (build/prerelease suffix ignored for
  # ordering). Returns nil for non-semver tags (e.g. "latest", "sha-abc123") so
  # they are ignored by the selector and never counted toward the cap.
  def parse(raw, id: nil)
    m = raw.to_s.strip.match(/\Av?(\d+)\.(\d+)\.(\d+)/)
    return nil unless m

    Version.new(raw, m[1].to_i, m[2].to_i, m[3].to_i, id)
  end

  # Accepts an array of raw tag strings OR pre-parsed Version structs.
  # Returns the Versions to KEEP, in priority order, capped at `limit`.
  def select_to_keep(versions, limit: DEFAULT_LIMIT)
    parsed = versions.map { |v| v.is_a?(Version) ? v : parse(v) }.compact
    return [] if parsed.empty?

    # Newest first, de-duplicated by (major,minor,patch).
    sorted = parsed.sort.reverse.uniq { |v| [ v.major, v.minor, v.patch ] }

    keep = []
    add = ->(v) { keep << v unless keep.any? { |k| k.line == v.line && k.patch == v.patch } }

    # Tier 1: latest within each major.
    sorted.group_by(&:major).each_value { |vs| add.call(vs.max) }

    # Tier 2: latest within each minor.
    sorted.group_by(&:line).each_value { |vs| add.call(vs.max) }

    # Tier 3: latest N patches within the leading major.minor line.
    lead = sorted.first.line
    sorted.select { |v| v.line == lead }.first(LATEST_PATCHES_IN_LEAD_LINE).each { |v| add.call(v) }

    # Tier 4: modulo-cadence across remaining older versions, most-recent first.
    remaining = sorted.reject { |v| keep.include?(v) }
    remaining.each_with_index { |v, i| add.call(v) if (i % CADENCE).zero? }

    keep.uniq.first(limit)
  end

  # The complement: Versions to prune (everything parseable that isn't kept).
  # Non-semver tags are never returned (never pruned by this tool). Neither is a
  # version whose id is in `protected_ids`, or whose id also carries a kept tag:
  # deletion is per id, and takes every tag on it.
  def select_to_prune(versions, limit: DEFAULT_LIMIT, protected_ids: [])
    parsed = versions.map { |v| v.is_a?(Version) ? v : parse(v) }.compact
                     .uniq { |v| [ v.major, v.minor, v.patch ] }
    keep = select_to_keep(parsed, limit: limit)
    kept = keep.map { |v| [ v.major, v.minor, v.patch ] }.to_set
    spared_ids = (protected_ids + keep.map(&:id)).compact.to_set
    parsed.reject { |v| kept.include?([ v.major, v.minor, v.patch ]) || spared_ids.include?(v.id) }
  end

  # Tags and digests from the protected list's text.
  def parse_protected_list(text)
    text.lines.map { |line| line.sub(/#.*/, "").strip }.reject(&:empty?)
  end

  # The package version (as the GitHub API returns it) a tag or digest names. A
  # container version's `name` is its digest.
  def find_version(package_versions, ref)
    package_versions.find { |v| v["name"] == ref || tags_of(v).include?(ref) }
  end

  def tags_of(package_version)
    package_version.dig("metadata", "container", "tags") || []
  end

  # Digests of the manifests an index points at; empty for a plain manifest.
  def child_digests(manifest)
    (manifest["manifests"] || []).map { |m| m.fetch("digest") }
  end

  # Resolves the protected refs, and the children of each, to package versions.
  # `fetch_manifest` takes a digest and returns the parsed manifest. Returns
  # [versions, missing refs].
  def resolve_protected(package_versions, refs, fetch_manifest:)
    found = []
    missing = []
    refs.each do |ref|
      version = find_version(package_versions, ref)
      next missing << ref if version.nil?

      found << version
      child_digests(fetch_manifest.call(version["name"])).each do |digest|
        child = find_version(package_versions, digest)
        child ? found << child : missing << "#{digest} (child of #{ref})"
      end
    end
    [ found.uniq { |v| v["id"] }, missing ]
  end
end

require "set"

# ---- CLI / GitHub API glue (only runs when invoked directly) ----------------
if __FILE__ == $PROGRAM_NAME
  require "net/http"
  require "json"
  require "uri"

  owner = ENV.fetch("GHCR_OWNER", "tadasant")
  package = ENV.fetch("GHCR_PACKAGE", "zimmer")
  owner_type = ENV.fetch("GHCR_OWNER_TYPE", "users")
  limit = Integer(ENV.fetch("RETENTION_LIMIT", GhcrRetention::DEFAULT_LIMIT))
  dry_run = ARGV.include?("--dry-run") || !ARGV.include?("--prune")
  token = ENV["GITHUB_TOKEN"]
  abort "GITHUB_TOKEN required" if token.nil? || token.empty?

  base = "https://api.github.com/#{owner_type}/#{owner}/packages/container/#{package}/versions"

  def gh(uri, token, method: :get)
    req = Net::HTTP.const_get(method.to_s.capitalize).new(uri)
    req["Authorization"] = "Bearer #{token}"
    req["Accept"] = "application/vnd.github+json"
    req["X-GitHub-Api-Version"] = "2022-11-28"
    Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |h| h.request(req) }
  end

  # Reads a manifest from the registry with an anonymous pull token (the package is public).
  def registry_manifest(repository, digest)
    res = Net::HTTP.get_response(URI("https://ghcr.io/token?scope=repository:#{repository}:pull"))
    abort "Registry token error #{res.code}" unless res.code.to_i == 200

    uri = URI("https://ghcr.io/v2/#{repository}/manifests/#{digest}")
    req = Net::HTTP::Get.new(uri)
    req["Authorization"] = "Bearer #{JSON.parse(res.body).fetch("token")}"
    req["Accept"] = %w[
      application/vnd.oci.image.index.v1+json
      application/vnd.docker.distribution.manifest.list.v2+json
      application/vnd.oci.image.manifest.v1+json
      application/vnd.docker.distribution.manifest.v2+json
    ].join(", ")
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |h| h.request(req) }
    abort "Registry error #{res.code} reading #{digest}" unless res.code.to_i == 200

    JSON.parse(res.body)
  end

  if ARGV.include?("--restore")
    ids = ARGV - [ "--restore" ]
    abort "--restore takes numeric package version ids only" if ids.empty? || !ids.all?(/\A\d+\z/)

    failed = false
    ids.each do |id|
      res = gh(URI("#{base}/#{id}/restore"), token, method: :post)
      unless res.code.to_i == 204
        failed = true
        puts "  restore id=#{id}: FAILED #{res.code} #{res.body}"
        next
      end

      puts "  restore id=#{id}: ok"
      res = gh(URI("#{base}/#{id}"), token)
      version = res.code.to_i == 200 ? JSON.parse(res.body) : {}
      puts "    #{version["name"] || "read-back failed: #{res.code}"} tags: #{GhcrRetention.tags_of(version).join(", ")}"
    end
    exit(failed ? 1 : 0)
  end

  # Paginate all versions. Each version has an id and metadata.container.tags[].
  page = 1
  package_versions = []
  raw_versions = []
  loop do
    res = gh(URI("#{base}?per_page=100&page=#{page}"), token)
    abort "GitHub API error #{res.code}: #{res.body}" unless res.code.to_i == 200

    batch = JSON.parse(res.body)
    break if batch.empty?

    package_versions.concat(batch)
    batch.each do |v|
      GhcrRetention.tags_of(v).each do |tag|
        parsed = GhcrRetention.parse(tag, id: v["id"])
        raw_versions << parsed if parsed
      end
    end
    page += 1
  end

  refs = GhcrRetention.parse_protected_list(File.read(File.join(__dir__, "ghcr_protected_versions.txt")))
  protected_versions, missing = GhcrRetention.resolve_protected(
    package_versions, refs, fetch_manifest: ->(digest) { registry_manifest("#{owner}/#{package}", digest) }
  )

  prune = GhcrRetention.select_to_prune(raw_versions, limit: limit, protected_ids: protected_versions.map { |v| v["id"] })
  keep = GhcrRetention.select_to_keep(raw_versions, limit: limit)

  puts "Parsed semver versions: #{raw_versions.uniq { |v| [ v.major, v.minor, v.patch ] }.size}"
  puts "Keeping #{keep.size}: #{keep.map(&:raw).join(', ')}"
  puts "Protected #{protected_versions.size} (kept on top of the cap):"
  protected_versions.each do |v|
    puts "  #{v["name"]} (id=#{v["id"]}) tags: #{GhcrRetention.tags_of(v).join(", ")}"
  end
  puts "Pruning #{prune.size}: #{prune.map(&:raw).join(', ')}"

  # A protected version that is gone is either already lost or a typo in the list.
  # Both need a person before anything else is deleted.
  abort "\nProtected but not in the registry: #{missing.join(', ')}. Nothing deleted." if missing.any?

  if dry_run
    puts "\n[dry-run] no deletions performed. Pass --prune to delete."
  else
    prune.each do |v|
      next if v.id.nil?

      res = gh(URI("#{base}/#{v.id}"), token, method: :delete)
      ok = [ 204, 200 ].include?(res.code.to_i)
      puts "  delete #{v.raw} (id=#{v.id}): #{ok ? 'ok' : "FAILED #{res.code}"}"
    end
  end
end
