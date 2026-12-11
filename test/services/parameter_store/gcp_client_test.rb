# frozen_string_literal: true

require "test_helper"
require "support/fake_parameter_store"

module ParameterStore
  class GcpClientTest < ActiveSupport::TestCase
    setup do
      @fake = FakeParameterStore.new
      @client = @fake.client
      @namespace = Namespace.static_namespace
    end

    test "resolves a secret parameter by dereferencing its Secret Manager pointer" do
      @fake.seed_secret("STRAD_API_KEY", "sk-live-value")

      assert_equal({ "STRAD_API_KEY" => "sk-live-value" }, @client.resolve(@namespace))
    end

    test "resolves a non-secret parameter straight from its envelope" do
      @fake.seed_plain("MCP_REGION", "us-east1")

      assert_equal({ "MCP_REGION" => "us-east1" }, @client.resolve(@namespace))
    end

    test "reads a full slice of parameters at once, never more, and keeps the list's order" do
      names = Array.new(GcpClient::FANOUT * 2) { |i| format("VAR_%02d", i) }
      names.each { |name| @fake.seed_plain(name, name.downcase) }
      in_flight = Concurrent::AtomicFixnum.new
      peak = Concurrent::AtomicFixnum.new
      # Opens only when a whole slice is waiting on it, so one-at-a-time reads time out here.
      barrier = Concurrent::CyclicBarrier.new(GcpClient::FANOUT)
      client = client_around(@fake) do |url, request|
        next request.call unless url.end_with?("/versions?pageSize=100")

        peak.update { |seen| [ seen, in_flight.increment ].max }
        assert barrier.wait(10), "a slice must be read concurrently"
        request.call.tap { in_flight.decrement }
      end

      resolved = client.resolve(@namespace)

      assert_equal names, resolved.keys
      assert_equal names.map(&:downcase), resolved.values
      assert_equal GcpClient::FANOUT, peak.value
    end

    test "one parameter that cannot be read fails the whole read, after every other read has finished" do
      3.times { |i| @fake.seed_plain("VAR_#{i}", "x") }
      broken = Namespace.parameter_id(Namespace.parameter_path("VAR_1"))
      started = Concurrent::AtomicFixnum.new
      finished = Concurrent::AtomicFixnum.new
      client = client_around(@fake) do |url, request|
        next request.call unless url.include?("/versions?")

        started.increment
        next [ 503, "" ] if url.include?("/#{broken}/")

        request.call.tap { finished.increment }
      end

      error = assert_raises(StoreError) { client.resolve(@namespace) }

      assert_equal 503, error.status
      assert_equal [ 3, 2 ], [ started.value, finished.value ]
    end

    test "the secret value never touches a Parameter Manager payload" do
      @fake.seed_secret("STRAD_API_KEY", "sk-live-value")

      assert_equal "sk-live-value", @client.resolve(@namespace).fetch("STRAD_API_KEY")
      @fake.parameter_payloads.each do |payload|
        assert_no_match(/sk-live-value/, payload,
          "the parameter must hold a __REF__ pointer, never the secret itself")
      end
    end

    test "reads the newest version of a rotated secret" do
      @fake.seed_secret("STRAD_API_KEY", "old")
      @fake.secrets[Namespace.parameter_id(Namespace.parameter_path("STRAD_API_KEY"))] << "new"

      assert_equal "new", @client.resolve(@namespace).fetch("STRAD_API_KEY")
    end

    test "ignores a parameter in the project that Zimmer does not manage" do
      @fake.seed_unmanaged("someone-elses-parameter", {
        "path" => "#{Namespace.static_namespace}NOT_OURS", "secret" => false, "value" => "x"
      })

      assert_empty @client.resolve(@namespace)
    end

    test "ignores a managed parameter whose envelope path is outside the namespace" do
      @fake.seed_plain("OTHER", "x", path: "/zimmer/somewhere-else/mcp/static/OTHER")

      assert_empty @client.resolve(@namespace)
    end

    # strad's Secrets Console labels everything it creates `managed-by=strad`,
    # including what it writes into Zimmer's own namespace.
    test "resolves a strad-labelled secret written into Zimmer's namespace" do
      @fake.seed_console_secret("ZIMMER_WEB_AUTH_GOOGLE_CLIENT_ID", "client-id.apps.googleusercontent.com")
      id = Namespace.parameter_id(Namespace.parameter_path("ZIMMER_WEB_AUTH_GOOGLE_CLIENT_ID"))
      assert_equal "strad", @fake.parameters.fetch(id).labels["managed-by"]

      assert_equal({ "ZIMMER_WEB_AUTH_GOOGLE_CLIENT_ID" => "client-id.apps.googleusercontent.com" },
        @client.resolve(@namespace))
    end

    test "resolves a strad-labelled plain parameter written into Zimmer's namespace" do
      @fake.seed_plain("MCP_REGION", "us-east1", managed_by: "strad")

      assert_equal({ "MCP_REGION" => "us-east1" }, @client.resolve(@namespace))
    end

    test "resolves zimmer- and strad-labelled parameters side by side" do
      @fake.seed_secret("FROM_ZIMMER", "zimmer-value")
      @fake.seed_console_secret("FROM_STRAD", "strad-value")

      assert_equal({ "FROM_ZIMMER" => "zimmer-value", "FROM_STRAD" => "strad-value" },
        @client.resolve(@namespace))
    end

    # The label is not the namespace fence: a strad-labelled parameter for some
    # other tree in the same project is rendered and dropped on its path.
    test "ignores a strad-labelled parameter whose envelope path is outside the namespace" do
      @fake.seed_plain("OTHER", "x", path: "/strad/production/secrets/static/OTHER", managed_by: "strad")
      @fake.seed_console_secret("ALSO_OTHER", "y", path: "/zimmer/somewhere-else/secrets/static/ALSO_OTHER")

      assert_empty @client.resolve(@namespace)
    end

    test "ignores a parameter in Zimmer's namespace labelled by some other manager" do
      @fake.seed_plain("NOT_OURS", "x", managed_by: "terraform")

      assert_empty @client.resolve(@namespace)
    end

    test "a parameter whose id collides with another path is not returned for it" do
      # `parameter_id` lowercases and folds punctuation, so these two paths share
      # one resource id. The envelope's own path is what tells them apart.
      colliding = "#{Namespace.static_namespace}other_name"
      assert_equal Namespace.parameter_id("#{Namespace.static_namespace}OTHER_NAME"),
        Namespace.parameter_id(colliding)

      @fake.seed_plain("ignored", "value", path: "/zimmer/other/mcp/static/OTHER_NAME")

      assert_empty @client.resolve(@namespace)
    end

    test "raises rather than returning an empty map when the store is unreachable" do
      @fake.seed_secret("STRAD_API_KEY", "sk-live-value")
      @fake.fail_with!(503)

      error = assert_raises(StoreError) { @client.resolve(@namespace) }
      assert_equal 503, error.status
    end

    test "a store error names the resource but never the response body" do
      @fake.fail_with!(403)

      error = assert_raises(StoreError) { @client.resolve(@namespace) }
      assert_match "/parameters", error.message
      assert_no_match(/error/, error.message, "the response body must not be echoed")
    end

    # --- the envelope's declared encoding --------------------------------------
    #
    # The value below is chosen so that base64 and base64url are NOT the same
    # string for it: it exercises BOTH substitutions — `/` against `_` and `+`
    # against `-` — and the url-safe spelling is unpadded. A value that
    # round-tripped identically under both would prove nothing about which
    # decoder is in use, and one that differed on only one of the two characters
    # would leave the other branch of the canonicalisation untested.

    ENCODES_DIFFERENTLY = "sk-live-??>>"

    test "the two alphabets really do disagree about the test value" do
      assert_equal "c2stbGl2ZS0_Pz4-", Base64.urlsafe_encode64(ENCODES_DIFFERENTLY, padding: false)
      assert_equal "c2stbGl2ZS0/Pz4+", Base64.strict_encode64(ENCODES_DIFFERENTLY)
    end

    test "decodes a secret whose envelope declares base64url" do
      @fake.seed_console_secret("STRAD_API_KEY", ENCODES_DIFFERENTLY)

      assert_equal({ "STRAD_API_KEY" => ENCODES_DIFFERENTLY }, @client.resolve(@namespace))
    end

    test "a value a JSON payload could not carry literally survives the round trip" do
      # The reason the console encodes at all: `:render` substitutes the bytes
      # into the payload TEXT, and Parameter Manager rejects the result as an
      # injection when they carry JSON structure.
      tokens = %([{"id":"1","token":"t"}])
      @fake.seed_console_secret("STRAD_TOKENS", tokens)

      assert_equal tokens, @client.resolve(@namespace).fetch("STRAD_TOKENS")
    end

    test "an envelope with no encoding field is served byte-identically" do
      # The regression that would be worse than the bug: a value written before
      # the encoding existed, or by Zimmer's own WriteClient, is literal bytes.
      # It must not be decoded just because it happens to look decodable — and
      # this one does, being valid unpadded base64url in its own right.
      @fake.seed_secret("LITERAL", "c2stbGl2ZS0_Pz4-")

      assert_equal({ "LITERAL" => "c2stbGl2ZS0_Pz4-" }, @client.resolve(@namespace))
    end

    # `"encoding": null` is the field spelled out as absent, which is what a
    # writer emitting the key unconditionally produces. Treating it as an
    # unknown encoding would refuse a perfectly ordinary literal value; treating
    # it as absent is the same reading the writer's own type gives it.
    test "an explicitly null encoding reads as absent" do
      @fake.seed_secret("EXPLICIT_NULL", "sk-live-value", encoding: :null)

      assert_equal({ "EXPLICIT_NULL" => "sk-live-value" }, @client.resolve(@namespace))
    end

    test "a non-secret parameter with no encoding field is served byte-identically" do
      @fake.seed_plain("MCP_REGION", "dXMtZWFzdDE")

      assert_equal({ "MCP_REGION" => "dXMtZWFzdDE" }, @client.resolve(@namespace))
    end

    test "refuses a value whose envelope declares an encoding this Zimmer does not implement" do
      @fake.seed_secret("FUTURE", "whatever", encoding: "rot13")

      resolved = @client.resolve_all([ @namespace ])

      assert_empty resolved.fetch(@namespace), "an unimplemented encoding must not be guessed at"
      assert_equal [ "FUTURE" ], resolved.undecodable.fetch(@namespace)
    end

    test "refusing an unimplemented encoding says so, naming the variable and not the value" do
      @fake.seed_secret("FUTURE", "sk-live-value", encoding: "rot13")
      logged = capture_parameter_store_errors { @client.resolve(@namespace) }

      assert_match(/FUTURE/, logged)
      assert_match(/rot13/, logged)
      assert_no_match(/sk-live-value/, logged, "the value must never reach the log")
    end

    test "refuses a value labelled base64url whose bytes are not base64url" do
      @fake.seed_secret("LIAR", "not base64url at all!", encoding: GcpClient::VALUE_ENCODING)

      resolved = @client.resolve_all([ @namespace ])

      assert_empty resolved.fetch(@namespace)
      assert_equal [ "LIAR" ], resolved.undecodable.fetch(@namespace)
    end

    test "refuses a value labelled base64url that decodes to invalid UTF-8" do
      @fake.seed_secret("BINARY", Base64.urlsafe_encode64("\xC3\x28".b, padding: false),
        encoding: GcpClient::VALUE_ENCODING)

      resolved = @client.resolve_all([ @namespace ])

      assert_empty resolved.fetch(@namespace)
      assert_equal [ "BINARY" ], resolved.undecodable.fetch(@namespace)
    end

    test "accepts the standard alphabet and padding under a base64url label" do
      # A value seeded by hand as plain base64 decodes to the same bytes, and is
      # refused only if it does not decode — never for how it is spelled.
      @fake.seed_secret("HAND_SEEDED", Base64.strict_encode64(ENCODES_DIFFERENTLY),
        encoding: GcpClient::VALUE_ENCODING)

      assert_equal ENCODES_DIFFERENTLY, @client.resolve(@namespace).fetch("HAND_SEEDED")
    end

    test "one refused parameter does not take the rest of the namespace down with it" do
      @fake.seed_console_secret("GOOD", "sk-live-good")
      @fake.seed_secret("BAD", "whatever", encoding: "rot13")

      resolved = @client.resolve_all([ @namespace ])

      assert_equal({ "GOOD" => "sk-live-good" }, resolved.fetch(@namespace))
      assert_equal [ "BAD" ], resolved.undecodable.fetch(@namespace)
    end

    test "nothing is undecodable when every envelope is honoured" do
      @fake.seed_console_secret("GOOD", "sk-live-good")

      assert resolved = @client.resolve_all(Namespace.read_namespaces)
      assert resolved.undecodable.values.all?(&:empty?)
    end

    # `encoded` is the other half of the snapshot's side-channel, and it exists
    # for NamespaceMigration: Zimmer's writer stores literal bytes and declares
    # no encoding, so a copy of a decoded value is not a copy of what the source
    # holds.
    test "the snapshot names, per namespace, the values whose envelope declared an encoding" do
      @fake.seed_console_secret("FROM_THE_CONSOLE", "sk-live-value")
      @fake.seed_secret("LITERAL", "sk-live-other")

      encoded = @client.resolve_all(Namespace.read_namespaces).encoded

      assert_equal [ "FROM_THE_CONSOLE" ], encoded.fetch(Namespace.static_namespace)
      assert_empty encoded.fetch(Namespace.legacy_static_namespace)
    end

    test "a refusal is recorded against the namespace the parameter sits in" do
      @fake.seed_secret("OLD_AND_ODD", "whatever", encoding: "rot13",
        path: "#{Namespace.legacy_static_namespace}OLD_AND_ODD")

      undecodable = @client.resolve_all(Namespace.read_namespaces).undecodable

      assert_empty undecodable.fetch(Namespace.static_namespace)
      assert_equal [ "OLD_AND_ODD" ], undecodable.fetch(Namespace.legacy_static_namespace)
    end

    # --- resolve_all -----------------------------------------------------------

    test "resolve_all buckets each namespace separately, in one pass over the project" do
      @fake.seed_secret("MIGRATED", "new")
      @fake.seed_secret("NOT_YET", "old", path: "#{Namespace.legacy_static_namespace}NOT_YET")
      before = @fake.requests.size

      resolved = @fake.client.resolve_all(Namespace.read_namespaces)

      assert_equal({ "MIGRATED" => "new" }, resolved.fetch(Namespace.static_namespace))
      assert_equal({ "NOT_YET" => "old" }, resolved.fetch(Namespace.legacy_static_namespace))
      # One list, then one versions-list and one render per parameter: the same
      # traffic a single-namespace resolve costs. Reading the pre-rename
      # namespace alongside the canonical one is meant to be free.
      assert_equal 5, @fake.requests.size - before
    end

    test "resolve_all keys every namespace asked for, empty ones included" do
      resolved = @fake.client.resolve_all(Namespace.read_namespaces)

      assert_equal Namespace.read_namespaces, resolved.keys
      assert resolved.values.all?(&:empty?)
    end

    test "resolve_all applies the envelope-path fence to each namespace on its own" do
      @fake.seed_plain("ELSEWHERE", "x", path: "/zimmer/somewhere-else/secrets/static/ELSEWHERE")

      resolved = @fake.client.resolve_all(Namespace.read_namespaces)

      assert resolved.values.all?(&:empty?)
    end

    test "held_permissions reports the subset Google says the credential holds" do
      @fake.held_permissions = [ Capabilities::READ_SECRET_VALUE ]

      assert_equal [ Capabilities::READ_SECRET_VALUE ],
        @client.held_permissions(Capabilities::PROBED_PERMISSIONS)
    end

    private

    # Everything the block logs at error level, as one string.
    def capture_parameter_store_errors
      io = StringIO.new
      previous = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(io).tap { |l| l.level = Logger::ERROR }
      yield
      io.string
    ensure
      Rails.logger = previous
    end

    # A client whose every request goes through the block, which gets the URL and a
    # proc that asks the fake store.
    def client_around(fake, &block)
      transport = Object.new
      transport.define_singleton_method(:request) do |method, url, headers, body|
        block.call(url, -> { fake.request(method, url, headers, body) })
      end
      account = Object.new
      account.define_singleton_method(:access_token) { |**| "fake-token" }
      GcpClient.new(project_id: FakeParameterStore::PROJECT, account: account, location: FakeParameterStore::LOCATION,
        pm_api_base: FakeParameterStore::PM_BASE, sm_api_base: FakeParameterStore::SM_BASE, transport: transport)
    end
  end
end
