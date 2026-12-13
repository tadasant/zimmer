# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class McpSecretPlaceholdersTest < ActiveSupport::TestCase
  setup do
    @interpolator = SecretsInterpolator.new(chain: SecretProviders::Chain.new([ SecretProviders::Env.new({}) ]))
    @interpolator.stubs(:get_env_value).returns(nil)
  end

  def placeholders(store: {}, previous: {})
    McpSecretPlaceholders.new(interpolator: @interpolator, previous: previous, store: store)
  end

  test "a variable SecretsLoader holds becomes a namespaced placeholder, and its value is collected" do
    resolver = placeholders(store: { "STRAD_API_KEY" => "fake-strad-value" })

    assert_equal "Bearer ${ZIMMER_MCP_STRAD_API_KEY}", resolver.resolve("Bearer ${STRAD_API_KEY}")
    assert_equal({ "ZIMMER_MCP_STRAD_API_KEY" => "fake-strad-value" }, resolver.values)
  end

  test "a variable only the interpolator chain holds is resolved from it" do
    @interpolator.stubs(:get_env_value).with("FROM_CREDENTIALS").returns("fake-credential-value")
    resolver = placeholders

    assert_equal "${ZIMMER_MCP_FROM_CREDENTIALS}", resolver.resolve("${FROM_CREDENTIALS}")
    assert_equal "fake-credential-value", resolver.values["ZIMMER_MCP_FROM_CREDENTIALS"]
  end

  test "an unresolvable variable falls back to its default, which is written as it is" do
    assert_equal "https://example.test", placeholders.resolve("${NOT_SET:-https://example.test}")
  end

  test "an unresolvable variable with no default raises the interpolator's own error" do
    error = assert_raises(SecretsInterpolator::MissingVariableError) { placeholders.resolve("${NOT_SET}") }
    assert_equal "NOT_SET", error.variable_name
  end

  test "resolve_hash_values! drops a key that resolves blank, as the interpolator does" do
    hash = { "A" => "${NOT_SET:-}", "B" => "" }
    placeholders.resolve_hash_values!(hash)

    assert_equal({ "B" => "" }, hash)
  end

  test "a placeholder from an earlier prepare keeps its name and its recorded value" do
    resolver = placeholders(previous: { "ZIMMER_MCP_OLD" => "fake-old-value" })

    assert_equal "${ZIMMER_MCP_OLD}", resolver.resolve("${ZIMMER_MCP_OLD}")
    assert_equal({ "ZIMMER_MCP_OLD" => "fake-old-value" }, resolver.values)
  end

  test "a placeholder with no recorded value is left for the runtime and logged, never raised" do
    resolver = placeholders

    assert_equal "${ZIMMER_MCP_GONE}", resolver.resolve("${ZIMMER_MCP_GONE}")
    assert_empty resolver.values
  end

  test "one value gets one name however many entries carry it" do
    resolver = placeholders

    first = resolver.placeholder_for("fake-shared-value", "server-a", "X-API-Key")
    second = resolver.placeholder_for("fake-shared-value", "server-b", "X-API-Key")

    assert_equal "${ZIMMER_MCP_SERVER_A_X_API_KEY}", first
    assert_equal first, second
  end

  test "two values that derive the same name get distinct names" do
    resolver = placeholders

    assert_equal "${ZIMMER_MCP_S_H}", resolver.placeholder_for("fake-value-one", "s", "h")
    assert_equal "${ZIMMER_MCP_S_H_2}", resolver.placeholder_for("fake-value-two", "s", "h")
  end

  test "hide_known_values replaces a stored value inside a longer string" do
    resolver = placeholders(store: { "DB_PASSWORD" => "fake-db-password" })

    assert_equal "postgres://u:${ZIMMER_MCP_DB_PASSWORD}@host/db",
      resolver.hide_known_values("postgres://u:fake-db-password@host/db")
    assert_equal "fake-db-password", resolver.values["ZIMMER_MCP_DB_PASSWORD"]
  end

  test "hide_known_values ignores values too short to be credentials" do
    resolver = placeholders(store: { "FLAG" => "true" })

    assert_equal "prefer=true", resolver.hide_known_values("prefer=true")
  end

  test "carries_secret? does not register anything" do
    resolver = placeholders(store: { "TOKEN" => "fake-token-value" })

    assert resolver.carries_secret?("x fake-token-value")
    assert_empty resolver.values
  end

  test "reveal substitutes this run's placeholders back" do
    resolver = placeholders(store: { "STRAD_API_KEY" => "fake-strad-value" })
    hidden = resolver.resolve("Bearer ${STRAD_API_KEY}")

    assert_equal "Bearer fake-strad-value", resolver.reveal(hidden)
  end

  test "register_exact refuses a name that already holds a different value" do
    resolver = placeholders

    assert resolver.register_exact("API_KEY", "fake-one")
    assert resolver.register_exact("API_KEY", "fake-one")
    assert_not resolver.register_exact("API_KEY", "fake-two")
  end
end
