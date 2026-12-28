defmodule EirinchanWeb.ScriptPath do
  @moduledoc false

  def allowed?(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" -> false
      String.contains?(trimmed, ["\u0000", "\r", "\n", "\t"]) -> false
      Regex.match?(~r/^[a-z][a-z0-9+.-]*:/i, trimmed) -> false
      String.contains?(trimmed, "\\") -> false
      String.starts_with?(trimmed, ["http://", "https://", "//"]) -> false
      String.contains?(trimmed, "..") -> false
      true -> true
    end
  end
end
