# frozen_string_literal: true

require "administrate/field/base"

# An Administrate field for a stored secret: the panel says whether it is set and
# never renders the value — not on the index, not on the show page, and not
# pre-filled into the edit form (Administrate's own Password field puts the
# value into the input's `value` attribute, i.e. into the page source).
#
# The form takes a NEW value. A blank submission keeps the stored one; the
# controller drops blank masked params before they reach the model (see
# Supervisor::McpOauthCredentialsController#resource_params).
class MaskedSecretField < Administrate::Field::Base
  def self.searchable? = false

  def self.sortable? = false

  UNREADABLE = Object.new.freeze

  def to_s
    return "set, but cannot be decrypted (the encryption key changed)" if data.equal?(UNREADABLE)

    data.present? ? "set (hidden)" : "not set"
  end

  private

  # An encrypted value written under another key raises when read. The panel says so
  # rather than failing the whole page.
  def read_value(data)
    super
  rescue ActiveRecord::Encryption::Errors::Decryption
    UNREADABLE
  end
end
