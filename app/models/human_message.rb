# frozen_string_literal: true

# One thing Zimmer *knows* a named human said, attached to the session where
# they actually said it.
#
# The defining property is provenance, not content. A HumanMessage exists only
# when the authenticated actor at an input boundary was established — the Zimmer
# web UI (a single human has browser access), a Slack user ID that maps to a
# User in the seeded roster, or an OAuth connection its approver chose to let
# act on their behalf (OauthServer::ACT_AS_HUMAN_SCOPE), whose approver's email
# maps to one. Everything else that arrives as a `user`-role turn —
# an agent's `follow_up` through the MCP/REST API, a router-composed spawn
# prompt, a scheduled or self-scheduled wake-up, a heartbeat nudge, a
# post-interruption resumption, a subagent message, a polled GitHub comment —
# is machine-authored and records NOTHING. A missing record is a correct, safe
# outcome; a wrongly-attributed one launders automation into authorization.
#
# Read-only is enforced here, not just by convention: a record cannot be updated
# or destroyed once written (except with the session it belongs to). The whole
# value of the thing is that it cannot be edited after the fact to say a human
# asked for something.
class HumanMessage < ApplicationRecord
  include BroadcastsThroughService

  # How the human's words reached Zimmer. This is the provenance a reader needs
  # in order to weigh a record — `web_ui` is Tadas typing into the browser;
  # `slack` is a message resolved to a human through the Slack user ID map;
  # `assistant` is a message an OAuth client acting on the human's behalf
  # delivered, which the human may have spoken to that assistant rather than
  # typed — and which anything that steered the assistant could also have
  # written. The provenance names the grant and the client, so a reader can
  # weigh it differently from the other two. `live_mode` is the person's own
  # words in a Live Mode conversation — typed, or their speech as transcribed —
  # whose turn was authenticated as theirs by the web UI or by the iOS app's
  # grant acting as them, recorded on the session the Live Mode assistant then
  # delivered a message into. The assistant chose that session and wrote what
  # it delivered (`relayed_message`), so the record carries both. `attested` is
  # a person's merge approval heard by ANOTHER Zimmer and carried here as a
  # signed token this Zimmer verified against a key it pinned
  # (MergeAttestations::Acceptor). The author is the local user that
  # deployment's approver maps to; the provenance names the issuer, the token's
  # id and what the person was asked.
  WEB_UI = "web_ui"
  SLACK = "slack"
  ASSISTANT = "assistant"
  LIVE_MODE = "live_mode"
  ATTESTED = "attested"
  CHANNELS = [ WEB_UI, SLACK, ASSISTANT, LIVE_MODE, ATTESTED ].freeze

  MAX_CONTENT_LENGTH = Session::PROMPT_MAX_LENGTH

  belongs_to :session

  # `author` stays a plain string key rather than becoming a user_id foreign
  # key. Two reasons, both about the record being evidence:
  #
  #   * These rows are immutable and already written. Rewriting `author` into an
  #     id — or adding an FK constraint to a roster row that can be edited or
  #     deleted at /supervisor/users — makes the record depend on the roster
  #     staying exactly as it is. A key that no longer resolves still renders
  #     what a human said, and says who they were.
  #   * Attribution happens at the boundary, from the actor. The key is the
  #     answer that boundary produced; storing it verbatim keeps the record
  #     readable without a join.
  belongs_to :user, primary_key: :key, foreign_key: :author, optional: true,
             inverse_of: :human_messages

  validates :channel, inclusion: { in: CHANNELS }
  validates :content, presence: true, length: { maximum: MAX_CONTENT_LENGTH }
  validates :occurred_at, presence: true
  validate :author_must_be_a_known_human

  scope :chronological, -> { order(:occurred_at, :id) }

  before_update { raise ActiveRecord::ReadOnlyRecord, "HumanMessage is read-only once recorded" }
  before_destroy do
    raise ActiveRecord::ReadOnlyRecord, "HumanMessage is read-only once recorded" unless destroyed_by_association
  end
  after_create_commit -> { broadcaster.provenance_changed([ session_id ]) }
  # A human speaking to a spot session moves it to the head of the spot queue.
  # THIS is the trigger for that, and it is the only honest one there is: the
  # record exists exactly when the authenticated actor at an input boundary was
  # established, so keying on it cannot mistake a router's `follow_up` or a fired
  # wake-up for a person. See Sessions::HumanInterventionPromotion.
  #
  # `after_create_commit`, like the broadcast above, and out of process: the job
  # reads the queue, writes a placement, pulls a turn forward and re-ranks a
  # second session, none of which the request delivering the human's message
  # should wait on.
  after_create_commit -> { HumanInterventionPromotionJob.perform_later(id) }

  # Renderers fall back to the raw key rather than dropping the record — a human
  # said it even if the roster has since changed.
  def display_name
    user&.display_name || author
  end

  # The free-form context the roster carries about this human, or nil. Read by
  # SessionHumanMessages when it builds the per-turn block, so a policy decision
  # can weigh who is speaking and not only what they said.
  def author_notes
    user&.notes.presence
  end

  # The specific boundary this came through (e.g. "web_ui.follow_up",
  # "slack.channel_message"), so two records on the same channel are still
  # distinguishable.
  def entry_point
    provenance["entry_point"]
  end

  def slack_permalink
    provenance["slack_permalink"]
  end

  # The Slack ts of a reply to a session's DM, and of the DM it answers.
  def slack_message_ts = provenance["slack_message_ts"]
  def slack_thread_ts = provenance["slack_thread_ts"]

  def slack_channel_name
    provenance["slack_channel"]
  end

  # The OAuth grant an `assistant` message came through, and the client's name
  # as it was when the message was recorded.
  def oauth_grant_id
    provenance["oauth_grant_id"]
  end

  def oauth_client_name
    provenance["oauth_client_name"]
  end

  # What the Live Mode assistant actually delivered into the session, beside
  # the person's own words in `content`. nil on every other channel.
  def relayed_message
    provenance["relayed_message"].presence if channel == LIVE_MODE
  end

  # What the person was answering: the assistant line before a `live_mode` message —
  # what "it" meant in "merge it" — or the DM a `slack` reply to a session's question
  # is in the thread of (OperatorDmReplyDelivery). A model's words, shown as that.
  def replying_to
    provenance["replying_to"].presence if [ LIVE_MODE, SLACK ].include?(channel)
  end

  # On a reply to a session's Slack DM, whether that DM was still what Zimmer sent
  # (OperatorDmEditCheck), and "unknown" when the record does not say. nil on anything else.
  def replying_to_edit_state
    return unless channel == SLACK && entry_point == OperatorDmReplyDelivery::ENTRY_POINT

    provenance["replying_to_edit_state"].presence_in(OperatorDmEditCheck::STATEMENTS.keys) || OperatorDmEditCheck::UNKNOWN
  end

  # On a `live_mode.authorize_merge` sign-off: the PR Zimmer named, and the
  # question Zimmer composed for the assistant to ask (nil when the person had
  # already said yes to the PR the conversation had open). On an `attested`
  # one, the same two, as the issuing Zimmer signed them.
  def confirmed_pr_url
    provenance["confirmed_pr_url"].presence if [ LIVE_MODE, ATTESTED ].include?(channel)
  end

  def read_back
    provenance["read_back"].presence if [ LIVE_MODE, ATTESTED ].include?(channel)
  end

  # The Zimmer that heard an `attested` approval and signed it.
  def attestation_issuer
    provenance["issuer"].presence if channel == ATTESTED
  end

  LIVE_MODE_SURFACES = { "web" => "web", "ios" => "iOS app", "carplay" => "CarPlay" }.freeze

  # Where this message reached Zimmer, in words a reader can weigh.
  def channel_label
    case channel
    when WEB_UI then "Zimmer web UI"
    when SLACK
      slack_channel_name.present? ? "Slack (#{slack_channel_name})" : "Slack"
    when ASSISTANT
      "#{oauth_client_name.presence || 'an assistant'} (OAuth grant ##{oauth_grant_id}, acting on their behalf)"
    when LIVE_MODE then live_mode_label
    when ATTESTED then attested_label
    else channel
    end
  end

  private

  def live_mode_label
    heard = provenance["heard"] == "spoken" ? "spoken, as transcribed" : "typed"
    where = [ LIVE_MODE_SURFACES[provenance["surface"]], heard ].compact.join(", ")
    "Live Mode (#{where}; delivered by the Live Mode assistant)"
  end

  def attested_label
    heard = [ LIVE_MODE_SURFACES[provenance["surface"]], provenance["heard"] == "spoken" ? "spoken" : nil ].compact.join(", ")
    said = [ provenance["remote_channel"] == LIVE_MODE ? "Live Mode" : provenance["remote_channel"], heard.presence ].compact.join(" ")
    "a signed approval from #{attestation_issuer || 'another Zimmer'} (#{said}; verified against a pinned key)"
  end

  def author_must_be_a_known_human
    return if author.present? && User.for_key(author).present?

    errors.add(:author, "must be a seeded user")
  end
end
