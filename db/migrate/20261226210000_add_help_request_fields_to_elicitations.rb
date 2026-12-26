# frozen_string_literal: true

# A session's own request for help (Mcp::Tools::RequestHelp) is an elicitation with a `kind`.
# The three `answer*` columns say who resolved any elicitation and through which surface;
# `answer_delivered_at` is the claim that makes handing the answer back to the session
# happen once.
class AddHelpRequestFieldsToElicitations < ActiveRecord::Migration[8.1]
  def change
    add_column :elicitations, :kind, :string
    add_column :elicitations, :answerer, :string
    add_column :elicitations, :answered_via, :string
    add_column :elicitations, :answered_by, :string
    add_column :elicitations, :answer_delivered_at, :datetime
  end
end
