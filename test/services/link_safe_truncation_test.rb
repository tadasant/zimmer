# frozen_string_literal: true

require "test_helper"

class LinkSafeTruncationTest < ActiveSupport::TestCase
  URL = "https://github.com/example-org/example-repo/issues/12#issuecomment-1234567890"

  test "text inside the limit is unchanged" do
    assert_equal "Steps: #{URL}", cut("Steps: #{URL}", 160)
  end

  test "text with no link is cut at a word" do
    assert_equal "one two...", cut("one two three four", 13)
  end

  test "text with no spaces is still cut to the limit" do
    assert_equal "#{'決' * 17}...", cut("決" * 50, 20)
    assert_equal "a #{'x' * 95}...", cut("a #{'x' * 500}", 100)
  end

  test "a link the cut lands in is kept whole, wherever the cut lands" do
    text = "Pick one. Options: #{URL}"

    (23..text.length).each { |limit| assert_equal text, cut(text, limit), "limit #{limit}" }
  end

  test "words after a kept link are dropped, and the dots do not touch it" do
    assert_equal "Options: #{URL} ...", cut("Options: #{URL} and then some more words", 40)
  end

  test "links after the cut follow the shortened text" do
    text = "#{'word ' * 40}see #{URL}, then (https://example.com/a_(b)) or https://example.com/c."

    assert_equal "word word word... #{URL} https://example.com/a_(b) https://example.com/c", cut(text, 20)
  end

  test "an address with no scheme is dropped rather than cut" do
    assert_equal "Set the key at...", cut("Set the key at settings.example.com/ui/secrets or say no", 30)
  end

  test "links past the room for them are left out whole" do
    long = "https://example.com/#{'a' * LinkSafeTruncation::LINK_ROOM}"

    assert_equal "See... #{URL}", cut("See #{long} or #{URL}", 20)
    assert_equal "word... #{URL}", cut("word word word #{long} #{URL}", 10)
  end

  test "the result is never longer than the limit and the room for links" do
    text = Array.new(200) { |n| "word#{n} https://example.com/#{n}" }.join(" ")

    (10..400).each do |limit|
      result = cut(text, limit)
      assert_operator result.length, :<=, limit + LinkSafeTruncation::LINK_ROOM + 1
      assert_empty result.scan(/\S*https?:\S*/) - text.split
    end
  end

  private

  def cut(text, limit) = LinkSafeTruncation.call(text, limit)
end
