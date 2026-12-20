defmodule Brood.Server.MixProject do
  use Mix.Project

  def project do
    [
      app: :brood_server,
      version: "0.6.25",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases(),
      test_ignore_filters: [~r"^test/support/"]
    ]
  end

  def releases do
    [
      brood_server: [
        steps: [:assemble, &Burrito.wrap/1],
        # Brood.help/0,1 reads the docs chunk at runtime.
        strip_beams: [keep: ["Docs"]],
        burrito: [
          targets: [
            linux_amd64: target(:linux, :x86_64),
            linux_arm64: target(:linux, :aarch64),
            macos_amd64: target(:darwin, :x86_64),
            macos_arm64: target(:darwin, :aarch64),
            windows_amd64: target(:windows, :x86_64)
          ]
        ]
      ]
    ]
  end

  # A native ERTS directory avoids depending on Burrito's hosted precompiled
  # archive. Set BURRITO_CUSTOM_ERTS when the build target matches the host.
  # Linux amd64 releases must take that ERTS from Debian bookworm (glibc 2.36).
  defp target(os, cpu) do
    [os: os, cpu: cpu] ++
      case System.get_env("BURRITO_CUSTOM_ERTS") do
        nil ->
          []

        path ->
          # Custom ERTS means target matches host, so release-built NIFs
          # already match. Burrito's NIF recompile derives includes from its
          # remote-ERTS layout, which a raw host ERTS dir lacks (erl_nif.h).
          [custom_erts: path, skip_nifs: true]
      end
  end

  def application do
    [extra_applications: [:logger], mod: {Brood.Server.Application, []}]
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:bandit, "~> 1.12"},
      {:plug, "~> 1.16"},
      {:websock_adapter, "~> 0.6.0"},
      {:websockex, "~> 0.5.1"},
      # Already resolved transitively (req -> finch, plug); declared so the
      # metrics seam does not depend on someone else's transitive dependency.
      {:telemetry, "~> 1.0"},
      {:req, "~> 0.5"},
      {:earmark_parser, "~> 1.4"},
      # Managed SSH from the agent REPL (wraps OTP :ssh).
      {:librarian, "~> 0.2"},
      {:exqlite, "~> 0.40.0"},
      {:burrito, "~> 1.5", runtime: false}
    ]
  end
end
