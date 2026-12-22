# frozen_string_literal: true

module Supervisor
  class ScriptRunsController < Supervisor::ApplicationController
    # Every script trigger run: which trigger, invoked by whom, with what
    # variables, and what each MCP tool call sent and returned.
    #
    # Index and show only. A run records tool calls that already happened, and
    # ScriptRunJob is the only thing that writes one.
  end
end
