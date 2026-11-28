# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "support/fake_gcs"

# Which failures GcsClient tries again, against a fake store over real HTTP.
class TranscriptStorage::GcsClientTest < ActiveSupport::TestCase
  setup do
    @gcs = FakeGcs.start
    account, = ParameterStore::ServiceAccount.parse(FakeGcs.key_json, token_url: "#{@gcs.url}/token")
    @client = TranscriptStorage::GcsClient.new(bucket: "zimmer-transcripts", account: account, api_base: @gcs.url)
    @pauses = []
    @client.stubs(:pause).with { |seconds| @pauses << seconds }
    # Mints the token, so the connects a test counts are the store's own.
    @client.generation("warm-up")
    @gcs.calls.clear
    @file = Tempfile.new("transcript")
    @file.write("the transcript bytes\n" * 1_000)
    @file.flush
  end

  teardown do
    FakeGcs::ConnectTimeouts.disarm
    @gcs.stop
    @file.close!
  end

  def create = @client.create("t.jsonl", path: @file.path, content_type: "application/x-ndjson")

  def verbs = @gcs.calls.map(&:first)

  test "an upload whose connect timed out is sent again, whole" do
    # Looked for, started, then the PUT's connect times out.
    FakeGcs::ConnectTimeouts.arm([ 3 ])

    generation = create

    assert_equal File.binread(@file.path), @gcs.objects.fetch("t.jsonl").bytes
    assert_equal generation, @gcs.objects.fetch("t.jsonl").generation
    assert_equal %w[GET POST PUT], verbs, "the timed-out PUT never reached the store"
    assert_equal 1, @pauses.size
  end

  test "backs off between attempts, and fails only once every attempt has" do
    FakeGcs::ConnectTimeouts.arm(:all)

    error = assert_raises(TranscriptStorage::RequestFailed) { create }

    assert_equal "metadata of t.jsonl failed after 3 attempts: Net::OpenTimeout", error.message
    assert_equal TranscriptStorage::GcsClient::MAX_ATTEMPTS - 1, @pauses.size
    assert_operator @pauses[0], :>=, 0.5
    assert_operator @pauses[0], :<=, 0.75
    assert_operator @pauses[1], :>=, 1.0
    assert_operator @pauses[1], :<=, 1.5
    assert_empty verbs
  end

  test "a refused connect is tried again" do
    Net::HTTP.any_instance.stubs(:connect).raises(Errno::ECONNREFUSED).then.raises(Errno::ECONNRESET)

    assert_raises(TranscriptStorage::RequestFailed) { @client.generation("t.jsonl") }
    assert_equal 2, @pauses.size
  end

  test "a 429 or a 5xx on a call safe to repeat is tried again" do
    @gcs.flakes.push([ "GET", 429 ], [ "POST", 503 ])

    create

    assert_equal %w[GET GET POST POST PUT], verbs
    assert @gcs.objects.key?("t.jsonl")
  end

  test "a 5xx on the PUT is not sent again: its body has gone" do
    @gcs.flakes.push([ "PUT", 503 ])

    error = assert_raises(TranscriptStorage::RequestFailed) { create }

    assert_equal "upload of t.jsonl: HTTP 503", error.message
    assert_equal 1, verbs.count("PUT")
    assert_empty @pauses
  end

  test "a read refused with a 5xx before any byte is read again; a 4xx is not" do
    create
    generation = @gcs.objects.fetch("t.jsonl").generation
    @gcs.flakes.push([ "GET", 502 ])

    pieces = []
    @client.read("t.jsonl", generation: generation) { |piece| pieces << piece }

    assert_equal File.binread(@file.path), pieces.join
    @gcs.refuse = 403
    assert_raises(TranscriptStorage::RequestFailed) { @client.read("t.jsonl", generation: generation) { nil } }
    assert_equal 1, @pauses.size
  end

  test "a connection dropped after the request was sent is not sent again" do
    Net::HTTP.any_instance.stubs(:request).raises(Errno::ECONNRESET)

    error = assert_raises(TranscriptStorage::RequestFailed) { @client.generation("t.jsonl") }

    assert_equal "metadata of t.jsonl failed: Errno::ECONNRESET", error.message
    assert_empty @pauses
  end
end
