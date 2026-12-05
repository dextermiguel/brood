import Config

import_config "#{config_env()}.exs"

config :brood_server, environment: config_env()

# Brood.sh children get a write-deny mount on credential homes when bwrap
# can bind /. :off disables it; :required fails closed if bwrap is missing.
config :brood_server, command_sandbox: :if_available
