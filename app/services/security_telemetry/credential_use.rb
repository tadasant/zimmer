# frozen_string_literal: true

require "ipaddr"

module SecurityTelemetry
  # How the busiest and the most widely used accepted credential were used over
  # the window: the most distinct client networks any one API key or OAuth grant
  # was used from, and the most calls any one made. A copied key that works is
  # refused nowhere, so these are the readings it moves.
  #
  # == Why not a counter
  #
  # A network seen by two processes, or in two buckets, is one network. Distinct
  # counts do not add up, so each process stores the set it saw and the report
  # takes the union per credential before it counts.
  #
  # Each process owns one entry per bucket, a snapshot of everything it saw in
  # that bucket, and rewrites it whole when it changes. The entry's number comes
  # from an atomic increment of the bucket's writer counter, so no two processes
  # share one, no write is a read-modify-write, and a report finds every entry by
  # reading the counter. That holds while Redis keeps the counter: if it is lost,
  # that bucket undercounts. A snapshot whose write failed is written again on the
  # next flush, so a short outage in which Redis keeps its data costs nothing.
  #
  # Snapshots go through the cache's coder, so in production they are signed
  # (SignedCacheCoder) and one this deployment did not write reads as absent. One
  # of an unexpected shape is skipped, so it cannot take the rest of the security
  # report down with it.
  #
  # == What is stored
  #
  # Per bucket and process: for each credential, a digest standing for it, its
  # call count, and a digest for each network. A digest is a truncated HMAC under
  # a key derived from the app's secret. It only has to be equal to itself, so
  # neither the address, the network nor the credential's id is stored, in Redis
  # or in this object. The network's digest covers the credential too, so the
  # same network under two credentials does not match. Every stored entry expires
  # SecurityTelemetry::TTL after its bucket began.
  #
  # == Bounds
  #
  # A snapshot holds at most CREDENTIAL_CAP credentials and NETWORK_CAP networks
  # for each, and a process holds at most BUCKETS snapshots. The reported network
  # count stops at NETWORK_CAP: past it, "used from everywhere" is the answer.
  class CredentialUse
    NETWORK_CAP = 64
    # Far more credentials than one circle of trust holds. One past it goes
    # uncounted in that process for that bucket.
    CREDENTIAL_CAP = 256
    IPV4_PREFIX = 24
    IPV6_PREFIX = 48
    DIGEST_CHARS = 16

    Usage = Struct.new(:calls, :networks)
    Snapshot = Struct.new(:writer, :dirty, :usages)

    # The network an address belongs to, or nil for anything that is not an address.
    def self.network_of(address)
      ip = IPAddr.new(address.to_s.split("%", 2).first.to_s).native
      ip.mask(ip.ipv4? ? IPV4_PREFIX : IPV6_PREFIX).to_s
    rescue IPAddr::Error
      nil
    end

    def initialize
      @snapshots = {} # bucket => Snapshot
      @lock = Mutex.new # guards @snapshots; never held across a store call
      @flush_lock = Mutex.new # one flush at a time; never taken by `record`
    end

    # Memory only.
    #
    # @param credential [String] what names the credential; only its digest is kept
    # @param address [String, nil] the client address; only its network's digest is kept
    def record(credential, address, now: Time.current)
      network = self.class.network_of(address)
      id = digest("credential", credential)
      network_id = digest("network", credential, network) if network
      bucket = SecurityTelemetry.bucket_for(now)

      @lock.synchronize do
        snapshot = @snapshots[bucket] ||= Snapshot.new(nil, false, {})
        usage = snapshot.usages[id]
        if usage.nil?
          next if snapshot.usages.size >= CREDENTIAL_CAP

          usage = snapshot.usages[id] = Usage.new(0, Set.new)
        end
        usage.calls += 1
        usage.networks << network_id if network_id && usage.networks.size < NETWORK_CAP
        snapshot.dirty = true
        prune(bucket)
      end
      nil
    end

    # Writes every changed snapshot, and forgets those that are written and over.
    # Stops at the first write the store does not take, and keeps it for next time.
    def flush!(now: Time.current)
      @flush_lock.synchronize do
        current = SecurityTelemetry.bucket_for(now)
        dirty = @lock.synchronize do
          prune(current)
          @snapshots.select { |_bucket, snapshot| snapshot.dirty }.keys
        end
        dirty.each { |bucket| break unless write(bucket, now) }
        @lock.synchronize { @snapshots.delete_if { |bucket, snapshot| bucket < current && !snapshot.dirty } }
      end
      nil
    end

    # @return [Hash] the two maxima over the window, from every process's stored snapshots
    def self.report(now: Time.current)
      current = SecurityTelemetry.bucket_for(now)
      buckets = (0...BUCKETS).map { |offset| current - offset }
      writers = Rails.cache.read_multi(*buckets.map { |bucket| writers_key(bucket) }, raw: true)
      keys = buckets.flat_map do |bucket|
        (1..writers[writers_key(bucket)].to_i).map { |writer| snapshot_key(bucket, writer) }
      end
      stored = keys.empty? ? {} : Rails.cache.read_multi(*keys)

      calls = Hash.new(0)
      networks = Hash.new { |hash, id| hash[id] = Set.new }
      stored.each_value do |usages|
        next unless well_formed?(usages)

        usages.each do |id, (count, network_ids)|
          calls[id] += count
          networks[id].merge(network_ids)
        end
      end

      {
        max_networks_per_credential: [ networks.each_value.map(&:size).max || 0, NETWORK_CAP ].min,
        max_calls_per_credential: calls.each_value.max || 0
      }
    end

    def self.well_formed?(usages)
      usages.is_a?(Hash) && usages.each_value.all? { |usage| usage in [ Integer, Array ] }
    end
    private_class_method :well_formed?

    def self.writers_key(bucket) = "#{KEY_PREFIX}:credential_use:#{bucket}:writers"
    def self.snapshot_key(bucket, writer) = "#{KEY_PREFIX}:credential_use:#{bucket}:#{writer}"

    private

    # @return [Boolean] whether the store took it
    def write(bucket, now)
      snapshot = @lock.synchronize { @snapshots[bucket] }
      return true if snapshot.nil?

      expires_in = bucket * BUCKET.to_i + TTL.to_i - now.to_i
      # nil when the store is down.
      snapshot.writer ||= Rails.cache.increment(self.class.writers_key(bucket), 1, expires_in: expires_in)
      return false if snapshot.writer.nil?

      # Cleared before the write, so a call recorded during it marks the snapshot again.
      usages = @lock.synchronize do
        snapshot.dirty = false
        snapshot.usages.transform_values { |usage| [ usage.calls, usage.networks.to_a ] }
      end
      stored = false
      begin
        stored = Rails.cache.write(self.class.snapshot_key(bucket, snapshot.writer), usages, expires_in: expires_in).present?
      ensure
        @lock.synchronize { snapshot.dirty = true } unless stored
      end
    end

    # Drops what no report will read again. Call with @lock held.
    def prune(current)
      @snapshots.delete_if { |bucket, _snapshot| bucket <= current - BUCKETS }
    end

    def digest(*parts)
      OpenSSL::HMAC.hexdigest("SHA256", hmac_key, parts.join("\0"))[0, DIGEST_CHARS]
    end

    def hmac_key
      @hmac_key ||= Rails.application.key_generator.generate_key("security_telemetry/credential_use", 32)
    end
  end
end
