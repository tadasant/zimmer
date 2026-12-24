# frozen_string_literal: true

require "good_job/job_performer"

# Lets a GoodJob pool take only the `agents` jobs that carry a label.
#
# GoodJob picks work by queue name alone, and a second queue name for people's turns would
# have to be followed by everything that names, counts, pauses or repairs the `agents` lane,
# and would strand its rows when the reservation went back to 0. So both pools read the one
# queue, and the pool ConnectionBudget calls PERSON_TURN_POOL narrows its query to rows
# labelled ConnectionBudget::PERSON_TURN_LABEL. Every other pool is untouched, and with no
# reservation there is no such pool.
#
# This leans on GoodJob's private #job_query. If a GoodJob upgrade renames it, the pool takes
# every turn and the reservation is gone, though nothing is stranded.
# test/integration/agents_reserved_threads_test.rb fails then.
module PersonTurnPool
  def initialize(queue_string, **)
    @person_turns_only = queue_string == ConnectionBudget::PERSON_TURN_POOL
    @wakes = Concurrent::AtomicFixnum.new
    super(@person_turns_only ? "agents" : queue_string, **)
  end

  # What GoodJob's logs and process state call the pool, so the two can be told apart.
  def name
    @person_turns_only ? ConnectionBudget::PERSON_TURN_POOL : super
  end

  # Counts the times the pool is offered work. GoodJob asks this before it checks for an
  # idle thread, so an offer that finds none is counted as well.
  def next?(...)
    @wakes.increment if @person_turns_only
    super
  end

  # An announcement carries a queue name and no labels, so machine-written turns wake this
  # pool too, for a look that finds nothing. A person's turn announced during that look
  # finds no idle thread and would wait for the next poll, ten seconds at worst. So a look
  # that finds nothing is repeated if the pool was offered work while it ran. What is left
  # is the instant between the last check here and GoodJob counting the thread as idle.
  def next(&)
    return super unless @person_turns_only

    loop do
      wakes = @wakes.value
      result = super
      return result if result || @wakes.value == wakes
    end
  end

  private

  def job_query
    return super unless @person_turns_only

    @person_turn_query ||= super.labeled([ ConnectionBudget::PERSON_TURN_LABEL ])
  end
end

GoodJob::JobPerformer.prepend(PersonTurnPool)
