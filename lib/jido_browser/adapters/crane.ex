defmodule Jido.Browser.Adapters.Crane do
  @moduledoc """
  Limited [Crane](https://crane.casa) adapter backed by `light_cdp`.

  Crane is a headless web platform engine written in Zig on V8. It implements
  the WHATWG and W3C specifications and serves the Chrome DevTools Protocol, so
  this adapter drives it with the same `light_cdp` client as the Lightpanda
  adapter.

  ## Crane 0.1 limits

  Crane 0.1 has no layout or paint:

    * `click/3` runs in JavaScript. It dispatches `pointerdown`, `mousedown`,
      `pointerup` and `mouseup`, then calls `element.click()`. Handlers run, but
      the events have `isTrusted: false`, and nothing is hit-tested.
    * `screenshot/2` returns an error.

  Without layout, `offsetParent` is `null` and `getClientRects()` is empty for
  every element, so layout-based visibility checks never pass. The adapter
  handles `wait_for_selector` and `is_visible` itself, judging visibility from
  computed styles (`display` on the element and its ancestors, and
  `visibility`). See `supported_commands/0`.

  Navigation, content extraction, JavaScript evaluation and typing are native.
  `evaluate/3` awaits promises. Other actions (title, URL, text, back, forward,
  reload, scroll, snapshots) use `Jido.Browser`'s JavaScript fallbacks. Tabs,
  state persistence and warm pools aren't supported.

  ## Optional dependencies

  Add `light_cdp` to the host application:

      {:light_cdp, "~> 0.2.1"}

  ## Installing Crane

  Install the binary from Crane's GitHub releases, for example with mise:

      mise use github:crane-casa/crane@0.1.0

  Don't use mise's or asdf's registry entry named `crane`: that is Google's
  container-registry tool. The adapter checks `crane --version` and refuses any
  other binary.

  ## Configuration

      config :jido_browser,
        adapter: Jido.Browser.Adapters.Crane,
        crane: [
          binary_path: "/path/to/crane",
          startup_timeout: 10_000
        ]

  Without `:binary_path`, the adapter looks for `crane` on `PATH`. Extra CLI
  flags (for example `["--blockedUrlPattern", "*://ads.example/*"]`) go in `:args`.
  """

  @compile {:no_warn_undefined, LightCDP.Connection}
  @compile {:no_warn_undefined, LightCDP.Page}

  @behaviour Jido.Browser.Adapter

  alias Jido.Browser.Adapters.Crane.Server
  alias Jido.Browser.Error
  alias Jido.Browser.Session

  @default_timeout 30_000
  @supported_extract_formats [:markdown, :html, :text]

  @click_script """
  (function (selector) {
    const el = document.querySelector(selector);
    if (!el) return { found: false };
    if (typeof el.focus === "function") el.focus();
    const init = { bubbles: true, cancelable: true, composed: true, view: window, button: 0 };
    const pointer = typeof PointerEvent === "function" ? PointerEvent : MouseEvent;
    el.dispatchEvent(new pointer("pointerdown", init));
    el.dispatchEvent(new MouseEvent("mousedown", init));
    el.dispatchEvent(new pointer("pointerup", init));
    el.dispatchEvent(new MouseEvent("mouseup", init));
    el.click();
    return { found: true };
  })(SELECTOR)
  """

  # Visibility from computed style, since Crane 0.1 computes styles but not layout.
  @visible_js """
  function craneVisible(el) {
    for (let node = el; node && node.nodeType === 1; node = node.parentElement) {
      if (getComputedStyle(node).display === "none") return false;
    }
    const visibility = getComputedStyle(el).visibility;
    return visibility !== "hidden" && visibility !== "collapse";
  }
  """

  @native_commands [:wait_for_selector, :is_visible]

  @impl true
  @spec start_session(keyword()) :: {:ok, Session.t()} | {:error, Error.t()}
  def start_session(opts \\ []) do
    with {:ok, connection} <- start_connection(opts) do
      Session.new(%{
        adapter: __MODULE__,
        connection: connection,
        capabilities: capabilities(),
        opts: Map.new(opts)
      })
    end
  end

  @doc false
  def start_connection(opts \\ []) do
    connection_module = module_opt(opts, :connection_module, LightCDP.Connection)
    page_module = module_opt(opts, :page_module, LightCDP.Page)
    server_module = module_opt(opts, :server_module, Server)

    with :ok <- ensure_optional_module(connection_module),
         :ok <- ensure_optional_module(page_module),
         {:ok, binary, version} <- find_crane_binary(opts, server_module),
         {:ok, server} <- start_server(server_module, opts, binary),
         {:ok, conn, page} <- open_page(connection_module, page_module, server, server_module) do
      {:ok,
       %{
         binary: binary,
         version: version,
         server: server,
         server_module: server_module,
         endpoint: server.endpoint,
         conn: conn,
         connection_module: connection_module,
         page: page,
         page_module: page_module,
         current_url: nil
       }}
    end
  end

  @impl true
  @spec end_session(Session.t()) :: :ok
  def end_session(%Session{connection: %{server: server, server_module: server_module} = connection}) do
    _ = call(connection.connection_module, :close, [connection.conn])
    _ = call(server_module, :stop, [server])
    :ok
  end

  def end_session(%Session{}), do: :ok

  @impl true
  @spec navigate(Session.t(), String.t(), keyword()) :: {:ok, Session.t(), map()} | {:error, Error.t()}
  def navigate(%Session{} = session, url, opts) do
    case page_call(session, :navigate, [page(session), url, timeout_opts(opts)]) do
      :ok -> {:ok, put_current_url(session, url), %{url: url}}
      {:error, reason} -> {:error, Error.navigation_error(url, reason)}
    end
  end

  @impl true
  @spec click(Session.t(), String.t(), keyword()) :: {:ok, Session.t(), map()} | {:error, Error.t()}
  def click(%Session{} = session, selector, opts) do
    script = String.replace(@click_script, "SELECTOR", Jason.encode!(selector))

    case runtime_evaluate(session, script, opts[:timeout] || @default_timeout) do
      {:ok, %{"found" => true}} ->
        {:ok, session, %{selector: selector}}

      {:ok, _not_found} ->
        {:error, Error.element_error("click", selector, :not_found)}

      {:error, reason} ->
        {:error, Error.element_error("click", selector, reason)}
    end
  end

  @impl true
  @spec type(Session.t(), String.t(), String.t(), keyword()) :: {:ok, Session.t(), map()} | {:error, Error.t()}
  def type(%Session{} = session, selector, text, opts) do
    case page_call(session, :fill, [page(session), selector, text, timeout_opts(opts)]) do
      :ok -> {:ok, session, %{selector: selector}}
      {:error, reason} -> {:error, Error.element_error("type", selector, reason)}
    end
  end

  @impl true
  @spec screenshot(Session.t(), keyword()) :: {:error, Error.AdapterError.t()}
  def screenshot(%Session{connection: connection}, _opts) do
    {:error,
     Error.adapter_error("Crane adapter does not support screenshots: Crane 0.1 has no layout or paint", %{
       adapter: __MODULE__,
       crane_version: connection[:version]
     })}
  end

  @impl true
  @spec extract_content(Session.t(), keyword()) :: {:ok, Session.t(), map()} | {:error, Error.t()}
  def extract_content(%Session{} = session, opts) do
    format = opts[:format] || :markdown
    selector = opts[:selector] || "body"

    with :ok <- validate_extract_format(format),
         {:ok, html} <- page_call(session, :content, [page(session)]),
         {:ok, selected_html} <- select_html(html, selector),
         {:ok, content} <- format_html(selected_html, format) do
      {:ok, session, %{content: content, format: format}}
    else
      {:error, %Error.AdapterError{} = error} -> {:error, error}
      {:error, reason} -> {:error, Error.adapter_error("Extract content failed", %{reason: reason})}
    end
  end

  @impl true
  @spec evaluate(Session.t(), String.t(), keyword()) :: {:ok, Session.t(), map()} | {:error, Error.t()}
  def evaluate(%Session{} = session, script, opts) do
    case runtime_evaluate(session, script, opts[:timeout] || @default_timeout) do
      {:ok, result} -> {:ok, session, %{result: result}}
      {:error, reason} -> {:error, Error.adapter_error("Evaluate failed", %{reason: reason})}
    end
  end

  @doc """
  Actions this adapter handles natively through `command/3`: `:wait_for_selector`
  and `:is_visible`, which need a layout-free visibility check. Every other
  action uses `Jido.Browser`'s JavaScript fallbacks.
  """
  @impl true
  @spec supported_commands() :: [atom()]
  def supported_commands, do: @native_commands

  @impl true
  @spec command(Session.t(), atom(), keyword()) :: {:ok, Session.t(), map()} | {:error, Error.t()}
  def command(%Session{} = session, :wait_for_selector, opts) do
    selector = Keyword.fetch!(opts, :selector)
    state = to_string(opts[:state] || :visible)
    timeout = opts[:timeout] || @default_timeout

    script = """
    (function (sel, state, timeout) {
      #{@visible_js}
      const start = Date.now();
      return new Promise((resolve) => {
        (function check() {
          const el = document.querySelector(sel);
          let found = false;
          if (state === "attached") found = !!el;
          else if (state === "detached") found = !el;
          else if (state === "visible") found = !!el && craneVisible(el);
          else if (state === "hidden") found = !el || !craneVisible(el);
          const elapsed = Date.now() - start;
          if (found) resolve({ found: true, elapsed: elapsed });
          else if (elapsed > timeout) resolve({ found: false, elapsed: elapsed });
          else setTimeout(check, 100);
        })();
      });
    })(#{Jason.encode!(selector)}, #{Jason.encode!(state)}, #{timeout})
    """

    # The page-side wait times out first; give CDP room to deliver the answer.
    case runtime_evaluate(session, script, timeout + 5_000) do
      {:ok, %{"found" => true} = result} -> {:ok, session, %{result: result}}
      {:ok, %{"found" => false}} -> {:error, Error.timeout_error("wait_for_selector #{selector}", timeout)}
      {:ok, other} -> {:error, Error.adapter_error("wait_for_selector returned an unexpected value", %{result: other})}
      {:error, reason} -> {:error, Error.adapter_error("wait_for_selector failed", %{reason: reason})}
    end
  end

  def command(%Session{} = session, :is_visible, opts) do
    selector = Keyword.fetch!(opts, :selector)

    script = """
    (function (sel) {
      #{@visible_js}
      const el = document.querySelector(sel);
      return el ? { exists: true, visible: craneVisible(el) } : { exists: false, visible: false };
    })(#{Jason.encode!(selector)})
    """

    evaluate(session, script, opts)
  end

  def command(%Session{}, action, _opts) do
    {:error,
     Error.invalid_error("Crane adapter has no native #{inspect(action)} command", %{
       adapter: __MODULE__,
       action: action,
       native_commands: @native_commands
     })}
  end

  defp capabilities do
    %{
      limited: true,
      javascript: true,
      screenshots: false,
      trusted_input: false,
      layout: false,
      native_snapshot: false,
      tabs: false,
      state: false,
      pools: false
    }
  end

  defp start_server(server_module, opts, binary) do
    server_opts = [
      binary: binary,
      host: Keyword.get(opts, :host, config(:host, "127.0.0.1")),
      port: Keyword.get(opts, :port) || config(:port, nil) || free_port(),
      startup_timeout: Keyword.get(opts, :startup_timeout, config(:startup_timeout, 10_000)),
      args: Keyword.get(opts, :args, config(:args, []))
    ]

    case call(server_module, :start, [server_opts]) do
      {:ok, server} -> {:ok, server}
      {:error, reason} -> {:error, Error.adapter_error("Failed to start Crane", %{reason: reason})}
    end
  end

  defp open_page(connection_module, page_module, server, server_module) do
    with {:ok, conn} <- call(connection_module, :open, [server.endpoint]),
         {:ok, page} <- new_page(page_module, conn, connection_module) do
      {:ok, conn, page}
    else
      {:error, reason} ->
        _ = call(server_module, :stop, [server])
        {:error, Error.adapter_error("Failed to connect to Crane over CDP", %{reason: reason})}
    end
  end

  defp new_page(page_module, conn, connection_module) do
    case call(page_module, :new, [conn]) do
      {:ok, page} ->
        {:ok, page}

      {:error, reason} ->
        _ = call(connection_module, :close, [conn])
        {:error, reason}
    end
  end

  defp find_crane_binary(opts, server_module) do
    with {:ok, path} <- locate_binary(opts),
         {:ok, version} <- check_version(server_module, path) do
      {:ok, path, version}
    end
  end

  defp locate_binary(opts) do
    case opts[:binary] || opts[:binary_path] || config(:binary_path, nil) do
      path when is_binary(path) and path != "" ->
        if File.exists?(path),
          do: {:ok, path},
          else: {:error, Error.adapter_error("Crane binary not found at #{path}", %{path: path})}

      _ ->
        case System.find_executable("crane") do
          nil ->
            {:error,
             Error.adapter_error(
               "Crane binary not found. Install it from https://github.com/crane-casa/crane/releases " <>
                 "(e.g. `mise use github:crane-casa/crane@0.1.0`) or set config :jido_browser, crane: [binary_path: ...]",
               %{}
             )}

          path ->
            {:ok, path}
        end
    end
  end

  defp check_version(server_module, path) do
    case call(server_module, :version, [path]) do
      {:ok, version} ->
        {:ok, version}

      {:error, {:not_crane, output}} ->
        {:error,
         Error.adapter_error(
           "#{path} is not the Crane browser (`crane --version` printed #{inspect(output)}). " <>
             "The mise/asdf registry `crane` is Google's container tool; install github:crane-casa/crane",
           %{path: path}
         )}

      {:error, reason} ->
        {:error, Error.adapter_error("Could not read the Crane version", %{path: path, reason: reason})}
    end
  end

  defp validate_extract_format(format) when format in @supported_extract_formats, do: :ok

  defp validate_extract_format(format) do
    {:error,
     Error.adapter_error("Unsupported Crane extract format", %{
       requested_format: format,
       supported_formats: @supported_extract_formats
     })}
  end

  defp select_html(html, selector) when selector in [nil, ""], do: {:ok, html}

  defp select_html(html, selector) do
    case Floki.parse_document(html) do
      {:ok, document} ->
        case Floki.find(document, selector) do
          [] -> {:error, Error.adapter_error("Selector did not match Crane page content", %{selector: selector})}
          nodes -> {:ok, Floki.raw_html(nodes)}
        end

      {:error, reason} ->
        {:error, Error.adapter_error("Failed to parse Crane HTML", %{reason: reason})}
    end
  end

  defp format_html(html, :html), do: {:ok, html}

  defp format_html(html, :text) do
    case Floki.parse_fragment(html) do
      {:ok, fragment} -> {:ok, fragment |> Floki.text(sep: "\n") |> String.trim()}
      {:error, reason} -> {:error, Error.adapter_error("Failed to parse Crane HTML fragment", %{reason: reason})}
    end
  end

  defp format_html(html, :markdown) do
    {:ok, html |> Html2Markdown.convert() |> String.trim()}
  rescue
    error -> {:error, Error.adapter_error("Failed to convert Crane HTML to markdown", %{reason: error})}
  end

  # Runtime.evaluate with awaitPromise, which LightCDP.Page.evaluate/3 doesn't set:
  # without it a script returning a promise answers `{}` straight away.
  defp runtime_evaluate(%Session{connection: connection}, expression, timeout) do
    params = %{expression: expression, returnByValue: true, awaitPromise: true}
    args = [connection.conn, "Runtime.evaluate", params, timeout, connection.page.session_id]

    case call(connection.connection_module, :send_command, args) do
      {:ok, %{"exceptionDetails" => details}} -> {:error, {:javascript_error, exception_text(details)}}
      {:ok, %{"result" => result}} -> {:ok, Map.get(result, "value")}
      {:ok, other} -> {:error, {:unexpected_cdp_result, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp exception_text(%{"exception" => %{"description" => description}}), do: description
  defp exception_text(%{"text" => text}), do: text
  defp exception_text(details), do: inspect(details)

  defp page_call(%Session{connection: %{page_module: page_module}}, function, args) do
    call(page_module, function, args)
  end

  defp call(module, function, args) do
    apply(module, function, args)
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp ensure_optional_module(module) do
    if Code.ensure_loaded?(module) do
      :ok
    else
      {:error,
       Error.adapter_error("Crane adapter requires the light_cdp optional dependency", %{
         module: module,
         adapter: __MODULE__
       })}
    end
  end

  defp put_current_url(%Session{connection: connection} = session, url) do
    %{session | connection: Map.put(connection, :current_url, url)}
  end

  defp timeout_opts(opts), do: [timeout: opts[:timeout] || @default_timeout]
  defp page(%Session{connection: %{page: page}}), do: page

  defp module_opt(opts, key, default), do: Keyword.get(opts, key, config(key, default))

  defp config(key, default) do
    :jido_browser
    |> Application.get_env(:crane, [])
    |> Keyword.get(key, default)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end
