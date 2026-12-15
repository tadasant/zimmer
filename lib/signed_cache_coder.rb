# frozen_string_literal: true

require "openssl"
require "zlib"
require "active_support/message_pack"

# The coder Rails.cache reads and writes Redis with (config/environments/*.rb).
#
# The cache is shared storage, so a read must not trust what it finds there. Two rules:
#
#   * An entry is authenticated before any of it is parsed. Each one carries an HMAC made
#     with a key derived from SECRET_KEY_BASE, and bytes without a valid one are a cache
#     miss: no parser, decompressor or deserializer ever sees them.
#   * What is parsed is data. Values are MessagePack with ActiveSupport's extension types
#     (Symbol, Time, BigDecimal, Set, ...), the strict factory that refuses any other class
#     on write and on read. Marshal is never called, so no read can instantiate an
#     arbitrary object even if the key were known.
#
# Rails' own `serializer: :message_pack` is neither: it still hands an entry that starts
# with Marshal's signature to Marshal.load, and falls back to constantizing class names.
#
# An entry written by anything else, including the Marshal entries an earlier release left
# behind, is a miss and gets rewritten. So is every entry after SECRET_KEY_BASE changes.
#
# What the signature does not cover: `raw: true` entries (the counters `increment` keeps)
# bypass every coder, and an entry is not bound to its key, so someone who can write to
# Redis can still reset a counter or copy one valid entry over another.
class SignedCacheCoder
  MAGIC = "ZC1\0".b.freeze
  DIGEST = "SHA256"
  MAC_BYTES = 32
  HEADER_BYTES = MAGIC.bytesize + MAC_BYTES
  PLAIN = "p".b.freeze
  DEFLATED = "z".b.freeze
  KEY_PURPOSE = "zimmer-rails-cache-entry-v1"

  # @param key [#call] returns the signing key. Called on first use rather than at boot:
  #   the store is built while the environment is still being configured, and asking
  #   Rails.application.key_generator for a key that early changes its digest.
  def initialize(key: -> { Rails.application.key_generator.generate_key(KEY_PURPOSE, MAC_BYTES) })
    @key_source = key
  end

  # @raise [ActiveSupport::MessagePack::UnserializableObjectError] for a value of a class
  #   outside the list. Cache a Hash of its fields instead.
  def dump(entry)
    seal(PLAIN, pack(entry))
  end

  def dump_compressed(entry, threshold)
    packed = pack(entry)
    if packed.bytesize >= threshold
      deflated = Zlib.deflate(packed)
      return seal(DEFLATED, deflated) if deflated.bytesize < packed.bytesize
    end
    seal(PLAIN, packed)
  end

  # @raise [ActiveSupport::Cache::DeserializationError] which the store reads as a miss
  def load(dumped)
    body = verified_body(dumped)
    raise ActiveSupport::Cache::DeserializationError, "not an entry this deployment signed" if body.nil?

    value, expires_at, version = unpack(body)
    ActiveSupport::Cache::Entry.new(value, expires_at: expires_at, version: version)
  end

  private

  def pack(entry)
    ActiveSupport::MessagePack.dump([ entry.value, entry.expires_at, entry.version ])
  end

  # Signed, so written by this deployment; unreadable means by a release whose types or
  # library differ. A miss, like any other entry this code did not write.
  def unpack(body)
    packed = body.byteslice(1..)
    packed = Zlib.inflate(packed) if body.start_with?(DEFLATED)
    ActiveSupport::MessagePack.load(packed)
  rescue StandardError => e
    raise ActiveSupport::Cache::DeserializationError, "#{e.class}: #{e.message}"
  end

  def seal(kind, payload)
    body = kind + payload.b
    MAGIC + mac(body) + body
  end

  def verified_body(dumped)
    return nil unless dumped.is_a?(String) && dumped.bytesize > HEADER_BYTES

    bytes = dumped.b
    return nil unless bytes.start_with?(MAGIC)

    body = bytes.byteslice(HEADER_BYTES..)
    body if OpenSSL.fixed_length_secure_compare(bytes.byteslice(MAGIC.bytesize, MAC_BYTES), mac(body))
  end

  def mac(body)
    OpenSSL::HMAC.digest(DIGEST, key, body)
  end

  def key
    @key ||= @key_source.call
  end
end
