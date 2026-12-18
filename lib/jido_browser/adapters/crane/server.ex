defmodule Jido.Browser.Adapters.Crane.Server do
  @moduledoc false
  # Starts and stops the `crane` binary as a CDP server.
  #
  # Crane is launched through erlexec (which `light_cdp` depends on), so the OS
  # process is supervised and killed reliably. Crane streams navigation, console
  # and error logs continuously, so its output goes to /dev/null rather than to
  # the caller's mailbox.

  # erlexec is an optional dependency (via light_cdp), so it's called through
  # exec/2, as the adapters call their other optional modules.
  @exec :exec

  @version_regex ~r/^crane (\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\b/
  @default_startup_timeout 10_000
  @poll_interval 50

  @type t :: %{
          pid: pid(),
          os_pid: non_neg_integer(),
          endpoint: String.t(),
          port: :inet.port_number(),
          host: String.t()
        }

  @doc """
  Starts Crane with its CDP server on `opts[:host]`:`opts[:port]` and its MCP
  server disabled, then waits until `/json/version` answers.
  """
  @spec start(keyword()) :: {:ok, t()} | {:error, term()}
  def start(opts) do
    binary = Keyword.fetch!(opts, :binary)
    host = Keyword.get(opts, :host, "127.0.0.1")
    port = Keyword.fetch!(opts, :port)
    startup_timeout = Keyword.get(opts, :startup_timeout, @default_startup_timeout)

    args =
      ["--remote-debugging-port=#{port}", "--mcp-port=off"] ++ Keyword.get(opts, :args, [])

    with :ok <- ensure_exec_started(),
         {:ok, pid, os_pid} <- run(binary, args) do
      endpoint = "http://#{host}:#{port}"
      server = %{pid: pid, os_pid: os_pid, endpoint: endpoint, port: port, host: host}

      case wait_until_ready(endpoint, startup_timeout) do
        :ok ->
          {:ok, server}

        {:error, reason} ->
          stop(server)
          {:error, reason}
      end
    end
  end

  @doc "Stops a Crane process started by `start/1`. Safe to call more than once."
  @spec stop(t() | term()) :: :ok
  def stop(%{os_pid: os_pid}) do
    exec(:kill, [os_pid, :sigterm])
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

  defp run(binary, args) do
    case exec(:run, [[binary | args], [:monitor, {:stdout, :null}, {:stderr, :null}]]) do
      {:ok, pid, os_pid} -> {:ok, pid, os_pid}
      {:error, reason} -> {:error, {:launch_failed, reason}}
    end
  end

  defp ensure_exec_started do
    case exec(:start, []) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, {:erlexec_unavailable, reason}}
    end
  end

  defp exec(function, args), do: apply(@exec, function, args)

  defp wait_until_ready(endpoint, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(endpoint, deadline)
  end

  defp poll(endpoint, deadline) do
    case Req.get(endpoint <> "/json/version", retry: false, receive_timeout: 1_000) do
      {:ok, %{status: 200, body: %{"Browser" => "Crane/" <> _}}} ->
        :ok

      {:ok, %{status: 200, body: body}} ->
        {:error, {:not_crane_endpoint, body}}

      _not_ready ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:startup_timeout, endpoint}}
        else
          Process.sleep(@poll_interval)
          poll(endpoint, deadline)
        end
    end
  end
end
