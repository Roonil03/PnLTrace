defmodule Pnltrace.MixProject do
  use Mix.Project

  def project do
    [
      app: :pnltrace,
      version: "0.1.0",
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      escript: [main_module: Pnltrace.CLI],
      deps: []
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
