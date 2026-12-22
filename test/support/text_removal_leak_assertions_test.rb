# frozen_string_literal: true

require "test_helper"
require "support/text_removal_leak_assertions"

class TextRemovalLeakAssertionsTest < ActiveSupport::TestCase
  include TextRemovalLeakAssertions

  VALUE = /4111|731/
  SESSION_ID = 987_321_731
  REMOVAL_ID = 984_111_000

  # A record whose ids and times all contain the digits searched for.
  def record(**changes)
    at = Time.utc(2026, 12, 22, 9, 0, 0, 731_000)
    TextRemoval.new({ id: REMOVAL_ID, status: "finished", target: "1 chosen event: #{SESSION_ID}:1", session_ids: [ SESSION_ID ], previewed_by: "test",
      match_count: 1, plan: { "sessions" => [ { "session_id" => SESSION_ID, "events" => [ { "ref" => "#{SESSION_ID}:1.0" } ] } ] },
      result: { SESSION_ID.to_s => { "removed" => 1 } }, created_at: at, updated_at: at, confirmed_at: at, finished_at: at }.merge(changes)).attributes.to_json
  end

  def check(text) = assert_not_leaked(VALUE, text, ids: [ SESSION_ID, REMOVAL_ID ], paths: [ "/tmp/d20261222-7315-x" ])

  test "ids and times that contain the digits are not a leak" do
    assert_match(/"id":984111000/, record)
    assert_match(/09:00:00\.731Z/, record)
    check(record)
  end

  test "nor are the other tokens Zimmer makes up" do
    [ "job_id: 20f63a1e-cab6-4a07-966c-741353b22731", %("digest":"#{"4111" * 16}"), "/assets/turbo.min-8a731f53.js", "/tmp/d20261222-7315-x/clone", "projects/-tmp-d20261222-7315-x-clone/a.jsonl" ].each do |text|
      assert_match(VALUE, text)
      check(text)
    end
  end

  test "it refuses to search with nothing to blank by, which would break up the text" do
    assert_raises(ArgumentError) { assert_not_leaked(VALUE, "731", ids: []) }
    assert_raises(ArgumentError) { assert_not_leaked(VALUE, "731", ids: [ SESSION_ID ], paths: [ "" ]) }
  end

  test "the value is found in every field that could hold it, beside ids and times that contain it" do
    {
      "in the target" => { target: "What follows a label (731)" },
      "in who asked" => { previewed_by: "test 731" },
      "as a number" => { plan: { "sessions" => [], "value" => 731 } },
      "in a place" => { plan: { "sessions" => [ { "session_id" => SESSION_ID, "places" => [ { "label" => "Door pin: 731" } ] } ] } },
      "in an outcome" => { result: { SESSION_ID.to_s => { "skipped" => "4111 1111 1111 1111" } } },
      "in a locator" => { locators: [ { "session_id" => SESSION_ID, "value" => "4111111111111111" } ] },
      "in the list of ids" => { session_ids: [ SESSION_ID, 731 ] },
      "run on to an id" => { target: "#{SESSION_ID}731" }
    }.each do |where, change|
      assert_raises(Minitest::Assertion, where) { check(record(**change)) }
    end
  end

  test "the value is found beside or inside what only resembles a made-up token" do
    [ "pin 731 20f63a1e-cab6-4a07-966c-741353b22d92", "2026-12-22T09:00:00.000Z 731", "2026-12-22 731", "4111-1111-1111-1111", "4111111111111111", "/assets/731.js", "x-731.js", "#{SESSION_ID}:731" ].each do |text|
      assert_raises(Minitest::Assertion, text) { check(text) }
    end
  end
end
