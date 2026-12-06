# frozen_string_literal: true

# The human and assistant messages of a session whose transcript has been purged from
# Postgres (TranscriptPurger), rendered by SessionConversationTextRenderer, so a search
# still finds what was said. Tool calls, tool output and bookkeeping are not kept; the
# whole transcript is in object storage.
class SessionConversationText < ApplicationRecord
  belongs_to :session
end
