defmodule Mix.Tasks.Compile.PnltraceSupervisor do
  use Mix.Task.Compiler

  @impl true
  def run(_args) do
    if match?({:unix, _}, :os.type()) do
      build = Path.join(Mix.Project.build_path(), "pnltrace_native")

      for args <- [
            ["-S", "native", "-B", build, "-DCMAKE_BUILD_TYPE=Release"],
            ["--build", build, "--config", "Release"]
          ] do
        case System.cmd("cmake", args, stderr_to_stdout: true) do
          {_, 0} -> :ok
          {output, _} -> Mix.raise("could not build the Unix kernel supervisor:\n" <> output)
        end
      end
    end

    {:noop, []}
  end
end

defmodule Pnltrace.MixProject do
  use Mix.Project

  def project do
    [
      app: :pnltrace,
      version: "0.1.0",
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      compilers: [:pnltrace_supervisor] ++ Mix.compilers(),
      escript: [main_module: Pnltrace.CLI],
      deps: []
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
