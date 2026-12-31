# frozen_string_literal: true

# Fires GitHub triggers from one webhook delivery.
#
# Webhooks::GithubController verifies the delivery, records it under its `X-GitHub-Delivery` id and
# enqueues this with the item it carries. From here on it is GithubTriggerPollerJob with detection
# swapped out: the same conditions, the same item predicates (GithubTriggerSearch), the same prompt
# and spawn (GithubTriggerFiring#fire).
#
# Which conditions each delivery serves:
#
# | Delivery | Conditions |
# | --- | --- |
# | `issues.opened` | `github_issue`, and `github_label` for an issue opened carrying a watched label |
# | `issues.reopened`, `pull_request.opened`, `pull_request.reopened` | `github_label` — the item re-enters the poller's `is:open` search carrying its labels |
# | `issues.labeled`, `pull_request.labeled` | `github_label`, for the one label that was added |
# | `issues.unlabeled`, `pull_request.unlabeled` | `github_label`, to re-arm — fires nothing |
# | `issues.closed`, `pull_request.closed` | `github_label`, to re-arm every watched label the item carries — fires nothing |
#
# `github_issue` conditions fire from `issues.opened` alone: their state is a `created_at` cursor,
# and nothing but opening an issue creates one.
#
# A fire is recorded in the condition's own state as well as claimed
# (TriggerCondition#record_github_webhook_fire!): the label key in the seen-set, the issue key among
# the seen issues. So the poller passes over it whatever becomes of the claim, including after a
# switch back to `poll`. What this does not do is move an issue condition's cursor. That belongs to
# the poller's full sweep, up to a day later (GithubTriggerSweepPlan), so an event the webhook never
# received is still there when the poller looks.
#
# A fire that spawns nothing — burst control, a pending session, an error — releases its claim and
# asks for that sweep at the poller's next interval instead (#leave_to_poller).
#
# The other write it makes is the opposite direction: an `unlabeled` or `closed` delivery takes a key
# OUT of a `github_label` seen-set and releases its claim (TriggerCondition#record_github_label_removal!), so
# that a label removed and put back fires again however short the gap — the poller alone needs its
# removal grace to notice a removal at all (#1692).
class GithubEventJob < ApplicationJob
  include GithubTriggerFiring

  # Latency-sensitive trigger firing, the lane SlackEventJob shares.
  queue_as :triggers

  # The arguments carry an issue's title and body. ActiveJob would print them on the INFO lines
  # it writes when this is enqueued and performed, which is the text Webhooks::BaseController
  # keeps out of the logs.
  self.log_arguments = false

  ISSUE_OPENED = "issues.opened"
  ISSUE_EVENT = "issue opened"

  # Deliveries that can put an item into a `github_label` condition's search result set: a label
  # added to an open item, or an item becoming open while carrying one. `github_label` keys an
  # event as (item, label), so both halves of that pair have to be able to change.
  LABEL_EVENTS = %w[
    issues.opened issues.reopened issues.labeled
    pull_request.opened pull_request.reopened pull_request.labeled
  ].freeze

  # Deliveries that take a label off an item. They fire nothing; they re-arm the (item, label) key.
  LABEL_REMOVED_EVENTS = %w[issues.unlabeled pull_request.unlabeled].freeze

  # Deliveries that take an item out of the poller's `is:open` search, with every label it carries.
  # Reopened still labelled, it fires again.
  CLOSED_EVENTS = %w[issues.closed pull_request.closed].freeze

  # What is kept of a delivery's item: the fields a search-API item carries that the poller reads,
  # and nothing else. `repository_url` is the one the poller derives the repository from, and
  # `state` is the poller's `is:open`.
  #
  # `updated_at` is the one field the poller does not read: it is when the change being delivered was
  # made (#changed_at).
  ITEM_FIELDS = %w[number title body html_url repository_url created_at updated_at state].freeze

  # The item in the shape GithubTriggerSearch reads a search-API item in.
  #
  # +object+ is the delivery's `issue` or `pull_request`. A `pull_request` object carries no
  # `repository_url` — the search API's only statement of which repo an item is in — so it is
  # rebuilt from the delivery's own `repository`, and `pull_request` is stamped on so
  # GithubTriggerSearch#pull_request? reads the item as one, exactly as the search's own
  # sub-object makes it.
  #
  # The body is cut one character past MAX_BODY_LENGTH: enough for #body_of and #context_block to
  # see that it was longer and add their truncation marker, without storing up to a megabyte of it
  # in the job's arguments.
  def self.item_arguments(object, repository: nil, pull_request: false)
    item = object.slice(*ITEM_FIELDS)
    item["repository_url"] = repository_url_for(object, repository)
    item["body"] = item["body"][0, MAX_BODY_LENGTH + 1] if item["body"].is_a?(String)

    user = object["user"]
    item["user"] = { "login" => user["login"].to_s } if user.is_a?(Hash) && user["login"].present?
    item["labels"] = Array(object["labels"]).filter_map { |label| { "name" => label["name"].to_s } if label.is_a?(Hash) && label["name"].present? }
    delivered_pull_request = object["pull_request"]
    if pull_request
      item["pull_request"] = { "url" => object["html_url"].to_s }
    elsif delivered_pull_request.present?
      item["pull_request"] = { "url" => (delivered_pull_request.is_a?(Hash) ? delivered_pull_request["url"] : delivered_pull_request).to_s }
    end
    item.compact
  end

  # "https://api.github.com/repos/owner/name", from whichever half of the delivery carries it.
  def self.repository_url_for(object, repository)
    delivered = object["repository_url"]
    return delivered if delivered.is_a?(String) && delivered.present?

    full_name = repository.is_a?(Hash) ? repository["full_name"].to_s : ""
    "https://api.github.com/repos/#{full_name}" if full_name.present?
  end

  # +event+ is the delivery's "<event>.<action>"; +label+ the name of the label a `labeled`
  # delivery added or an `unlabeled` one removed, and nil for every other event.
  #
  # The arguments are shape-checked rather than trusted, and +item+ has a default, so a job already
  # in the queue when a release changes what this takes fails SOFT: it fires nothing and says so,
  # instead of raising an ArgumentError that pages. The poller is the backstop for whatever such a
  # job was carrying, and is asked to look at its next interval.
  def perform(delivery_id, event, item = nil, label = nil)
    # Switched back to `poll` between accepting this and running it: the poller owns every event
    # again and claims none of them, so firing here could double-fire.
    return unless Webhooks::Source.github.webhook_enabled?

    unless event.is_a?(String) && item.is_a?(Hash)
      Rails.logger.warn "[GithubEventJob] GitHub delivery #{delivery_id} arrived with arguments this release " \
                        "does not read (#{event.class}, #{item.class}); firing nothing and leaving it to the poller"
      served_conditions(TriggerCondition::GITHUB_CONDITION_TYPES).each { |condition| leave_to_poller(condition) }
      return
    end

    return unless item["number"].present? && item["repository_url"].present?

    fire_issue_conditions(delivery_id, item) if event == ISSUE_OPENED
    fire_label_conditions(delivery_id, event, item, label) if LABEL_EVENTS.include?(event)
    rearm_label_conditions(delivery_id, item, [ label ], "the label was removed") if LABEL_REMOVED_EVENTS.include?(event)
    rearm_label_conditions(delivery_id, item, labels_for(item), "the item was closed") if CLOSED_EVENTS.include?(event)
  end

  private

  def fire_issue_conditions(delivery_id, item)
    each_condition(delivery_id, "github_issue", item) do |condition|
      next unless issue_match?(condition, item)

      fired = fire(condition, item, event: ISSUE_EVENT, via: "webhook")
      fired ? record_fired(condition, item, item_key(item)) : leave_to_poller(condition)
    end
  end

  # A `labeled` delivery names the one label that was just added. An `opened`/`reopened` one names
  # none: what changed is that the item entered the poller's `is:open` search, so every label it
  # carries is a key that search would now return.
  def fire_label_conditions(delivery_id, event, item, label)
    names = event.end_with?(".labeled") ? [ label.to_s ].select(&:present?) : labels_for(item)
    return if names.empty?

    each_condition(delivery_id, "github_label", item) do |condition|
      label_matches(condition, item, names).each do |configured|
        # The same event string the poller writes for the same key, so a session a delivery fired
        # reads identically to one a poll fired.
        fired = fire(condition, item, event: "label added: #{configured}", via: "webhook", label: configured)
        fired ? record_fired(condition, item, "#{item_key(item)}:#{configured}", label: configured) : leave_to_poller(condition)
      end
    end
  end

  # Watched labels came off +item+, or it closed carrying them. Every condition that could hold their
  # keys drops them now, so the next add, or a reopen, is a new event — see TriggerCondition#record_github_label_removal!.
  #
  # The item's state does not matter: a label removed from a closed item is still removed, and the
  # key would otherwise sit out the poller's removal grace like any other. A condition the poller
  # has not baselined (or is about to re-baseline) holds no keys and no claims to release, and
  # writing a seen-set into it would mark it baselined, so it is skipped.
  def rearm_label_conditions(delivery_id, item, labels, reason)
    names = labels.compact_blank.map(&:downcase)
    return if names.empty?

    each_condition(delivery_id, "github_label", item) do |condition|
      next unless condition.github_pull_requests? == pull_request?(item)
      next unless condition.github_repos.any? { |repo| repo.casecmp?(repo_of(item)) }
      next unless condition.github_baselined?
      next if condition.github_baseline_retargeted?

      condition.github_labels.select { |watched| names.include?(searched_label(watched)) }.each do |configured|
        key = "#{item_key(item)}:#{configured}"
        if condition.record_github_label_removal!(key, at: changed_at(item))
          Rails.logger.info "[GithubEventJob] Condition #{condition.id} re-armed #{key} on GitHub delivery #{delivery_id}: " \
                            "#{reason}, so its next add fires"
        else
          Rails.logger.info "[GithubEventJob] Condition #{condition.id} ignored the removal of #{key} on GitHub delivery " \
                            "#{delivery_id}: a fire after it already holds the key"
          # Usually a re-add's fire. It can also be the add this removal undid, delivered late: only
          # the poller's search can tell, and it drops the key if the label is gone.
          leave_to_poller(condition)
        end
      end
    end
  end

  # The claim already stops a second fire, so a failure here is worth a WARN and no more.
  def record_fired(condition, item, key, label: nil)
    condition.record_github_webhook_fire!(key, claim_key: github_claim_key(condition, item, label))
  rescue => e
    Rails.logger.warn "[GithubEventJob] Could not record #{key} as fired for condition #{condition.id}: #{e.message}; " \
                      "its claim still stops a second fire"
  end

  # Nothing was fired for an event that should fire, or might have, so have the poller look at its next interval
  # rather than at the daily check.
  def leave_to_poller(condition)
    condition.owe_github_full_sweep!
  rescue => e
    Rails.logger.warn "[GithubEventJob] Could not ask for an early sweep of condition #{condition.id}: #{e.message}; " \
                      "the daily check still covers it"
  end

  # Whether the session +condition+ already fired for this label came after the change +item+'s
  # delivery reports, and so covers it. An item opened with its label on sends both `opened` and
  # `labeled`, and the second finds the first one's claim.
  def fired_since?(condition, item, label)
    TriggerEventClaim.where(trigger_condition_id: condition.id, event_key: github_claim_key(condition, item, label))
      .where(created_at: changed_at(item)..).exists?
  end

  # When the change a delivery reports was made: the item's `updated_at`, which GitHub stamps with
  # it. A delivery without one is treated as happening now.
  def changed_at(item)
    Time.iso8601(item["updated_at"].to_s)
  rescue ArgumentError
    Time.current
  end

  def each_condition(delivery_id, condition_type, item)
    served_conditions(condition_type).each do |condition|
      yield condition
    rescue => e
      # #fire rescues its own spawn failures, so what reaches here failed before any fire began —
      # reading the condition or matching the item. No claim was taken, so the poller still owns
      # the event and fires it on its next sweep: WARN, not ERROR.
      leave_to_poller(condition)
      Rails.logger.warn "[GithubEventJob] Could not match condition #{condition.id} for GitHub delivery #{delivery_id} " \
                        "(#{item_key(item)}): #{e.class}: #{e.message} — leaving it to the poller"
      ErrorReporter.report_exception(
        e,
        level: :warning,
        context: {
          title: "GitHub webhook trigger fire failed",
          source: "GithubEventJob",
          details: "Condition #{condition.id} on trigger '#{condition.trigger&.name}' (ID: #{condition.trigger_id}) " \
                   "failed on GitHub delivery #{delivery_id}. The poller is the backstop for this event.",
          condition_id: condition.id,
          trigger_id: condition.trigger_id
        }
      )
    end
  end

  def served_conditions(condition_type)
    Webhooks::Source.github.served_conditions
      .where(condition_type: condition_type)
      .joins(:trigger)
      .where(triggers: { status: "enabled" })
      .includes(:trigger)
  end

  # Whether GithubTriggerPollerJob#process_new_issue_condition would fire +condition+ for +item+ if
  # its search had returned it. Each clause names the part of the poller it mirrors.
  def issue_match?(condition, item)
    # `is:issue` in #issue_query.
    return false if pull_request?(item)

    # The repo group in #issue_query. `repo:` qualifiers ignore case.
    return false unless condition.github_repos.any? { |repo| repo.casecmp?(repo_of(item)) }

    # A never-polled condition is baselined by its first tick, which fires nothing.
    cursor = condition.github_last_issue_at
    return false if cursor.blank?

    # `created:>=` the window the poller queries, INDEX_LAG_GRACE behind its cursor. An issue opened
    # before that — a transferred one keeps its original creation time — is not in any window the
    # poller will search.
    window_start = (Time.iso8601(cursor) - GithubTriggerPollerJob::INDEX_LAG_GRACE).utc.iso8601
    return false if item["created_at"].to_s < window_start

    # The two rejections in #process_new_issue_condition.
    return false if condition.github_seen_issue_keys.include?(item_key(item))
    return false if predates_repo_baseline?(item, condition.github_issue_repo_baselines)

    # The `-label:` terms in #issue_query, asked for exactly as GithubSearchService.exclude_label_terms
    # asks for them — see #searched_label.
    excluded = condition.github_exclude_labels.map { |label| searched_label(label) }
    labels_for(item).none? { |label| excluded.include?(label.to_s.downcase) }
  end

  # Which of +names+ GithubTriggerPollerJob#process_label_condition would fire +condition+ for if
  # its search had returned +item+ — as the CONFIGURED spelling of each, because that is the casing
  # the poller's seen-set and this claim's key are written in. Each clause names the part of the
  # poller it mirrors.
  def label_matches(condition, item, names)
    # `is:open` in #label_query. A label added to a closed item is not in the poller's result set,
    # and the poller has no way to learn of it later either — it is simply not an event.
    return [] unless item["state"].to_s == "open"

    # `is:pr` / `is:issue` in #label_query. A condition watches one or the other, never both.
    return [] unless condition.github_pull_requests? == pull_request?(item)

    # The repo group in #label_query. `repo:` qualifiers ignore case.
    return [] unless condition.github_repos.any? { |repo| repo.casecmp?(repo_of(item)) }

    # An un-baselined condition is baselined by its first tick, which fires nothing; a retargeted
    # one is re-baselined by its next tick, for the same reason. Both are #baseline_everything.
    return [] unless condition.github_baselined?
    return [] if condition.github_baseline_retargeted?

    # The `label:` group in #label_query, asked for exactly as GithubSearchService.label_group asks
    # for it — see #searched_label. The value is the CONFIGURED spelling, because that is what the
    # poller's seen-set and the claim key are written in.
    watched = condition.github_labels.index_by { |label| searched_label(label) }
    seen = condition.github_seen_items.map { |key| key.to_s.downcase }.to_set

    names.filter_map do |name|
      configured = watched[name.to_s.downcase]
      next if configured.nil?

      # `current_keys - seen` in #process_label_condition. A key already held is not a new event —
      # which includes one whose removal is still inside the removal grace (GithubTriggerPollCadence),
      # where the poller does not fire a re-add either. Compared case-insensitively like every clause
      # around it: the two paths read the repository's casing from different fields, and the
      # direction this would fail in is a duplicate session.
      if seen.include?("#{item_key(item)}:#{configured}".downcase)
        # GitHub does not order deliveries, so this may be a re-add that overtook its own removal,
        # which will drop the key and find nothing left to fire. The poller is asked to look once the
        # removal is in.
        leave_to_poller(condition) unless fired_since?(condition, item, configured)
        next
      end

      # The `absorbed` branch: a repo or label the baseline does not cover is having its first
      # tick, and what it already carries is state rather than an event.
      next unless condition.github_baseline_covers?(repo_of(item), configured)

      configured
    end.uniq
  end
end
