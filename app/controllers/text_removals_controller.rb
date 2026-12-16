# frozen_string_literal: true

# Removing chosen text from stored sessions: ask, look at what it would change, confirm.
#
# The text is in one request, the POST that previews. It is filtered from the log
# (config/initializers/filter_parameter_logging.rb), and that request always redirects, so
# it is in no page, URL or flash either.
class TextRemovalsController < ApplicationController
  before_action :forbid_caching

  def index
    @removals = TextRemoval.recent.limit(20)
    @session_ids = params[:session_ids].to_s.first(400)
  end

  def show
    @removal = TextRemoval.find(params[:id])
  end

  def create
    removal = TextRemovals::Preview.call(target: target, session_ids: params[:session_ids].to_s.split(/[\s,]+/), by: operator)
    redirect_to text_removal_path(removal)
  rescue TextRemovals::Error => e
    redirect_to text_removals_path(session_ids: params[:session_ids].to_s.first(400)), alert: "Nothing was changed: #{e.message}."
  end

  def confirm
    removal = TextRemoval.find(params[:id])
    removal.confirm!(by: operator, expected_count: params[:expected_count])
    redirect_to text_removal_path(removal), notice: "Removing. This page shows the result when it is done."
  rescue TextRemovals::Error => e
    redirect_to text_removal_path(removal), alert: "Nothing was changed: #{e.message}."
  end

  private

  def target
    after = params[:removal_after].presence
    case params[:kind]
    when "pattern" then TextRemovals::Target.pattern(params[:pattern].to_s)
    when "events" then TextRemovals::Target.events(params[:events], copies: params[:copies] != "0")
    when "after" then TextRemovals::Target.after(after.to_s, take: params[:take].to_s, line: line)
    else TextRemovals::Target.value(params[:removal_value].to_s, after: after)
    end
  end

  def line
    return if params[:line].blank?

    ids = params[:session_ids].to_s.split(/[\s,]+/).reject(&:empty?)
    raise TextRemovals::Error, "a line number needs exactly one session" unless ids.one?

    [ Session.locate(ids.first)&.id, params[:line].to_i ]
  end

  def operator
    email = current_web_identity&.email
    email.present? ? "web (#{email})" : "web"
  end

  def forbid_caching = response.headers["Cache-Control"] = "no-store"
end
