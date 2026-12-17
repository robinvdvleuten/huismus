defmodule Huismus.MixProject do
  use Mix.Project

  def project do
    [
      app: :huismus,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Huismus.Application, []}
    ]
  end

  defp deps do
    [
      {:mqttx, "~> 0.13.0"},
      {:thousand_island, "~> 1.4"}
    ]
  end
end
