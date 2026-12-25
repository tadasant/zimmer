# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "support/fake_parameter_store"

class ConnectorsControllerTest < ActionDispatch::IntegrationTest
  CATALOG = {
    "secrets-service-account" => {
      "title" => "Secrets Service Account",
      "description" => "Strad-hosted secrets MCP server.",
      "type" => "streamable-http",
      "url" => "https://strad.tadasant.com/mcp?servers=secrets",
      "headers" => { "Authorization" => "Bearer ${STRAD_API_KEY}" }
    },
    "notion" => {
      "title" => "Notion",
      "description" => "Hosted Notion MCP server.",
      "type" => "streamable-http",
      "url" => "https://mcp.notion.example.com/mcp"
    },
    # Static header auth under a vendor's own header name. Rendered, this row is
    # the one that read "Needs authorization" next to a key the same card
    # reported as resolving.
    "google-maps" => {
      "title" => "Google Maps",
      "description" => "Google Maps Grounding Lite MCP server.",
      "type" => "streamable-http",
      "url" => "https://mapstools.example.com/mcp",
      "headers" => { "X-Goog-Api-Key" => "${GOOGLE_MAPS_API_KEY}" }
    }
  }.freeze

  setup do
    # An agent session with that server attached holds the real key, and the pages under test
    # report the variable as unresolved.
    @original_strad_api_key = ENV.delete("STRAD_API_KEY")
    AirCatalogService.stubs(:entries_for).returns({})
    AirCatalogService.stubs(:entries_for).with(:mcp).returns(CATALOG)
    # The global fixtures carry credentials for servers this stubbed catalog does
    # not contain, which would show up as "unclaimed" in every assertion below.
    McpOauthCredential.delete_all
    # These tests are about the page, not the sign-in wall. The wall reads its
    # settings through the same SecretProviders.chain the secret-store tests
    # stub to fail, and a cold read through a failing store answers 503 before
    # the controller runs. Pin the gate off so the store's health reaches only
    # the page under test.
    WebAuth::Configuration.stubs(:current).returns(WebAuth::Configuration.new({}))
  end

  teardown { ENV["STRAD_API_KEY"] = @original_strad_api_key }

  test "index lists every catalog server" do
    get connectors_path

    assert_response :success
    assert_select "h1", "Connectors"
    assert_select "h3", text: "Secrets Service Account", count: 1
    assert_select "h3", text: "Notion", count: 1
  end

  test "index defers every probe to its own frame, and hands the frames to the loader" do
    get connectors_path

    assert_response :success
    CATALOG.each_key do |name|
      # `lazy` is the no-JavaScript floor, not the behaviour: the frame keeps
      # working on scroll if the controller never connects. With it connected,
      # connector_list_controller promotes these to eager in a bounded window, so
      # nothing waits on the viewport. Both halves have to be here — drop the
      # target and every badge below the fold goes back to needing a scroll.
      assert_select "turbo-frame##{frame_id(name)}[loading=lazy][src=?][data-connector-list-target=frame]",
        connector_path(name)
    end
    assert_select "[data-controller=connector-list]"
    assert_select "[data-connector-list-target=list]"
    # The unresolved rows are readable before any probe runs.
    assert_select "[data-connector-state=checking]", count: CATALOG.size
  end

  test "a resolved row carries the severity rank the browser sorts on" do
    # The rank is the contract between ConnectorsHelper and the sort controller.
    # Without it in the markup the sort silently degrades to "leave everything
    # where it is", which looks exactly like a page that was never sorted.
    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-connector-rank=?]",
      ConnectorsHelper::SEVERITY_RANKS.fetch(:missing_configuration).to_s

    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-rank=?]",
      ConnectorsHelper::SEVERITY_RANKS.fetch(:needs_authorization).to_s
  end

  # A server whose short id a second composed catalog also contributes is
  # addressed by its fully-qualified `@owner/repo/<id>` (ArtifactIdentity), and
  # that contains slashes — which the `resources … param: :name` member route
  # could not hold, so the row for the very server the qualification exists to
  # disambiguate 404'd. The show route is a glob for that reason, and the
  # collection route above it must still win.
  test "a connector whose name is a qualified AIR id is reachable" do
    qualified = "@acme/catalog/notion"
    AirCatalogService.stubs(:entries_for).with(:mcp).returns(
      CATALOG.merge(qualified => CATALOG.fetch("notion"))
    )

    assert_equal "/connectors/#{qualified}", connector_path(qualified)

    get connector_path(qualified)
    assert_response :success
    assert_select "[data-connector=?]", qualified

    get secret_store_connectors_path
    assert_response :success
  end

  test "every state the probe can report has a rank, so nothing sorts by accident" do
    # A state with no rank falls back to "ready", which quietly buries a problem
    # row among the healthy ones. The probe is free to add a state; this is what
    # makes forgetting the rank a failing test rather than a silent regression.
    assert_equal ConnectorStatusProbe::STATES.sort,
      ConnectorsHelper::SEVERITY_RANKS.keys.sort
  end

  test "index renders even when a probe would fail" do
    ConnectorStatusProbe.any_instance.stubs(:call).raises(RuntimeError, "boom")

    get connectors_path

    assert_response :success
    assert_select "h1", "Connectors"
  end

  test "show renders the missing-configuration state with actionable help text" do
    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-connector-state=missing_configuration]"
    # The fragment's root <turbo-frame> is unwrapped by assert_select's HTML
    # parser, so assert on the markup: Turbo needs the id to match the frame
    # that requested it, or the response is discarded.
    assert_match %(id="#{frame_id('secrets-service-account')}"), response.body
    assert_match "STRAD_API_KEY", response.body
    assert_match SecretsLocation.edit_command, response.body
    assert_match "mcp_secrets:", response.body
    assert_match SecretsLocation.credentials_path, response.body
  end

  test "the missing-configuration help points at the Secrets Console and says whose it is" do
    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-secret-console=elsewhere]" do
      assert_select "a[data-secret-console-link][href=?]", SecretsLocation.console_url
    end
    # No Parameter Store is configured here, so the console administers nothing
    # Zimmer reads. Saying that is the point of the block: the console is the
    # obvious place to go looking, and a value set there is accepted and ignored.
    assert_select "[data-secret-console=administers]", count: 0
    assert_match SecretsLocation.console_project_id, response.body
  end

  test "the help distinguishes Zimmer's own ${VAR} from the credential the gateway presents" do
    # A gateway-hosted server has two credentials in two places. The console owns
    # the second and never the first, and fixing the wrong one leaves the row
    # exactly as it was — so the row has to name which is which.
    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-gateway-console=secrets]" do |elements|
      copy = elements.first.text
      assert_match "/strad/prod/mcp/secrets/static/", copy
      assert_match "STRAD_API_KEY", copy
      # The console administers that path, but the gateway still resolves its
      # credentials at deploy time — so a value saved there is registered and not
      # delivered. Saying "the console owns this one" without saying that is the
      # documented way to send someone off to make a change that silently does
      # nothing.
      assert_match "registry rather than a delivery path", copy
    end
  end

  test "the gateway note survives the console being pointed somewhere else" do
    # The whole reason the console URL is overridable is that a Zimmer-scoped
    # console may replace it. If "is this behind the gateway" were derived from
    # the console URL, this note would silently vanish from every row that still
    # has a second credential the moment that happened.
    ENV[SecretsLocation::ENV_CONSOLE_URL] = "https://console.example.test/ui/secrets"
    ENV[SecretsLocation::ENV_CONSOLE_PROJECT_ID] = "zimmer-secrets-prod"
    ENV[SecretsLocation::ENV_CONSOLE_LOCATION] = "global"

    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-gateway-console=secrets]"
  ensure
    [ SecretsLocation::ENV_CONSOLE_URL, SecretsLocation::ENV_CONSOLE_PROJECT_ID,
      SecretsLocation::ENV_CONSOLE_LOCATION ].each { |key| ENV.delete(key) }
  end

  test "a server Zimmer reaches directly gets no gateway-credential note" do
    get connector_path("notion")

    assert_response :success
    assert_select "[data-gateway-console]", count: 0
  end

  test "show renders the ready state for a server with a stored credential" do
    create_credential("notion")

    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-state=ready]"
    assert_match "OAuth is complete", response.body
  end

  test "show does not leak the access token" do
    credential = create_credential("notion")

    get connector_path("notion")

    assert_response :success
    assert_no_match(/#{Regexp.escape(credential.access_token)}/, response.body)
  end

  # A declaration that is doing nothing has to be visible: it is how an operator
  # notices a deploy that lost the token broker's switch.
  test "show says when an entry declares brokered auth but the broker is off here" do
    saved = ENV[TokenBroker::ENABLED_ENV]
    ENV.delete(TokenBroker::ENABLED_ENV)
    entry = { "type" => "streamable-http", "url" => "https://strad.example.com/mcp?servers=x", "brokered_auth" => { "scopes" => [ "slug:x" ] } }
    AirCatalogService.stubs(:entries_for).returns({})
    AirCatalogService.stubs(:entries_for).with(:mcp).returns("x" => entry)

    get connector_path("x")
    assert_response :success
    assert_select "[data-broker-off]", text: /broker is off on this deployment/

    ENV[TokenBroker::ENABLED_ENV] = "true"
    get connector_path("x")
    assert_select "[data-broker-off]", count: 0
  ensure
    saved.nil? ? ENV.delete(TokenBroker::ENABLED_ENV) : ENV[TokenBroker::ENABLED_ENV] = saved
  end

  test "show 404s for a server that is not in the catalog" do
    get connector_path("nope")

    assert_response :not_found
  end

  test "index lists credentials no catalog server claims" do
    orphan = McpOauthCredential.create!(
      server_name: "retired-server",
      server_url: "https://retired.example.com/mcp",
      credential_key: "retired-server|deadbeef",
      client_id: "client-id",
      access_token: "access-token"
    )

    get connectors_path

    assert_response :success
    assert_select "h2", text: "Unclaimed credentials"
    assert_select "##{ActionView::RecordIdentifier.dom_id(orphan)}"
  end

  test "index does not list a credential a catalog server claims" do
    create_credential("notion")

    get connectors_path

    assert_response :success
    assert_no_match(/Unclaimed credentials/, response.body)
  end


  # --- the secret-store banner -----------------------------------------------

  test "index loads the secret store banner without waiting for a scroll" do
    get connectors_path

    assert_response :success
    # One request, at the top of the page, that nobody should have to scroll to
    # trigger — so it is plain eager rather than a member of the throttled queue.
    assert_select "turbo-frame#secret_store_status[src=?]", secret_store_connectors_path
    assert_select "turbo-frame#secret_store_status[loading=lazy]", count: 0
  end

  test "secret_store reports the encrypted credentials when no resolver is configured" do
    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-secret-store=rails_credentials]"
    assert_match SecretsLocation.credentials_path, response.body
    assert_match "not configured", response.body
  end

  test "secret_store names the project and flags a least-privilege credential" do
    fake = FakeParameterStore.new
    fake.held_permissions = [ ParameterStore::Capabilities::READ_SECRET_VALUE,
                              ParameterStore::Capabilities::RENDER_PARAMETER ]
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-secret-store=parameter_store]"
    assert_select "[data-store-capabilities=least_privilege]"
    assert_match FakeParameterStore::PROJECT, response.body
  end

  # The namespace rename is the one change whose half-done state is invisible
  # everywhere else: the resolver reads both namespaces, so nothing raises and
  # nothing is missing whether the data has moved or not. This banner line is the
  # only surface that tells the two apart — and it has to be, because the writer
  # credential is not deployed and the move is run by a human elsewhere.
  test "secret_store names the variables still sitting in the pre-rename namespace" do
    fake = FakeParameterStore.new
    fake.seed_secret("MOVED_ALREADY", "1")
    fake.seed_secret("STILL_AT_OLD_PATH", "2",
      path: ParameterStore::Namespace.legacy_parameter_path("STILL_AT_OLD_PATH"))
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-legacy-namespace=remaining]" do |elements|
      copy = elements.first.text
      assert_match "STILL_AT_OLD_PATH", copy
      assert_no_match(/MOVED_ALREADY/, copy)
      assert_match ParameterStore::Namespace.legacy_static_namespace, copy
    end
  end

  test "secret_store says the pre-rename read path can be dropped once it is empty" do
    fake = FakeParameterStore.new
    fake.seed_secret("MOVED_ALREADY", "1")
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-legacy-namespace=empty]"
  end

  # The banner's whole job is to report the store's health in words. A store that
  # cannot be listed is already said, better, by the capability lines — taking the
  # page down to say it a second time would be a poor trade.
  test "secret_store still renders when the store cannot be listed" do
    fake = FakeParameterStore.new
    fake.fail_with!(503)
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-secret-store=parameter_store]"
    assert_select "[data-store-legacy-namespace]", count: 0
  end

  # A name whose envelope declares an encoding Zimmer does not implement is
  # refused rather than served, and from the connector row that refusal is
  # indistinguishable from a name nobody ever seeded. This line is the only place
  # the two are told apart.
  test "secret_store names the variables it holds back rather than serving" do
    fake = FakeParameterStore.new
    fake.seed_console_secret("SERVED", "sk-live-value")
    fake.seed_secret("HELD_BACK", "whatever", encoding: "rot13")
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-undecodable=present]" do |elements|
      copy = elements.first.text
      assert_match "HELD_BACK", copy
      assert_no_match(/SERVED/, copy)
    end
  end

  test "secret_store says nothing about held-back names when there are none" do
    fake = FakeParameterStore.new
    fake.seed_console_secret("SERVED", "sk-live-value")
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-undecodable]", count: 0
  end

  # Issue #233. The resolver reads only through `parameterVersions.render`, so a
  # credential holding `versions.access` without it resolves nothing at all —
  # reporting it as the intended least-privilege shape is the green-banner,
  # nothing-works state the banner exists to prevent.
  test "secret_store reports a credential that can access but not render as unable to read" do
    fake = FakeParameterStore.new
    fake.held_permissions = [ ParameterStore::Capabilities::READ_SECRET_VALUE ]
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-capabilities=least_privilege]", count: 0
    assert_select "[data-store-capabilities=cannot_read]" do |elements|
      assert_match ParameterStore::Capabilities::RENDER_PARAMETER, elements.first.text
    end
  end

  test "secret_store calls out a credential that can also write" do
    fake = FakeParameterStore.new
    fake.held_permissions = [ ParameterStore::Capabilities::READ_SECRET_VALUE,
                              ParameterStore::Capabilities::WRITE_SECRET_VALUE ]
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-capabilities=over_privileged]"
    assert_match ParameterStore::Capabilities::WRITE_SECRET_VALUE, response.body
  end

  # The narrowing this banner suggests is advice an operator will follow literally,
  # so it has to name all three roles the runbook grants. Naming only viewer +
  # secretAccessor drops `parameterVersions.render` and turns a working credential
  # into one where nothing resolves from the store.
  test "secret_store's over-privileged banner suggests all three read roles, not a narrowing that breaks render" do
    fake = FakeParameterStore.new
    fake.held_permissions = [ ParameterStore::Capabilities::READ_SECRET_VALUE,
                              ParameterStore::Capabilities::RENDER_PARAMETER,
                              ParameterStore::Capabilities::WRITE_SECRET_VALUE ]
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-capabilities=over_privileged]" do |elements|
      copy = elements.first.text
      assert_match "roles/parametermanager.parameterViewer", copy
      assert_match "roles/parametermanager.parameterAccessor", copy
      assert_match "roles/secretmanager.secretAccessor", copy
    end
  end

  test "secret_store says it could not find out rather than guessing" do
    fake = FakeParameterStore.new
    fake.fail_with!(403)
    stub_chain_with(fake)

    get secret_store_connectors_path

    assert_response :success
    assert_select "[data-store-capabilities=unprobed]"
    assert_match "Could not confirm", response.body
  end

  # --- the Authorize button ---------------------------------------------------

  # The point of the button: authorizing a connector must not cost the user a
  # throwaway session, so the row posts to initiate with no session_id at all.
  test "an unauthorized OAuth row offers Authorize and posts a session-less initiate" do
    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-state=needs_authorization]"
    assert_select "form[action=?][method=post]", mcp_oauth_initiate_path do
      assert_select "input[name=server_name][value=notion]"
      assert_select "input[name=session_id]", count: 0
      assert_select "input[data-connector-authorize=notion][value=Authorize]"
    end
  end

  test "an authorized OAuth row offers Disconnect and no Authorize button" do
    create_credential("notion")

    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-state=ready]"
    assert_select "[data-connector-authorize]", count: 0
    assert_select "form[action=?]", mcp_oauth_credential_path(McpOauthCredential.last)
  end

  # An expired credential with no refresh token is the one other row a consent
  # screen fixes, and re-authorizing overwrites the dead credential in place.
  test "a needs-re-auth row offers Re-authorize" do
    create_credential("notion").update!(expires_at: 1.hour.ago, refresh_token: nil, token_endpoint: nil)

    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-state=needs_reauth]"
    assert_select "input[data-connector-authorize=notion][value=Re-authorize]"
  end

  # Issue #64, at the level the user saw it: a green row that quietly becomes a
  # re-authorization prompt later. The server issued no refresh token, which is
  # permanent, so the row says it while the credential still works.
  test "a ready row whose server issued no refresh token states the standing limitation" do
    create_credential("notion").update!(refresh_token: nil, refresh_token_unsupported: true)

    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-state=ready]"
    assert_select "[data-connector-no-refresh-token=notion]" do |elements|
      copy = elements.first.text
      assert_match "no refresh token", copy
      assert_match "authorize it again", copy
    end
  end

  test "a ready row with a refresh token carries no re-authorization warning" do
    create_credential("notion").update!(refresh_token: "refresh",
      token_endpoint: "https://mcp.notion.example.com/token")

    get connector_path("notion")

    assert_response :success
    assert_select "[data-connector-state=ready]"
    assert_select "[data-connector-no-refresh-token]", count: 0
  end

  # A `${VAR}` credential is not OAuth. No consent screen will ever set
  # STRAD_API_KEY, so offering to start one would be a lie.
  test "a missing-configuration row offers no Authorize button" do
    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-connector-state=missing_configuration]"
    assert_select "[data-connector-authorize]", count: 0
  end

  # The reported bug, at the level the user actually saw it: the card offered an
  # OAuth flow while, three lines below, badging the very key that authenticates
  # the server as resolved. Asserting the rendered row (not just the probe's
  # return value) is what keeps those two halves from contradicting each other.
  test "a row authenticated by a vendor-spelled API-key header offers no Authorize button" do
    fake = FakeParameterStore.new
    fake.seed_secret("GOOGLE_MAPS_API_KEY", "AIza-not-a-real-key")
    stub_chain_with(fake)

    get connector_path("google-maps")

    assert_response :success
    assert_select "[data-connector-state=ready]"
    assert_select "[data-connector-authorize]", count: 0
    assert_select "form[action=?]", mcp_oauth_initiate_path, count: 0
    assert_no_match "No OAuth credential is stored yet", response.body
    # The key it authenticates with is still named, and still badged resolved.
    assert_select "[data-secret-source=GOOGLE_MAPS_API_KEY][data-secret-source-badge=GSM]"
  end

  test "an unset vendor-spelled API key reads as missing configuration, not as needing OAuth" do
    get connector_path("google-maps")

    assert_response :success
    assert_select "[data-connector-state=missing_configuration]"
    assert_select "[data-connector-authorize]", count: 0
    assert_match "GOOGLE_MAPS_API_KEY", response.body
  end

  # --- secret-source badges ---------------------------------------------------

  test "a connector row badges the provider that resolved each secret" do
    fake = FakeParameterStore.new
    fake.seed_secret("STRAD_API_KEY", "sk-live")
    stub_chain_with(fake)

    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-secret-source=STRAD_API_KEY][data-secret-source-badge=GSM]"
    assert_match "Google Secret Manager", response.body
  end

  test "an unset secret badges Unresolved rather than rendering nothing" do
    get connector_path("secrets-service-account")

    assert_response :success
    assert_select "[data-secret-source=STRAD_API_KEY][data-secret-source-badge=Unresolved]"
  end

  private

  def stub_chain_with(fake)
    SecretProviders.stubs(:chain).returns(
      SecretProviders::Chain.new([ fake.provider, SecretProviders::RailsCredentials.new ])
    )
  end


  # The frame id the view actually emits — asserted through the helper so the
  # test pins the index/partial agreement, not a hand-copied string.
  def frame_id(server_name)
    ApplicationController.helpers.connector_frame_id(server_name)
  end

  def create_credential(name)
    McpOauthCredential.create!(
      server_name: name,
      server_url: CATALOG.fetch(name)["url"],
      credential_key: McpOauthCredential.compute_credential_key(name, ServersConfig.credential_config(name)),
      client_id: "client-id",
      access_token: "secret-access-token",
      expires_at: 2.hours.from_now
    )
  end
end
