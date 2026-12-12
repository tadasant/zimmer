# frozen_string_literal: true

# The three numbers that size Zimmer's pre-warming, as runtime settings.
#
# == Resolution
#
# Each knob resolves the same way, first answer wins, and the result is clamped
# to the knob's bounds:
#
#   1. the AppSetting column, when it is set (not NULL);
#   2. the ENV variable that sized it before it was a setting;
#   3. the shipped default.
#
# So a deployment that never sets one behaves exactly as it did when the ENV
# variable was the only way, and clearing a setting hands the knob back to ENV.
#
# == Cost
#
# One read of the AppSetting row per call, uncached. The pools ask for their size
# on each one-minute refill, on each health report and in each `serves?` check at
# a session start, so a primary-key read is cheap next to what those do. A caller
# that already holds the row passes it as `setting:`.
#
# == Changing one
#
# #apply! is the single write path, used by the Settings page, REST and the
# `set_prewarming_knobs` MCP tool. It saves the row and writes one
# PrewarmingDecision per knob it moved, in one transaction. With `bounded: true`
# (MCP, and REST under an API key) it first enforces the bounded-tuning rules:
# see #bounded_violations.
module PrewarmingKnobs
  Knob = Data.define(:key, :env, :min, :max, :label, :description, :default_proc) do
    def default = default_proc.call
    def range = (min..max)
  end

  # One resolved knob: its value, where that came from, and its bounds.
  Resolved = Data.define(:key, :value, :source, :stored, :env_value, :default, :min, :max, :label)

  # About what one warm Claude Code process holds in RAM, idle with its MCP
  # servers connected. A note for whoever tunes the process count, not a guard.
  PROCESS_MEMORY_MB = 250

  # The bounded-tuning rules (MCP, and REST under an API key).
  MAX_STEP = 1
  MIN_CHANGE_SPACING = 20.hours

  # Turning a pool off, or back on, is a person's decision. A bounded caller can
  # neither set these knobs to 0 nor move them from 0.
  NO_ZERO_FROM_BOUNDED = %w[warm_router_processes warm_clone_pool_size].freeze

  KNOBS = {
    "warm_router_processes" => Knob.new(
      key: "warm_router_processes", env: "WARM_ROUTER_PROCESSES", min: 0, max: 3,
      label: "Warm router processes",
      description: "Idle Claude Code processes kept booted for router sessions, each for a different " \
                   "configuration: the router root's defaults first, then the busiest learned ones. " \
                   "About #{PROCESS_MEMORY_MB} MB of RAM apiece. 0 turns the pool off.",
      default_proc: -> { WarmProcessPool::DEFAULT_SIZE }
    ),
    "warm_clone_pool_size" => Knob.new(
      key: "warm_clone_pool_size", env: "QUICK_ROUTER_WARM_CLONES", min: 0, max: 5,
      label: "Warm clones per key",
      description: "Ready clones kept per pooled (repository, branch). A busy key under the active-roots " \
                   "scope gets at least 2. 0 turns the clone pool off.",
      default_proc: -> { WarmClonePool.default_size }
    ),
    "warm_clone_pool_max_clones" => Knob.new(
      key: "warm_clone_pool_max_clones", env: "WARM_CLONE_POOL_MAX_CLONES", min: 1, max: 30,
      label: "Warm clones in total",
      description: "The most clones the active-roots scope keeps across every key. Has no effect " \
                   "under the router-only scope.",
      default_proc: -> { WarmPoolPolicy::DEFAULT_MAX_CLONES }
    )
  }.freeze

  KEYS = KNOBS.keys.freeze

  # Serializes #apply! across processes, so the spacing rule holds under races.
  ADVISORY_LOCK_KEY = 0x5052_4557 # "PREW"

  # A refusal from #apply!, carrying every rule the request broke.
  class Refused < StandardError
    attr_reader :violations

    def initialize(violations)
      @violations = violations
      super(violations.join(" "))
    end
  end

  module_function

  def knob(key)
    KNOBS.fetch(key.to_s) { raise ArgumentError, "unknown pre-warming knob #{key}" }
  end

  # @return [Integer] the knob's effective value
  def value(key, setting: nil)
    resolve(key, setting: setting).value
  end

  # @return [Resolved]
  def resolve(key, setting: nil)
    spec = knob(key)
    setting ||= AppSetting.current(context: "PrewarmingKnobs.resolve(#{spec.key})")
    stored = stored_value(setting, spec.key)
    env_value = env_value(spec)

    value, source = if !stored.nil? then [ stored, "setting" ]
    elsif !env_value.nil? then [ env_value, "env" ]
    else [ spec.default, "default" ]
    end

    Resolved.new(key: spec.key, value: value.to_i.clamp(spec.min, spec.max), source: source, stored: stored,
                 env_value: env_value, default: spec.default, min: spec.min, max: spec.max, label: spec.label)
  end

  # @return [Array<Resolved>] every knob, from one read of the row
  def resolve_all(setting: nil)
    setting ||= AppSetting.current(context: "PrewarmingKnobs.resolve_all")
    KEYS.map { |key| resolve(key, setting: setting) }
  end

  # The column on this row, or nil when it is unset, the column is not there yet
  # (new code against a schema that predates the migration), or the row is
  # AppSetting::NULL.
  def stored_value(setting, column)
    return nil unless setting.respond_to?(:has_attribute?) && setting.has_attribute?(column)

    setting[column]
  end

  # The ENV variable as an integer, or nil when it is unset or not a number —
  # an unparseable value falls through to the default, as it always did.
  def env_value(spec)
    raw = ENV[spec.env].presence
    raw && Integer(raw, 10)
  rescue ArgumentError
    nil
  end

  # Change knobs and record each change.
  #
  # @param changes [Hash{String=>Integer,nil}] knob => new stored value; nil
  #   clears the setting so the knob falls back to ENV or its default (an
  #   unbounded caller only)
  # @param reason [String] why, required
  # @param actor [String] who, e.g. "web:/settings" or "mcp:session-42"
  # @param bounded [Boolean] enforce #bounded_violations first
  # @param metrics [Hash, #call] the snapshot the decision was made on, or a
  #   callable that builds it — called only when something moves
  # @return [Array<Hash>] one { key:, from:, to:, source_before:, source_after: } per knob that moved
  # @raise [Refused] a rule was broken; nothing was saved
  def apply!(changes:, reason:, actor:, bounded:, metrics: {}, now: Time.current)
    changes = (changes || {}).to_h.transform_keys(&:to_s)
    unknown = changes.keys - KEYS
    raise Refused, [ "Unknown knob(s): #{unknown.join(', ')}. Valid: #{KEYS.join(', ')}." ] if unknown.any?

    violations = []
    parsed = changes.to_h { |key, raw| [ key, parse_value(key, raw, violations) ] }
    raise Refused, violations if violations.any?
    return [] if parsed.empty?

    # Built before the transaction, never inside it: the report rescues its own
    # failures section by section, and a failed statement inside the transaction
    # would already have aborted it, turning the save below into
    # InFailedSqlTransaction. It also keeps the report's scans out of the lock.
    snapshot = (metrics.respond_to?(:call) ? metrics.call : metrics).to_h

    AppSetting.transaction do
      # Two callers checking the spacing rule at once would both pass it.
      AppSetting.connection.execute("SELECT pg_advisory_xact_lock(#{ADVISORY_LOCK_KEY})")

      setting = AppSetting.editable
      before = resolve_all(setting: setting).index_by(&:key)
      # A request for the value a knob already has moves nothing: the value
      # stored, or — with nothing stored — the value it already resolves to from
      # ENV or the default, which storing would only pin. Clearing (nil) a stored
      # value still moves.
      moving = parsed.reject do |key, value|
        value == before[key].stored || (before[key].stored.nil? && !value.nil? && value == before[key].value)
      end
      next [] if moving.empty?

      violations << "A reason is required." if reason.to_s.strip.empty?
      violations.concat(bounded_violations(moving, before: before, setting: setting, now: now)) if bounded
      raise Refused, violations if violations.any?

      setting.policy_change_source = actor
      moving.each { |key, value| setting.public_send(:"#{key}=", value) }
      setting.save!
      after = resolve_all(setting: setting).index_by(&:key)

      moving.keys.map do |key|
        PrewarmingDecision.create!(
          knob: key, from_value: before[key].value, to_value: after[key].value, reason: reason.to_s.strip,
          actor: actor, created_at: now,
          metrics: snapshot.merge("stored_before" => before[key].stored, "stored_after" => after[key].stored,
                                       "source_before" => before[key].source, "source_after" => after[key].source)
        )
        { key: key, from: before[key].value, to: after[key].value,
          source_before: before[key].source, source_after: after[key].source }
      end
    end
  end

  # Record a bounded review that changed nothing.
  def record_review!(reason:, actor:, metrics: {}, now: Time.current)
    raise Refused, [ "A reason is required." ] if reason.to_s.strip.empty?

    metrics = metrics.call if metrics.respond_to?(:call)
    PrewarmingDecision.create!(knob: nil, from_value: nil, to_value: nil, reason: reason.to_s.strip,
                               actor: actor, metrics: metrics, created_at: now)
  end

  # The rules a bounded caller (an agent) is held to, beyond the knob's bounds:
  #
  # * at most MAX_STEP up or down per knob per call;
  # * at most one change per knob per MIN_CHANGE_SPACING, from any surface — so
  #   an agent can neither oscillate nor undo a person's change straight away;
  # * never to or from 0 for the two knobs that turn a pool off: a pool a person
  #   turned off stays off until a person turns it on;
  # * never raise the router process count while the pool's toggle is off,
  #   where the change would do nothing anyone could observe.
  #
  # @return [Array<String>] the rules broken, empty when none
  def bounded_violations(moving, before:, setting:, now: Time.current)
    moving.flat_map do |key, value|
      current = before[key].value
      broken = []
      if value.nil?
        broken << "#{key}: clearing a setting is not a bounded change; set a value."
        next broken
      end
      if NO_ZERO_FROM_BOUNDED.include?(key) && value.zero?
        broken << "#{key}: setting it to 0 turns the pool off, which is a person's decision (Settings page)."
      end
      if NO_ZERO_FROM_BOUNDED.include?(key) && (current.zero? || before[key].stored == 0)
        broken << "#{key}: the pool is off (0); turning it back on is a person's decision (Settings page)."
      end
      if (value - current).abs > MAX_STEP
        broken << "#{key}: #{current} -> #{value} moves by #{(value - current).abs}; at most #{MAX_STEP} per change."
      end
      if key == "warm_router_processes" && value > current && !setting.warm_router_process_enabled?
        broken << "warm_router_processes: the warm router process toggle (Settings -> Experimental) is off, " \
                  "so raising the count would change nothing."
      end
      last = PrewarmingDecision.last_change_for(key)
      if last && last.created_at > now - MIN_CHANGE_SPACING
        next_allowed = last.created_at + MIN_CHANGE_SPACING
        broken << "#{key}: last changed #{last.created_at.utc.iso8601} by #{last.actor}; the next change is " \
                  "allowed after #{next_allowed.utc.iso8601} (one per #{(MIN_CHANGE_SPACING / 1.hour).to_i}h)."
      end
      broken
    end
  end

  def parse_value(key, raw, violations)
    spec = knob(key)
    return nil if raw.nil? || raw.to_s.strip.empty?

    value = raw.is_a?(Integer) ? raw : Integer(raw.to_s.strip, 10)
    unless spec.range.cover?(value)
      violations << "#{key}: #{value} is outside #{spec.min}-#{spec.max}."
    end
    value
  rescue ArgumentError, TypeError
    violations << "#{key}: #{raw.inspect} is not a whole number."
    nil
  end
end
