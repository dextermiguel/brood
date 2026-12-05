# Live provider catalog hits are opt-in: mix test --include live
Code.require_file("support/telemetry_probe.exs", __DIR__)
Code.require_file("support/mesh_test_peer.exs", __DIR__)

ExUnit.start(exclude: [:live])
