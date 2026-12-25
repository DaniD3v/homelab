resource "pocketid_group" "opencloud_admin" {
  name          = "opencloud-admin"
  friendly_name = "OpenCloud admins"
}

resource "pocketid_group" "opencloud_users" {
  name          = "opencloud-users"
  friendly_name = "OpenCloud users"
}

resource "pocketid_client" "opencloud" {
  name      = "OpenCloud"
  client_id = "opencloud"
  is_public = true

  callback_urls = [
    "https://files.danidev.vip/oidc-callback.html",
    "https://files.danidev.vip/oidc-silent-redirect.html",
    "oc://android.opencloud.eu",
    "oc://ios.opencloud.eu",
  ]
  logout_callback_urls = ["https://files.danidev.vip/"]
}
