# frozen_string_literal: true

# One session sent another a message: `from_session` queued or interrupted `session`, once per time.
#
# The lineage graph cannot answer "who did it send this message to". An uncle link is written once per
# pair, and never for a session's own descendant, so a second message, or one to a child, leaves no new
# link. SlackFastRoute::Scorer needs exactly that answer, and these rows are it.
#
# Written by Sessions::RecordUncleEdge, which every follow-up and interrupt that names its sender passes through (a report to a
# parent does not), and kept only as long
# as the scorer looks back.
class SessionHandoff < ApplicationRecord
  RETENTION = 14.days

  belongs_to :session
  belongs_to :from_session, class_name: "Session"

  def self.prune(now: Time.current) = where(created_at: ...(now - RETENTION)).delete_all
end
