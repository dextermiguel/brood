defmodule Brood.ChannelsTestBootTest do
  use ExUnit.Case

  # Regression: mix test often inherits the developer's BROOD_STATE_DIR, whose
  # live channel config would otherwise boot a real Telegram poller during every
  # test run - spamming the user's actual chat with crash-recovery notices and
  # 409-conflict delivery errors. The app-booted Channels manager must therefore
  # start with no adapters in the test build, regardless of state-dir contents.
  test "app-booted channels manager starts no adapters in test builds" do
    assert Brood.Server.Channels.list() == []
    assert DynamicSupervisor.which_children(Brood.Server.Channels.DynamicSupervisor) == []
    assert Process.whereis(Brood.Server.Telegram.Bot) == nil
  end
end
