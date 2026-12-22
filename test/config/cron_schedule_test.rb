# frozen_string_literal: true

require "test_helper"
require "json"

# The check on config/cron_schedule.rb.
#
# A cron entry that goes missing is silent: no error, no log, no alert, just a job that
# never runs. GithubTriggerPollerJob was once scheduled in production and not staging, and
# the omission was invisible until the trigger was exercised end-to-end there -- the UI
# accepted it, the condition validated, and the poller simply never ticked.
#
# So the first job here is the boring one: pin the fully resolved hash for every
# environment against test/fixtures/files/good_job_cron_schedule.json, so a typo'd
# expression, a dropped entry or a duplicated key fails CI rather than quietly stopping a
# job forever. That snapshot is a record of what the three environment files scheduled
# before tadasant/zimmer#457 consolidated them, which is what makes the consolidation
# provably behaviour-preserving. Changing a schedule means regenerating it, on purpose, in
# a diff a reviewer can read -- the command is in docs/operate/background-jobs.md.
class CronScheduleTest < ActiveSupport::TestCase
  SCHEDULE_FILE = Rails.root.join("config/cron_schedule.rb")
  PINNED = JSON.parse(Rails.root.join("test/fixtures/files/good_job_cron_schedule.json").read).freeze

  # Jobs production schedules and staging does not, each with the reason. It is empty, and
  # empty is the rule rather than an accident: staging exists to rehearse production, so an
  # omission is only legitimate when the reason is about staging itself -- a resource
  # staging does not have, or a signal that would be production's rather than staging's own.
  #
  # "It pages #alerts" is not one of those reasons, and the schedule never treated it as one:
  # staging schedules GithubTriggerHealthCheckJob, SystemHealthMonitorJob,
  # ElicitationEndpointHealthCheckJob and both trigger pollers. On staging none of them reaches
  # the channel at all -- staging reports into a GlitchTip project with no recipient, and the
  # Grafana rule on Zimmer's error logs subtracts staging (tadasant/zimmer#686).
  #
  # Adding a row back is a conscious decision, not a way to silence the test below.
  NOT_ON_STAGING = {}.freeze

  def resolved(environment)
    CronSchedule.for(environment).to_h { |name, entry| [ name.to_s, entry.transform_keys(&:to_s) ] }
  end

  def job_classes(environment)
    CronSchedule.for(environment).values.map { |entry| entry[:class] }.to_set
  end

  # --- the pin -------------------------------------------------------------------

  test "each environment resolves to exactly the pinned schedule" do
    CronSchedule::ENVIRONMENTS.each do |environment|
      expected = PINNED.fetch(environment.to_s)
      actual = resolved(environment)

      assert_equal expected.keys.to_set, actual.keys.to_set,
                   "the set of cron entries for #{environment} changed. Dropped: " \
                   "#{(expected.keys - actual.keys).sort.inspect}; added: " \
                   "#{(actual.keys - expected.keys).sort.inspect}. If that is intended, update " \
                   "test/fixtures/files/good_job_cron_schedule.json in the same commit."

      expected.each do |name, entry|
        assert_equal entry, actual.fetch(name),
                     "the #{name} cron entry for #{environment} changed. Update " \
                     "test/fixtures/files/good_job_cron_schedule.json in the same commit if intended."
      end
    end
  end

  test "the pin covers every environment that has a schedule, and no others" do
    assert_equal CronSchedule::ENVIRONMENTS.map(&:to_s).to_set, PINNED.keys.to_set
  end

  test "every environment file delegates to the single schedule" do
    CronSchedule::ENVIRONMENTS.each do |environment|
      source = Rails.root.join("config/environments/#{environment}.rb").read

      assert_includes source, "config.good_job.cron = CronSchedule.for(:#{environment})",
                      "config/environments/#{environment}.rb no longer resolves its cron from " \
                      "config/cron_schedule.rb"
      refute_includes source, "config.good_job.cron = {",
                      "config/environments/#{environment}.rb declares a cron literal again. That is the " \
                      "duplication tadasant/zimmer#457 removed; a second copy drifts from the first in silence."
    end
  end

  test "the schedule file is required at boot rather than autoloaded" do
    # config/environments/*.rb runs before autoload paths are configured, so an autoloaded
    # constant here would raise NameError during :load_environment_config -- loudly, but
    # in the worker process, which is the one that would otherwise run the whole fleet's
    # cron.
    assert_includes Rails.root.join("config/application.rb").read, %(require_relative "cron_schedule")
  end

  test "no cron entry name is declared twice" do
    # A duplicated key in a Ruby hash literal does not raise: the second silently wins,
    # and the first job is gone. Count the names in the source rather than in the hash.
    names = SCHEDULE_FILE.read.scan(/^    (\w+): \{$/).flatten
    duplicates = names.tally.select { |_, count| count > 1 }.keys

    assert_empty duplicates, "config/cron_schedule.rb declares these entries more than once: #{duplicates.inspect}"
    assert_equal names.size, CronSchedule::ENTRIES.size,
                 "config/cron_schedule.rb has #{names.size} entry names in its source but " \
                 "#{CronSchedule::ENTRIES.size} in ENTRIES"
  end

  test "no entry carries a key nothing reads" do
    # `for` hand-builds the hash GoodJob gets, so a key it does not know about is dropped
    # on the floor. GoodJob::CronEntry reads `set`, `args`, `kwargs` and
    # `enabled_by_default` too; writing one of those on an entry without teaching `for`
    # about it would look configured and do nothing.
    CronSchedule::ENTRIES.each do |name, entry|
      assert_empty entry.keys - CronSchedule::ENTRY_KEYS,
                   "cron entry #{name} carries keys nothing reads: #{(entry.keys - CronSchedule::ENTRY_KEYS).inspect}"
    end
  end

  test "every scheduled job class appears in the background-jobs docs table" do
    # AGENTS.md sends any cron change to that page, and a job missing from it is a job
    # nobody operating Zimmer knows runs. Asserted rather than trusted, because the page
    # had silently fallen three jobs behind the schedule.
    page = Rails.root.join("docs/src/content/docs/operate/background-jobs.md").read
    undocumented = CronSchedule::ENTRIES.values.map { |entry| entry[:class] }.uniq
                                        .reject { |name| page.include?("`#{name}`") }

    assert_empty undocumented,
                 "These scheduled jobs are not named in docs/src/content/docs/operate/background-jobs.md: " \
                 "#{undocumented.sort.join(', ')}. Add a row to its cron table."
  end

  # --- which tick ------------------------------------------------------------------

  # Sessions start on round minutes, in the same process as these jobs. See PICKING A TICK
  # in config/cron_schedule.rb.
  test "nothing that fires a few times an hour fires on a minute ending in 0" do
    piled_up = CronSchedule.for(:production).select do |_, entry|
      cron = Fugit.parse_cron(entry[:cron])
      cron.rough_frequency.between?(61, 59.minutes.to_i) && cron.minutes&.any? { |minute| (minute % 10).zero? }
    end

    assert_empty piled_up.transform_values { |entry| entry[:cron] }
  end

  test "every entry fires on a second CronFreshness has a witness for" do
    # A tick counts as missed only when another key fired at that exact second, and only
    # seconds 0 and 30 have keys that fire every minute. slack_trigger_poller_fresh is the
    # exception: its class is watched through the full pass's key.
    unwatched = CronSchedule.for(:production).reject do |_, entry|
      (Fugit.parse_cron(entry[:cron]).seconds - [ 0, 30 ]).empty?
    end

    assert_equal [ :slack_trigger_poller_fresh ], unwatched.keys
  end

  # --- what runs where -----------------------------------------------------------

  test "staging schedules every cron job production does, minus the declared exceptions" do
    missing = job_classes(:production) - job_classes(:staging) - NOT_ON_STAGING.keys.to_set

    assert_empty missing,
                 "These cron jobs are scheduled in production but not staging: #{missing.to_a.sort.join(', ')}. " \
                 "Add :staging to their `environments:` in config/cron_schedule.rb, or list them in " \
                 "NOT_ON_STAGING with a reason."
  end

  test "the staging omissions are exactly the ones declared here" do
    # The other direction: an entry that quietly stops running on staging has to be
    # written down before this passes again.
    omitted = (job_classes(:production) - job_classes(:staging)).to_a.sort

    assert_equal NOT_ON_STAGING.keys.sort, omitted,
                 "the set of jobs production runs and staging does not has changed. Every one of them " \
                 "needs an entry in NOT_ON_STAGING saying why."
  end

  test "staging does not schedule cron jobs production has never heard of" do
    extra = job_classes(:staging) - job_classes(:production)

    assert_empty extra,
                 "These cron jobs are scheduled in staging but not production: #{extra.to_a.sort.join(', ')}. " \
                 "A job that only ever runs on staging is almost certainly a mistake."
  end

  test "development schedules nothing production does not" do
    extra = job_classes(:development) - job_classes(:production)

    assert_empty extra, "Scheduled in development but not production: #{extra.to_a.sort.join(', ')}"
  end

  test "the GitHub trigger poller is scheduled in both deployed environments" do
    # The regression that motivated this file: a trigger type is useless in an
    # environment whose cron never runs its poller.
    %i[production staging].each do |environment|
      assert_includes job_classes(environment), "GithubTriggerPollerJob",
                      "GithubTriggerPollerJob is not scheduled in #{environment}; github_label and " \
                      "github_issue conditions would never fire there."
    end
  end

  test "every cron job class actually exists" do
    CronSchedule::ENTRIES.each do |name, entry|
      assert entry[:class].safe_constantize, "#{name} schedules #{entry[:class]}, but no such class exists"
    end
  end

  # --- the resolver --------------------------------------------------------------

  test "for/1 hands GoodJob exactly the keys it builds, and nothing of ours" do
    CronSchedule::ENVIRONMENTS.each do |environment|
      CronSchedule.for(environment).each do |name, entry|
        expected = CronSchedule::GOOD_JOB_KEYS + CronSchedule::OPTIONAL_GOOD_JOB_KEYS.select { |key| CronSchedule::ENTRIES[name].key?(key) }
        assert_equal expected.to_set, entry.keys.to_set,
                     "#{name} resolves to #{entry.keys.inspect} in #{environment}; `for` builds " \
                     "#{CronSchedule::GOOD_JOB_KEYS.inspect} plus the optional keys the entry sets, " \
                     "and `environments` is ours, not GoodJob's"
      end
    end
  end

  test "for/1 hands an entry's args to GoodJob, and only that entry's" do
    entries = {
      plain: { cron: "* * * * *", class: "SlackTriggerPollerJob", description: "full", environments: %i[production] },
      with_args: {
        cron: "20,40 * * * * *", class: "SlackTriggerPollerJob", description: "fresh",
        args: [ "fresh" ], environments: %i[production]
      }
    }

    schedule = CronSchedule.for(:production, entries)
    assert_equal [ "fresh" ], schedule.dig(:with_args, :args)
    refute schedule[:plain].key?(:args)
    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: entries[:with_args].merge(args: "fresh") }) }
  end

  # Two entries, one class, one singleton key: the full pass at :00 and the fresh passes
  # at :20 and :40 must never land on the same second, or one of each pair would be
  # refused by the other's slot at random.
  test "the Slack poller runs a full pass at :00 and fresh passes at :20 and :40" do
    full = CronSchedule::ENTRIES.fetch(:slack_trigger_poller)
    fresh = CronSchedule::ENTRIES.fetch(:slack_trigger_poller_fresh)

    assert_equal "SlackTriggerPollerJob", full[:class]
    assert_equal "SlackTriggerPollerJob", fresh[:class]
    refute full.key?(:args), "the full pass is the job's default and takes no argument"
    assert_equal [ "fresh" ], fresh[:args]
    assert_includes SlackTriggerPollerJob::PASSES, fresh[:args].first

    assert_equal [ 0 ], Fugit.parse_cron(full[:cron]).seconds
    assert_equal [ 20, 40 ], Fugit.parse_cron(fresh[:cron]).seconds
    assert_equal full[:environments], fresh[:environments]
  end

  test "for/1 filters by environment and applies a per-environment override" do
    entries = {
      everywhere: {
        cron: "* * * * *", class: "HeartbeatSweepJob", description: "everywhere",
        environments: %i[production staging development]
      },
      production_only: {
        cron: "0 7 * * *", class: "CertExpiryMonitorJob", description: "prod",
        environments: %i[production]
      },
      slower_locally: {
        cron: "*/30 * * * * *", class: "ZombieReaperJob", description: "override",
        environments: %i[production development],
        cron_overrides: { development: "*/10 * * * *" }
      }
    }

    assert_equal %i[everywhere production_only slower_locally], CronSchedule.for(:production, entries).keys
    assert_equal %i[everywhere], CronSchedule.for(:staging, entries).keys
    assert_equal %i[everywhere slower_locally], CronSchedule.for(:development, entries).keys

    assert_equal "*/30 * * * * *", CronSchedule.for(:production, entries).dig(:slower_locally, :cron)
    assert_equal "*/10 * * * *", CronSchedule.for(:development, entries).dig(:slower_locally, :cron)
  end

  test "for/1 accepts a string environment and rejects an unknown one" do
    assert_equal CronSchedule.for(:production), CronSchedule.for("production")
    assert_raises(ArgumentError) { CronSchedule.for(:test) }
  end

  test "validate! rejects a table that would schedule nothing, or nothing that fires" do
    valid = { cron: "* * * * *", class: "HeartbeatSweepJob", description: "d", environments: %i[production] }

    assert_nothing_raised { CronSchedule.validate!({ ok: valid }) }

    CronSchedule::GOOD_JOB_KEYS.each do |key|
      assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.except(key) }) }
    end

    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.merge(cron_overides: "typo") }) }
    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.merge(set: { priority: -10 }) }) }
    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.merge(environments: []) }) }
    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.merge(environments: %i[qa]) }) }
    assert_raises(RuntimeError) do
      CronSchedule.validate!({ broken: valid.merge(cron_overrides: { staging: "0 * * * *" }) })
    end
  end

  # An exemption from the cron-freshness page is an argument, not a flag: without the
  # sentence, a reviewer has nothing to disagree with and the key goes unwatched quietly.
  test "freshness_exempt is accepted with a reason, refused without one, and never reaches GoodJob" do
    valid = { cron: "0 6 * * *", class: "ClaudeCodeUpdateJob", description: "d", environments: %i[production] }
    exempt = valid.merge(freshness_exempt: "Runs only when an operator enables it in the dashboard")

    assert_nothing_raised { CronSchedule.validate!({ ok: exempt }) }
    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.merge(freshness_exempt: true) }) }
    assert_raises(RuntimeError) { CronSchedule.validate!({ broken: valid.merge(freshness_exempt: "  ") }) }

    assert_equal CronSchedule::GOOD_JOB_KEYS.to_set, CronSchedule.for(:production, { ok: exempt })[:ok].keys.to_set
    assert_equal({ "ok" => exempt[:freshness_exempt] }, CronSchedule.freshness_exemptions({ ok: exempt, other: valid }))
  end

  # --- cron syntax ---------------------------------------------------------------
  #
  # The seconds field is load-bearing. The heartbeat sweep and the GitHub PR poll pass are
  # scheduled with six-field cron ("*/30 * * * * *") and their comments promise a 30-second
  # cadence. GoodJob does not normalize that: CronEntry#next_at hands the expression straight
  # to Fugit::Cron#next_time. If a fugit upgrade ever stopped honoring the leading seconds
  # field, they would quietly drop to some other cadence with no error anywhere. Assert it
  # instead of trusting it.

  def cron_expressions
    CronSchedule::ENTRIES.values.map { |entry| entry[:cron] } +
      CronSchedule::ENTRIES.values.flat_map { |entry| (entry[:cron_overrides] || {}).values }
  end

  test "every cron expression in the schedule parses" do
    refute_empty cron_expressions

    cron_expressions.each do |expression|
      assert_instance_of Fugit::Cron, Fugit.parse_cron(expression),
                         "#{expression.inspect} is not a cron expression GoodJob can schedule"
    end
  end

  # Asserted against the expressions actually in the config, not a literal, so this covers
  # both halves: a fugit that stopped honoring the seconds field, and an edit that quietly
  # demoted one of these pollers to a five-field cron while leaving its "30 seconds" comment.
  test "every six-field cron expression in the schedule fires on second boundaries" do
    scanned = cron_expressions.uniq.select { |expression| expression.split.size == 6 }

    refute_empty scanned,
                 "No six-field cron expressions left in the schedule. If that was deliberate, delete " \
                 "this test and the 'Sub-minute cron works' note in docs/operate/background-jobs.md."

    scanned.each do |expression|
      parsed = Fugit.parse_cron(expression)

      refute_equal [ 0 ], parsed.seconds,
                   "#{expression.inspect} is six-field but resolves to one fire per minute; fugit is no " \
                   "longer reading the leading seconds field"

      from = Time.utc(2026, 1, 1, 0, 0, 0)
      fire_times = 4.times.each_with_object([]) do |_, times|
        from = parsed.next_time(from).to_t.utc
        times << from
      end

      # An entry whose minute field is not `*` uses the seconds field to pick its tick, not
      # to fire faster than once a minute.
      if parsed.minutes
        assert fire_times.all? { |time| parsed.seconds.include?(time.sec) },
               "#{expression.inspect} does not fire on its own seconds: #{fire_times.map { |t| t.strftime('%H:%M:%S') }.inspect}"
        next
      end

      gaps = fire_times.each_cons(2).map { |a, b| b - a }
      assert gaps.all? { |gap| gap < 60 },
             "#{expression.inspect} is six-field but fires no more than once a minute: gaps #{gaps.inspect} " \
             "(#{fire_times.map { |t| t.strftime('%H:%M:%S') }.inspect})"

      # Every six-field entry in the config today is "*/30 * * * * *", and the job comments
      # plus docs/operate/background-jobs.md all state 30 seconds. Pin that exact number for
      # those, while leaving a differently-spaced six-field entry free to be added above.
      next unless expression == "*/30 * * * * *"

      assert_equal [ 30, 30, 30 ], gaps,
                   "expected a 30-second cadence from #{expression.inspect}, got #{gaps.inspect}"
    end
  end

  test "five-field cron is the same expression with seconds pinned to zero" do
    # This is why "* * * * *" means once a minute: not because seconds are unsupported,
    # but because the omitted seconds field defaults to 0.
    assert_equal [ 0 ], Fugit.parse_cron("* * * * *").seconds
  end
end
