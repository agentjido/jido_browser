defmodule Jido.Browser.AdapterHandlesCommandTest do
  use ExUnit.Case, async: true

  alias Jido.Browser.Adapter

  defmodule NoCommand do
    def evaluate(_session, _script, _opts), do: :ok
  end

  defmodule AllCommands do
    def command(_session, _action, _opts), do: :ok
  end

  defmodule ExplicitAll do
    def command(_session, _action, _opts), do: :ok
    def supported_commands, do: :all
  end

  defmodule SomeCommands do
    def command(_session, _action, _opts), do: :ok
    def supported_commands, do: [:wait_for_selector, :is_visible]
  end

  test "adapters without command/3 handle nothing natively" do
    refute Adapter.handles_command?(NoCommand, :get_title)
  end

  test "command/3 without supported_commands/0 keeps today's behaviour: every action" do
    assert Adapter.handles_command?(AllCommands, :get_title)
    assert Adapter.handles_command?(AllCommands, :list_tabs)
  end

  test "supported_commands/0 returning :all handles every action" do
    assert Adapter.handles_command?(ExplicitAll, :anything)
  end

  test "supported_commands/0 limits command/3 to the listed actions" do
    assert Adapter.handles_command?(SomeCommands, :wait_for_selector)
    assert Adapter.handles_command?(SomeCommands, :is_visible)
    refute Adapter.handles_command?(SomeCommands, :get_title)
  end

  test "built-in adapters keep their previous routing" do
    for adapter <- [
          Jido.Browser.Adapters.AgentBrowser,
          Jido.Browser.Adapters.Vibium,
          Jido.Browser.Adapters.Web,
          Jido.Browser.Adapters.Lightpanda
        ] do
      Code.ensure_loaded!(adapter)
      previous = function_exported?(adapter, :command, 3)
      assert Adapter.handles_command?(adapter, :get_title) == previous, inspect(adapter)
    end
  end
end
