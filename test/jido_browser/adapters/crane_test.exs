defmodule Jido.Browser.Adapters.CraneTest do
  use ExUnit.Case, async: false

  alias Jido.Browser
  alias Jido.Browser.Actions.IsVisible
  alias Jido.Browser.Actions.WaitForSelector
  alias Jido.Browser.Adapters.Crane
  alias Jido.Browser.Adapters.Crane.Server
  alias Jido.Browser.Error
  alias Jido.Browser.Session

  @owner_key {__MODULE__, :owner}

  defmodule FakeServer do
    def start(opts) do
      send(owner(), {:server_start, opts})

      case :persistent_term.get({Jido.Browser.Adapters.CraneTest, :server_start}, :ok) do
        :ok -> {:ok, %{endpoint: "http://127.0.0.1:#{opts[:port] || 9999}", os_pid: 4242, port: opts[:port]}}
        error -> error
      end
    end

    def stop(server) do
      send(owner(), {:server_stop, server})
      :ok
    end

    def version(path) do
      send(owner(), {:server_version, path})
      :persistent_term.get({Jido.Browser.Adapters.CraneTest, :version}, {:ok, "0.1.0"})
    end

    defp owner, do: :persistent_term.get({Jido.Browser.Adapters.CraneTest, :owner})
  end

  defmodule FakeConnection do
    def open(endpoint) do
      send(owner(), {:conn_open, endpoint})

      case :persistent_term.get({Jido.Browser.Adapters.CraneTest, :conn_open}, :ok) do
        :ok -> {:ok, :fake_conn}
        error -> error
      end
    end

    def close(conn) do
      send(owner(), {:conn_close, conn})
      :ok
    end

    # {substrings that must all appear in the expression, CDP answer}, first match wins.
    @responses [
      {["throw"], {:ok, %{"exceptionDetails" => %{"exception" => %{"description" => "Error: boom"}}}}},
      {[~s|"#missing"|, "el.click()"], {:value, %{"found" => false}}},
      {["el.click()"], {:value, %{"found" => true}}},
      {["craneVisible", ~s|"#never"|], {:value, %{"found" => false, "elapsed" => 101}}},
      {["craneVisible", "Promise"], {:value, %{"found" => true, "elapsed" => 5}}},
      {["craneVisible"], {:value, %{"exists" => true, "visible" => true}}},
      {["document.title"], {:value, "Crane Fixture"}},
      {["undefined"], {:ok, %{"result" => %{"type" => "undefined"}}}}
    ]

    def send_command(conn, "Runtime.evaluate", params, timeout, session_id) do
      send(owner(), {:runtime_evaluate, conn, params, timeout, session_id})

      @responses
      |> Enum.find_value({:value, %{"answer" => 42}}, fn {needles, answer} ->
        if Enum.all?(needles, &String.contains?(params.expression, &1)), do: answer
      end)
      |> case do
        {:value, v} -> {:ok, %{"result" => %{"type" => "object", "value" => v}}}
        answer -> answer
      end
    end

    defp owner, do: :persistent_term.get({Jido.Browser.Adapters.CraneTest, :owner})
  end

  defmodule FakePage do
    def new(conn) do
      send(owner(), {:page_new, conn})
      {:ok, %{fake: :page, session_id: "sid-1"}}
    end

    def navigate(page, url, opts) do
      send(owner(), {:page_navigate, page, url, opts})

      if String.contains?(url, "fail"),
        do: {:error, :net_error},
        else: :ok
    end

    def fill(page, selector, text, opts) do
      send(owner(), {:page_fill, page, selector, text, opts})
      :ok
    end

    def content(page) do
      send(owner(), {:page_content, page})

      {:ok,
       """
       <html>
         <head><title>Crane Fixture</title></head>
         <body><main><h1>Hello</h1><p>World</p></main></body>
       </html>
       """}
    end

    defp owner, do: :persistent_term.get({Jido.Browser.Adapters.CraneTest, :owner})
  end

  setup do
    old_config = Application.get_env(:jido_browser, :crane, [])
    :persistent_term.put(@owner_key, self())

    Application.put_env(:jido_browser, :crane,
      binary_path: fake_binary(),
      server_module: FakeServer,
      connection_module: FakeConnection,
      page_module: FakePage
    )

    on_exit(fn ->
      Application.put_env(:jido_browser, :crane, old_config)

      for key <- [:owner, :version, :server_start, :conn_open] do
        :persistent_term.erase({__MODULE__, key})
      end
    end)

    :ok
  end

  describe "start_session/1" do
    test "starts Crane on the requested port, connects over CDP and opens a page" do
      assert {:ok, %Session{} = session} = Crane.start_session(port: 9555, startup_timeout: 2_000, args: ["--slim"])

      assert session.adapter == Crane
      assert session.connection.binary == fake_binary()
      assert session.connection.version == "0.1.0"
      assert session.connection.endpoint == "http://127.0.0.1:9555"
      assert session.connection.current_url == nil
      assert session.capabilities.limited
      assert session.capabilities.javascript
      refute session.capabilities.screenshots
      refute session.capabilities.trusted_input
      refute session.capabilities.pools

      assert_receive {:server_version, binary}
      assert binary == fake_binary()
      assert_receive {:server_start, opts}
      assert opts[:binary] == fake_binary()
      assert opts[:port] == 9555
      assert opts[:startup_timeout] == 2_000
      assert opts[:args] == ["--slim"]
      assert_receive {:conn_open, "http://127.0.0.1:9555"}
      assert_receive {:page_new, :fake_conn}
    end

    test "lets Crane bind a free port when none is configured" do
      assert {:ok, _session} = Crane.start_session()
      assert_receive {:server_start, opts}
      assert opts[:port] == 0
    end

    test "refuses a binary that isn't Crane (e.g. Google's container tool)" do
      :persistent_term.put({__MODULE__, :version}, {:error, {:not_crane, "v0.20.2"}})

      assert {:error, %Error.AdapterError{message: message}} = Crane.start_session()
      assert message =~ "is not the Crane browser"
      assert message =~ "github:crane-casa/crane"
      refute_received {:server_start, _}
    end

    test "reports a missing binary path" do
      assert {:error, %Error.AdapterError{message: message}} =
               Crane.start_session(binary_path: "/nonexistent/crane")

      assert message =~ "Crane binary not found at /nonexistent/crane"
    end

    test "reports a Crane startup failure" do
      :persistent_term.put({__MODULE__, :server_start}, {:error, {:startup_timeout, "http://127.0.0.1:1"}})

      assert {:error, %Error.AdapterError{message: "Failed to start Crane"}} = Crane.start_session()
      refute_received {:conn_open, _}
    end

    test "stops Crane when the CDP connection fails" do
      :persistent_term.put({__MODULE__, :conn_open}, {:error, :econnrefused})

      assert {:error, %Error.AdapterError{message: "Failed to connect to Crane over CDP"}} =
               Crane.start_session(port: 9556)

      assert_receive {:server_stop, %{port: 9556}}
    end

    test "requires the light_cdp optional dependency" do
      assert {:error, %Error.AdapterError{message: message}} =
               Crane.start_session(connection_module: Module.concat(["Missing", "LightCDP"]))

      assert message =~ "light_cdp"
    end
  end

  describe "operations" do
    setup do
      {:ok, session} = Crane.start_session(port: 9557)
      flush()
      {:ok, session: session}
    end

    test "navigate/3 records the URL and passes the timeout", %{session: session} do
      assert {:ok, session, %{url: "https://example.com"}} =
               Crane.navigate(session, "https://example.com", timeout: 1_234)

      assert session.connection.current_url == "https://example.com"
      assert_receive {:page_navigate, %{fake: :page}, "https://example.com", [timeout: 1_234]}
    end

    test "navigate/3 wraps failures as navigation errors", %{session: session} do
      assert {:error, %Error.NavigationError{}} = Crane.navigate(session, "https://fail.example", [])
    end

    test "click/3 dispatches the click in JavaScript with the selector JSON-encoded", %{session: session} do
      selector = ~s|button[data-x="a'b"]|
      assert {:ok, ^session, %{selector: ^selector}} = Crane.click(session, selector, [])

      assert_receive {:runtime_evaluate, :fake_conn, %{expression: script, awaitPromise: true}, 30_000, "sid-1"}
      assert script =~ Jason.encode!(selector)
      assert script =~ "el.click()"
      assert script =~ "mousedown"
    end

    test "click/3 reports a selector that matches nothing", %{session: session} do
      assert {:error, %Error.ElementError{}} = Crane.click(session, "#missing", [])
    end

    test "type/4 inserts text natively", %{session: session} do
      assert {:ok, _session, %{selector: "#q"}} = Crane.type(session, "#q", "hello", timeout: 500)
      assert_receive {:page_fill, _page, "#q", "hello", [timeout: 500]}
    end

    test "screenshot/2 is unsupported in Crane 0.1", %{session: session} do
      assert {:error, %Error.AdapterError{message: message, details: details}} = Crane.screenshot(session, [])
      assert message =~ "no layout or paint"
      assert details.crane_version == "0.1.0"
    end

    test "extract_content/2 converts the selected HTML", %{session: session} do
      assert {:ok, _session, %{content: markdown, format: :markdown}} =
               Crane.extract_content(session, selector: "main")

      assert markdown =~ "Hello"
      assert markdown =~ "World"

      assert {:ok, _session, %{content: "Hello\nWorld", format: :text}} =
               Crane.extract_content(session, selector: "main", format: :text)

      assert {:ok, _session, %{content: html, format: :html}} =
               Crane.extract_content(session, selector: "h1", format: :html)

      assert html =~ "<h1>Hello</h1>"
    end

    test "extract_content/2 rejects unmatched selectors and unknown formats", %{session: session} do
      assert {:error, %Error.AdapterError{message: "Selector did not match Crane page content"}} =
               Crane.extract_content(session, selector: ".nope")

      assert {:error, %Error.AdapterError{message: "Unsupported Crane extract format"}} =
               Crane.extract_content(session, format: :pdf)
    end

    test "evaluate/3 awaits promises and returns the value", %{session: session} do
      assert {:ok, _session, %{result: %{"answer" => 42}}} =
               Crane.evaluate(session, "Promise.resolve({answer: 42})", timeout: 700)

      assert_receive {:runtime_evaluate, :fake_conn, params, 700, "sid-1"}
      assert params.awaitPromise == true
      assert params.returnByValue == true
    end

    test "evaluate/3 returns nil for undefined and errors for exceptions", %{session: session} do
      assert {:ok, _session, %{result: nil}} = Crane.evaluate(session, "undefined", [])

      assert {:error,
              %Error.AdapterError{message: "Evaluate failed", details: %{reason: {:javascript_error, "Error: boom"}}}} =
               Crane.evaluate(session, "throw new Error('boom')", [])
    end

    test "supported_commands/0 lists only the layout-free visibility commands" do
      assert Crane.supported_commands() == [:wait_for_selector, :is_visible]
    end

    test "wait_for_selector is native and gives CDP more time than the page-side wait", %{session: session} do
      assert {:ok, _session, %{result: %{"found" => true}}} =
               Browser.wait_for_selector(session, "#ready", timeout: 2_000)

      assert_receive {:runtime_evaluate, _conn, %{expression: script, awaitPromise: true}, 7_000, _sid}
      assert script =~ "craneVisible"
      assert script =~ "getComputedStyle"
      refute script =~ "offsetParent"
    end

    test "wait_for_selector reports a timeout when the element never appears", %{session: session} do
      assert {:error, %Error.TimeoutError{}} = Browser.wait_for_selector(session, "#never", timeout: 100)
    end

    test "is_visible uses the computed-style check", %{session: session} do
      assert {:ok, _session, %{result: %{"exists" => true, "visible" => true}}} =
               Browser.is_visible(session, "#shown")

      assert_receive {:runtime_evaluate, _conn, %{expression: script}, _timeout, _sid}
      assert script =~ "craneVisible"
    end

    test "unlisted commands fall back to JavaScript instead of reaching command/3", %{session: session} do
      assert {:error, %Error.InvalidError{}} = Crane.command(session, :get_title, [])
      assert {:ok, _session, %{title: "Crane Fixture"}} = Browser.get_title(session)
    end

    test "end_session/1 closes the connection and stops Crane", %{session: session} do
      assert :ok = Crane.end_session(session)
      assert_receive {:conn_close, :fake_conn}
      assert_receive {:server_stop, %{port: 9557}}
    end

    test "actions use the layout-free results", %{session: session} do
      assert {:ok, %{visible: true, exists: true}} =
               IsVisible.run(%{selector: "#shown"}, %{session: session})

      assert {:ok, %{elapsed_ms: 5, status: "success"}} =
               WaitForSelector.run(%{selector: "#shown"}, %{session: session})
    end
  end

  defmodule FakeExec do
    def start, do: {:error, {:already_started, self()}}

    def run([binary, port, "--mcp-port=off"], [:monitor, :stderr, {:stdout, :null}]) do
      send(owner(), {:launch, self(), port})

      case binary do
        "ready" ->
          send(self(), {:stderr, 42, "crane 0.1.0\nDevTools listening on ws://127.0."})
          send(self(), {:stderr, 42, "0.1:9555/devtools/browser/fixture\n"})

        "busy" ->
          send(self(), {:DOWN, 42, :process, self(), {:exit_status, 256}})

        "silent" ->
          :ok
      end

      {:ok, self(), 42}
    end

    def stop(pid), do: send(owner(), {:stop, pid})

    defp owner, do: :persistent_term.get({Jido.Browser.Adapters.CraneTest, :owner})
  end

  describe "Server.start/1" do
    test "reads the child process's own endpoint across stderr chunks" do
      assert {:ok, server} = Server.start([binary: "ready"], FakeExec)
      assert_receive {:launch, pid, "--remote-debugging-port=0"}
      assert server.endpoint == "http://127.0.0.1:9555"
      assert :ok = Server.stop(server)
      assert_receive {:stop, ^pid}
    end

    test "stops on early exit, incorrect port or missing banner" do
      for {binary, reason} <- [
            {"busy", {:launch_failed, {:exit_status, 256}}},
            {"ready", :unexpected_crane_port},
            {"silent", :startup_timeout}
          ] do
        assert {:error, ^reason} = Server.start([binary: binary, port: 9888, startup_timeout: 50], FakeExec)
        assert_receive {:launch, pid, "--remote-debugging-port=9888"}
        assert_receive {:stop, ^pid}
      end
    end

    test "extra flags cannot change the listeners" do
      for flag <- ["--remote-debugging-port=9222", "--remote-debugging-pipe", "--mcp-port=9223", "--mcp"] do
        assert {:error, :invalid_crane_args} = Server.start([binary: "ready", args: [flag]], FakeExec)
      end

      refute_received {:launch, _, _}
    end
  end

  describe "Server.version/1" do
    test "accepts Crane and rejects other binaries named crane" do
      dir = Path.join(System.tmp_dir!(), "jido_browser_crane_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      crane = script(dir, "crane", ~s|echo "crane 0.1.0 (1ca8672a7)"|)
      nightly = script(dir, "crane-nightly", ~s|echo "crane 0.2.0-dev (abc)"|)
      google = script(dir, "google-crane", ~s|echo "v0.20.2"|)
      broken = script(dir, "broken", "exit 3")

      assert {:ok, "0.1.0"} = Server.version(crane)
      assert {:ok, "0.2.0-dev"} = Server.version(nightly)
      assert {:error, {:not_crane, "v0.20.2" <> _}} = Server.version(google)
      assert {:error, {:version_failed, 3, _}} = Server.version(broken)
    end
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  # Any existing file works: the fake server never executes it.
  defp fake_binary, do: Path.expand(__ENV__.file)

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end
