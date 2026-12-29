defmodule EirinchanWeb.CodeMapController do
  use EirinchanWeb, :controller

  plug(EirinchanWeb.Plugs.RequireModerator)
  plug(EirinchanWeb.Plugs.RequireModeratorRole, role: "mod")

  def show(conn, params) do
    paths = EirinchanWeb.CodeMap.paths()
    current = Enum.find(paths, &(&1.id == params["flow"]))
    step = Enum.find(1..4, 1, &(Integer.to_string(&1) == params["step"]))

    conn
    |> put_private(:skip_public_document_cache, true)
    |> put_resp_header("x-robots-tag", "noindex, nofollow, noarchive")
    |> put_root_layout(false)
    |> render(:show, layout: false, paths: paths, current: current, step: step)
  end
end
