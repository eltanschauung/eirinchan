defmodule Eirinchan.Tripcode do
  @moduledoc false

  alias Eirinchan.Command

  @command_timeout_ms 2_000

  @php_tripcode_script """
  [$name, $secure_trip_salt, $custom_tripcodes] = json_decode(fgets(STDIN), true, 512, JSON_THROW_ON_ERROR);

  if (!is_array($custom_tripcodes)) {
      $custom_tripcodes = array();
  }

  if (!preg_match('/^([^#]+)?(##|#)(.+)$/u', $name, $match)) {
      echo json_encode(array('name' => $name, 'tripcode' => null));
      exit(0);
  }

  $display_name = $match[1];
  $secure = $match[2] === '##';
  $trip = $match[3];

  $trip = mb_convert_encoding($trip, 'Shift_JIS', 'UTF-8');
  $salt = substr($trip . 'H..', 1, 2);
  $salt = preg_replace('/[^.-z]/', '.', $salt);
  $salt = strtr($salt, ':;<=>?@[\\\\]^_`', 'ABCDEFGabcdef');

  if ($secure) {
      $custom_key = "##" . $trip;

      if (isset($custom_tripcodes[$custom_key])) {
          $tripcode = $custom_tripcodes[$custom_key];
      } else {
          $tripcode = '!!' . substr(
              crypt(
                  $trip,
                  str_replace(
                      '+',
                      '.',
                      '_..A.' . substr(base64_encode(sha1($trip . $secure_trip_salt, true)), 0, 4)
                  )
              ),
              -10
          );
      }
  } else {
      $custom_key = "#" . $trip;

      if (isset($custom_tripcodes[$custom_key])) {
          $tripcode = $custom_tripcodes[$custom_key];
      } else {
          $tripcode = '!' . substr(crypt($trip, $salt), -10);
      }
  }

  echo json_encode(array('name' => $display_name, 'tripcode' => $tripcode));
  """

  def split_name_and_tripcode(name, config) when is_binary(name) do
    case Regex.run(~r/^(.*?)(##?)(.+)$/u, name) do
      [_, display_name, _marker, _secret] ->
        run_tripcode_command(name, config, display_name)

      _ ->
        {trim_to_nil(name), nil}
    end
  end

  def split_name_and_tripcode(name, _config), do: {name, nil}

  # Extract only the displayed identity without calculating/storing a tripcode
  # or exposing its password to a non-post destination such as feedback.
  def display_name(name) when is_binary(name) do
    case Regex.run(~r/^(.*?)(##?)(.+)$/u, String.trim(name)) do
      [_, display_name, _marker, _secret] -> trim_to_nil(display_name)
      _ -> trim_to_nil(name)
    end
  end

  def display_name(_name), do: nil

  defp run_tripcode_command(name, config, display_name) do
    php = System.find_executable("php")

    if is_binary(php) do
      secure_trip_salt = config |> Map.get(:secure_trip_salt, "") |> to_string()
      custom_tripcodes = Map.get(config, :custom_tripcode, %{})

      timeout = Application.get_env(:eirinchan, :tripcode_command_timeout_ms, @command_timeout_ms)

      case Command.run(
             php,
             ["-r", @php_tripcode_script, "--"],
             stdin_line: Jason.encode!([name, secure_trip_salt, custom_tripcodes]),
             stderr_to_stdout: true,
             timeout: timeout
           ) do
        {output, 0} ->
          case Jason.decode(output) do
            {:ok, %{"name" => display_name, "tripcode" => tripcode}} ->
              {trim_to_nil(display_name), trim_to_nil(tripcode)}

            _ ->
              {trim_to_nil(display_name), nil}
          end

        _ ->
          {trim_to_nil(display_name), nil}
      end
    else
      {trim_to_nil(display_name), nil}
    end
  end

  defp trim_to_nil(nil), do: nil

  defp trim_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_to_nil(value), do: value
end
