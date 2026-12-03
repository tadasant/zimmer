# frozen_string_literal: true

module OauthServer
  # Native apps built in as clients that may do exactly one thing on `/mcp`:
  # call `quick_router`, such as Strad for iOS, whose "ask Zimmer about this
  # screen" button sends the person's words and what the screen showed (see
  # Mcp::Tools::QuickRouter's `screen_context` argument).
  #
  # Each is built in the way OauthServer::NativeApp is, for the same reasons: a
  # fixed `client_id` found or created on first use, never registered and never
  # pruned, and one fixed private-use redirect URI (RFC 8252 §7.1) that a
  # registered client could not claim. The code that URI carries is worthless
  # without the PKCE verifier that never left the app that started the flow
  # (RFC 8252 §8.1).
  #
  # What differs from Zimmer's own app is reach. A grant to one of these clients
  # sees `quick_router` and no other tool on `/mcp` (Mcp::Context#tools), and is
  # refused by the REST API, which takes only the first-party app's tokens. A
  # token lifted off the phone can read nothing directly, only the replies to
  # the router sessions it starts, at most ten a minute. The router itself still
  # has its full reach, so what such a token can get done is whatever the router
  # agrees to do for the words it sends.
  #
  # The person still picks relay-only or acts-on-my-behalf at consent, and the
  # connection is listed and revoked on Settings → API keys like any other.
  module QuickRouterApps
    App = Data.define(:client_id, :client_name, :redirect_uri)

    APPS = [
      App.new(
        client_id: "strad-ios",
        client_name: "Strad for iOS",
        # The reverse of Strad's bundle id, `com.tadasant.strad`, with a path of
        # its own so the app can tell this callback from its sign-in to strad.
        redirect_uri: "com.tadasant.strad:/zimmer/oauth/callback"
      )
    ].index_by(&:client_id).freeze

    module_function

    def client_id?(client_id)
      APPS.key?(client_id.to_s)
    end

    # @return [OauthServer::Client]
    def client(client_id)
      app = APPS.fetch(client_id.to_s)
      row = Client.find_by(client_id: app.client_id) || create_client(app)
      # The constants are the truth: a row written by an older build follows them.
      if row.redirect_uris != [ app.redirect_uri ] || row.client_name != app.client_name ||
         row.registration_type != Client::QUICK_ROUTER_APP
        row.update!(redirect_uris: [ app.redirect_uri ], client_name: app.client_name,
                    registration_type: Client::QUICK_ROUTER_APP)
      end
      row
    end

    def create_client(app)
      Client.create!(
        client_id: app.client_id,
        registration_type: Client::QUICK_ROUTER_APP,
        client_name: app.client_name,
        redirect_uris: [ app.redirect_uri ],
        grant_types: ClientMetadata::GRANT_TYPES
      )
    rescue ActiveRecord::RecordNotUnique
      # Two first sign-ins at once: the other request created it.
      Client.find_by!(client_id: app.client_id)
    end
  end
end
