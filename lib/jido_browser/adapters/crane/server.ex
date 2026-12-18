defmodule Jido.Browser.Adapters.Crane.Server do
  @moduledoc false

  @version_regex ~r/^crane (\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\b/
  @endpoint_regex ~r{^DevTools listening on ws://127\.0\.0\.1:([0-9]+)/devtools/browser/}m
  @default_startup_timeout 10_000
  @host "127.0.0.1"

  @type t :: %{
          pid: pid(),
          os_pid: non_neg_integer(),
          endpoint: String.t(),
          port: :inet.port_number(),
          host: String.t(),
          exec: module()
        }

  @doc """
  Starts Crane with MCP disabled. Port zero lets Crane bind a free port.
  Only the child process can announce its own CDP listener.
  """
  @spec start(keyword(), module()) :: {:ok, t()} | {:error, term()}
  def start(opts, exec \\ :exec) do
    binary = Keyword.fetch!(opts, :binary)
    port = Keyword.get(opts, :port, 0)
    timeout = Keyword.get(opts, :startup_timeout, @default_startup_timeout)
    args = Keyword.get(opts, :args, [])

    with :ok <- validate_options(port, timeout, args),
         :ok <- ensure_exec_started(exec) do
      cmd = [binary, "--remote-debugging-port=#{port}", "--mcp-port=off" | args]

      # The short-lived task receives stderr and the erlexec monitor message.
      # Later page logs and exit notifications never enter the caller's mailbox.
      Task.async(fn -> launch(exec, cmd, port, timeout) end)
      |> Task.await(:infinity)
    end
  end

  @doc "Stops the managed process by its Erlang PID, even if the OS has reused its process number."
  @spec stop(t() | term()) :: :ok
  def stop(%{exec: exec, pid: pid}) when is_pid(pid) do
    exec.stop(pid)
    :ok
  catch
    _kind, _reason -> :ok
  end

  def stop(_server), do: :ok

  @doc """
  Returns Crane's version from `crane --version`, or an error if the binary
  isn't Crane (the mise and asdf registries' `crane` is Google's container tool).
  """
  @spec version(String.t()) :: {:ok, String.t()} | {:error, term()}
  def version(binary) do
    case System.cmd(binary, ["--version"], stderr_to_stdout: true) do
      {output, 0} ->
        case Regex.run(@version_regex, String.trim(output)) do
          [_, version] -> {:ok, version}
          nil -> {:error, {:not_crane, String.slice(output, 0, 200)}}
        end

      {output, status} ->
        {:error, {:version_failed, status, String.slice(output, 0, 200)}}
    end
  rescue
    error -> {:error, {:version_failed, Exception.message(error)}}
  end

  defp validate_options(port, timeout, args)
       when port in 0..65_535 and is_integer(timeout) and timeout in 0..4_294_967_295 and is_list(args) do
    if Enum.all?(args, &(is_binary(&1) and not String.starts_with?(&1, ["--mcp", "--remote-debugging-"]))) do
      :ok
    else
      {:error, :invalid_crane_args}
    end
  end

  defp validate_options(_, _, _), do: {:error, :invalid_crane_options}

  defp ensure_exec_started(exec) do
    case exec.start() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, {:erlexec_unavailable, reason}}
    end
  end

  defp launch(exec, cmd, port, timeout) do
    case exec.run(cmd, [:monitor, :stderr, {:stdout, :null}]) do
      {:ok, pid, os_pid} ->
        child = %{pid: pid, os_pid: os_pid, exec: exec}
        deadline = System.monotonic_time(:millisecond) + timeout

        case await_listener(child, port, deadline, "") do
          {:ok, bound} ->
            {:ok, Map.merge(child, %{port: bound, host: @host, endpoint: "http://#{@host}:#{bound}"})}

          {:error, _} = error ->
            stop(child)
            error
        end

      {:error, reason} ->
        {:error, {:launch_failed, reason}}
    end
  catch
    kind, reason -> {:error, {:launch_failed, {kind, reason}}}
  end

  defp await_listener(%{os_pid: os_pid, pid: pid} = child, port, deadline, buffer) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:stderr, ^os_pid, data} ->
        banner = buffer <> data

        case Regex.run(@endpoint_regex, banner) do
          [_, value] -> check_port(String.to_integer(value), port)
          nil when byte_size(banner) < 16_384 -> await_listener(child, port, deadline, banner)
          nil -> {:error, :invalid_startup_banner}
        end

      {:DOWN, ^os_pid, :process, ^pid, reason} ->
        {:error, {:launch_failed, reason}}
    after
      remaining -> {:error, :startup_timeout}
    end
  end

  defp check_port(bound, port) when bound in 1..65_535 and port in [0, bound], do: {:ok, bound}
  defp check_port(_, _), do: {:error, :unexpected_crane_port}
end
