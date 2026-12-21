# frozen_string_literal: true

# Keeps NpxInstallPool stocked with ready installs of the catalog's npx MCP servers.
# A pass over a full pool lists a few directories and does nothing else.
#
# On `maintenance`, like the warm clone refill: a pass can run an npm install.
class NpxInstallPoolReplenishJob < ApplicationJob
  queue_as :maintenance
  include SingletonSweep

  def perform
    result = NpxInstallPool.replenish!
    return if result.values.all?(&:zero?)

    StructuredLogger.new({ service: "NpxInstallPoolReplenishJob" }).info("npx install pool replenished", **result)
  end
end
