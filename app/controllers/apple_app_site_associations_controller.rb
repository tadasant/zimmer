# frozen_string_literal: true

# GET /.well-known/apple-app-site-association — which iOS app may open this
# deployment's pages as universal links, and which pages (IosAppLinks).
#
# Apple's CDN fetches it, unauthenticated, when the app is installed and every
# so often after. It must answer 200 with JSON and no redirect, so it sits
# outside the web UI's sign-in gate, as the OAuth discovery documents do. An
# edge that gates the whole host has to let this one path through. Nothing in
# it is a secret: a Team ID and a bundle id are printed in every signed build.
class AppleAppSiteAssociationsController < ActionController::API
  def show
    return head :not_found unless IosAppLinks.configured?

    response.set_header("Cache-Control", "public, max-age=3600")
    render json: IosAppLinks.association
  end
end
