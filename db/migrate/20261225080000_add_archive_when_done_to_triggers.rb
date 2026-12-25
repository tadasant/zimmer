# frozen_string_literal: true

# `archive_when_done` — Zimmer archives a session this trigger started when it ends
# a turn cleanly (Sessions::ArchiveWhenDone). Default false: opt-in per trigger.
class AddArchiveWhenDoneToTriggers < ActiveRecord::Migration[8.1]
  def change
    add_column :triggers, :archive_when_done, :boolean, default: false, null: false
  end
end
