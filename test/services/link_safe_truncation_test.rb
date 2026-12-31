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

  test "a link is kept to its real end" do
    [
      "https://example.com/watch/abcdefghij_", "https://example.com/café/menu", "https://example.com/決定/page?x=1",
      "https://example.com/wiki/A_(b_(c))_d", "HTTPS://EXAMPLE.COM/foo/bar", "https://example.com/a?ids[]=1&b=2",
      "https://example.com/wiki/A–B_theory", "https://example.com/a😀/b"
    ].each do |link|
      assert_equal "Go to #{link} ...", cut("Go to #{link} and then some more words", 18)
      assert_equal "word... #{link}", cut("word word word (see #{link}), then more", 10)
    end
  end

  test "what surrounds a link is not taken for part of it" do
    assert_equal "word... https://example.com/a", cut("word word word <https://example.com/a|Doc>", 10)
    assert_equal "word... https://example.com/a", cut('word word word {\"url\":\"https://example.com/a\"}', 10)
    assert_equal "word... https://example.com/a", cut("word word word _https://example.com/a_", 10)
    assert_equal "word... https://example.com/a", cut("word word word [https://example.com/a].", 10)
    assert_equal "word... https://example.com/a https://example.com/b",
      cut("word word word [x](https://example.com/a)[y](https://example.com/b)", 10)
  end

  test "a link is not lost with the unfinished word after it" do
    assert_equal "See... https://example.com/a", cut("See (https://example.com/a),and-then more words", 32)
  end

  test "blank lines at the end do not get past the limit" do
    assert_equal "Approve?", cut("Approve?#{"\n" * 5000}", 150)
  end

  test "a link the scan stops inside is left out whole" do
    scan = LinkSafeTruncation::SCAN_LIMIT

    (scan - 30..scan).each do |start|
      result = cut("#{'word ' * (start / 5)}#{' ' * (start % 5)}https://example.com/abc.d", 10)
      assert_includes [ "word...", "word... https://example.com/abc.d" ], result
    end
    assert_equal "See...", cut("See https://example.com/#{'a' * (scan * 2)}", 20)
    assert_equal "word... https://example.com/a", cut("#{'word ' * 1_994} https://example.com/abc"[0, scan].sub(/\S+\z/, "").ljust(scan - 21) + "https://example.com/a", 10)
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
      assert_operator result.length, :<=, limit + LinkSafeTruncation::LINK_ROOM
      assert_empty result.scan(/\S*https?:\S*/) - text.split
    end
  end

  private

  def cut(text, limit) = LinkSafeTruncation.call(text, limit)
end
