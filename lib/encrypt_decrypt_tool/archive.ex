defmodule EncryptDecryptTool.Archive do
  @moduledoc """
  Zip a folder / unzip an archive using Erlang's built-in `:zip` module —
  no external dependency needed for this part.
  """

  @doc """
  Zips `dir` into `out` (a .zip path). Returns `{:ok, out}` or `{:error, reason}`.

  `exclude` is a list of gitignore-style glob patterns (see
  `EncryptDecryptTool.Config.exclude_patterns/0`) evaluated relative to
  `dir`: a pattern with no `/` matches its basename at any depth (e.g.
  `"deps"` skips `deps/` wherever it appears), a pattern containing `/` is
  anchored to `dir`. Matching a directory excludes everything under it.
  """
  def pack(dir, out, exclude \\ []) do
    dir = Path.expand(dir)

    cond do
      not File.dir?(dir) ->
        {:error, "not a directory: #{dir}"}

      true ->
        relative = list_files_relative(dir, exclude)

        if relative == [] do
          {:error, "no files found under #{dir}"}
        else
          label = "packing #{length(relative)} file(s), #{human_size(total_size(dir, relative))}"
          files = Enum.map(relative, &String.to_charlist/1)

          with_heartbeat(label, fn ->
            out
            |> String.to_charlist()
            |> :zip.create(files, cwd: String.to_charlist(dir))
          end)
          |> case do
            {:ok, _} -> {:ok, out}
            {:error, reason} -> {:error, inspect(reason)}
          end
        end
    end
  end

  @doc "Extracts `zip_path` into `out_dir`. Returns `{:ok, [paths]}` or `{:error, reason}`."
  def unpack(zip_path, out_dir) do
    if not File.regular?(zip_path) do
      {:error, "not a file: #{zip_path}"}
    else
      File.mkdir_p!(out_dir)

      zip_path
      |> String.to_charlist()
      |> :zip.extract(cwd: String.to_charlist(out_dir))
      |> case do
        {:ok, extracted} -> {:ok, Enum.map(extracted, &List.to_string/1)}
        {:error, reason} -> {:error, inspect(reason)}
      end
    end
  end

  defp list_files_relative(dir, exclude) do
    excluded = excluded_paths(dir, exclude)

    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(&MapSet.member?(excluded, &1))
    |> Enum.map(&Path.relative_to(&1, dir))
  end

  defp excluded_paths(_dir, []), do: MapSet.new()

  defp excluded_paths(dir, patterns) do
    patterns
    |> Enum.flat_map(&matching_paths(dir, &1))
    |> Enum.flat_map(&with_descendants/1)
    |> MapSet.new()
  end

  # A pattern with no "/" matches its basename at any depth ("deps" catches
  # both "deps/" and "sub/deps/"); a pattern containing "/" is anchored to
  # `dir` only.
  defp matching_paths(dir, pattern) do
    pattern = String.trim_trailing(pattern, "/")
    glob = if String.contains?(pattern, "/"), do: pattern, else: Path.join("**", pattern)

    dir
    |> Path.join(glob)
    |> Path.wildcard(match_dot: true)
  end

  defp with_descendants(path) do
    if File.dir?(path) do
      [path | Path.wildcard(Path.join(path, "**"), match_dot: true)]
    else
      [path]
    end
  end

  defp total_size(dir, relative_paths) do
    Enum.reduce(relative_paths, 0, fn rel, acc ->
      case File.stat(Path.join(dir, rel)) do
        {:ok, %File.Stat{size: size}} -> acc + size
        _ -> acc
      end
    end)
  end

  defp human_size(bytes) when bytes >= 1_000_000_000,
    do: "#{Float.round(bytes / 1_000_000_000, 2)} GB"

  defp human_size(bytes) when bytes >= 1_000_000, do: "#{Float.round(bytes / 1_000_000, 1)} MB"
  defp human_size(bytes) when bytes >= 1_000, do: "#{Float.round(bytes / 1_000, 1)} KB"
  defp human_size(bytes), do: "#{bytes} B"

  # `:zip.create/3` is a single blocking call with no progress callback, so
  # this can't show real per-file percentage — it runs the work in a Task
  # and prints an elapsed-time heartbeat on the same line until it returns.
  # Silent for fast packs: nothing is printed before the first 250ms tick.
  defp with_heartbeat(label, fun) do
    fun
    |> Task.async()
    |> await_with_heartbeat(label, System.monotonic_time(:millisecond), false)
  end

  defp await_with_heartbeat(task, label, started_at, printed?) do
    case Task.yield(task, 250) do
      {:ok, result} ->
        if printed?, do: IO.write(:stderr, "\r" <> String.duplicate(" ", 80) <> "\r")
        result

      nil ->
        elapsed = Float.round((System.monotonic_time(:millisecond) - started_at) / 1000, 1)
        IO.write(:stderr, "\r#{label} — #{elapsed}s elapsed")
        await_with_heartbeat(task, label, started_at, true)
    end
  end
end
