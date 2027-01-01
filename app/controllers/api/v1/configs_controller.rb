# frozen_string_literal: true

# API controller for exposing all static configurations.
#
# Provides read-only access to application configuration metadata including:
#   - MCP servers (name, title, description only - no sensitive fields)
#   - Agent roots (preconfigured repository settings)
#   - Runtime models (selectable agent models per runtime)
#   - Goals (session completion criteria)
#
# All endpoints require API key authentication via X-API-Key header.
class Api::V1::ConfigsController < Api::BaseController
  # Zimmer's iOS app: read-only: agent roots, models and goals for the new-session form.
  accepts_native_app_tokens only: %i[index]

  # GET /api/v1/configs
  # Returns all static configuration data in a single response.
  #
  # Response structure:
  #   {
  #     mcp_servers: [...],      # Available MCP server options
  #     agent_roots: [...],      # Preconfigured agent repository roots
  #     runtime_models: {...},   # Selectable model catalog per runtime
  #     goals: [...],            # Available session goals
  #     geneses: [...]           # Where a session can come from, for the board's Genesis filter
  #   }
  def index
    render json: {
      mcp_servers: mcp_servers_data,
      agent_roots: agent_roots_data,
      runtime_models: runtime_models_data,
      goals: goals_data,
      geneses: SessionGenesis::KINDS.map { |kind| { key: kind.key, label: kind.label } }
    }
  end

  private

  # Returns MCP server metadata (non-sensitive fields only), each carrying
  # whether Zimmer can start it right now. A client picking from this list has
  # the same stake the session form's picker does: attaching a server whose
  # `${VAR}` does not resolve fails the whole session at prepare time, not just
  # that server. `unavailable_reason` is nil exactly when `unavailable` is false.
  def mcp_servers_data
    McpServerOptions.all
  end

  # Returns agent root configurations
  def agent_roots_data
    AgentRootsConfig.all.map(&:to_h)
  end

  # Returns selectable model metadata grouped by runtime. `effort_levels` are
  # the `config.effort` values the model takes (empty when it takes none) and
  # `default_effort` the level it runs at when none is set. `source` is
  # "built_in", "added" (see /api/v1/model_catalog_entries) or "gateway" (see
  # /api/v1/inference_gateway_models). An added model also carries its CLI check,
  # and a gateway one the limits the gateway gave, null where it gave none.
  def runtime_models_data
    ModelCatalog.runtimes.index_with do |runtime|
      {
        default: ModelCatalog.default_for(runtime),
        models: ModelCatalog.models_for(runtime).map do |model|
          data = {
            id: model[:id],
            label: model[:label],
            default: !!model[:default],
            requires_oauth: !!model[:requires_oauth],
            source: model[:source],
            effort_levels: model[:effort_levels] || [],
            default_effort: model[:default_effort]
          }
          case model[:source]
          when "added" then data.merge(model.slice(:cli_listed, :cli_version, :cli_note))
          when "gateway" then data.merge(model.slice(:context_tokens, :max_output_tokens, :images))
          else data
          end
        end
      }
    end
  end

  # Returns goal configurations
  def goals_data
    GoalsConfig.all.map(&:to_h)
  end
end
