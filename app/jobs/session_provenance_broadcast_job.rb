# frozen_string_literal: true

# Nothing enqueues this. It exists so that rows queued by an image that still did are
# retired quietly: GoodJob fails a row whose class is gone, and that failure is an ERROR
# line, which pages.
#
# It does nothing on purpose. Those rows asked for a panel to be rendered for every
# session in a lineage; open pages refetch their own (BroadcastService#provenance_changed).
#
# Delete it once a deploy carrying this version has drained `default` of these rows.
class SessionProvenanceBroadcastJob < ApplicationJob
  queue_as :default

  def perform(_session_id) = nil
end
