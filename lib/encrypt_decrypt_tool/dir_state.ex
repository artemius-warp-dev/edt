defmodule EncryptDecryptTool.DirState do
  @moduledoc """
  Auto-managed per-directory state in `.edt-drive.exs` (like `.git/`
  remembering a remote) — not meant to be hand-edited like `.edt.exs`.
  Holds the Drive file a directory's `push` upserts into (`:file_id`) and
  a fingerprint of what was last pushed (`:fingerprint`, for
  `push --if-changed`).
  """

  @filename ".edt-drive.exs"

  @doc "The state file's name inside a directory."
  def filename, do: @filename

  @doc "The value stored under `key` for `dir`, or `nil`."
  def get(nil, _key), do: nil
  def get(dir, key), do: Map.get(read(dir), key)

  @doc "Merges `values` (a keyword list) into `dir`'s state. A `nil` dir is a no-op."
  def put(nil, _values), do: :ok

  def put(dir, values) do
    state = Map.merge(read(dir), Map.new(values))
    File.write(Path.join(dir, @filename), inspect(state, limit: :infinity) <> "\n")
  end

  defp read(dir) do
    path = Path.join(dir, @filename)

    if File.exists?(path) do
      case Code.eval_file(path) do
        {%{} = state, _bindings} -> state
        _ -> %{}
      end
    else
      %{}
    end
  rescue
    _ -> %{}
  end
end
