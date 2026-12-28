defmodule Eirinchan.Posts.InterleavingTest do
  use Eirinchan.DataCase, async: false
  alias Eirinchan.Posts
  alias Eirinchan.Runtime.Config

  defmodule PauseRepo do
    for {name, arity} <- Eirinchan.Repo.__info__(:functions),
        name in [
          :one,
          :one!,
          :all,
          :get,
          :get!,
          :get_by,
          :get_by!,
          :insert,
          :insert!,
          :insert_all,
          :update,
          :update_all,
          :delete_all,
          :preload,
          :query,
          :query!,
          :rollback,
          :exists?,
          :aggregate,
          :in_transaction?
        ] do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: apply(Eirinchan.Repo, unquote(name), [unquote_splicing(args)])
    end

    def transaction(fun) do
      if Process.get(:after_prepare), do: Process.delete(:after_prepare).()
      Eirinchan.Repo.transaction(fun)
    end
  end

  defmodule PausePreparer do
    def prepare_uploads(a, c, o) do
      result = Posts.UploadPreparation.prepare_uploads(a, c, o)
      Process.put(:after_prepare, Process.delete(:interleave))
      result
    end

    defdelegate cleanup_uploads(a), to: Posts.UploadPreparation
  end

  test "interleaved submissions" do
    for mode <- ["thread", "global"] do
      b =
        board_fixture(%{
          config_overrides: %{generation_strategy: "build_on_load", duplicate_file_mode: mode}
        })

      c = Config.compose(nil, %{}, b.config_overrides, request_host: "example.test")
      t = thread_fixture(b)
      f = upload_fixture("fixture.png", mode)
      g = duplicate_upload_fixture(f, "copy.png")

      Process.put(:interleave, fn ->
        other = reply_fixture(b, t, %{body: "other comment", file: g})
        Process.put(:other, other)
      end)

      result =
        Posts.create_post(
          b,
          %{
            "body" => "first comment",
            "thread" => to_string(t.public_id),
            "file" => f,
            "post" => "New Reply"
          },
          config: c,
          request: %{referer: "http://example.test/#{b.uri}/index.html"},
          repo: PauseRepo,
          upload_preparer: PausePreparer
        )

      assert Process.delete(:other)
      assert {:error, :duplicate_file} = result
    end
  end
end
