defmodule Jido.Browser.Adapters.CraneIntegrationTest do
  @moduledoc """
  Integration tests for the Crane adapter against a local fixture server.

  Run with:

      CRANE_PATH=/path/to/crane mix test test/jido_browser/adapters/crane_integration_test.exs --include integration

  Requires the Crane binary (`mise use github:crane-casa/crane@0.1.0`, or a
  release from https://github.com/crane-casa/crane/releases) and the
  `light_cdp` optional dependency.
  """
  use ExUnit.Case, async: false

  alias Jido.Browser
  alias Jido.Browser.Adapters.Crane
  alias Jido.Browser.Error
  alias Jido.Browser.TestSupport.IntegrationTestServer

  @binary System.get_env("CRANE_PATH") || System.find_executable("crane")

  @skip_reason (cond do
                  not Code.ensure_loaded?(LightCDP.Connection) ->
                    "crane integration unavailable: light_cdp optional dependency not loaded"

                  is_nil(@binary) ->
                    "crane integration unavailable: set CRANE_PATH or put crane on PATH"

                  true ->
                    nil
                end)

  @moduletag :integration
  @moduletag :crane
  @moduletag timeout: 120_000
  if @skip_reason, do: @moduletag(skip: @skip_reason)

  @command_timeout 30_000

  setup_all do
    {:ok, server} = IntegrationTestServer.start()
    on_exit(fn -> IntegrationTestServer.stop(server) end)
    {:ok, base_url: IntegrationTestServer.base_url(server)}
  end

  setup do
    case Browser.start_session(adapter: Crane, binary_path: @binary, timeout: @command_timeout) do
      {:ok, session} ->
        on_exit(fn -> Browser.end_session(session) end)
        {:ok, session: session}

      {:error, reason} ->
        flunk("Failed to start Crane integration session: #{inspect(reason)}")
    end
  end

  test "navigates, reads, evaluates and types", %{session: session, base_url: base_url} do
    assert session.connection.version =~ ~r/^\d+\.\d+\.\d+/

    {:ok, session, nav} = Browser.navigate(session, "#{base_url}/", timeout: @command_timeout)
    assert nav.url == "#{base_url}/"

    {:ok, session, %{title: "Integration Test Home"}} = Browser.get_title(session, timeout: @command_timeout)
    {:ok, session, %{url: url}} = Browser.get_url(session, timeout: @command_timeout)
    assert url == "#{base_url}/"

    {:ok, session, content} = Browser.extract_content(session, selector: "body", format: :text)
    assert content.content =~ "Integration Test Home"

    {:ok, session, %{result: "Integration Test Home"}} =
      Browser.evaluate(session, "document.querySelector('h1').textContent", timeout: @command_timeout)

    {:ok, session, %{selector: "#search-input"}} =
      Browser.type(session, "#search-input", "crane integration", timeout: @command_timeout)

    {:ok, _session, %{result: "crane integration"}} =
      Browser.evaluate(session, "document.querySelector('#search-input').value", timeout: @command_timeout)
  end

  test "clicks run page handlers through JavaScript", %{session: session, base_url: base_url} do
    {:ok, session, _} = Browser.navigate(session, "#{base_url}/refs", timeout: @command_timeout)
    {:ok, session, _} = Browser.type(session, "#ref-input", "from crane", timeout: @command_timeout)
    {:ok, session, %{selector: "#ref-button"}} = Browser.click(session, "#ref-button", timeout: @command_timeout)

    {:ok, _session, %{result: "Submitted: from crane"}} =
      Browser.evaluate(session, "document.getElementById('ref-output').textContent", timeout: @command_timeout)

    assert {:error, %Error.ElementError{}} = Browser.click(session, "#does-not-exist", timeout: @command_timeout)
  end

  test "waits for dynamic content and follows a click-triggered navigation", %{
    session: session,
    base_url: base_url
  } do
    {:ok, session, _} = Browser.navigate(session, "#{base_url}/dynamic", timeout: @command_timeout)
    {:ok, session, _} = Browser.wait_for_selector(session, "#ready-message", timeout: 5_000)

    {:ok, session, %{result: "Dynamic content ready"}} =
      Browser.evaluate(session, "document.getElementById('ready-message').textContent", timeout: @command_timeout)

    {:ok, session, _} = Browser.navigate(session, "#{base_url}/delayed-navigation", timeout: @command_timeout)
    {:ok, session, _} = Browser.click(session, "#go-next", timeout: @command_timeout)
    assert await_title(session, "Integration Test Next")
  end

  test "goes back and forward through history", %{session: session, base_url: base_url} do
    {:ok, session, _} = Browser.navigate(session, "#{base_url}/", timeout: @command_timeout)
    {:ok, session, _} = Browser.navigate(session, "#{base_url}/article", timeout: @command_timeout)

    {:ok, session, _} = Browser.back(session, timeout: @command_timeout)
    assert await_title(session, "Integration Test Home")

    {:ok, session, _} = Browser.forward(session, timeout: @command_timeout)
    assert await_title(session, "Integration Test Article")
  end

  test "judges visibility without layout and awaits promises", %{session: session} do
    html = """
    <html><body>
      <div id="shown">shown</div>
      <div id="none" style="display:none">none</div>
      <div style="display:none"><span id="nested">nested</span></div>
      <div id="invisible" style="visibility:hidden">invisible</div>
    </body></html>
    """

    url = "data:text/html," <> URI.encode(html, &URI.char_unreserved?/1)
    {:ok, session, _} = Browser.navigate(session, url, timeout: @command_timeout)

    for {selector, expected} <- [{"#shown", true}, {"#none", false}, {"#nested", false}, {"#invisible", false}] do
      assert {:ok, _session, %{result: %{"exists" => true, "visible" => ^expected}}} =
               Browser.is_visible(session, selector, timeout: @command_timeout),
             selector
    end

    assert {:ok, _session, %{result: %{"exists" => false}}} = Browser.is_visible(session, "#absent")

    {:ok, session, _} = Browser.wait_for_selector(session, "#shown", timeout: 2_000)
    {:ok, session, _} = Browser.wait_for_selector(session, "#none", state: :hidden, timeout: 2_000)
    {:ok, session, _} = Browser.wait_for_selector(session, "#none", state: :attached, timeout: 2_000)

    assert {:error, %Error.TimeoutError{}} = Browser.wait_for_selector(session, "#none", timeout: 300)

    {:ok, _session, %{result: 7}} =
      Browser.evaluate(session, "new Promise(r => setTimeout(() => r(7), 200))", timeout: @command_timeout)
  end

  test "screenshots are unsupported in Crane 0.1", %{session: session, base_url: base_url} do
    {:ok, session, _} = Browser.navigate(session, "#{base_url}/", timeout: @command_timeout)
    assert {:error, %Error.AdapterError{message: message}} = Browser.screenshot(session, timeout: @command_timeout)
    assert message =~ "no layout or paint"
  end

  defp await_title(session, expected, attempts \\ 50) do
    case Browser.get_title(session, timeout: @command_timeout) do
      {:ok, _session, %{title: ^expected}} ->
        true

      _other when attempts > 0 ->
        Process.sleep(100)
        await_title(session, expected, attempts - 1)

      other ->
        flunk("expected title #{inspect(expected)}, last answer: #{inspect(other)}")
    end
  end
end
